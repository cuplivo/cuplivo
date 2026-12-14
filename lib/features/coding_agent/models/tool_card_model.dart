/// The shared presentation model for tool-call cards (plan §9, P3 extraction).
///
/// Two producers feed it:
///
/// * the Paseo protocol layer — `ToolCallDetail` (11 variants) adapted by
///   [ToolCardModel.fromPaseoDetail];
/// * the built-in chat workspace tools — `WorkspaceToolPart` adapted by
///   [ToolCardModel.fromChatPart].
///
/// The card widget renders only this model, so both surfaces share one
/// chrome. The chat page keeps its existing bespoke card in P3 (the model
/// + adapter land here with characterization tests; migrating the chat
/// card onto it is a P4 evaluation so P3 does not touch the hot chat path).
library;

import '../../../core/services/paseo_client/models/timeline_item.dart';
import '../../../core/services/workspace/workspace_tool_metadata.dart';
import '../../chat/widgets/workspace_tool_ui.dart';

/// Canonical card status. Wire values map onto these; an unrecognised wire
/// status keeps its raw text in [ToolCardModel.statusLabel] with
/// [ToolStatus.unknown].
enum ToolStatus {
  /// Still executing (spinner).
  running,

  /// Finished successfully (check).
  completed,

  /// Finished with an error (alert).
  failed,

  /// Canceled by user/provider (dimmed).
  canceled,

  /// Anything the wire produced that we do not know; the raw text is kept.
  unknown,
}

/// One expandable code/text block inside a card (shell output, file
/// content, a diff).
class ToolCardCodeBlock {
  const ToolCardCodeBlock({required this.code, this.language, this.title});

  final String code;

  /// Optional syntax hint (`shell`, `diff`, a file extension's language…).
  final String? language;

  /// Optional heading above the block (e.g. the diff's file path).
  final String? title;
}

/// Presentation-only projection of one tool call. Pure value object: no
/// widget, l10n or theme references, so both adapters and their tests stay
/// free of the framework.
class ToolCardModel {
  const ToolCardModel({
    required this.toolName,
    required this.title,
    required this.status,
    this.statusLabel,
    this.summaryLines = const <String>[],
    this.codeBlocks = const <ToolCardCodeBlock>[],
    this.metaLines = const <String>[],
    this.errorText,
    this.planText,
  });

  /// Bare tool name (`shell`, `read`, or the chat side's `read_file`…).
  /// Also the `@`-mention/tool identity the card header shows.
  final String toolName;

  /// Header title (already localized by the adapter when it can be; the
  /// Paseo adapter leaves provider names verbatim).
  final String title;

  final ToolStatus status;

  /// Raw wire status, kept when [status] is [ToolStatus.unknown] (and for
  /// diagnostics on known values the widget may ignore it).
  final String? statusLabel;

  /// Short one-line-ish facts under the header (paths, counts, exit code).
  final List<String> summaryLines;

  /// Expandable bodies, largest/contentful last.
  final List<ToolCardCodeBlock> codeBlocks;

  /// Quiet facts (cwd, duration, truncated marker…).
  final List<String> metaLines;

  /// Failure message, when the call failed.
  final String? errorText;

  /// Plan body for `plan` details (rendered as a checklist-ish block).
  final String? planText;

  bool get isRunning => status == ToolStatus.running;
  bool get isFailed => status == ToolStatus.failed;

