import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../core/services/plugins/plugin_display_metrics.dart';
import '../../../core/services/plugins/plugin_renderer.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_web_runtime.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../theme/app_semantic_colors.dart';
import '../../../utils/platform_utils.dart';

/// The nine colours and the text scale a plugin's own page reads.
///
/// The table in `PluginSandbox.themeVariables` says where each name comes from;
/// this is the only place that can see the theme. Semantic colours win over the
/// generated scheme so a panel and the GenUI beside it are the same green.
Map<String, String> pluginThemeTokens(
  ThemeData theme, {
  double textScale = 1.0,
}) {
  final scheme = theme.colorScheme;
  final semantic = theme.extension<AppSemanticColors>();
  String css(Color color) {
    final rgb = (color.toARGB32() & 0x00FFFFFF).toRadixString(16);
    return '#${rgb.padLeft(6, '0')}';
  }

  return <String, String>{
    '--cpl-bg': css(scheme.surface),
    '--cpl-card': css(semantic?.surfaceCard ?? scheme.surfaceContainerLow),
    '--cpl-fg': css(scheme.onSurface),
    '--cpl-sec': css(scheme.onSurfaceVariant),
    '--cpl-line': css(semantic?.hairline ?? scheme.outlineVariant),
    '--cpl-ok': css(semantic?.success ?? scheme.tertiary),
    '--cpl-warn': css(semantic?.warning ?? scheme.error),
    '--cpl-error': css(scheme.error),
    '--cpl-primary': css(scheme.primary),
    '--cpl-text-scale': textScale.toStringAsFixed(3),
  };
}

/// One plugin's page, in the engine the app already ships for its browser.
///
/// `addJavaScriptHandler` hands the Dart return value back to JavaScript as the
/// promise's result, so a host call is one round trip. The page's own `render()`
/// answers over the same handler: a platform call cannot await a JavaScript
/// promise, so the tree travels as a message rather than as a return value.
class InAppWebViewPluginView implements PluginWebView {
  InAppWebViewPluginView({
    required this.controller,
    this.onTerminated,
    this.onLog,
  });

  static const String handlerName = 'cuplivo';

  final InAppWebViewController controller;

  /// The platform killed the page (Android renderer gone, or WebKit's content
  /// process terminated). The owner drops this runtime and rebuilds on the next
  /// render — there is no way to revive a dead page in place.
  final void Function()? onTerminated;

  /// What the page printed. A plugin that throws on its first line is
  /// otherwise completely silent: the render just times out.
  final void Function(String message)? onLog;

  Completer<void>? _ready;

  @override
  Future<void> get ready {
    // A view that has never been asked to load anything is not ready — and an
    // empty document's `onLoadStop` must not be mistaken for ours. This is
    // what made the first Android run flaky: the initial about:blank load
    // completed `ready`, the render ran against about:blank, and
    // `window.__cuplivo` was undefined there.
    return (_ready ??= Completer<void>()).future;
  }

  /// Called by the widget when the document has finished loading.
  void markReady() {
    final ready = _ready;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  Future<Object?> Function(Object? message)? _handler;

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
    controller.addJavaScriptHandler(
      handlerName: handlerName,
      callback: (args) async {
        final handler = _handler;
        if (handler == null) return null;
        return handler(args.isEmpty ? null : args.first);
      },
    );
  }

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    if (_disposed) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    // Arm the wait *before* the load, so the `onLoadStop` that answers it can
    // only be this document's.
    _ready = Completer<void>();
    await controller.loadData(
      data: html,
      mimeType: 'text/html',
      encoding: 'utf-8',
      baseUrl: WebUri(baseUrl),
    );
  }

  @override
  Future<void> evaluate(String script) async {
    // A disposed view still has a controller; calling it reaches a platform
    // view that no longer exists and throws `MissingPluginException` from the
    // channel. Say what happened instead, in the host's own vocabulary.
    if (_disposed) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    await controller.evaluateJavascript(source: script);
  }

  bool _disposed = false;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(
        PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin page was dropped before it loaded',
        ),
      );
    }
    // The *widget* owns the controller: taking the page out of the tree
    // disposes it. Disposing it here as well is what threw
    // "used after being disposed" on the first device run — the second owner
    // finds a channel that is already gone.
    onTerminated?.call();
  }
}

