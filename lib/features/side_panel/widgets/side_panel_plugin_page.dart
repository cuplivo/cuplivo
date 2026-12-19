import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../l10n/app_localizations.dart';
import '../../plugins/services/plugin_pages.dart';
import '../../plugins/providers/plugin_provider.dart';
import '../../plugins/widgets/plugin_web_host.dart';
import '../models/side_panel_tab.dart';

/// One plugin page inside the desktop side panel.
///
/// The engine is not mounted here: the host owns every page above the app's
/// routes. This widget is a measured hole — it reports its rect and the host
/// draws the page there, exactly as `PluginPanelPage` does for a settings pane.
/// Closing the tab closes the hole, and the host closes only this instance.
class SidePanelPluginPage extends StatefulWidget {
  const SidePanelPluginPage({super.key, required this.tab});

  final PluginTab tab;

  @override
  State<SidePanelPluginPage> createState() => _SidePanelPluginPageState();
}

class _SidePanelPluginPageState extends State<SidePanelPluginPage> {
  final _frameKey = GlobalKey();
  bool _started = false;
  bool _starting = false;
  bool _failed = false;
  StreamSubscription<String>? _dropped;

  PluginRuntimeKey get _key => widget.tab.runtimeKey;

  /// This surface's reference, gone; and if nobody else holds one, the page is
  /// stopped. Two calls because the failure paths can run after a collapse
  /// already released it, and a page created by an in-flight prepare after that
  /// release is exactly the orphan A11k exists to prevent.
  Future<void> _dropPage() async {
    await PluginPages.instance.release(_key, PluginPageOwner.sidePanel);
    await PluginPages.instance.stopIfUnpinned(_key);
  }

  @override
  void initState() {
    super.initState();
    _dropped = PluginWebHostState.instance?.pageDropped.listen(_onDropped);
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  @override
  void didUpdateWidget(SidePanelPluginPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tab.id == widget.tab.id) {
      // Same page, a newer call: the tab carries the context of the call being
      // waited on *now*, and the page must answer that one (round A11g). The
      // document stays — this only moves which call the page's `cuplivo.reply`
      // resolves — but it must be written here rather than relying on the push
      // that follows the open: a push to a released runtime is a no-op, and the
      // page would then answer the previous call.
      if (!identical(oldWidget.tab.context, widget.tab.context)) {
        unawaited(
          context.read<PluginProvider?>()?.preparePageInstance(
            _key,
            context: widget.tab.context,
          ),
        );
      }
      return;
    }
    _closePage();
    _started = false;
    _starting = false;
    _failed = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The panel keeps this widget (and its tab) alive while collapsed
    // (`Visibility(maintainState: true)`), so collapsing does not dispose it.
    // What changes is `TickerMode`: on the way back in, the page's runtime was
    // released, and this is the moment to mount it again.
    final visible = TickerMode.valuesOf(context).enabled;
    if (!visible) {
      // Left the page. The tab stays; the page does not (round A11k) — a
      // WebView nobody can see is a process nobody needs. If a tool call is
      // still waiting on it, its own `wait` reference keeps the page alive.
      //
      // The host's claim goes back first, and whether or not this page ever
      // started: the host draws the page where it last measured it, so a claim
      // left behind is a board still painted beside the next screen. The
      // reference below is a different question — it stops the runtime — and
      // `wait` may hold it, which is why the two are separate.
      PluginWebHostState.instance?.dropPanelInstance(_key);
      if (_started || _starting) {
        _started = false;
        _starting = false;
        unawaited(_dropPage());
      }
      return;
    }
    if (_started || _starting) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  void _onDropped(String pluginId) {
    if (pluginId != widget.tab.pluginId || !_started || !mounted) return;
    setState(() {
      _started = false;
      _failed = true;
    });
  }

  Future<void> _start() async {
    if (!mounted || _starting || _started) return;
    _starting = true;
    final provider = context.read<PluginProvider?>();
    // The page exists because this tab shows it. Acquire before preparing, so a
    // call that starts waiting while the document loads is not the only owner.
    await PluginPages.instance.acquire(_key, PluginPageOwner.sidePanel);
    if (provider == null) {
      _starting = false;
      unawaited(_dropPage());
      setState(() => _failed = true);
      return;
    }
    final ok = await provider.preparePageInstance(
      _key,
      context: widget.tab.context,
    );
    _starting = false;
    if (!mounted) return;
    if (!ok) {
      // The narrow hole the fifth device run left open: a page that cannot be
      // prepared must release its reference, which cancels the call waiting on
      // it instead of keeping the call for the user to close the tab.
      unawaited(_dropPage());
      setState(() => _failed = true);
      return;
    }
    if (!TickerMode.valuesOf(context).enabled) {
      // Collapsed while the document loaded: keep nothing.
      _started = false;
      unawaited(_dropPage());
      return;
    }
    final host = PluginWebHostState.instance;
    if (host == null) {
      unawaited(_dropPage());
      setState(() => _failed = true);
      return;
    }
    // Measure now, claim second: `openPanelInstance` publishes the panel id at
    // once, and a frame with an id and no frame is a page drawn over the whole
    // window, under the host's bar, before the post-frame measurement lands.
    // The hole is already laid out — it is what the panel is showing.
    _syncFrame(immediate: true);
    await host.openPanelInstance(_key, title: widget.tab.pluginName);
    if (!mounted || !TickerMode.valuesOf(context).enabled) {
      // Collapsed while the panel was being claimed. Give the claim back and
      // keep nothing: a claim for a tab nobody is looking at is the board over
      // the next screen, and it outlives this widget's `dispose` because the
      // dispose already ran before the claim existed.
      _started = false;
      host.dropPanelInstance(_key);
      unawaited(_dropPage());
      return;
    }
    setState(() {
      _started = true;
      _failed = false;
    });
    _syncFrame();
  }

  /// Reports this hole's box to the host, now or after the next layout.
  ///
  /// [immediate] is for the moment before a claim is published: the box is
  /// already laid out, and waiting a frame would leave the panel id pointing at
  /// a page with no rect.
  void _syncFrame({bool immediate = false}) {
    if (immediate) {
      _reportFrame();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reportFrame();
    });
  }

