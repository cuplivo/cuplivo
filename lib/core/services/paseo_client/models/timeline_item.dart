/// `AgentTimelineItem` (10 variants) and `ToolCallDetail` (11 variants).
///
/// Field-for-field port of `ref/paseo/packages/protocol/src/agent-types.ts`
/// and the wire schemas in `messages.ts`
/// (`AgentTimelineItemPayloadSchema`, `ToolCallDetailPayloadSchema`).
///
/// Tolerance contract:
/// * Parsing never throws. A missing/wrong-typed field reads as the neutral
///   default (`''` / 0 / false / empty) — never a guessed value.
/// * An unknown item `type` (or detail `type`) is dropped to a placeholder
///   variant that keeps the raw JSON available for debugging/logging, and the
///   parse stats count it. Counters let the UI surface "this host speaks a
///   newer protocol" instead of silently swallowing rows.
/// * Enum fields keep the raw wire string when unrecognised (e.g. a future
///   tool status), exposing [isKnown] flags rather than inventing a mapping.

library;

import 'json_wire.dart';

/// Mutable counters threaded through tolerant parsing.
class PaseoParseStats {
  int unknownItemTypes = 0;
  int unknownDetailTypes = 0;
  int unknownToolStatuses = 0;

  /// The wire `type` strings of dropped timeline items, in arrival order.
  final List<String> unknownItemTypeNames = [];

  /// The wire `type` strings of dropped tool details, in arrival order.
  final List<String> unknownDetailTypeNames = [];
}

/// A provider message id / client message id pair carried by user/assistant
/// rows. Either may be absent on older daemons.
typedef TimelineMessageIds = ({String? messageId, String? clientMessageId});

/// `UploadedImageSchema` (messages.ts:865).
class UploadedImage {
  const UploadedImage({
    required this.id,
    required this.fileName,
    required this.mimeType,
    required this.size,
    required this.path,
  });

  final String id;
  final String fileName;
  final String mimeType;
  final int size;
  final String path;

  factory UploadedImage.fromWire(Object? v) {
    final m = wireMap(v);
    return UploadedImage(
      id: wireString(m['id']),
      fileName: wireString(m['fileName']),
      mimeType: wireString(m['mimeType']),
      size: wireInt(m['size']),
      path: wireString(m['path']),
    );
  }
}

/// `AgentTaskItem` (agent-types.ts:439).
class AgentTaskItem {
  const AgentTaskItem({
    required this.text,
    required this.completed,
    this.id,
    this.status,
    this.activeForm,
  });

  final String text;
  final bool completed;
  final String? id;

  /// Wire enum: `pending | in_progress | completed`. Null when absent or
  /// unrecognised (raw value is not retained; the field is presentation-only).
  final String? status;
  final String? activeForm;

  factory AgentTaskItem.fromWire(Object? v) {
    final m = wireMap(v);
    final status = wireStringOrNull(m['status']);
    return AgentTaskItem(
      text: wireString(m['text']),
      completed: wireBool(m['completed']),
      id: wireStringOrNull(m['id']),
      status:
          (status == 'pending' ||
              status == 'in_progress' ||
              status == 'completed')
          ? status
          : null,
      activeForm: wireStringOrNull(m['activeForm']),
    );
  }
}

/// `McpToolIdentity` (agent-types.ts:611): which MCP server + tool a call hits.
class McpToolIdentity {
  const McpToolIdentity({required this.server, required this.tool});

  final String server;
  final String tool;

  factory McpToolIdentity.fromWire(Object? v) {
    final m = wireMap(v);
    return McpToolIdentity(
      server: wireString(m['server']),
      tool: wireString(m['tool']),
    );
  }
}

/// `ProviderSwitchContextSummary` (agent-types.ts:420).
class ProviderSwitchContext {
  const ProviderSwitchContext({
    required this.includedItems,
    required this.truncated,
    required this.charCount,
    required this.budgetChars,
    this.omittedReasons = const [],
  });

