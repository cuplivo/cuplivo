import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../theme/app_font_weights.dart';

/// Desktop drop events are broadcast to every registered target in the window.
/// Accept them only on the surface that would receive a pointer at that point.
class DesktopFileDropTarget extends StatefulWidget {
  const DesktopFileDropTarget({
    super.key,
    required this.onFiles,
    required this.overlay,
    required this.child,
  });

  final ValueChanged<List<DropItem>> onFiles;
  final Widget overlay, child;

  @override
  State<DesktopFileDropTarget> createState() => _DesktopFileDropTargetState();
}

class _DesktopFileDropTargetState extends State<DesktopFileDropTarget> {
  bool _enabled = false;
  bool _hover = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    if (!_enabled) _hover = false;
  }

  bool _hit(Offset global) {
    final result = HitTestResult();
    RendererBinding.instance.hitTestInView(
      result,
      global,
      View.of(context).viewId,
    );
    final surface = context.findRenderObject();
    return result.path.any((entry) => identical(entry.target, surface));
  }

  void _setHover(bool hover) {
    if (_hover != hover) setState(() => _hover = hover);
  }

  void _update(DropEventDetails event) => _setHover(_hit(event.globalPosition));

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    child: DropTarget(
      enable: _enabled,
      onDragEntered: _update,
      onDragUpdated: _update,
      onDragExited: _enabled ? (_) => _setHover(false) : null,
      onDragDone: (event) {
        if (_hit(event.globalPosition)) widget.onFiles(event.files);
      },
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          if (_hover)
            Positioned.fill(child: IgnorePointer(child: widget.overlay)),
        ],
      ),
    ),
  );
}

/// The drop look every desktop surface shows: the surface dims and one bordered
/// card says what will happen.
class DesktopDropOverlay extends StatelessWidget {
  const DesktopDropOverlay({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ColoredBox(
      color: cs.scrim.withValues(alpha: 0.12),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
          decoration: BoxDecoration(
            color: cs.surface.withValues(alpha: 0.95),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: cs.primary.withValues(alpha: 0.4),
              width: 2,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(fontSize: 16, fontWeight: AppFontWeights.semibold),
          ),
        ),
      ),
    );
  }
}
