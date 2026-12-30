import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../icons/lucide_adapter.dart';

import '../../../core/services/plugins/plugin_renderer.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../intelligent_ui/catalog/ui_catalog.dart';
import '../../intelligent_ui/runtime/ui_surface_controller.dart';
import '../../intelligent_ui/runtime/ui_surface_state.dart';
import '../../intelligent_ui/widgets/genui_interactions.dart';
import '../../intelligent_ui/widgets/genui_node.dart';
import '../../intelligent_ui/widgets/genui_theme.dart';
import '../../../l10n/app_localizations.dart';

/// Renders one plugin slot from the GenUI source the plugin returned.
///
/// The plugin is asked once per mount; a refresh is an explicit [reload] (or a
/// new key from the parent). Three states, all of them local to the slot:
/// loading, the plugin's own tree, or a one-line failure — a broken plugin must
/// never blank the surface it lives in (I9).
///
/// The shell is deliberately card-less: `GenUiNode` inside a theme scope, not
/// `GenUiSurface`. A card would add padding and a header, and a footer strip has
/// a 44 px budget (see the slot contract).
class PluginSlotView extends StatefulWidget {
  const PluginSlotView({
    super.key,
    required this.host,
    required this.pluginId,
    this.slot = PluginSlotNames.sidebarFooter,
    this.onAsk,
    this.refreshSeconds,
    this.inputs = const <String, Object?>{},
    this.revision = 0,
  });

  final PluginRenderer host;
  final String pluginId;
  final String slot;
  final GenUiAskHandler? onAsk;

  /// Changes when the host says the plugin has new data; the slot asks again
  /// without remounting, so a footer updates on the next frame.
  final int revision;

  /// The plugin's declared refresh cadence, in seconds; null means "render
  /// once". A countdown or a running total is stale the moment it is drawn, so
  /// a slot that ships one says how often it wants to be asked again.
  final int? refreshSeconds;

  /// What the slot was asked with — a selection action gets the selected
  /// text, and the plugin reads it from `config.inputs`.
  final Map<String, Object?> inputs;

  @override
  State<PluginSlotView> createState() => PluginSlotViewState();
}

class PluginSlotViewState extends State<PluginSlotView> {
  UiSurfaceController? _controller;
  String? _error;
  bool _loading = true;
  int _epoch = 0;

  Timer? _timer;

  @override
  void initState() {
    super.initState();
    reload();
    _armTimer();
  }

  @override
  void didUpdateWidget(PluginSlotView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final identityChanged =
        oldWidget.pluginId != widget.pluginId ||
        oldWidget.slot != widget.slot ||
        !mapEquals(oldWidget.inputs, widget.inputs);
    if (identityChanged || oldWidget.revision != widget.revision) {
      reload(newSurface: identityChanged);
    }
    if (oldWidget.refreshSeconds != widget.refreshSeconds) {
      _armTimer();
    }
  }

  void _armTimer() {
    _timer?.cancel();
    final seconds = widget.refreshSeconds;
    if (seconds == null || seconds <= 0) return;
    _timer = Timer.periodic(Duration(seconds: seconds), (_) {
      if (mounted) reload();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller?.dispose();
    super.dispose();
  }

  /// Asks the plugin again and swaps the source in.
  ///
  /// A refresh keeps the same controller: remounting would blank the slot to a
  /// spinner on every tick and reset the surface's inputs, which is exactly the
  /// state-carry rule R2c-A forbids for a slot that ever holds a switch.
  Future<void> reload({bool newSurface = false}) async {
    final epoch = ++_epoch;
    var existing = _controller;
    if (newSurface) {
      // A different conversation (or a different surface identity) is a new
      // surface: the old tree must not show for even one frame under the new
      // inputs, and the old controller's local state belongs to the old
      // surface. The page itself is not reloaded; the next render asks it for
      // the new inputs through the same runtime.
      existing?.dispose();
      _controller = null;
      existing = null;
    }
    if (existing == null) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    try {
      final source = await widget.host.render(
        widget.pluginId,
        slot: widget.slot,
        inputs: widget.inputs,
      );
      // A plugin returns declarations; the header carries the protocol and
      // catalog versions, which stay the app's to know — a plugin that
      // hard-coded them would break on the next catalog bump.
      final wired = source.trimLeft().startsWith('ui ')
          ? source
          : '${UiCatalog.header}\n$source';
      if (!mounted || epoch != _epoch) return;
      final controller =
          existing ??
          UiSurfaceController(
            owner: UiSurfaceOwner(
              revisionId: 'plugin:${widget.pluginId}:${widget.slot}',
              surfaceKey: 'root',
            ),
          );
      final carried = controller.state.inputs;
      controller.updateSource(
        wired,
        closed: true,
        generation: UiGenerationStatus.complete,
      );
      if (carried.isNotEmpty) {
        controller.setInputs(carried, token: controller.token);
      }
      setState(() {
        _controller = controller;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _error = _describe(error);
        _loading = false;
      });
    }
  }

  /// The one line a slot shows: localized for host-side reasons, verbatim
  /// for the plugin's own error text (it is data, not a label).
  String _describe(Object error) {
    final l10n = AppLocalizations.of(context)!;
    if (error is PluginHostException) {
      return switch (error.code) {
        PluginHostErrorCode.notInstalled => l10n.pluginErrorNotInstalled,
        PluginHostErrorCode.brokenManifest =>
          error.detail ?? l10n.pluginErrorBroken,
        PluginHostErrorCode.disabled => l10n.pluginErrorDisabled,
        PluginHostErrorCode.failed =>
          error.detail?.isNotEmpty == true
              ? error.detail!
              : l10n.pluginErrorFailed,
      };
    }
    return '$error';
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        height: 24,
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 1.6),
          ),
        ),
      );
    }
    final error = _error;
    if (error != null) {
      return PluginSlotError(message: error, onRetry: reload);
    }
    final controller = _controller;
    if (controller == null) {
      return const SizedBox.shrink();
    }
    return GenUiThemeScope(
      child: GenUiInteractionHost(
        surface: controller,
        onAsk: widget.onAsk,
        child: GenUiNode(controller: controller, id: 'root'),
      ),
    );
  }
}

/// One line of failure, sized for a slot: what happened and a way to retry.
class PluginSlotError extends StatelessWidget {
  const PluginSlotError({super.key, required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      constraints: const BoxConstraints(minHeight: 24),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: colors.errorContainer.withValues(alpha: .35),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Lucide.TriangleAlert, size: 14, color: colors.error),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.error),
            ),
          ),
          if (onRetry != null)
            GestureDetector(
              onTap: onRetry,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: 8),
                child: Text(
                  AppLocalizations.of(context)!.pluginRetry,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.primary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
