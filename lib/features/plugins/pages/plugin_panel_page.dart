import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_page_engines.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';
import '../services/plugin_pages.dart';
import '../widgets/plugin_page_view.dart';

/// A plugin's page as a workspace: its own route, the whole window, and the page
/// itself as the route's body.
///
/// The page widget is the same one a settings pane or the side panel mounts — the
/// difference is only the box, which is the point of U-Panel-Surface. The native
/// view belongs to this route's subtree (round U-WebView-Host A), so anything the
/// app draws later — a drawer, search suggestions, a dialog — is above it by
/// Flutter's own paint order, on every platform.
///
/// Leaving the route still stops the page (round A11k): the document comes back
/// from the plugin's own store and `cuplivo.context()`, so a kept-alive WebView
/// would buy nothing but a process. Closing a *panel* while the runtime has other
/// references (a blocked `wait` call) leaves the document alive.
Route<void> pluginWorkspaceRoute({
  required String pluginId,
  required String title,
  required Future<bool> Function() prepare,
  PluginPageOwner owner = PluginPageOwner.route,
  PluginRuntimeKey? instanceKey,
}) {
  return MaterialPageRoute<void>(
    builder: (routeContext) => PluginPanelPage(
      pluginId: pluginId,
      instanceKey: instanceKey,
      title: title,
      owner: owner,
      onClose: () => Navigator.of(routeContext).pop(),
      prepare: prepare,
    ),
  );
}

/// Opens [summary]'s page as a workspace, if it declares one.
Future<void> openPluginWorkspace(BuildContext context, PluginSummary summary) {
  final provider = context.read<PluginProvider>();
  final key = PluginRuntimeKey(
    pluginId: summary.id,
    instanceId: PluginRuntimeKey.surfaceInstanceId('workspace'),
  );
  return Navigator.of(context).push<void>(
    pluginWorkspaceRoute(
      pluginId: summary.id,
      title: summary.name,
      instanceKey: key,
      owner: PluginPageOwner.workspace,
      prepare: () => provider.preparePageInstance(key),
    ),
  );
}

/// Pushes one plugin page on its default instance. This is what "open the panel"
/// means now: a normal route whose body hosts the view, never an overlay claim.
/// A page already on screen is reused — the runtime's one document is handed no
/// second host.
Future<void> openPluginPageRoute(
  BuildContext context, {
  required String pluginId,
  required String title,
  PluginRuntimeKey? instanceKey,
}) async {
  final provider = context.read<PluginProvider>();
  final key = instanceKey ?? PluginRuntimeKey.plugin(pluginId);
  if (PluginPageEngines.instance.isVisible(key)) {
    await provider.preparePageInstance(key);
    return;
  }
  await Navigator.of(context).push<void>(
    pluginWorkspaceRoute(
      pluginId: pluginId,
      title: title,
      instanceKey: key,
      prepare: () => provider.preparePageInstance(key),
    ),
  );
}

/// One plugin's page, hosted by the surface that opened it.
///
/// The engine is not mounted by the app shell any more: this page asks
/// `PluginPageView` for the runtime's engine and puts its view in its own body,
/// which is why opening a plugin from the list never covers the rest of the app.
class PluginPanelPage extends StatefulWidget {
  const PluginPanelPage({
    super.key,
    required this.pluginId,
    this.instanceKey,
    required this.title,
    required this.owner,
    required this.onClose,
    required this.prepare,
  });

  final String pluginId;
  final PluginRuntimeKey? instanceKey;
  final String title;

  /// Which surface is showing this page. It is the reference this widget holds
  /// while it lives, and the name the page is released under when it goes.
  final PluginPageOwner owner;

  /// Back. The pane that owns this page decides how it goes away, because on
  /// desktop this page is a body inside a pane, not a route.
  final VoidCallback onClose;

  /// Makes the page showable: the runtime mounts and loads its document.
  ///
  /// It has to happen before the view attaches, because a plugin opened from the
  /// list may never have rendered a slot, and a page over an empty document is
  /// a spinner that never ends. False means it could not start here.
  final Future<bool> Function() prepare;

  @override
  State<PluginPanelPage> createState() => _PluginPanelPageState();
}