  final int includedItems;
  final bool truncated;
  final int charCount;
  final int budgetChars;
  final List<String> omittedReasons;

  factory ProviderSwitchContext.fromWire(Object? v) {
    final m = wireMap(v);
    return ProviderSwitchContext(
      includedItems: wireInt(m['includedItems']),
      truncated: wireBool(m['truncated']),
      charCount: wireInt(m['charCount']),
      budgetChars: wireInt(m['budgetChars']),
      omittedReasons: wireStringList(m['omittedReasons']),
    );
  }
}

// ---------------------------------------------------------------------------
// ToolCallDetail — 11 variants (agent-types.ts:265, messages.ts:726)
// ---------------------------------------------------------------------------

sealed class ToolCallDetail {
  const ToolCallDetail();

  /// Wire discriminator.
  String get wireType;

  factory ToolCallDetail.fromWire(Object? v, PaseoParseStats stats) {
    final m = wireMap(v);
    final type = wireString(m['type']);
    switch (type) {
      case 'shell':
        return ToolShellDetail(
          command: wireString(m['command']),
          cwd: wireStringOrNull(m['cwd']),
          output: wireStringOrNull(m['output']),
          exitCode: m.containsKey('exitCode')
              ? wireIntOrNull(m['exitCode'])
              : null,
        );
      case 'read':
        return ToolReadDetail(
          filePath: wireString(m['filePath']),
          content: wireStringOrNull(m['content']),
          offset: wireIntOrNull(m['offset']),
          limit: wireIntOrNull(m['limit']),
        );
      case 'edit':
        return ToolEditDetail(
          filePath: wireString(m['filePath']),
          oldString: wireStringOrNull(m['oldString']),
          newString: wireStringOrNull(m['newString']),
          unifiedDiff: wireStringOrNull(m['unifiedDiff']),
        );
      case 'write':
        return ToolWriteDetail(
          filePath: wireString(m['filePath']),
          content: wireStringOrNull(m['content']),
        );
      case 'search':
        final toolName = wireStringOrNull(m['toolName']);
        final mode = wireStringOrNull(m['mode']);
        return ToolSearchDetail(
          query: wireString(m['query']),
          toolName:
              (toolName == 'search' ||
                  toolName == 'grep' ||
                  toolName == 'glob' ||
                  toolName == 'web_search')
              ? toolName
              : null,
          content: wireStringOrNull(m['content']),
          filePaths:
              wireStringList(m['filePaths']).isEmpty && m['filePaths'] is! List
              ? null
              : wireStringList(m['filePaths']),
          webResults: wireList(m['webResults'], WebSearchResult.fromWire),
          annotations: m['annotations'] is List
              ? wireStringList(m['annotations'])
              : null,
          numFiles: wireIntOrNull(m['numFiles']),
          numMatches: wireIntOrNull(m['numMatches']),
          durationMs: wireIntOrNull(m['durationMs']),
          durationSeconds: wireIntOrNull(m['durationSeconds']),
          truncated: wireBoolOrNull(m['truncated']),
          mode:
              (mode == 'content' ||
                  mode == 'files_with_matches' ||
                  mode == 'count')
              ? mode
              : null,
        );
      case 'fetch':
        return ToolFetchDetail(
          url: wireString(m['url']),
          prompt: wireStringOrNull(m['prompt']),
          result: wireStringOrNull(m['result']),
          code: wireIntOrNull(m['code']),
          codeText: wireStringOrNull(m['codeText']),
          bytes: wireIntOrNull(m['bytes']),
          durationMs: wireIntOrNull(m['durationMs']),
        );
      case 'worktree_setup':
        return ToolWorktreeSetupDetail(
          worktreePath: wireString(m['worktreePath']),
          branchName: wireString(m['branchName']),
          log: wireString(m['log']),
          commands: wireList(m['commands'], WorktreeSetupCommand.fromWire),
          truncated: wireBoolOrNull(m['truncated']),
        );
      case 'sub_agent':
        return ToolSubAgentDetail(
          subAgentType: wireStringOrNull(m['subAgentType']),
          description: wireStringOrNull(m['description']),
          childSessionId: wireStringOrNull(m['childSessionId']),
          log: wireStringOrNull(m['log']),
          actions: m['actions'] is List
              ? wireList(m['actions'], SubAgentAction.fromWire)
              : null,
        );
      case 'plain_text':
        return ToolPlainTextDetail(
          label: wireStringOrNull(m['label']),
          text: wireStringOrNull(m['text']),
          icon: wireStringOrNull(m['icon']),
        );
      case 'plan':
        return ToolPlanDetail(text: wireString(m['text']));
      case 'unknown':
        return ToolUnknownDetail(input: m['input'], output: m['output']);
      default:
        stats.unknownDetailTypes++;
        stats.unknownDetailTypeNames.add(type);
        return ToolUnknownDetail(input: v, output: null, rawType: type);
    }
  }
}

