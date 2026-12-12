/// Shared tool-call card over [ToolCardModel] (plan §9 P3 extraction).
///
/// Renders the header (status glyph + title), summary lines, optional plan
/// body, expandable code/diff blocks and meta lines. Both the workbench
/// (Paseo details) and — once migrated — the chat workspace card consume
/// this widget; status labels go through l10n here so adapters stay pure.
library;

import 'package:flutter/material.dart';

import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../models/tool_card_model.dart';

class ToolCardView extends StatefulWidget {
  const ToolCardView({super.key, required this.model});

  final ToolCardModel model;

  @override
  State<ToolCardView> createState() => _ToolCardViewState();
}

class _ToolCardViewState extends State<ToolCardView> {
  bool _blocksExpanded = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final model = widget.model;
    final hasBlocks = model.codeBlocks.isNotEmpty;
    // Running calls show their tail immediately; finished calls start
    // collapsed so a long shell log doesn't bury the conversation.
    final expanded = model.isRunning || _blocksExpanded;

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                _statusGlyph(context),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    model.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: AppFontWeights.medium,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                if (hasBlocks && !model.isRunning)
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () =>
                        setState(() => _blocksExpanded = !_blocksExpanded),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        _blocksExpanded
                            ? Lucide.ChevronDown
                            : Lucide.ChevronRight,
                        size: 15,
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final line in model.summaryLines)
                  SelectableText(
                    line,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontFamily: 'monospace',
                      color: cs.onSurface.withValues(alpha: 0.85),
                    ),
                  ),
                if (model.errorText != null && model.errorText!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      model.errorText!,
                      style: TextStyle(fontSize: 12.5, color: cs.error),
                    ),
                  ),
                if (model.metaLines.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      model.metaLines.join(' · '),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurface.withValues(alpha: 0.55),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (model.planText != null && model.planText!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: SelectableText(
                model.planText!,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: cs.onSurface.withValues(alpha: 0.85),
                ),
              ),
            ),
          if (hasBlocks && expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final block in model.codeBlocks) ...[
                    if (block.title != null && block.title!.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          block.title!,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: AppFontWeights.medium,
                            color: cs.onSurface.withValues(alpha: 0.6),
                          ),
                        ),
                      ),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: cs.surface.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SelectableText(
                        _trimBlock(block.code),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          fontFamily: 'monospace',
                          color: cs.onSurface.withValues(alpha: 0.9),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                ],
              ),
            ),
          if (model.status == ToolStatus.unknown &&
              model.statusLabel != null &&
              model.statusLabel!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Text(
                model.statusLabel!,
                style: TextStyle(
                  fontSize: 11,
                  color: cs.onSurface.withValues(alpha: 0.5),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _statusGlyph(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    return switch (widget.model.status) {
      ToolStatus.running => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
          ),
          const SizedBox(width: 6),
          Text(
            l10n.codingAgentWorkbenchToolRunning,
            style: TextStyle(fontSize: 11.5, color: cs.primary),
          ),
        ],
      ),
      ToolStatus.completed => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Lucide.Check, size: 14, color: cs.primary),
          const SizedBox(width: 6),
          Text(
            l10n.codingAgentWorkbenchToolCompleted,
            style: TextStyle(
              fontSize: 11.5,
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ),
      ToolStatus.failed => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Lucide.CircleAlert, size: 14, color: cs.error),
          const SizedBox(width: 6),
          Text(
            l10n.codingAgentWorkbenchToolFailed,
            style: TextStyle(fontSize: 11.5, color: cs.error),
          ),
        ],
      ),
      ToolStatus.canceled => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Lucide.Circle,
            size: 14,
            color: cs.onSurface.withValues(alpha: 0.5),
          ),
          const SizedBox(width: 6),
          Text(
            l10n.codingAgentWorkbenchToolCanceled,
            style: TextStyle(
              fontSize: 11.5,
              color: cs.onSurface.withValues(alpha: 0.5),
            ),
          ),
        ],
      ),
      ToolStatus.unknown => Icon(
        Lucide.CircleAlert,
        size: 14,
        color: cs.onSurface.withValues(alpha: 0.5),
      ),
    };
  }

  static const int _maxBlockChars = 20000;

  String _trimBlock(String code) {
    if (code.length <= _maxBlockChars) return code;
    return '${code.substring(0, _maxBlockChars)}\n…';
  }
}
