import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';
import '../services/plugin_pages.dart';
import '../widgets/plugin_web_host.dart';

/// A plugin's page as a workspace: its own route, the whole window, and the
/// host framing the document inside it.
///
/// The page widget is the same one a settings pane mounts — the difference is
/// only the box, which is the whole point of U-Panel-Surface. Leaving the route
/// closes the box **and** stops the page (round A11k): the document comes back
/// from the plugin's own store and `cuplivo.context()`, so a kept-alive WebView
/// bought nothing but a process.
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

/// One plugin's page, hosted by the surface that opened it.
///
/// The engine is not mounted here — the host owns every page, above the app's
/// routes — so this page is a measured hole: it reports its rect and the host
/// draws the page there (U-Panel-Surface A, narrowed for desktop). That is why
/// opening a panel never reloads it, and why closing this page leaves the
/// document alive for the slot it also renders.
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
  /// It has to happen before the panel opens, because a plugin opened from the
  /// list may never have rendered a slot, and a page over an empty document is
  /// a black rectangle. False means it could not start here.
  final Future<bool> Function() prepare;

  @override
  State<PluginPanelPage> createState() => _PluginPanelPageState();
}

class _PluginPanelPageState extends State<PluginPanelPage> {
  final _frameKey = GlobalKey();
  PluginRuntimeKey get _key =>
      widget.instanceKey ?? PluginRuntimeKey.plugin(widget.pluginId);
  bool _started = false;
  PluginProvider? _panelProvider;
  void Function(String pluginId)? _closeCallback;
  bool _ready = false;
  bool _failed = false;

  /// How many times this page has been rebuilt after the platform killed it.
  /// One: a page that keeps dying is a broken plugin, not a page worth
  /// remounting forever.
  int _recoveries = 0;
  StreamSubscription<String>? _dropped;

  @override
  void initState() {
    super.initState();
    // The engine can go away under an open panel — Android kills a renderer,
    // WebKit terminates a content process, both without asking. The page
    // cannot come back by itself, and blank is the worst possible answer.
    _dropped = PluginWebHostState.instance?.pageDropped.listen(_onPageDropped);
  }

  void _onPageDropped(String pluginId) {
    if (pluginId != widget.pluginId || !_started || !mounted) return;
    if (_recoveries >= 1) {
      setState(() => _failed = true);
      return;
    }
    _recoveries++;
    setState(() {
      _started = false;
      _ready = false;
      _failed = false;
    });
    // The host drops the page during this frame; mounting a new one inside it
    // would re-enter the host's build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_start());
    });
  }

  @override
  void dispose() {
    _dropped?.cancel();
    final provider = _panelProvider;
    if (provider != null && identical(provider.closePanel, _closeCallback)) {
      provider.closePanel = null;
    }
    // Close now, not from a callback. The host is the only place that knows a
    // page is on screen, and a close that waits for the next frame is one that
    // never happens when the pane is replaced mid-build: the WebView then stays
    // over the chat with whatever state it was showing.
    PluginWebHostState.instance?.dropPanelInstance(_key);
    // Leaving the surface ends the page (round A11k). If a tool call is waiting
    // on it, that call holds its own reference and the page survives until the
    // answer arrives — but a page nobody references is stopped here, not kept
    // "for next time".
    unawaited(_dropPage());
    super.dispose();
  }

  Future<void> _dropPage() async {
    await PluginPages.instance.release(_key, widget.owner);
    await PluginPages.instance.stopIfUnpinned(_key);
  }

  /// Lets the provider close this surface before it swaps the code behind it.
  /// Absent in the host-only widget tests, where nothing can reload.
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
    if (_started) return;
    _started = true;
    await PluginPages.instance.acquire(_key, widget.owner);
    final ready = await widget.prepare();
    if (!mounted) return;
    if (!ready) {
      unawaited(_dropPage());
      setState(() => _failed = true);
      return;
    }
    if (_visible) {
      PluginWebHostState.instance?.openPanelInstance(_key);
    }
    if (mounted) setState(() => _ready = true);
  }

  /// Whether this page is actually on screen.
  ///
  /// The host draws the page's WebView at a rect this page reports, and a page
  /// that is merely *kept* in the tree — an `IndexedStack`, a route pushed on
  /// top — still builds, so it would keep reporting and keep the WebView on top
  /// of whatever replaced it. Disposal cannot cover that: the shell keeps the
  /// subtree alive on purpose. These two inherited values are the app's own
  /// signals for "this tab is not the one" and "another route covers me"
  /// (`home_page.dart:624` reads the same `TickerMode` for the same reason).
  bool _visible = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _registerClosePanel();
    final route = ModalRoute.of(context);
    final visible =
        TickerMode.valuesOf(context).enabled && (route?.isCurrent ?? true);
    if (visible == _visible) return;
    _visible = visible;
    final host = PluginWebHostState.instance;
    if (!visible) {
      host?.dropPanelInstance(_key);
      return;
    }
    if (!_ready) return;
    // Back on screen with the document still loaded: measure the box again and
    // show the same page, rather than mounting a second one.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _reportFrame();
      PluginWebHostState.instance?.openPanelInstance(_key);
    });
  }

  void _reportFrame() {
    final host = PluginWebHostState.instance;
    final box = _frameKey.currentContext?.findRenderObject() as RenderBox?;
    final space = host?.frameSpace;
    if (host == null || box == null || space == null || !box.hasSize) return;
    final local = space.globalToLocal(box.localToGlobal(Offset.zero));
    host.setPanelFrame(local & box.size);
  }

  @override
  Widget build(BuildContext context) {
    // The box is only known after layout, so the frame is reported first and
    // the page opened second: opening first would flash a window-sized page
    // for a frame. Reporting on every build also keeps the frame right when
    // the window is resized or the sidebar is dragged.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_visible) return;
      _reportFrame();
      unawaited(_start());
    });
    return Scaffold(
      // The page itself is painted by the host over this box; a scaffold
      // colour here would show as a seam around the app bar.
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onClose),
        title: Text(widget.title),
      ),
      body: ColoredBox(
        // The page paints its own background, but only once its CSS is in
        // place and its first frame is drawn. Until then this shows through,
        // and a fixed colour here is the difference between "the panel opens"
        // and "the panel flashes black in a light app".
        color: Theme.of(context).colorScheme.surface,
        child: SizedBox.expand(
          key: _frameKey,
          child: _failed
              ? Center(
                  child: Text(AppLocalizations.of(context)!.pluginStateBroken),
                )
              : (_ready
                    ? null
                    : const Center(child: CircularProgressIndicator())),
        ),
      ),
    );
  }
}