class WebSearchResult {
  const WebSearchResult({required this.title, required this.url});
  final String title;
  final String url;
  factory WebSearchResult.fromWire(Object? v) {
    final m = wireMap(v);
    return WebSearchResult(
      title: wireString(m['title']),
      url: wireString(m['url']),
    );
  }
}

class ToolShellDetail extends ToolCallDetail {
  const ToolShellDetail({
    required this.command,
    this.cwd,
    this.output,
    this.exitCode,
  });
  final String command;
  final String? cwd;
  final String? output;

  /// Wire: `number | null` optional. Distinguishing "absent" from "null"
  /// matters little for display; both read as null here.
  final int? exitCode;
  @override
  String get wireType => 'shell';
}

class ToolReadDetail extends ToolCallDetail {
  const ToolReadDetail({
    required this.filePath,
    this.content,
    this.offset,
    this.limit,
  });
  final String filePath;
  final String? content;
  final int? offset;
  final int? limit;
  @override
  String get wireType => 'read';
}

class ToolEditDetail extends ToolCallDetail {
  const ToolEditDetail({
    required this.filePath,
    this.oldString,
    this.newString,
    this.unifiedDiff,
  });
  final String filePath;
  final String? oldString;
  final String? newString;
  final String? unifiedDiff;
  @override
  String get wireType => 'edit';
}

class ToolWriteDetail extends ToolCallDetail {
  const ToolWriteDetail({required this.filePath, this.content});
  final String filePath;
  final String? content;
  @override
  String get wireType => 'write';
}

class ToolSearchDetail extends ToolCallDetail {
  const ToolSearchDetail({
    required this.query,
    this.toolName,
    this.content,
    this.filePaths,
    this.webResults = const [],
    this.annotations,
    this.numFiles,
    this.numMatches,
    this.durationMs,
    this.durationSeconds,
    this.truncated,
    this.mode,
  });

  /// Wire enum: `search | grep | glob | web_search`, null when absent/unknown.
  final String? toolName;
  final String query;
  final String? content;
  final List<String>? filePaths;
  final List<WebSearchResult> webResults;
  final List<String>? annotations;
  final int? numFiles;
  final int? numMatches;
  final int? durationMs;
  final int? durationSeconds;
  final bool? truncated;

  /// Wire enum: `content | files_with_matches | count`.
  final String? mode;
  @override
  String get wireType => 'search';
}

class ToolFetchDetail extends ToolCallDetail {
  const ToolFetchDetail({
    required this.url,
    this.prompt,
    this.result,
    this.code,
    this.codeText,
    this.bytes,
    this.durationMs,
  });
  final String url;
  final String? prompt;
  final String? result;
  final int? code;
  final String? codeText;
  final int? bytes;
  final int? durationMs;
  @override
  String get wireType => 'fetch';
}

