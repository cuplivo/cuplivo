/// Read-only rendering of one agent timeline entry (plan §11 P3):
/// all 10 `AgentTimelineItem` variants, with tool calls going through the
/// shared [ToolCardModel] card.
///
/// Rendering rules (P3 scope):
/// * user messages: plain text, right-aligned bubble, image count caption;
/// * assistant messages: Markdown via [MarkdownWithCodeHighlight]
///   (`streaming` only while a turn is still running);
/// * reasoning: collapsible block, collapsed by default;
/// * tool calls: [ToolCardView] over [ToolCardModel.fromPaseoDetail];
/// * todo / error / notification / compaction / provider_switch: compact
///   labeled rows;
/// * plugin: generic card (kind + collapsible JSON) per ADR D5;
/// * unknown wire types: a labeled placeholder row — the seq span is kept
///   by the replica, so the row must stay visible, never dropped.
library;

import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../core/services/paseo_client/models/timeline_cursor.dart';
import '../../../core/services/paseo_client/models/timeline_item.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/markdown/markdown_with_code_highlight.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../models/tool_card_model.dart';
import 'tool_card_view.dart';

/// One timeline row. [streaming] marks the tail row of a running turn.
class AgentTimelineRowView extends StatelessWidget {
  const AgentTimelineRowView({
    super.key,
    required this.entry,
    this.streaming = false,
  });

  final TimelineEntry entry;
  final bool streaming;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final item = entry.item;
    return switch (item) {
      UserMessageItem(:final text, :final images) => _userRow(
        context,
        l10n,
        text,
        images.length,
      ),
      AssistantMessageItem(:final text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: MarkdownWithCodeHighlight(
          text: text,
          baseStyle: const TextStyle(fontSize: 14.5, height: 1.5),
          streaming: streaming,
          detailsStateKey: Object.hash(entry.seqStart, entry.seqEnd),
        ),
      ),
      ReasoningItem(:final text) => _ReasoningBlock(text: text),
      ToolCallItem(:final name, :final detail, :final status, :final error) =>
        ToolCardView(
          model: ToolCardModel.fromPaseoDetail(
            callName: name,
            detail: detail,
            status: status,
            error: error,
          ),
        ),
      TodoItem(:final items) => _todoRow(context, items),
      ErrorItem(:final message) => _labeledRow(
        context,
        icon: Lucide.CircleAlert,
        text: message,
        tone: _Tone.error,
      ),
      NotificationItem(:final level, :final message, :final isKnownLevel) =>
        _labeledRow(
          context,
          icon: _notificationIcon(level),
          text: message,
          tone: switch (level) {
            'error' => _Tone.error,
            'warning' => _Tone.warning,
            _ => _Tone.neutral,
          },
          trailing: isKnownLevel ? null : level,
        ),
      CompactionItem(:final trigger, :final preTokens) => _dividerRow(
        context,
        l10n.codingAgentWorkbenchCompaction,
        meta: [
          if (trigger != null) trigger,
          if (preTokens != null) '$preTokens',
        ].join(' · '),
      ),
      PluginItem(:final pluginId, :final kind, :final version, :final data) =>
        _PluginCard(
          pluginId: pluginId,
          kind: kind,
          version: version,
          data: data,
        ),
      ProviderSwitchItem(
        :final fromProvider,
        :final toProvider,
        :final fromModel,
        :final toModel,
      ) =>
        _dividerRow(
          context,
          l10n.codingAgentWorkbenchProviderSwitch(fromProvider, toProvider),
          meta: [
            if (fromModel != null) fromModel,
            if (toModel != null && toModel != fromModel) toModel,
          ].join(' · '),
        ),
      UnknownTimelineItem(:final rawType) => _dividerRow(
        context,
        l10n.codingAgentWorkbenchUnknownItem(rawType),
      ),
    };
  }

  Widget _userRow(
    BuildContext context,
    AppLocalizations l10n,
    String text,
    int imageCount,
  ) {
    final cs = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 520),
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            SelectableText(
              text,
              style: const TextStyle(fontSize: 14.5, height: 1.45),
            ),
            if (imageCount > 0) ...[
              const SizedBox(height: 4),
              Text(
                l10n.codingAgentWorkbenchImages(imageCount),
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _todoRow(BuildContext context, List<AgentTaskItem> items) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final t in items)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    t.completed ? Lucide.Check : Lucide.Circle,
                    size: 14,
                    color: t.completed
                        ? cs.primary
                        : cs.onSurface.withValues(alpha: 0.55),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      t.text,
                      style: TextStyle(
                        fontSize: 13,
                        decoration: t.completed
                            ? TextDecoration.lineThrough
                            : null,
                        color: t.completed
                            ? cs.onSurface.withValues(alpha: 0.55)
                            : cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _labeledRow(
    BuildContext context, {
    required IconData icon,
    required String text,
    required _Tone tone,
    String? trailing,
  }) {
    final cs = Theme.of(context).colorScheme;
    final color = switch (tone) {
      _Tone.error => cs.error,
      _Tone.warning => const Color(0xFFB7791F),
      _Tone.neutral => cs.onSurface.withValues(alpha: 0.62),
    };
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 13, height: 1.4, color: color),
            ),
          ),
          if (trailing != null && trailing.isNotEmpty)
            Text(trailing, style: TextStyle(fontSize: 11, color: color)),
        ],
      ),
    );
  }

  Widget _dividerRow(BuildContext context, String text, {String meta = ''}) {
    final cs = Theme.of(context).colorScheme;
    final style = TextStyle(
      fontSize: 12,
      fontWeight: AppFontWeights.medium,
      color: cs.onSurface.withValues(alpha: 0.55),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(child: Divider(color: cs.onSurface.withValues(alpha: 0.16))),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Text(meta.isEmpty ? text : '$text · $meta', style: style),
          ),
          Expanded(child: Divider(color: cs.onSurface.withValues(alpha: 0.16))),
        ],
      ),
    );
  }

  IconData _notificationIcon(String level) => switch (level) {
    'error' => Lucide.CircleAlert,
    'warning' => Lucide.TriangleAlert,
    _ => Lucide.info,
  };
}

