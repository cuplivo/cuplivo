import 'package:flutter/material.dart';

import '../widgets/plugin_web_host.dart';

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
    required this.title,
    required this.onClose,
  });

  final String pluginId;
  final String title;

  /// Back. The pane that owns this page decides how it goes away, because on
  /// desktop this page is a body inside a pane, not a route.
  final VoidCallback onClose;

  @override
  State<PluginPanelPage> createState() => _PluginPanelPageState();
}

class _PluginPanelPageState extends State<PluginPanelPage> {
  final _frameKey = GlobalKey();

  @override
  void dispose() {
    // Closing a page that is being removed from the tree must not rebuild the
    // host mid-build, so the host hears about it after this frame. The pane may
    // also be going away because another settings pane was chosen.
    final host = PluginWebHostState.instance;
    if (host == null) {
      super.dispose();
      return;
    }
    final pluginId = widget.pluginId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!host.mounted) return;
      host.setPanelFrame(null);
      if (host.panelId == pluginId) host.closePanel();
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The box is only known after layout, so the frame is reported first and
    // the page opened second: opening first would flash a window-sized page
    // for a frame. Reporting on every build also keeps the frame right when
    // the window is resized or the sidebar is dragged.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final host = PluginWebHostState.instance;
      final box = _frameKey.currentContext?.findRenderObject() as RenderBox?;
      final space = host?.frameSpace;
      if (host == null || box == null || space == null || !box.hasSize) return;
      final local = space.globalToLocal(box.localToGlobal(Offset.zero));
      host.setPanelFrame(local & box.size);
      if (host.panelId != widget.pluginId) host.openPanel(widget.pluginId);
    });
    return Scaffold(
      // The page itself is painted by the host over this box; a scaffold
      // colour here would show as a seam around the app bar.
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onClose),
        title: Text(widget.title),
      ),
      body: SizedBox.expand(key: _frameKey),
    );
  }
}