  /// Adapts one Paseo `tool_call` row (all 11 details) into the shared
  /// model. [callName] is the provider-visible tool name; [detail] carries
  /// the structured payload.
  factory ToolCardModel.fromPaseoDetail({
    required String callName,
    required ToolCallDetail detail,
    required String status,
    Object? error,
  }) {
    final resolved = _statusFromWire(status);
    String? errorText;
    if (error != null) {
      errorText = error is String ? error : error.toString();
    }
    final summary = <String>[];
    final blocks = <ToolCardCodeBlock>[];
    final meta = <String>[];
    String? planText;
    String title = callName;

    switch (detail) {
      case ToolShellDetail(
        :final command,
        :final cwd,
        :final output,
        :final exitCode,
      ):
        title = 'shell';
        summary.add(command);
        if (cwd != null && cwd.isNotEmpty) meta.add(cwd);
        if (exitCode != null) meta.add('exit $exitCode');
        if (output != null && output.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: output, language: 'shell'));
        }
      case ToolReadDetail(
        :final filePath,
        :final content,
        :final offset,
        :final limit,
      ):
        title = 'read';
        summary.add(filePath);
        final range = <String>[];
        if (offset != null) range.add('offset $offset');
        if (limit != null) range.add('limit $limit');
        if (range.isNotEmpty) meta.add(range.join(' · '));
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
      case ToolEditDetail(
        :final filePath,
        :final oldString,
        :final newString,
        :final unifiedDiff,
      ):
        title = 'edit';
        summary.add(filePath);
        final diff = unifiedDiff ?? _joinDiff(oldString, newString);
        if (diff != null && diff.isNotEmpty) {
          blocks.add(
            ToolCardCodeBlock(code: diff, language: 'diff', title: filePath),
          );
        }
      case ToolWriteDetail(:final filePath, :final content):
        title = 'write';
        summary.add(filePath);
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
      case ToolSearchDetail(
        :final toolName,
        :final query,
        :final content,
        :final filePaths,
        :final webResults,
        :final annotations,
        :final numFiles,
        :final numMatches,
        :final durationMs,
        :final truncated,
        :final mode,
      ):
        title = toolName ?? 'search';
        summary.add(query);
        final counts = <String>[];
        if (numFiles != null) counts.add('$numFiles files');
        if (numMatches != null) counts.add('$numMatches matches');
        if (durationMs != null) counts.add('${durationMs}ms');
        if (counts.isNotEmpty) meta.add(counts.join(' · '));
        if (mode != null) meta.add(mode);
        if (truncated == true) meta.add('truncated');
        final body = StringBuffer();
        if (content != null && content.isNotEmpty) body.write(content);
        if (filePaths != null && filePaths.isNotEmpty) {
          if (body.isNotEmpty) body.write('\n');
          body.write(filePaths.join('\n'));
        }
        for (final r in webResults) {
          if (body.isNotEmpty) body.write('\n');
          body.write('${r.title}\n${r.url}');
        }
        if (annotations != null && annotations.isNotEmpty) {
          if (body.isNotEmpty) body.write('\n');
          body.write(annotations.join('\n'));
        }
        final text = body.toString();
        if (text.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: text));
        }
      case ToolFetchDetail(
        :final url,
        :final prompt,
        :final result,
        :final code,
        :final codeText,
        :final bytes,
        :final durationMs,
      ):
        title = 'fetch';
        summary.add(url);
        final facts = <String>[];
        if (code != null) {
          facts.add(codeText == null ? '$code' : '$code $codeText');
        }
        if (bytes != null) facts.add('$bytes B');
        if (durationMs != null) facts.add('${durationMs}ms');
        if (facts.isNotEmpty) meta.add(facts.join(' · '));
        if (prompt != null && prompt.isNotEmpty) meta.add(prompt);
        if (result != null && result.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: result));
        }
      case ToolWorktreeSetupDetail(
        :final worktreePath,
        :final branchName,
        :final log,
        :final commands,
        :final truncated,
      ):
        title = 'worktree_setup';
        summary.add(branchName);
        meta.add(worktreePath);
        if (truncated == true) meta.add('truncated');
        for (final c in commands) {
          summary.add('${c.command} (${c.status})');
        }
        final body = StringBuffer();
        if (log.isNotEmpty) body.write(log);
        for (final c in commands) {
          if (c.log.isNotEmpty) {
            if (body.isNotEmpty) body.write('\n');
            body.write(c.log);
          }
        }
        final text = body.toString();
        if (text.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: text));
        }
      case ToolSubAgentDetail(
        :final subAgentType,
        :final description,
        :final childSessionId,
        :final log,
        :final actions,
      ):
        title = 'sub_agent';
        if (description != null && description.isNotEmpty) {
          summary.add(description);
        }
        if (subAgentType != null && subAgentType.isNotEmpty) {
          meta.add(subAgentType);
        }
        if (childSessionId != null && childSessionId.isNotEmpty) {
          meta.add(childSessionId);
        }
        if (actions != null) {
          for (final a in actions) {
            summary.add(
              a.summary == null || a.summary!.isEmpty
                  ? a.toolName
                  : '${a.toolName}: ${a.summary}',
            );
          }
        }
        if (log != null && log.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: log));
        }
      case ToolPlainTextDetail(:final label, :final text, :final icon):
        title = label ?? callName;
        if (icon != null && icon.isNotEmpty) meta.add(icon);
        if (text != null && text.isNotEmpty) {
          summary.add(text);
        }
      case ToolPlanDetail(:final text):
        title = 'plan';
        planText = text;
      case ToolUnknownDetail(:final input, :final output, :final rawType):
        title = rawType ?? 'unknown';
        final shown = output ?? input;
        if (shown != null) {
          summary.add(shown.toString());
        }
    }

    return ToolCardModel(
      toolName: title,
      title: title == callName || callName.isEmpty
          ? title
          : '$title · $callName',
      status: resolved,
      statusLabel: status,
      summaryLines: List.unmodifiable(summary),
      codeBlocks: List.unmodifiable(blocks),
      metaLines: List.unmodifiable(meta),
      errorText: errorText,
      planText: planText,
    );
  }

  /// Adapts one built-in chat workspace tool part. Read-only projection —
  /// the chat card itself is unchanged in P3; this adapter exists so the
  /// shared card can adopt the chat surface later without a redesign, and
  /// its characterization test pins the mapping.
  factory ToolCardModel.fromChatPart(WorkspaceToolPart part) {
    final meta = workspaceMetadataFrom(part.metadata);
    final status = _statusFromChatMeta(part, meta);
    final summary = <String>[];
    final blocks = <ToolCardCodeBlock>[];
    final metaLines = <String>[];

    switch (part.toolName) {
      case 'shell':
        final command = workspaceCommandOf(part, meta: meta);
        if (command.isNotEmpty) summary.add(command);
        if (meta?.exitCode != null) metaLines.add('exit ${meta!.exitCode}');
        final tail = workspaceOutputTailLines(part: part, meta: meta);
        if (tail.isNotEmpty) {
          blocks.add(
            ToolCardCodeBlock(code: tail.join('\n'), language: 'shell'),
          );
        }
      case 'read_file':
        final path = workspacePathOf(part, meta: meta);
        if (path.isNotEmpty) summary.add(path);
        final content = part.content;
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
      case 'write_file':
        final path = workspacePathOf(part, meta: meta);
        if (path.isNotEmpty) summary.add(path);
        final lines = workspaceWriteLineCount(part);
        if (lines != null) metaLines.add('$lines lines');
        final content = part.arguments['content']?.toString();
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
      case 'edit_file':
        final path = workspacePathOf(part, meta: meta);
        if (path.isNotEmpty) summary.add(path);
        final added = meta?.added;
        final removed = meta?.removed;
        if (added != null || removed != null) {
          final parts = <String>[
            if (added != null) '+$added',
            if (removed != null) '-$removed',
          ];
          metaLines.add(parts.join(' '));
        }
        final diff = part.content;
        if (diff != null && diff.isNotEmpty) {
          blocks.add(
            ToolCardCodeBlock(code: diff, language: 'diff', title: path),
          );
        }
      case 'list_dir':
      case 'glob':
        final shown = part.toolName == 'list_dir'
            ? workspacePathOf(part, meta: meta)
            : workspacePatternOf(part);
        if (shown.isNotEmpty) summary.add(shown);
        final content = part.content;
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
      case 'grep':
        final pattern = workspacePatternOf(part);
        if (pattern.isNotEmpty) summary.add(pattern);
        final content = part.content;
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
      case 'view_image':
        final path = workspacePathOf(part, meta: meta);
        if (path.isNotEmpty) summary.add(path);
      default:
        final path = workspacePathOf(part, meta: meta);
        if (path.isNotEmpty) summary.add(path);
        final content = part.content;
        if (content != null && content.isNotEmpty) {
          blocks.add(ToolCardCodeBlock(code: content));
        }
    }

    if (meta?.durationMs != null) {
      metaLines.add('${meta!.durationMs}ms');
    }

    return ToolCardModel(
      toolName: part.toolName,
      // The chat card localizes titles at render time via
      // `workspaceToolTitle`; the model keeps the bare name so the shared
      // widget can apply the same localization on both surfaces.
      title: part.toolName,
      status: status,
      summaryLines: List.unmodifiable(summary),
      codeBlocks: List.unmodifiable(blocks),
      metaLines: List.unmodifiable(metaLines),
      errorText: workspaceErrorMessage(part, meta),
    );
  }
}