class _PluginPanelPageState extends State<PluginPanelPage>
    with WidgetsBindingObserver {
  PluginRuntimeKey get _key =>
      widget.instanceKey ?? PluginRuntimeKey.plugin(widget.pluginId);

  bool _started = false;
  bool _ready = false;
  bool _failed = false;
  bool _reloading = false;
  bool _autoReloadArmed = true;
  bool _autoReloadPending = false;
  bool _resumed = true;
  int _generation = 0;

  PluginProvider? _panelProvider;
  void Function(String pluginId)? _closeCallback;

  @override
  void initState() {
    super.initState();
    _resumed = _isForeground;
    WidgetsBinding.instance.addObserver(this);
    // Acquire before preparing, so a call that starts waiting while the document
    // loads is not the only owner.
    // This page instance is its own surface: two routes of the same owner share
    // one key, and each must hold its own reference.
    unawaited(PluginPages.instance.acquire(_key, widget.owner, token: this));
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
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
    if (!mounted || !resumed) return;
    _autoReloadArmed = true;
    if (_failed || _autoReloadPending) _scheduleAutoReload();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _registerClosePanel();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final provider = _panelProvider;
    if (provider != null && identical(provider.closePanel, _closeCallback)) {
      provider.closePanel = null;
    }
    // Leaving the surface ends the page (round A11k). If a tool call is waiting
    // on it, that call holds its own reference and the page survives until the
    // answer arrives — but a page nobody references is stopped here, not kept
    // "for next time".
    unawaited(_dropPage());
    super.dispose();
  }

  bool get _busy => _reloading || (_started && !_ready && !_failed);

  Future<void> _dropPage() async {
    await PluginPages.instance.release(_key, widget.owner, token: this);
    await PluginPages.instance.stopIfUnpinned(_key);
  }

  /// Lets the provider close this surface before it swaps the code behind it.
  /// Absent in widget tests, where nothing can reload.
  void _registerClosePanel() {
    final provider = context.read<PluginProvider?>();
    if (provider == null || identical(_panelProvider, provider)) return;
    _closeCallback ??= (pluginId) {
      if (pluginId == widget.pluginId) widget.onClose();
    };
    provider.closePanel = _closeCallback;
    _panelProvider = provider;
  }

  Future<void> _start() async {
    if (_started || !mounted) return;
    setState(() => _started = true);
    final ready = await _prepare();
    if (!mounted) {
      // The surface left while its document loaded: a runtime created after the
      // release is exactly the orphan round A11k exists to prevent.
      await PluginPages.instance.stopIfUnpinned(_key);
      return;
    }
    if (!ready) {
      unawaited(_dropPage());
      _showFailure();
      return;
    }
    setState(() => _ready = true);
  }

  Future<bool> _prepare() async {
    try {
      return await widget.prepare();
    } catch (error) {
      debugPrint('plugin page ${_key.id}: prepare failed: $error');
      return false;
    }
  }

  /// Rebuilds the page from its own store, removing the current view first.
  ///
  /// The old view must be disposed before the runtime stops: its State owns a
  /// drop subscription and a claim, and either one would remount the engine
  /// behind this fresh generation.
  Future<void> _refresh() async {
    if (_reloading || !mounted) return;
    _reloading = true;
    _autoReloadPending = false;
    try {
      setState(() {
        _ready = false;
        _failed = false;
        _generation++;
      });
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) {
        await PluginPages.instance.stopIfUnpinned(_key);
        return;
      }
      await PluginPages.instance.acquire(_key, widget.owner, token: this);
      await PluginPages.instance.reload(_key);
      if (!mounted) {
        await PluginPages.instance.stopIfUnpinned(_key);
        return;
      }
      final ready = await _prepare();
      if (!mounted) {
        await PluginPages.instance.stopIfUnpinned(_key);
        return;
      }
      if (!ready) {
        unawaited(_dropPage());
        _showFailure();
        return;
      }
      setState(() {
        _ready = true;
        _failed = false;
      });
    } catch (error) {
      debugPrint('plugin page ${_key.id}: refresh failed: $error');
      if (!mounted) {
        await PluginPages.instance.stopIfUnpinned(_key);
        return;
      }
      unawaited(_dropPage());
      _showFailure();
    } finally {
      _reloading = false;
    }
  }

  void _showFailure() {
    if (!mounted) return;
    setState(() {
      _failed = true;
      _ready = false;
    });
    _scheduleAutoReload();
  }

  /// The one automatic rebuild a foreground entry gets after a failure.
  void _scheduleAutoReload() {
    if (!mounted || !_autoReloadArmed) return;
    _autoReloadPending = true;
    if (!_resumed) return;
    _autoReloadArmed = false;
    _autoReloadPending = false;
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _generation != generation || _reloading) return;
      unawaited(_refresh());
    });
  }

  void _onViewTerminalFailure() {
    _scheduleAutoReload();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onClose),
        title: Text(widget.title),
        actions: [
          IconButton(
            onPressed: _busy ? null : _refresh,
            tooltip: l10n.browserReload,
            icon: const Icon(LucideIcons.rotateCw),
          ),
        ],
      ),
      body: _failed
          ? Center(
              child: Text(
                l10n.pluginStateBroken,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            )
          : (_ready
                ? PluginPageView(
                    key: ValueKey<Object>((_key, _generation)),
                    runtimeKey: _key,
                    prepare: _prepare,
                    onTerminalFailure: _onViewTerminalFailure,
                  )
                : const Center(child: CircularProgressIndicator())),
    );
  }
}