/// Mounts the pages behind the pool.
///
/// A plugin's slot runtime is never visible — slots return a GenUI tree and
/// Flutter draws that — but a platform view still has to be in the tree for its
/// engine to exist. So each live plugin gets a one-pixel, non-interactive page
/// in an overlay, and nothing else on screen knows it is there.
///
/// The host is the only place that knows a plugin id has a page; the pool asks
/// for one and gets a view back.
class PluginWebHost extends StatefulWidget {
  const PluginWebHost({
    super.key,
    this.buildHost,
    required this.child,
    this.mountTimeout = const Duration(seconds: 15),
    this.mountable,
  });

  /// Called with the state so the app can request pages without holding the
  /// widget itself:
  /// `key.currentState!.viewForInstance(PluginRuntimeKey.plugin(id))`.
  final void Function(PluginWebHostState state)? buildHost;

  /// Whether this build can mount a page at all. Null asks the one platform
  /// predicate the browser shares; a test overrides it, because a widget test
  /// has no `InAppWebViewPlatform` and building one asserts.
  final bool? mountable;

  bool get _canMount => mountable ?? PlatformUtils.hasEmbeddedWebView;

  /// How long a page may take to come up.
  ///
  /// A platform view that never calls back would otherwise leave every slot
  /// waiting forever — a spinner with no end is worse than an error the user
  /// can read and the next render can retry.
  final Duration mountTimeout;

  /// The app's own tree. The pages ride above it in a one-pixel overlay
  /// instead of beside it, so a plugin's engine cannot affect layout.
  final Widget child;

  @override
  State<PluginWebHost> createState() => PluginWebHostState();
}

class PluginWebHostState extends State<PluginWebHost> {
  /// The host owns the live page per instance. One plugin may have several
  /// (sidebar tabs anchored to different messages); dropping one instance leaves
  /// the sibling's page and runtime alone.
  final _mounted = <PluginRuntimeKey, _MountedPlugin>{};

  /// The plugin whose page fills the window, or null.
  ///
  /// A panel is the same document as the slot runtime, made visible
  /// (round U-Panel-Surface): nothing reloads, nothing is evaluated twice, and
  /// state the user built up in the panel is still there when it closes.
  /// The page that fills the window, or null.
  ///
  /// A panel is the same document as the slot runtime, made visible
  /// (round U-Panel-Surface): nothing reloads, nothing is evaluated twice, and
  /// state the user built up in the panel is still there when it closes.
  PluginRuntimeKey? _panelKey;

  /// What the bar above a full-window panel says. The desktop pane draws its
  /// own app bar, so this is only read where the host draws chrome.
  String? _panelTitle;

  /// Where the panel sits, in this stack's coordinates; null fills the window.
  ///
  /// A desktop settings pane sets it so the plugin's page stays inside the
  /// column it was opened from, instead of covering the window (round
  /// U-Panel-Surface's A, narrowed for desktop). The page cannot simply be
  /// moved into the pane: re-parenting an `InAppWebView` recreates it, and a
  /// recreated page is a reloaded document.
  Rect? _panelFrame;

  /// Told when a panel opens or closes, so the runtime pool can pin the page
  /// the user is looking at. Set by `PluginProvider`; null everywhere else.
  static void Function(String pluginId, bool open)? onPanelChanged;

  /// The instance-scoped version of [onPanelChanged]. A side-panel tab pins its
  /// own page, not every page of the plugin.
  static void Function(PluginRuntimeKey key, bool open)? onInstancePanelChanged;

  /// Told when one page instance is gone, so the owner can forget that runtime
  /// and no other instance of the same plugin.
  static void Function(PluginRuntimeKey key)? onPageDropped;

  /// Told when the app's colours changed, with the new values.
  ///
  /// The host sits under the app's `MaterialApp`, so it is rebuilt by a theme
  /// switch; that rebuild is the only place that can notice one.
  static void Function(Map<String, String> tokens)? onThemeChanged;

