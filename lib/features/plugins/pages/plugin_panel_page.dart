import 'dart:async';

import 'package:flutter/material.dart';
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

class _PluginPanelPageState extends State<PluginPanelPage> {
  PluginRuntimeKey get _key =>
      widget.instanceKey ?? PluginRuntimeKey.plugin(widget.pluginId);

  bool _started = false;
  bool _ready = false;
  bool _failed = false;

  PluginProvider? _panelProvider;
  void Function(String pluginId)? _closeCallback;

  @override
  void initState() {
    super.initState();
    // Acquire before preparing, so a call that starts waiting while the document
    // loads is not the only owner.
    // This page instance is its own surface: two routes of the same owner share
    // one key, and each must hold its own reference.
    unawaited(PluginPages.instance.acquire(_key, widget.owner, token: this));
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _registerClosePanel();
  }

  @override
  void dispose() {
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
    _started = true;
    final ready = await widget.prepare();
    if (!mounted) {
      // The surface left while its document loaded: a runtime created after the
      // release is exactly the orphan round A11k exists to prevent.
      await PluginPages.instance.stopIfUnpinned(_key);
      return;
    }
    if (!ready) {
      unawaited(_dropPage());
      setState(() => _failed = true);
      return;
    }
    setState(() => _ready = true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onClose),
        title: Text(widget.title),
      ),
      body: _failed
          ? Center(child: Text(AppLocalizations.of(context)!.pluginStateBroken))
          : (_ready
                ? PluginPageView(
                    key: ValueKey(_key),
                    runtimeKey: _key,
                    prepare: widget.prepare,
                  )
                : const Center(child: CircularProgressIndicator())),
    );
  }
}
