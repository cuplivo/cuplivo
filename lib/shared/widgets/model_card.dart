import 'package:flutter/material.dart';
import '../../icons/lucide_adapter.dart';
import 'package:provider/provider.dart';

import '../../core/providers/settings_provider.dart';
import '../../core/services/haptics.dart';
import '../../features/home/utils/model_display_helper.dart';
import '../../features/home/widgets/model_icon.dart';
import '../../l10n/app_localizations.dart';
import '../../theme/app_font_weights.dart';
import '../../theme/app_semantic_colors.dart';

/// The card the app uses to say "this task uses this model".
///
/// Shared rather than copied: the default-model page and a plugin's model roles
/// answer the same question, and two cards would drift the way two of anything
/// does. Line one is the name, line two the description, line three the model
/// and its picker.

/// The card the app uses to say "this task uses this model".
///
/// Shared rather than copied: the default-model page and a plugin's model roles
/// answer the same question, and two cards would drift the way two of anything
/// does. Line one is the name, line two the description, line three the model
/// and its picker.

class ModelCard extends StatelessWidget {
  const ModelCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.modelProvider,
    required this.modelId,
    required this.onPick,
    this.onReset,
    this.fallbackProvider,
    this.fallbackModelId,
    this.disabledWhenUnset = false,
    this.showResetWhenUnset = false,
    this.resetTooltip,
    this.onDisable,
    this.configAction,
    this.footer,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? modelProvider;
  final String? modelId;
  final String? fallbackProvider;
  final String? fallbackModelId;
  final bool disabledWhenUnset;
  final bool showResetWhenUnset;
  final String? resetTooltip;
  final VoidCallback onPick;
  final VoidCallback? onReset;
  final VoidCallback? onDisable;
  final VoidCallback? configAction;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final settings = context.read<SettingsProvider>();
    final l10n = AppLocalizations.of(context)!;

    // Check if using fallback (not explicitly set)
    final usingFallback = modelProvider == null || modelId == null;

    // Use fallback values if needed
    final effectiveProvider = modelProvider ?? fallbackProvider;
    final effectiveModelId = modelId ?? fallbackModelId;

    String? providerName;
    String? modelDisplay;
    if (effectiveProvider != null && effectiveModelId != null) {
      final cfg = settings.getProviderConfig(effectiveProvider);
      providerName = cfg.name.isNotEmpty ? cfg.name : effectiveProvider;
      modelDisplay = modelDisplayName(
        settings,
        effectiveProvider,
        effectiveModelId,
      );
    }

    // Override display text if using fallback
    if (usingFallback) {
      modelDisplay = disabledWhenUnset
          ? l10n.defaultModelPageNotEnabled
          : l10n.defaultModelPageUseCurrentModel;
    }
    final baseBg = context.appColors.surfaceCard;
    return Container(
      decoration: BoxDecoration(
        color: baseBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: context.appColors.hairline, width: 0.6),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 18, color: cs.onSurface),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: AppFontWeights.semibold,
                    ),
                  ),
                ),
                if (onReset != null && (!usingFallback || showResetWhenUnset))
                  Tooltip(
                    message: resetTooltip ?? l10n.defaultModelPageResetDefault,
                    child: TactileIconButton(
                      icon: Lucide.RotateCcw,
                      color: cs.onSurface,
                      size: 20,
                      onTap: onReset!,
                    ),
                  ),
                if (onDisable != null)
                  Tooltip(
                    message: l10n.defaultModelPageDisable,
                    child: TactileIconButton(
                      icon: Lucide.Ban,
                      color: cs.onSurface,
                      size: 20,
                      onTap: onDisable!,
                    ),
                  ),
                if (configAction != null)
                  TactileIconButton(
                    icon: Lucide.Settings,
                    color: cs.onSurface,
                    size: 20,
                    onTap: configAction!,
                  ),
              ],
            ),
            const SizedBox(height: 6),
            // description under title
            Text(
              subtitle,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: 4),
            const SizedBox(height: 8),
            TactileRow(
              onTap: onPick,
              builder: (pressed) {
                final bg = context.appColors.surfaceFill;
                final overlay = cs.onSurface.withValues(
                  alpha: isDark ? 0.06 : 0.05,
                );
                final pressedBg = Color.alphaBlend(overlay, bg);
                return AnimatedScale(
                  scale: pressed ? 0.98 : 1.0,
                  duration: const Duration(milliseconds: 110),
                  curve: Curves.easeOutCubic,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    curve: Curves.easeOutCubic,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: pressed ? pressedBg : bg,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        CurrentModelIcon(
                          providerKey: effectiveProvider,
                          modelId: effectiveModelId,
                          size: 24,
                          iconScale: .62,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            modelDisplay ?? (providerName ?? '-'),
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: AppFontWeights.semibold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
            if (footer != null) ...[const SizedBox(height: 12), footer!],
          ],
        ),
      ),
    );
  }
}

class TactileIconButton extends StatefulWidget {
  const TactileIconButton({
    super.key,
    required this.icon,
    required this.color,
    required this.onTap,
    this.size = 22,
  });
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final double size;
  @override
  State<TactileIconButton> createState() => TactileIconButtonState();
}

class TactileIconButtonState extends State<TactileIconButton> {
  bool _pressed = false;
  @override
  Widget build(BuildContext context) {
    final base = widget.color;
    final pressColor = base.withValues(alpha: 0.7);
    final icon = Icon(
      widget.icon,
      size: widget.size,
      color: _pressed ? pressColor : base,
    );
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: () {
          Haptics.light();
          widget.onTap();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: icon,
        ),
      ),
    );
  }
}

class TactileRow extends StatefulWidget {
  const TactileRow({super.key, required this.builder, this.onTap});
  final Widget Function(bool pressed) builder;
  final VoidCallback? onTap;
  @override
  State<TactileRow> createState() => TactileRowState();
}

class TactileRowState extends State<TactileRow> {
  bool _pressed = false;
  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: widget.onTap == null ? null : (_) => _setPressed(true),
      onTapUp: widget.onTap == null
          ? null
          : (_) async {
              // Keep pressed state for a short moment to avoid flicker
              await Future.delayed(const Duration(milliseconds: 60));
              if (mounted) _setPressed(false);
            },
      onTapCancel: widget.onTap == null ? null : () => _setPressed(false),
      onTap: widget.onTap == null
          ? null
          : () {
              if (context.read<SettingsProvider>().hapticsOnListItemTap) {
                Haptics.soft();
              }
              widget.onTap!.call();
            },
      child: widget.builder(_pressed),
    );
  }
}