  /// Pages the platform took away, by id.
  ///
  /// A panel showing one has to ask for a new page: the document is gone, and
  /// the alternative is a transparent rectangle with a title bar that never
  /// comes back. A stream rather than a callback because the panel is the
  /// interested party, and it may be any page of the app's tree.
  final _dropped = StreamController<String>.broadcast();

  Stream<String> get pageDropped => _dropped.stream;

  /// The mounted host, or null when no app tree is running (a test, a unit
  /// probe). A static handle rather than a provider lookup on purpose: the
  /// host sits above the app's own `MaterialApp`, and reaching back up into a
  /// context from `initState` threw in a release build once already — the
  /// symptom was a grey window with no error on it.
  static PluginWebHostState? instance;

  @override
  void initState() {
    super.initState();
    instance = this;
    widget.buildHost?.call(this);
  }

  Map<String, String>? _themeTokens;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    PluginDisplayMetrics.textScale = textScale;
    final tokens = pluginThemeTokens(Theme.of(context), textScale: textScale);
    if (mapEquals(tokens, _themeTokens)) return;
    _themeTokens = tokens;
    // A page that is already loaded hears about it through one `evaluate`;
    // new pages get the same values inside the document the host composes.
    onThemeChanged?.call(tokens);
  }

  @override
  void dispose() {
    if (identical(instance, this)) instance = null;
    _dropped.close();
    super.dispose();
  }

  /// Shows [pluginId]'s default page full screen. The page is mounted if needed.
  Future<void> openPanel(String pluginId, {String? title}) =>
      openPanelInstance(PluginRuntimeKey.plugin(pluginId), title: title);

  /// Shows one page instance full screen (or in a measured frame). A side-panel
  /// tab passes its own key; the page is the same document, pinned per instance.
  Future<void> openPanelInstance(PluginRuntimeKey key, {String? title}) async {
    if (!widget._canMount) {
      // Still a panel state change, so the pool pin and the way back are
      // exercised even where no engine exists.
      setState(() {
        _panelKey = key;
        _panelTitle = title;
      });
      if (key.instanceId == 'default') {
        onPanelChanged?.call(key.pluginId, true);
      }
      onInstancePanelChanged?.call(key, true);
      return;
    }
    // Mount now so the panel has something to show; a mount that fails shows
    // up in the slot, and the panel still needs a way back out.
    final existed = _mounted.containsKey(key);
    if (kDebugMode) {
      debugPrint(
        'plugin host: opening panel ${key.id} '
        '(${existed ? 'already mounted' : 'first open'})',
      );
    }
    unawaited(viewForInstance(key).then<void>((_) {}, onError: (Object _) {}));
    setState(() {
      _panelKey = key;
      _panelTitle = title;
    });
    if (key.instanceId == 'default') {
      onPanelChanged?.call(key.pluginId, true);
    }
    onInstancePanelChanged?.call(key, true);
  }

  void closePanel() {
    final key = _panelKey;
    if (key == null) return;
    setState(() {
      _panelKey = null;
      _panelTitle = null;
    });
    if (key.instanceId == 'default') {
      onPanelChanged?.call(key.pluginId, false);
    }
    onInstancePanelChanged?.call(key, false);
  }

  /// Closes the panel from a page that is being torn down.
  ///
  /// The state changes here and now; only the repaint is scheduled. A close
  /// that waits for a post-frame callback is a close that can be lost: when the
  /// pane hosting the page is replaced mid-build, the callback never runs and
  /// the host keeps a panel id and a frame — the plugin's WebView then stays on
  /// top of whatever screen replaced the settings.
  void dropPanel(String pluginId) =>
      dropPanelInstance(PluginRuntimeKey.plugin(pluginId));

  /// Gives the panel claim back when [key] is the page it claims.
  ///
  /// The claim goes first, before anything else in a drop path can re-enter here
  /// (a disposed view calls back through `onTerminated`) or observe the host
  /// still drawing a page it no longer holds. One sentence, one place.
  void _releaseClaim(PluginRuntimeKey key) {
    if (_panelKey == key) dropPanelInstance(key);
  }

  /// Closes the panel only when the exact instance is the one showing.
  void dropPanelInstance(PluginRuntimeKey key) {
    final current = _panelKey;
    if (current != key) {
      if (_panelFrame != null) _panelFrame = null;
      _scheduleRebuild();
      return;
    }
    _panelKey = null;
    _panelTitle = null;
    _panelFrame = null;
    if (key.instanceId == 'default') {
      onPanelChanged?.call(key.pluginId, false);
    }
    onInstancePanelChanged?.call(key, false);
    _scheduleRebuild();
  }

  bool _rebuildScheduled = false;

  /// One rebuild per frame at most, and never one that runs after this state is
  /// gone.
  void _scheduleRebuild() {
    if (_rebuildScheduled) return;
    _rebuildScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rebuildScheduled = false;
      if (mounted) setState(() {});
    });
  }

  bool get panelOpen => _panelKey != null;

  /// The plugin whose page is showing, if any.
  String? get panelId => _panelKey?.pluginId;

  /// The exact page instance on screen, if any.
  PluginRuntimeKey? get panelKey => _panelKey;

  /// The box the panel is confined to, in this stack's coordinates; null when
  /// it fills the window.
  Rect? get panelFrame => _panelFrame;

  /// The box a caller measures a frame against: this host's area.
  RenderBox? get frameSpace => context.findRenderObject() as RenderBox?;

  /// Confines the panel to [frame] (this stack's coordinates), or lets it fill
  /// the window when null. The page reports its own rect, so the panel follows
  /// a resize without the document ever moving.
  void setPanelFrame(Rect? frame) {
    if (_panelFrame == frame) return;
    setState(() => _panelFrame = frame);
  }

  /// Publishes [box] as the rect the panel is confined to, in this host's
  /// coordinates.
  ///
  /// A box that has not been laid out publishes nothing: measuring before layout
  /// would place the page at 0×0, and the settings pane can be rebuilt before its
  /// frame exists. The side panel and the settings pane both come through here,
  /// so the same rect is converted one way only.
  void reportPanelFrameFrom(RenderObject? box) {
    if (box is! RenderBox || !box.hasSize || !box.attached) return;
    final space = frameSpace;
    if (space == null || !space.attached || !space.hasSize) return;
    setPanelFrame(box.localToGlobal(Offset.zero, ancestor: space) & box.size);
  }

  /// The page for one instance. A side-panel tab passes a key whose instanceId
  /// is its anchor; two keys of one plugin are two pages, not one.
  Future<PluginWebView> viewForInstance(PluginRuntimeKey key) async {
    if (!widget._canMount) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'this build has no plugin engine',
      );
    }
    final existing = _mounted[key];
    if (existing != null) return _awaitReady(key, existing);
    final mounted = _MountedPlugin();
    _mounted[key] = mounted;
    if (kDebugMode) debugPrint('plugin host: mounting ${key.id}');
    setState(() {});
    return _awaitReady(key, mounted);
  }

  Future<PluginWebView> _awaitReady(
    PluginRuntimeKey key,
    _MountedPlugin mounted,
  ) {
    return mounted.ready.future.timeout(
      widget.mountTimeout,
      onTimeout: () {
        unmountInstance(key);
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin engine did not start within '
          '${widget.mountTimeout.inSeconds}s',
        );
      },
    );
  }

  /// Drops one page instance, leaving every other instance of the plugin alive.
  ///
  /// The claim goes with the page: a key with no mounted page cannot be what the
  /// host draws. Every path here — a mount timeout, a content process the
  /// platform killed, the pool stopping a runtime nobody references — otherwise
  /// leaves `_panelKey`/`_panelFrame` behind, and those two numbers are a hole
  /// drawn over whatever screen is showing.
  void unmountInstance(PluginRuntimeKey key) {
    final mounted = _mounted.remove(key);
    if (mounted == null) {
      // Never mounted, or already dropped: only a claim can be left to give
      // back. `dropPanelInstance` is the one close, so both paths announce it
      // in the same words (`onInstancePanelChanged(key, false)`).
      _releaseClaim(key);
      return;
    }
    // The claim goes first: see [_releaseClaim].
    _releaseClaim(key);
    if (!mounted.ready.isCompleted) {
      // Anyone already waiting must hear about it; a dropped page that leaves
      // its callers hanging is the bug this whole timeout exists for.
      mounted.ready.completeError(
        PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin page went away before it started',
        ),
      );
    }
    mounted.view?.dispose();
    // The runtime behind this page is dead even though the panel may still be
    // open: forget it, then tell whoever is showing it. A panel that keeps
    // drawing this page would stay transparent forever.
    _notifyDropped(key);
    // A pool that is shutting down disposes runtimes after the tree is gone;
    // there is nothing left to rebuild then, and setState would assert.
    // (`this.mounted`, because the local `mounted` above is the page.)
    if (this.mounted) setState(() {});
  }

  /// Tells the two owners that the page behind [key] is gone: the client, which
  /// must forget that instance, and a panel, which must ask for another.
  void _notifyDropped(PluginRuntimeKey key) {
    onPageDropped?.call(key);
    if (!_dropped.isClosed) _dropped.add(key.pluginId);
  }

  /// The same drop, from a test. The platform's own callbacks need an engine,
  /// and a widget test has none; what the panel does afterwards is the part
  /// worth pinning.
  @visibleForTesting
  void debugDropPage(String pluginId) =>
      debugDropInstance(PluginRuntimeKey.plugin(pluginId));

  @visibleForTesting
  void debugDropInstance(PluginRuntimeKey key) {
    _mounted.remove(key)?.view?.dispose();
    _notifyDropped(key);
    // The same claim rule as `unmountInstance`, without completing `ready` with
    // an error: a test drops a page that may still have a `prepare` listening.
    _releaseClaim(key);
    if (mounted) setState(() {});
  }

  /// Plugin ids with at least one mounted page.
  @visibleForTesting
  Set<String> get mountedIds =>
      _mounted.keys.map((key) => key.pluginId).toSet();

  @visibleForTesting
  Set<PluginRuntimeKey> get mountedKeys => _mounted.keys.toSet();

  @override
  Widget build(BuildContext context) {
    final panel = _panelKey;
    // Chrome only while the panel fills the window: a confined panel sits
    // inside a page that draws its own app bar and its own way back.
    final chrome = panel != null && _panelFrame == null;
    final safeTop = MediaQuery.paddingOf(context).top;
    final inset = chrome ? safeTop + _chromeHeight : 0.0;
    // The stack is always here, even with no page mounted: returning `child`
    // directly and switching to a `Stack` on the first page would change this
    // widget's shape, and Flutter answers a shape change by rebuilding the
    // subtree — the app's whole navigator in this case.
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_mounted.isNotEmpty)
          Positioned(
            // A full-window panel starts under the bar, so its first line is
            // never under the back button.
            top: inset,
            left: 0,
            right: 0,
            bottom: 0,
            // Not `IgnorePointer` around the whole stack: the panel is this
            // stack's full-size page and the user is meant to tap and scroll
            // it. Each page decides for itself — a slot page is one invisible
            // pixel and must never take input (the browser's own hidden/active
            // tab pair does exactly this).
            child: Stack(
              children: [
                for (final entry in _mounted.entries)
                  _positionedPage(entry, panel: panel),
              ],
            ),
          ),
        if (chrome) _panelBar(context, top: safeTop),
      ],
    );
  }

  /// Height of the bar a full-window panel gets above it.
  static const double _chromeHeight = 52;

  /// The bar above a full-window panel: back and the plugin's name, drawn by
  /// the host because the page cannot know it is being shown full screen.
  Widget _panelBar(BuildContext context, {required double top}) {
    final theme = Theme.of(context);
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      height: top + _chromeHeight,
      child: Material(
        color: theme.colorScheme.surface,
        child: Padding(
          padding: EdgeInsets.only(top: top),
          child: Row(
            children: [
              IconButton(
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                onPressed: closePanel,
                icon: const Icon(Lucide.ArrowLeft),
              ),
              Expanded(
                child: Text(
                  _panelTitle ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              const SizedBox(width: 12),
            ],
          ),
        ),
      ),
    );
  }

  /// One plugin's page: one pixel while hidden, the panel's box while open.
  Widget _positionedPage(
    MapEntry<PluginRuntimeKey, _MountedPlugin> entry, {
    required PluginRuntimeKey? panel,
  }) {
    final open = entry.key == panel;
    final frame = open ? _panelFrame : null;
    final page = InAppWebView(
      key: ValueKey(entry.key),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        disableContextMenu: true,
        transparentBackground: true,
        supportZoom: false,
        // The entry is inlined, so the page needs no file access at all — and
        // without it the page cannot read a neighbouring plugin's data.
        allowFileAccess: false,
        allowContentAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: false,
        geolocationEnabled: false,
        // No downloads, no media autoplay: a plugin renders GenUI, it does not
        // get to start background audio.
        allowBackgroundAudioPlaying: false,
      ),
      // Anything that would leave the document is a bug in the plugin, not a
      // destination the user asked for.
      shouldOverrideUrlLoading: (_, action) async =>
          NavigationActionPolicy.CANCEL,
      onWebViewCreated: (controller) {
        final view = InAppWebViewPluginView(
          controller: controller,
          onTerminated: () => unmountInstance(entry.key),
          onLog: (line) => debugPrint('${entry.key.id}: $line'),
        );
        entry.value.markReady = view.markReady;
        entry.value.view = view;
        if (kDebugMode) {
          debugPrint('plugin host: created ${entry.key.id}');
        }
        if (entry.value.ready.isCompleted) {
          // The platform built a second view under us. The newest controller is
          // the live one, but completing `ready` twice is a crash — and whoever
          // is waiting already holds the old view.
          debugPrint('plugin host: recreated ${entry.key.id}');
          return;
        }
        entry.value.ready.complete(view);
      },
      onWebContentProcessDidTerminate: (_) => unmountInstance(entry.key),
      // The document is in place and its scripts have run: this is the only
      // safe moment to ask it to draw.
      onLoadStop: (_, url) {
        if (kDebugMode) {
          debugPrint('plugin host: loaded ${entry.key.id} ($url)');
        }
        entry.value.markReady?.call();
      },
      onConsoleMessage: (_, message) =>
          debugPrint('${entry.key.id} console: ${message.message}'),
      onReceivedError: (_, request, error) =>
          debugPrint('${entry.key.id}: ${error.description} (${request.url})'),
    );
    // One wrapper chain in every state — 1 px, the panel's frame, or the whole
    // window. Only `Positioned`'s numbers change, so Flutter updates the
    // subtree in place. Swapping a wrapper when the panel opened (an earlier
    // version wrapped the framed page in a `ClipRect` and the hidden one in an
    // `IgnorePointer`) changed the subtree's shape: Flutter rebuilt it, the
    // platform view was created twice, `ready` completed twice, and the second,
    // empty view is what the user ended up looking at.
    final rect = open ? frame : null;
    final stretch = open && rect == null;
    return Positioned(
      // The key belongs on the outermost child of the stack, not only on the
      // view inside it: when one plugin is dropped, a keyless `Positioned`
      // list shifts by one, Flutter reuses the wrapper by position, the inner
      // `InAppWebView`'s key no longer matches, and *another* plugin's platform
      // view is rebuilt under a runtime that still holds the old controller —
      // every later call then throws MissingPluginException.
      key: ValueKey(entry.key),
      left: rect?.left ?? 0,
      top: rect?.top ?? 0,
      width: !open ? 1 : rect?.width,
      height: !open ? 1 : rect?.height,
      right: stretch ? 0 : null,
      bottom: stretch ? 0 : null,
      child: IgnorePointer(
        // Toggling this instead of wrapping only when open keeps the page at
        // one tree position: moving an `InAppWebView` to another parent
        // recreates it, and a recreated page is a reloaded document.
        ignoring: !open,
        child: ClipRect(child: page),
      ),
    );
  }
}

class _MountedPlugin {
  final ready = Completer<PluginWebView>();
  InAppWebViewPluginView? view;
  void Function()? markReady;
}