enum _Tone { neutral, warning, error }

/// Collapsed-by-default reasoning block (the shared reasoning surface the
/// chat uses has conversation-scoped state; the workbench keeps its own
/// local expansion state — same visual contract, no coupling).
class _ReasoningBlock extends StatefulWidget {
  const _ReasoningBlock({required this.text});

  final String text;

  @override
  State<_ReasoningBlock> createState() => _ReasoningBlockState();
}

class _ReasoningBlockState extends State<_ReasoningBlock> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    _expanded ? Lucide.ChevronDown : Lucide.ChevronRight,
                    size: 15,
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    Lucide.Brain,
                    size: 14,
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    l10n.codingAgentWorkbenchReasoning,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: AppFontWeights.medium,
                      color: cs.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: SelectableText(
                widget.text,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: cs.onSurface.withValues(alpha: 0.75),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Generic plugin card (ADR D5): kind + version header, collapsible raw
/// JSON body. Executable plugin UI never runs here.
class _PluginCard extends StatefulWidget {
  const _PluginCard({
    required this.pluginId,
    required this.kind,
    required this.version,
    required this.data,
  });

  final String pluginId;
  final String kind;
  final double version;
  final Object? data;

  @override
  State<_PluginCard> createState() => _PluginCardState();
}

class _PluginCardState extends State<_PluginCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    _expanded ? Lucide.ChevronDown : Lucide.ChevronRight,
                    size: 15,
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    Lucide.Sparkles,
                    size: 14,
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${widget.pluginId} · ${widget.kind} v${widget.version}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: AppFontWeights.medium,
                        color: cs.onSurface.withValues(alpha: 0.75),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: SelectableText(
                _prettyJson(widget.data),
                style: TextStyle(
                  fontSize: 12,
                  fontFamily: 'monospace',
                  color: cs.onSurface.withValues(alpha: 0.8),
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _prettyJson(Object? data) {
    try {
      return const JsonEncoder.withIndent('  ').convert(data);
    } catch (_) {
      return '$data';
    }
  }
}
