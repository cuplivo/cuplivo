import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../../../utils/platform_utils.dart';

String get quoteKeyboardHint =>
    defaultTargetPlatform == TargetPlatform.macOS ? '⌘L' : 'Ctrl+L';

class SelectionQuickToolbar extends StatelessWidget {
  const SelectionQuickToolbar({
    super.key,
    required this.onQuote,
    required this.onTranslate,
    this.pluginActions = const <SelectionPluginAction>[],
  });
  final VoidCallback? onQuote;
  final VoidCallback onTranslate;

  /// Actions a plugin contributes to this selection, labelled by the plugin
  /// itself. Empty for every selection when no plugin asks for the slot, which
  /// is what keeps the toolbar the width it always was.
  final List<SelectionPluginAction> pluginActions;
  @override
  Widget build(BuildContext context) {
    final labels = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final radius = BorderRadius.circular(8);
    final primary = pluginActions.take(2).toList(growable: false);
    final overflow = pluginActions.skip(2).toList(growable: false);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.brightness == Brightness.dark
            ? context.appColors.surfaceFill
            : context.overlaySurface,
        borderRadius: radius,
        border: Border.all(
          color: context.appColors.hairlineStrong.withValues(alpha: .16),
        ),
        boxShadow: [
          BoxShadow(
            color: cs.shadow.withValues(alpha: .12),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (onQuote != null) ...[
                Flexible(
                  child: _SelectionAction(
                    onTap: onQuote!,
                    label: labels.selectionQuote,
                    shortcut: quoteKeyboardHint,
                  ),
                ),
                Container(
                  width: 1,
                  height: 16,
                  color: context.appColors.hairlineStrong.withValues(
                    alpha: .16,
                  ),
                ),
              ],
              Flexible(
                child: _SelectionAction(
                  onTap: onTranslate,
                  label: labels.selectionTranslate,
                ),
              ),
              for (final action in primary) ...[
                Container(
                  width: 1,
                  height: 16,
                  color: context.appColors.hairlineStrong.withValues(
                    alpha: .16,
                  ),
                ),
                Flexible(
                  child: _SelectionAction(
                    onTap: action.onTap,
                    label: action.label,
                    iconPath: action.iconPath,
                  ),
                ),
              ],
              if (overflow.isNotEmpty) ...[
                Container(
                  width: 1,
                  height: 16,
                  color: context.appColors.hairlineStrong.withValues(
                    alpha: .16,
                  ),
                ),
                Flexible(
                  child: _SelectionAction(
                    onTap: () => _showMore(context, overflow),
                    label: labels.selectionMore,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// One plugin-contributed action in the selection toolbar.
class SelectionPluginAction {
  const SelectionPluginAction({
    required this.id,
    required this.label,
    required this.onTap,
    this.iconPath,
  });

  /// The manifest action id, used only to keep the entries distinct.
  final String id;

  /// Shown verbatim: it is the plugin's own name for what it does.
  final String label;
  final String? iconPath;
  final VoidCallback onTap;
}

Future<void> _showMore(
  BuildContext context,
  List<SelectionPluginAction> actions,
) async {
  Widget row(BuildContext menuContext, SelectionPluginAction action) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () {
        Navigator.of(menuContext).pop();
        action.onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            _ActionIcon(iconPath: action.iconPath),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                action.label,
                style: const TextStyle(fontSize: 13),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  if (PlatformUtils.isDesktopTarget) {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 240),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final action in actions) row(dialogContext, action),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
    return;
  }
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [for (final action in actions) row(sheetContext, action)],
        ),
      ),
    ),
  );
}

class _ActionIcon extends StatelessWidget {
  const _ActionIcon({this.iconPath});
  final String? iconPath;

  @override
  Widget build(BuildContext context) {
    final path = iconPath;
    if (path == null || !File(path).existsSync()) {
      return const SizedBox(width: 18, height: 18);
    }
    return SizedBox(
      width: 18,
      height: 18,
      child: SvgPicture.file(File(path), fit: BoxFit.contain),
    );
  }
}

class _SelectionAction extends StatelessWidget {
  const _SelectionAction({
    required this.label,
    required this.onTap,
    this.shortcut,
    this.iconPath,
  });
  final String label;
  final VoidCallback onTap;
  final String? shortcut;
  final String? iconPath;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      child: IosCardPress(
        focusable: true,
        haptics: false,
        onTap: onTap,
        mouseCursor: SystemMouseCursors.basic,
        baseColor: Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (iconPath != null) ...[
              _ActionIcon(iconPath: iconPath),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.2,
                  fontWeight: AppFontWeights.medium,
                  color: cs.onSurface,
                ),
              ),
            ),
            if (shortcut != null) ...[
              const SizedBox(width: 8),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: .06),
                  borderRadius: BorderRadius.circular(3),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: 1,
                  ),
                  child: Text(
                    shortcut!,
                    style: TextStyle(
                      fontSize: 10,
                      height: 1.2,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class SelectionToolbarPositionDelegate extends SingleChildLayoutDelegate {
  const SelectionToolbarPositionDelegate({
    required this.anchor,
    required this.viewport,
  });
  final Rect anchor, viewport;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        maxWidth: math.max(0, viewport.width - 16),
        maxHeight: viewport.height,
      );
  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final above = anchor.top - childSize.height - 8;
    final top = above >= viewport.top + 8 ? above : anchor.bottom + 8;
    return Offset(
      anchor.left.clamp(
        viewport.left + 8,
        math.max(viewport.left + 8, viewport.right - childSize.width - 8),
      ),
      top.clamp(
        viewport.top + 8,
        math.max(viewport.top + 8, viewport.bottom - childSize.height - 8),
      ),
    );
  }

  @override
  bool shouldRelayout(SelectionToolbarPositionDelegate oldDelegate) =>
      anchor != oldDelegate.anchor || viewport != oldDelegate.viewport;
}