  void _reportFrame() {
    final host = PluginWebHostState.instance;
    final box = _frameKey.currentContext?.findRenderObject() as RenderBox?;
    final space = host?.frameSpace;
    if (host == null || box == null || space == null || !box.hasSize) return;
    final local = box.localToGlobal(Offset.zero, ancestor: space);
    host.setPanelFrame(local & box.size);
  }

  void _closePage() {
    // `dropPanelInstance`, not `closePanel`: this runs from a page that is being
    // torn down — a replaced pane, a closed window — where the host may be
    // finalizing its tree and a `setState` would assert. The drop still clears
    // the panel's id and frame now, which is the part that cannot wait.
    PluginWebHostState.instance?.dropPanelInstance(_key);
  }

  @override
  void dispose() {
    _dropped?.cancel();
    _closePage();
    unawaited(_dropPage());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final provider = context.watch<PluginProvider?>();
    final live = provider?.isPageLive(_key) ?? false;
    if (_started && live) {
      // The host paints the page above this transparent hole.
      return SizedBox.expand(key: _frameKey);
    }
    final evicted = _started && !live;
    final title = evicted
        ? l.sidePanelEvictedTitle
        : (_failed ? l.pluginErrorFailed : '…');
    final body = evicted
        ? l.sidePanelEvictedBody(PluginRuntimePool.defaultLimit - 1)
        : widget.tab.anchorLabel;
    return Center(
      key: _frameKey,
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            Text(
              body,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (evicted || _failed) ...[
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _failed ? () => unawaited(_start()) : _restart,
                child: Text(l.browserReload),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _restart() {
    setState(() {
      _started = false;
      _failed = false;
    });
    unawaited(_start());
  }
}