ToolStatus _statusFromWire(String status) => switch (status) {
  'running' => ToolStatus.running,
  'completed' => ToolStatus.completed,
  'failed' => ToolStatus.failed,
  'canceled' => ToolStatus.canceled,
  _ => ToolStatus.unknown,
};

ToolStatus _statusFromChatMeta(
  WorkspaceToolPart part,
  WorkspaceToolMetadata? meta,
) {
  if (part.loading) return ToolStatus.running;
  return switch (meta?.status) {
    'running' => ToolStatus.running,
    'completed' || 'success' || 'ok' => ToolStatus.completed,
    'error' || 'failed' => ToolStatus.failed,
    'denied' || 'canceled' => ToolStatus.canceled,
    _ => ToolStatus.completed,
  };
}

String? _joinDiff(String? oldString, String? newString) {
  if (oldString == null && newString == null) return null;
  final buffer = StringBuffer();
  if (oldString != null && oldString.isNotEmpty) {
    for (final line in oldString.split('\n')) {
      buffer.writeln('-$line');
    }
  }
  if (newString != null && newString.isNotEmpty) {
    for (final line in newString.split('\n')) {
      buffer.writeln('+$line');
    }
  }
  final text = buffer.toString().trimRight();
  return text.isEmpty ? null : text;
}