/// One command row of a `worktree_setup` detail
/// (`WorktreeSetupCommandSnapshotSchema`, messages.ts:707).
class WorktreeSetupCommand {
  const WorktreeSetupCommand({
    required this.index,
    required this.command,
    required this.cwd,
    this.log = '',
    required this.status,
    required this.exitCode,
    this.durationMs,
  });

  final int index;
  final String command;
  final String cwd;

  /// Wire defaults to `''` when absent (`log: z.string().optional().default('')`).
  final String log;

  /// Wire enum: `running | completed | failed`. Unknown wires keep the raw
  /// string; [isKnownStatus] is false then.
  final String status;
  bool get isKnownStatus =>
      status == 'running' || status == 'completed' || status == 'failed';
  final int? exitCode;
  final int? durationMs;

  factory WorktreeSetupCommand.fromWire(Object? v) {
    final m = wireMap(v);
    return WorktreeSetupCommand(
      index: wireInt(m['index']),
      command: wireString(m['command']),
      cwd: wireString(m['cwd']),
      log: wireString(m['log']),
      status: wireString(m['status']),
      exitCode: wireIntOrNull(m['exitCode']),
      durationMs: wireIntOrNull(m['durationMs']),
    );
  }
}

class ToolWorktreeSetupDetail extends ToolCallDetail {
  const ToolWorktreeSetupDetail({
    required this.worktreePath,
    required this.branchName,
    required this.log,
    required this.commands,
    this.truncated,
  });
  final String worktreePath;
  final String branchName;
  final String log;
  final List<WorktreeSetupCommand> commands;
  final bool? truncated;
  @override
  String get wireType => 'worktree_setup';
}

/// One recorded sub-agent action (`actions[]` of the `sub_agent` detail).
class SubAgentAction {
  const SubAgentAction({
    required this.index,
    required this.toolName,
    this.summary,
  });
  final int index;
  final String toolName;
  final String? summary;
  factory SubAgentAction.fromWire(Object? v) {
    final m = wireMap(v);
    return SubAgentAction(
      index: wireInt(m['index']),
      toolName: wireString(m['toolName']),
      summary: wireStringOrNull(m['summary']),
    );
  }
}

class ToolSubAgentDetail extends ToolCallDetail {
  const ToolSubAgentDetail({
    this.subAgentType,
    this.description,
    this.childSessionId,
    this.log,
    this.actions,
  });
  final String? subAgentType;
  final String? description;
  final String? childSessionId;
  final String? log;
  final List<SubAgentAction>? actions;
  @override
  String get wireType => 'sub_agent';
}

class ToolPlainTextDetail extends ToolCallDetail {
  const ToolPlainTextDetail({this.label, this.text, this.icon});

  /// Wire enum `TOOL_CALL_ICON_NAMES` (wrench, square_terminal, eye, pencil,
  /// search, bot, sparkles, brain, mic_vocal). Raw string kept verbatim so a
  /// future icon name renders as an unknown glyph rather than dropping.
  final String? label;
  final String? text;
  final String? icon;
  @override
  String get wireType => 'plain_text';
}

class ToolPlanDetail extends ToolCallDetail {
  const ToolPlanDetail({required this.text});
  final String text;
  @override
  String get wireType => 'plan';
}

/// The wire `unknown` detail, and the sink for unrecognised detail types.
/// [rawType] is non-null only when the wire type was not in the known set
/// (then [input] holds the whole raw detail object).
class ToolUnknownDetail extends ToolCallDetail {
  const ToolUnknownDetail({this.input, this.output, this.rawType});
  final Object? input;
  final Object? output;
  final String? rawType;
  @override
  String get wireType => rawType ?? 'unknown';
}

// ---------------------------------------------------------------------------
// AgentTimelineItem — 10 variants (agent-types.ts:455, messages.ts:875)
// ---------------------------------------------------------------------------

