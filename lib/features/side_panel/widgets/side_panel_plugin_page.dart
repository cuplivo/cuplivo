import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../l10n/app_localizations.dart';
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
    if (!TickerMode.valuesOf(context).enabled || _started || _starting) return;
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
    if (provider == null) {
      _starting = false;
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
      setState(() => _failed = true);
      return;
    }
    final host = PluginWebHostState.instance;
    if (host == null) {
      setState(() => _failed = true);
      return;
    }
    await host.openPanelInstance(_key, title: widget.tab.pluginName);
    if (!mounted) return;
    setState(() {
      _started = true;
      _failed = false;
    });
    _syncFrame();
  }

  void _syncFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final host = PluginWebHostState.instance;
      final box = _frameKey.currentContext?.findRenderObject() as RenderBox?;
      final space = host?.frameSpace;
      if (host == null || box == null || space == null) return;
      final local = box.localToGlobal(Offset.zero, ancestor: space);
      host.setPanelFrame(local & box.size);
    });
  }

  void _closePage() {
    final host = PluginWebHostState.instance;
    if (host != null && host.panelKey == _key) host.closePanel();
  }

  @override
  void dispose() {
    _dropped?.cancel();
    _closePage();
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
