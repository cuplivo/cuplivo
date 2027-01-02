import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/services/plugins/plugin_page_engine.dart';
import '../../../core/services/plugins/plugin_page_engines.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../l10n/app_localizations.dart';

/// One plugin page, placed by the surface that shows it.
///
/// The engine is created and kept by [PluginPageEngines]; this widget only puts
/// its platform view where the surface's body is. That is the whole of round
/// U-WebView-Host A: because the native view sits in the page's own subtree, a
/// drawer, a search suggestion or a dialog drawn later is above it by Flutter's
/// own paint order — on iOS and macOS too, where the platform composites the
/// WebView itself and a later Flutter sibling could never cover it.
///
/// The first attach waits for the route transition to finish and is covered by
/// the theme's surface colour until the document has loaded, so opening a page
/// does not create a visible WKWebView mid-transition (issue #1170) and does not
/// flash a stretched 1×1 document (issue #1169). Hiding is the browser's
/// inactive-tab rule: [Visibility] with `maintainState`, never a reload.
class PluginPageView extends StatefulWidget {
  const PluginPageView({
    super.key,
    required this.runtimeKey,
    this.prepare,
    this.onTerminalFailure,
  });

  final PluginRuntimeKey runtimeKey;

  /// Rebuilds the runtime after the platform takes the page away. Null when the
  /// surface cannot prepare one (a widget test), in which case a terminated page
  /// shows the error instead of remounting.
  final Future<bool> Function()? prepare;

  /// Called once when this host reaches the terminal failure state. A refused
  /// claim is a placeholder, not this failure, and does not notify.
  final VoidCallback? onTerminalFailure;

  @override
  State<PluginPageView> createState() => _PluginPageViewState();
}