sealed class AgentTimelineItem {
  const AgentTimelineItem();

  /// Wire discriminator.
  String get wireType;

  factory AgentTimelineItem.fromWire(Object? v, PaseoParseStats stats) {
    final m = wireMap(v);
    final type = wireString(m['type']);
    switch (type) {
      case 'user_message':
        return UserMessageItem(
          text: wireString(m['text']),
          messageId: wireStringOrNull(m['messageId']),
          clientMessageId: wireStringOrNull(m['clientMessageId']),
          images: wireList(m['images'], UploadedImage.fromWire),
        );
      case 'assistant_message':
        return AssistantMessageItem(
          text: wireString(m['text']),
          messageId: wireStringOrNull(m['messageId']),
        );
      case 'reasoning':
        return ReasoningItem(text: wireString(m['text']));
      case 'tool_call':
        final status = wireString(m['status']);
        final known =
            status == 'running' ||
            status == 'completed' ||
            status == 'failed' ||
            status == 'canceled';
        if (!known) stats.unknownToolStatuses++;
        return ToolCallItem(
          callId: wireString(m['callId']),
          name: wireString(m['name']),
          mcp: m['mcp'] == null ? null : McpToolIdentity.fromWire(m['mcp']),
          detail: ToolCallDetail.fromWire(m['detail'], stats),
          metadata: wireMapOrNull(m['metadata']),
          agentMessage: wireMapOrNull(m['agentMessage']),
          // `error` is `null` for running/completed/canceled and non-null
          // for failed; kept raw because its shape is provider-defined.
          error: m['error'],
          status: status,
          isKnownStatus: known,
        );
      case 'todo':
        return TodoItem(items: wireList(m['items'], AgentTaskItem.fromWire));
      case 'error':
        return ErrorItem(message: wireString(m['message']));
      case 'notification':
        final level = wireString(m['level']);
        return NotificationItem(
          level: level,
          message: wireString(m['message']),
          isKnownLevel:
              level == 'info' || level == 'warning' || level == 'error',
        );
      case 'compaction':
        final status = wireString(m['status']);
        final trigger = wireStringOrNull(m['trigger']);
        return CompactionItem(
          status: status,
          isKnownStatus: status == 'loading' || status == 'completed',
          trigger: (trigger == 'auto' || trigger == 'manual') ? trigger : null,
          preTokens: wireIntOrNull(m['preTokens']),
        );
      case 'plugin':
        return PluginItem(
          id: wireString(m['id']),
          pluginId: wireString(m['pluginId']),
          kind: wireString(m['kind']),
          version: wireNum(m['version']).toDouble(),
          data: m['data'],
        );
      case 'provider_switch':
        return ProviderSwitchItem(
          fromProvider: wireString(m['fromProvider']),
          toProvider: wireString(m['toProvider']),
          fromModel: wireStringOrNull(m['fromModel']),
          toModel: wireStringOrNull(m['toModel']),
          fromSessionId: wireStringOrNull(m['fromSessionId']),
          toSessionId: wireStringOrNull(m['toSessionId']),
          context: ProviderSwitchContext.fromWire(m['context']),
        );
      default:
        stats.unknownItemTypes++;
        stats.unknownItemTypeNames.add(type);
        return UnknownTimelineItem(rawType: type, raw: v);
    }
  }
}

class UserMessageItem extends AgentTimelineItem {
  const UserMessageItem({
    required this.text,
    this.messageId,
    this.clientMessageId,
    this.images = const [],
  });
  final String text;
  final String? messageId;
  final String? clientMessageId;
  final List<UploadedImage> images;
  @override
  String get wireType => 'user_message';
}

class AssistantMessageItem extends AgentTimelineItem {
  const AssistantMessageItem({required this.text, this.messageId});
  final String text;
  final String? messageId;
  @override
  String get wireType => 'assistant_message';
}

