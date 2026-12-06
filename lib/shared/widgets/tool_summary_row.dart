/// The second line under a tool's switch, shown only while the tool is on.
///
/// The main row answers on/off; this answers "set to what", and is the way into
/// the setting. A tap on the switch must never open a dialog, which is why the
/// two decisions are two rows rather than one row with a chevron.
///
/// It is a row, not a switch: the tool is already on, and there is nothing here
/// to toggle.
library;

import 'package:flutter/material.dart';

import '../../icons/lucide_adapter.dart';
import '../../theme/app_semantic_colors.dart';

class ToolSummaryRow extends StatelessWidget {
  const ToolSummaryRow({
    super.key,
    required this.label,
    required this.configured,
    required this.onTap,
    this.inset = 42,
    this.height = 34,
    this.fontSize = 13,
  });

  /// What the row says, e.g. 「模型 · gpt-image-1」 or 「未配置 · 去选择」.
  final String label;

  /// False paints the label in the warning colour: the tool is on but has
  /// nothing to run with yet.
  final bool configured;
  final VoidCallback onTap;

  /// Left inset that lines the text up under the main row's label.
  final double inset;
  final double height;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = configured
        ? cs.onSurface.withValues(alpha: 0.6)
        : context.appColors.warning;
    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          height: height,
          child: Padding(
            padding: EdgeInsets.only(left: inset, right: 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: fontSize, color: color),
                  ),
                ),
                Icon(
                  Lucide.ChevronRight,
                  size: fontSize + 1,
                  color: cs.onSurface.withValues(alpha: 0.35),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