class _PluginPageViewState extends State<PluginPageView>
    with WidgetsBindingObserver {
  PluginPageEngine? _engine;
  Widget? _nativeView;
  StreamSubscription<PluginRuntimeKey>? _drops;
  StreamSubscription<PluginRuntimeKey>? _contested;
  StreamSubscription<void>? _claimChanges;

  Animation<double>? _entryAnimation;
  Animation<double>? _coverAnimation;

  bool _attached = false;
  bool _duplicate = false;
  bool _negotiating = false;
  bool _claimed = false;
  bool _visible = true;
  bool _notifiedVisible = false;
  bool _viewReady = false;
  bool _documentReady = false;
  bool _failed = false;
  bool _mounting = false;
  bool _mountTried = false;
  bool _needsRemount = false;
  bool _recovering = false;
  bool _resumed = true;
  int _recoveries = 0;
  int _recoverySeq = 0;
  int _epoch = 0;
  Timer? _claimGrace;

  @override
  void initState() {
    super.initState();
    _resumed = _isForeground;
    WidgetsBinding.instance.addObserver(this);
    _drops = PluginPageEngines.instance.dropped.listen(_onDropped);
    _contested = PluginPageEngines.instance.contested.listen(_onContested);
    _claimChanges = PluginPageEngines.instance.claimChanges.listen(
      (_) => _claimsChanged(),
    );
  }

  static bool get _isForeground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _resumed) return;
    _resumed = resumed;
    if (!mounted) return;
    if (!resumed) {
      // Keep the pin and the provider's visibility: only the engine pauses.
      final engine = _engine;
      if (engine != null) {
        unawaited(engine.setVisible(false).catchError((Object _) {}));
      }
      return;
    }
    _recoveries = 0;
    final engine = _engine;
    if (engine != null && _visible) {
      unawaited(engine.setVisible(true).catchError((Object _) {}));
    }
    if (_visible) {
      _ensureClaim();
      if (_claimed) _reportVisible();
      if (_presentationSettled && !_attached) _scheduleAttach();
      _flushPendingRecovery();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _watchRouteMotion();
    final visible = _computeVisible();
    if (visible != _visible) {
      _visible = visible;
      _syncVisibility();
    }
    if (visible) {
      _ensureClaim();
      if (_claimed) _reportVisible();
    }
    if (!_mountTried) {
      _mountTried = true;
      unawaited(_mount());
    }
    if (_visible && _resumed && _presentationSettled && !_attached) {
      _scheduleAttach();
    }
    if (_visible && _resumed && _needsRemount) _flushPendingRecovery();
  }

  bool _computeVisible() {
    // An opaque route above this one disables `TickerMode` for the whole
    // offstage subtree (Overlay's `tickerEnabled: false`), while a dialog does
    // not — and a dialog must paint *over* a page that stays visible, which is
    // the whole point of the view living in this route.
    return TickerMode.valuesOf(context).enabled && Visibility.of(context);
  }

  void _watchRouteMotion() {
    final route = ModalRoute.of(context);
    final entry = route?.animation;
    final cover = route?.secondaryAnimation;
    if (identical(_entryAnimation, entry) &&
        identical(_coverAnimation, cover)) {
      return;
    }
    _entryAnimation?.removeStatusListener(_motionChanged);
    _coverAnimation?.removeStatusListener(_motionChanged);
    _entryAnimation = entry;
    _coverAnimation = cover;
    _entryAnimation?.addStatusListener(_motionChanged);
    _coverAnimation?.addStatusListener(_motionChanged);
  }

  void _motionChanged(AnimationStatus status) {
    if (_presentationSettled && mounted) _scheduleAttach();
  }

  /// A route is settled when its own entry finished and nothing covers it.
  /// Every widget sits in *some* route; a pane body's route is already complete,
  /// so it attaches on the next frame, exactly like a non-route surface.
  bool get _presentationSettled {
    final route = ModalRoute.of(context);
    if (route == null) return true;
    final entry = route.animation;
    final cover = route.secondaryAnimation;
    return (entry == null || entry.status == AnimationStatus.completed) &&
        (cover == null || cover.status == AnimationStatus.dismissed);
  }

  void _scheduleAttach() {
    if (!mounted || !_resumed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _resumed) _attach();
    });
  }

  Future<void> _mount() async {
    if (_mounting || !mounted) return;
    _mounting = true;
    try {
      final engine = await PluginPageEngines.instance.viewFor(
        widget.runtimeKey,
      );
      if (!mounted) return;
      if (engine.isDisposed) {
        _markFailed();
        return;
      }
      setState(() {
        _engine = engine;
        _failed = false;
      });
      unawaited(_watchDocument(engine));
      unawaited(
        engine.setVisible(_visible && _resumed).catchError((Object _) {}),
      );
      if (_visible && _resumed && _presentationSettled) _scheduleAttach();
    } catch (error) {
      if (!mounted) return;
      _markFailed();
    } finally {
      _mounting = false;
    }
  }

  Future<void> _watchDocument(PluginPageEngine engine) async {
    try {
      await engine.ready;
      if (!mounted || !identical(_engine, engine)) return;
      setState(() => _documentReady = true);
    } catch (error) {
      if (!mounted || !identical(_engine, engine)) return;
      _markFailed();
    }
  }

  /// Claims the engine for this host and builds its one platform view.
  ///
  /// A second host for the same key is refused and shows a placeholder: mounting
  /// the same native view twice is exactly what the old app-level host's single
  /// claim prevented.
  void _attach() {
    final engine = _engine;
    if (!mounted ||
        _attached ||
        _duplicate ||
        !_visible ||
        !_resumed ||
        !_presentationSettled ||
        engine == null) {
      return;
    }
    _ensureClaim();
    if (!_claimed) return;
    _reportVisible();
    final epoch = ++_epoch;
    final view = engine.buildView();
    setState(() {
      _nativeView = view;
      _attached = true;
      _viewReady = false;
    });
    unawaited(_awaitView(engine, epoch));
  }

  Future<void> _awaitView(PluginPageEngine engine, int epoch) async {
    try {
      await engine.viewReady;
      if (!mounted || epoch != _epoch || !identical(_engine, engine)) return;
      try {
        await engine.setVisible(_visible && _resumed);
      } catch (_) {
        // Focus or media controls must not strand the viewport.
      }
      if (!mounted || epoch != _epoch) return;
      setState(() => _viewReady = true);
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      _markFailed();
    }
  }

  void _syncVisibility() {
    final engine = _engine;
    if (engine != null) {
      unawaited(
        engine.setVisible(_visible && _resumed).catchError((Object _) {}),
      );
    }
    if (_visible) {
      _ensureClaim();
      if (_claimed) _reportVisible();
      if (_resumed && (_attached || _presentationSettled)) {
        _scheduleAttach();
      }
      return;
    }
    _reportHidden();
  }

  void _claimsChanged() {
    if (!mounted || !_duplicate) return;
    if (PluginPageEngines.instance.isClaimed(widget.runtimeKey)) return;
    _claimGrace?.cancel();
    _claimGrace = null;
    _negotiating = false;
    setState(() => _duplicate = false);
    _ensureClaim();
    if (_claimed) {
      _reportVisible();
      if (_needsRemount) {
        _flushPendingRecovery();
      } else {
        _scheduleAttach();
      }
    }
  }

  void _reportVisible() {
    if (_notifiedVisible || !_claimed || !_visible) return;
    _notifiedVisible = true;
    PluginPageEngines.instance.reportVisibility(widget.runtimeKey, this, true);
  }

  void _reportHidden() {
    if (!_notifiedVisible) return;
    _notifiedVisible = false;
    PluginPageEngines.instance.reportVisibility(widget.runtimeKey, this, false);
  }

  /// Someone else needs the view while this host is offstage.
  ///
  /// The engine stays — its document is the page — but the platform view must
  /// come out of this route's tree so the waiting host can attach it (the
  /// keep-alive token is what makes that a reattach, not a reload). When this
  /// route comes back on screen it claims and attaches again.
  void _onContested(PluginRuntimeKey key) {
    if (key != widget.runtimeKey || !mounted) return;
    if (_visible) return;
    _standDown();
  }

  void _standDown() {
    if (!mounted || !_claimed) return;
    _epoch++;
    _claimed = false;
    // The claim is what owns the visible flag: releaseClaim has told the
    // provider this surface is hidden, so a later claim must report visible
    // again.
    _notifiedVisible = false;
    _claimGrace?.cancel();
    _claimGrace = null;
    _negotiating = false;
    PluginPageEngines.instance.releaseClaim(widget.runtimeKey, this);
    setState(() {
      _nativeView = null;
      _attached = false;
      _viewReady = false;
      _duplicate = false;
    });
  }

  /// One host per page.
  ///
  /// The claim is taken as soon as this surface is showing the page, not only
  /// when a native view exists: a build with no embedded WebView has no engine,
  /// and a second host must still not mount anything while the first one's slot
  /// is alive.
  void _ensureClaim() {
    if (_claimed || _duplicate) return;
    if (PluginPageEngines.instance.claim(widget.runtimeKey, this)) {
      _claimed = true;
      _claimGrace?.cancel();
      _claimGrace = null;
      _negotiating = false;
      return;
    }
    debugPrint(
      'plugin page ${widget.runtimeKey.id}: already hosted by another view',
    );
    // A refusal is not an error yet: the current holder may be offstage and
    // about to hand the view over. Show the normal cover while that is
    // negotiated, and only call the page broken if nothing happened.
    _negotiating = true;
    _claimGrace?.cancel();
    _claimGrace = Timer(const Duration(milliseconds: 600), () {
      if (!mounted || !_duplicate) return;
      setState(() => _negotiating = false);
    });
    setState(() => _duplicate = true);
  }

  void _onDropped(PluginRuntimeKey key) {
    if (key != widget.runtimeKey || !mounted) return;
    final owned = _claimed;
    _epoch++;
    _recoverySeq++;
    _recovering = false;
    if (owned) {
      PluginPageEngines.instance.releaseClaim(widget.runtimeKey, this);
    }
    _claimed = false;
    _notifiedVisible = false;
    _claimGrace?.cancel();
    _claimGrace = null;
    _negotiating = false;
    setState(() {
      _engine = null;
      _nativeView = null;
      _attached = false;
      _viewReady = false;
      _documentReady = false;
      if (owned) {
        _duplicate = false;
        _failed = false;
      }
    });
    _needsRemount = true;
    // A host without the claim only drops its stale engine: the owner rebuilds
    // it, and this host joins that rebuild when it takes the view over.
    if (!owned || !_resumed || !_visible) return;
    _flushPendingRecovery();
  }

  void _flushPendingRecovery() {
    if (!mounted || !_resumed || !_visible || !_needsRemount) return;
    if (_recovering) return;
    if (PluginPageEngines.instance.isMounted(widget.runtimeKey)) {
      _needsRemount = false;
      unawaited(_mount());
      return;
    }
    if (_recoveries >= 1) {
      _needsRemount = false;
      _markFailed();
      return;
    }
    _needsRemount = false;
    _scheduleRemount();
  }

  void _scheduleRemount() {
    if (!mounted || !_resumed || !_visible || _recovering) return;
    _recovering = true;
    final seq = ++_recoverySeq;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || seq != _recoverySeq) return;
      if (!_resumed || !_visible) {
        _recovering = false;
        _needsRemount = true;
        return;
      }
      if (_recoveries >= 1) {
        _markFailed();
        return;
      }
      _recoveries++;
      unawaited(_remount(seq));
    });
  }

  Future<void> _remount(int seq) async {
    final prepare = widget.prepare;
    if (prepare != null) {
      var ok = false;
      try {
        ok = await prepare();
      } catch (error) {
        debugPrint(
          'plugin page ${widget.runtimeKey.id}: prepare failed: $error',
        );
      }
      if (!mounted || seq != _recoverySeq) return;
      if (!ok) {
        _markFailed();
        return;
      }
    }
    if (!mounted || seq != _recoverySeq) return;
    if (!_resumed || !_visible) {
      _recovering = false;
      _needsRemount = true;
      if (_recoveries > 0) _recoveries--;
      return;
    }
    await _mount();
    if (!mounted || seq != _recoverySeq) return;
    _recovering = false;
    _flushPendingRecovery();
  }

  void _markFailed() {
    if (!mounted) return;
    _recoverySeq++;
    _recovering = false;
    _needsRemount = false;
    if (_failed) return;
    setState(() => _failed = true);
    widget.onTerminalFailure?.call();
  }

  @override
  void dispose() {
    _epoch++;
    _recoverySeq++;
    _recovering = false;
    WidgetsBinding.instance.removeObserver(this);
    _drops?.cancel();
    _contested?.cancel();
    _claimChanges?.cancel();
    _claimGrace?.cancel();
    _entryAnimation?.removeStatusListener(_motionChanged);
    _coverAnimation?.removeStatusListener(_motionChanged);
    // Visibility first: the registry uses the claim to decide whether to tell
    // the provider, and releaseClaim clears both.
    _reportHidden();
    // Unconditional: it also removes this host from the registry's waiter set
    // when it lost the claim and is going away without ever taking the view.
    PluginPageEngines.instance.releaseClaim(widget.runtimeKey, this);
    final engine = _engine;
    if (engine != null) {
      unawaited(engine.setVisible(false).catchError((Object _) {}));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    final l10n = AppLocalizations.of(context)!;
    if (_failed) {
      return ColoredBox(
        color: surface,
        child: Center(
          child: Text(
            l10n.pluginStateBroken,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      );
    }
    final view = _nativeView;
    final covered = !_viewReady || !_documentReady;
    return ColoredBox(
      color: surface,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (view != null)
            Visibility(visible: _visible, maintainState: true, child: view),
          if (_duplicate && !_negotiating)
            Center(
              child: Text(
                l10n.pluginStateBroken,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            )
          else if (covered)
            ColoredBox(
              color: surface,
              child: Center(
                child: _documentReady
                    ? const SizedBox.shrink()
                    : const CircularProgressIndicator(),
              ),
            ),
        ],
      ),
    );
  }
}