class ReasoningItem extends AgentTimelineItem {
  const ReasoningItem({required this.text});
  final String text;
  @override
  String get wireType => 'reasoning';
}

/// Wire `tool_call` with status `running|completed|failed|canceled`.
/// The base is shared; [error] is null except for failed (kept raw).
class ToolCallItem extends AgentTimelineItem {
  const ToolCallItem({
    required this.callId,
    required this.name,
    required this.mcp,
    required this.detail,
    required this.metadata,
    required this.agentMessage,
    required this.error,
    required this.status,
    required this.isKnownStatus,
  });

  final String callId;
  final String name;
  final McpToolIdentity? mcp;
  final ToolCallDetail detail;
  final Map<String, Object?>? metadata;

  /// Raw `agentMessage` object (peer-message provenance). Kept as a map:
  /// its schema lives in `agent-message.ts` and is parsed by the feature
  /// layer (P3+), not needed for replica bookkeeping.
  final Map<String, Object?>? agentMessage;
  final Object? error;

  /// Raw wire status string; unknown values keep their text with
  /// [isKnownStatus] false.
  final String status;
  final bool isKnownStatus;

  bool get isRunning => status == 'running';
  bool get isCompleted => status == 'completed';
  bool get isFailed => status == 'failed';
  bool get isCanceled => status == 'canceled';

  @override
  String get wireType => 'tool_call';
}

class TodoItem extends AgentTimelineItem {
  const TodoItem({required this.items});
  final List<AgentTaskItem> items;
  @override
  String get wireType => 'todo';
}

class ErrorItem extends AgentTimelineItem {
  const ErrorItem({required this.message});
  final String message;
  @override
  String get wireType => 'error';
}

class NotificationItem extends AgentTimelineItem {
  const NotificationItem({
    required this.level,
    required this.message,
    required this.isKnownLevel,
  });

  /// Wire enum: `info | warning | error`. Raw string kept; unknown levels
  /// carry [isKnownLevel] false.
  final String level;
  final String message;
  final bool isKnownLevel;
  @override
  String get wireType => 'notification';
}

class CompactionItem extends AgentTimelineItem {
  const CompactionItem({
    required this.status,
    required this.isKnownStatus,
    this.trigger,
    this.preTokens,
  });

  /// Wire enum: `loading | completed`.
  final String status;
  final bool isKnownStatus;

  /// Wire enum: `auto | manual`, null when absent/unknown.
  final String? trigger;
  final int? preTokens;
  @override
  String get wireType => 'compaction';
}

class PluginItem extends AgentTimelineItem {
  const PluginItem({
    required this.id,
    required this.pluginId,
    required this.kind,
    required this.version,
    required this.data,
  });
  final String id;
  final String pluginId;
  final String kind;
  final double version;

  /// Arbitrary plugin JSON (`JsonValue`), kept raw.
  final Object? data;
  @override
  String get wireType => 'plugin';
}

class ProviderSwitchItem extends AgentTimelineItem {
  const ProviderSwitchItem({
    required this.fromProvider,
    required this.toProvider,
    this.fromModel,
    this.toModel,
    this.fromSessionId,
    this.toSessionId,
    required this.context,
  });
  final String fromProvider;
  final String toProvider;
  final String? fromModel;
  final String? toModel;
  final String? fromSessionId;
  final String? toSessionId;
  final ProviderSwitchContext context;
  @override
  String get wireType => 'provider_switch';
}

/// An unrecognised timeline item type. The raw wire value is retained so the
/// row can be logged/inspected; the row still occupies its seq span in the
/// replica (dropping the seq would corrupt cursor arithmetic).
class UnknownTimelineItem extends AgentTimelineItem {
  const UnknownTimelineItem({required this.rawType, required this.raw});
  final String rawType;
  final Object? raw;
  @override
  String get wireType => rawType;
}
