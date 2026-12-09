import 'dart:async';

import 'package:flutter/material.dart';

import '../../../l10n/app_localizations.dart';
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
    required this.prepare,
  });

  final String pluginId;
  final String title;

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
  bool _started = false;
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
    // Close now, not from a callback. The host is the only place that knows a
    // page is on screen, and a close that waits for the next frame is one that
    // never happens when the pane is replaced mid-build: the WebView then stays
    // over the chat with whatever state it was showing.
    PluginWebHostState.instance?.dropPanel(widget.pluginId);
    super.dispose();
  }

  Future<void> _start() async {
    if (_started) return;
    _started = true;
    final ready = await widget.prepare();
    if (!mounted) return;
    if (!ready) {
      setState(() => _failed = true);
      return;
    }
    PluginWebHostState.instance?.openPanel(widget.pluginId);
    if (mounted) setState(() => _ready = true);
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
