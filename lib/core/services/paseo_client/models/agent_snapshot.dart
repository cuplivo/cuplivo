/// `AgentSnapshotPayloadSchema` key fields (messages.ts:1055) and the
/// directory-sync metadata (messages.ts:1552-1570, 5127).
///
/// Only the fields the P1 client acts on are modelled; the rest of the wire
/// object is ignored by the tolerant reader. Status is the closed 5-value
/// lifecycle enum (`agent-lifecycle.ts`); an unknown wire status string is
/// kept raw with [AgentSnapshot.isKnownStatus] false instead of guessing.

library;

import 'json_wire.dart';
import 'timeline_item.dart' show PaseoParseStats;

/// `AGENT_LIFECYCLE_STATUSES` (agent-lifecycle.ts:1).
const paseoAgentStatuses = {
  'initializing',
  'idle',
  'running',
  'error',
  'closed',
};

/// Attention reasons (`attentionReason`, messages.ts:1095).
const paseoAttentionReasons = {'finished', 'error', 'permission'};

/// One available mode (`AgentModeSchema`, messages.ts:403).
class AgentMode {
  const AgentMode({
    required this.id,
    required this.label,
    this.description,
    this.icon,
    this.colorTier,
    this.isUnattended,
  });

  final String id;
  final String label;
  final String? description;
  final String? icon;
  final String? colorTier;
  final bool? isUnattended;

  factory AgentMode.fromWire(Object? v) {
    final m = wireMap(v);
    return AgentMode(
      id: wireString(m['id']),
      label: wireString(m['label']),
      description: wireStringOrNull(m['description']),
      icon: wireStringOrNull(m['icon']),
      colorTier: wireStringOrNull(m['colorTier']),
      isUnattended: wireBoolOrNull(m['isUnattended']),
    );
  }
}

/// `AgentBackgroundWorkSummarySchema` (messages.ts:1042).
class AgentBackgroundWork {
  const AgentBackgroundWork({
    required this.count,
    this.runningCount,
    this.heartbeatCount,
  });

  final int count;
  final int? runningCount;
  final int? heartbeatCount;

  factory AgentBackgroundWork.fromWire(Object? v) {
    final m = wireMap(v);
    return AgentBackgroundWork(
      count: wireInt(m['count']),
      runningCount: wireIntOrNull(m['runningCount']),
      heartbeatCount: wireIntOrNull(m['heartbeatCount']),
    );
  }
}

/// `AgentActiveTurnPayloadSchema` (messages.ts:1037).
class AgentActiveTurn {
  const AgentActiveTurn({required this.turnId, required this.startedAt});
  final String turnId;

  /// ISO timestamp string, or null when the daemon does not know it.
  final String? startedAt;

  factory AgentActiveTurn.fromWire(Object? v) {
    final m = wireMap(v);
    return AgentActiveTurn(
      turnId: wireString(m['turnId']),
      startedAt: wireStringOrNull(m['startedAt']),
    );
  }
}

/// `AgentUsageSchema` (messages.ts:567) — all fields optional.
class AgentUsage {
  const AgentUsage({
    this.inputTokens,
    this.cachedInputTokens,
    this.outputTokens,
    this.totalCostUsd,
    this.contextWindowMaxTokens,
    this.contextWindowUsedTokens,
  });

  final int? inputTokens;
  final int? cachedInputTokens;
  final int? outputTokens;
  final double? totalCostUsd;
  final int? contextWindowMaxTokens;
  final int? contextWindowUsedTokens;

  factory AgentUsage.fromWire(Object? v) {
    final m = wireMap(v);
    return AgentUsage(
      inputTokens: wireIntOrNull(m['inputTokens']),
      cachedInputTokens: wireIntOrNull(m['cachedInputTokens']),
      outputTokens: wireIntOrNull(m['outputTokens']),
      totalCostUsd: m['totalCostUsd'] is num
          ? (m['totalCostUsd'] as num).toDouble()
          : null,
      contextWindowMaxTokens: wireIntOrNull(m['contextWindowMaxTokens']),
      contextWindowUsedTokens: wireIntOrNull(m['contextWindowUsedTokens']),
    );
  }
}

/// `AgentMetricSchema` (messages.ts:576).
class AgentMetric {
  const AgentMetric({required this.label, required this.value, this.tone});
  final String label;
  final String value;

  /// Wire enum: `default | ok | warning | danger`.
  final String? tone;

  factory AgentMetric.fromWire(Object? v) {
    final m = wireMap(v);
    final tone = wireStringOrNull(m['tone']);
    return AgentMetric(
      label: wireString(m['label']),
      value: wireString(m['value']),
      tone:
          (tone == 'default' ||
              tone == 'ok' ||
              tone == 'warning' ||
              tone == 'danger')
          ? tone
          : null,
    );
  }
}

/// Key fields of `AgentSnapshotPayloadSchema` (messages.ts:1055).
///
/// Required wire fields that are absent/wrong-typed read as neutral defaults
/// (empty id, `idle`-unrelated empty status with [isKnownStatus] false) —
/// parsing never throws, per the tolerant-parse contract.
class AgentSnapshot {
  const AgentSnapshot({
    required this.id,
    required this.provider,
    required this.cwd,
    this.workspaceId,
    this.model,
    required this.createdAt,
    required this.updatedAt,
    this.lastUserMessageAt,
    required this.status,
    required this.isKnownStatus,
    this.backgroundWork,
    this.waitingOn,
    this.activeTurn,
    this.nextTurnPending,
    this.currentModeId,
    this.availableModes = const [],
    this.pendingPermissionCount = 0,
    this.persistenceSessionId,
    this.usageScopeKey,
    this.lastUsage,
    this.sessionMetrics = const [],
    this.lastError,
    this.title,
    this.labels = const {},
    this.requiresAttention,
    this.attentionReason,
    this.attentionTimestamp,
    this.archivedAt,
    this.providerUnavailable,
    this.internal,
    this.background,
    this.thinkingOptionId,
    this.effectiveThinkingOptionId,
    this.syncSeq,
  });

  final String id;
  final String provider;
  final String cwd;
  final String? workspaceId;

  /// Wire `string | null` (required, nullable).
  final String? model;
  final String createdAt;
  final String updatedAt;

  /// Wire `string | null` (required, nullable).
  final String? lastUserMessageAt;

  /// Raw wire status string (normally one of [paseoAgentStatuses]).
  final String status;
  final bool isKnownStatus;

  final AgentBackgroundWork? backgroundWork;

  /// Counted background work + awaited agents; absent on older daemons.
  final int? waitingOn;
  final AgentActiveTurn? activeTurn;
  final bool? nextTurnPending;
  final String? currentModeId;
  final List<AgentMode> availableModes;

  /// Only the count is modelled in P1; the permission request objects are
  /// parsed by the permissions feature (P4).
  final int pendingPermissionCount;
  final String? persistenceSessionId;
  final String? usageScopeKey;
  final AgentUsage? lastUsage;
  final List<AgentMetric> sessionMetrics;
  final String? lastError;

  /// Wire `string | null` (required, nullable).
  final String? title;
  final Map<String, String> labels;

  // Attention trio (messages.ts:1094-1096).
  final bool? requiresAttention;
  final String? attentionReason;
  final String? attentionTimestamp;

  /// Non-null means archived (wire `string | null`, optional).
  final String? archivedAt;
  final bool? providerUnavailable;
  final bool? internal;
  final bool? background;
  final String? thinkingOptionId;
  final String? effectiveThinkingOptionId;

  /// Directory-sync sequence of the latest projection carrying this
  /// agent (`syncSeq`, messages.ts:5124). Directory responses stamp it on
  /// the entry wrapper, not the snapshot itself; the api layer folds it
  /// in so [DirectorySync] can apply the stale-page guard. Null outside
  /// directory responses.
  final int? syncSeq;

  bool get isArchived => archivedAt != null;

  factory AgentSnapshot.fromWire(Object? v, {PaseoParseStats? stats}) {
    final m = wireMap(v);
    final status = wireString(m['status']);
    final known = paseoAgentStatuses.contains(status);
    final persistence = wireMapOrNull(m['persistence']);
    return AgentSnapshot(
      id: wireString(m['id']),
      provider: wireString(m['provider']),
      cwd: wireString(m['cwd']),
      workspaceId: wireStringOrNull(m['workspaceId']),
      model: wireStringOrNull(m['model']),
      createdAt: wireString(m['createdAt']),
      updatedAt: wireString(m['updatedAt']),
      lastUserMessageAt: wireStringOrNull(m['lastUserMessageAt']),
      status: status,
      isKnownStatus: known,
      backgroundWork: m['backgroundWork'] == null
          ? null
          : AgentBackgroundWork.fromWire(m['backgroundWork']),
      waitingOn: wireIntOrNull(m['waitingOn']),
      activeTurn: m['activeTurn'] == null
          ? null
          : AgentActiveTurn.fromWire(m['activeTurn']),
      nextTurnPending: wireBoolOrNull(m['nextTurnPending']),
      currentModeId: wireStringOrNull(m['currentModeId']),
      availableModes: wireList(m['availableModes'], AgentMode.fromWire),
      pendingPermissionCount: m['pendingPermissions'] is List
          ? (m['pendingPermissions'] as List).length
          : 0,
      persistenceSessionId: persistence == null
          ? null
          : wireStringOrNull(persistence['sessionId']),
      usageScopeKey: wireStringOrNull(m['usageScopeKey']),
      lastUsage: m['lastUsage'] == null
          ? null
          : AgentUsage.fromWire(m['lastUsage']),
      sessionMetrics: wireList(m['sessionMetrics'], AgentMetric.fromWire),
      lastError: wireStringOrNull(m['lastError']),
      title: wireStringOrNull(m['title']),
      labels: wireStringMap(m['labels']),
      requiresAttention: wireBoolOrNull(m['requiresAttention']),
      attentionReason: _attentionReason(m['attentionReason']),
      attentionTimestamp: wireStringOrNull(m['attentionTimestamp']),
      archivedAt: wireStringOrNull(m['archivedAt']),
      providerUnavailable: wireBoolOrNull(m['providerUnavailable']),
      internal: wireBoolOrNull(m['internal']),
      background: wireBoolOrNull(m['background']),
      thinkingOptionId: wireStringOrNull(m['thinkingOptionId']),
      effectiveThinkingOptionId: wireStringOrNull(
        m['effectiveThinkingOptionId'],
      ),
    );
  }

  static String? _attentionReason(Object? v) {
    final s = wireStringOrNull(v);
    return (s != null && paseoAttentionReasons.contains(s)) ? s : null;
  }
}

// ---------------------------------------------------------------------------
// Directory sync metadata (messages.ts:1562) + pageInfo (messages.ts:5127)
// ---------------------------------------------------------------------------

/// `DirectorySyncMetadataSchema`: `{generation, headSeq, mode, reason?, removals[]}`.
class DirectorySyncMetadata {
  const DirectorySyncMetadata({
    required this.generation,
    required this.headSeq,
    required this.mode,
    this.reason,
    this.removals = const [],
  });

  final String generation;
  final int headSeq;

  /// Wire enum: `snapshot | changes`. Unknown values are kept raw; the
  /// replica treats anything that is not `changes` as a snapshot.
  final String mode;
  final String? reason;
  final List<DirectorySyncRemoval> removals;

  bool get isSnapshot => mode != 'changes';

  /// The request cursor this metadata advances to:
  /// `{generation, afterSeq: headSeq}` (`DirectorySyncRequestSchema`, :1552).
  ({String generation, int afterSeq}) get nextRequestCursor =>
      (generation: generation, afterSeq: headSeq);

  factory DirectorySyncMetadata.fromWire(Object? v) {
    final m = wireMap(v);
    return DirectorySyncMetadata(
      generation: wireString(m['generation']),
      headSeq: wireInt(m['headSeq']),
      mode: wireString(m['mode']),
      reason: wireStringOrNull(m['reason']),
      removals: wireList(m['removals'], DirectorySyncRemoval.fromWire),
    );
  }
}

/// `DirectorySyncRemovalSchema`: `{id, seq}` (messages.ts:1557).
class DirectorySyncRemoval {
  const DirectorySyncRemoval({required this.id, required this.seq});
  final String id;
  final int seq;

  factory DirectorySyncRemoval.fromWire(Object? v) {
    final m = wireMap(v);
    return DirectorySyncRemoval(
      id: wireString(m['id']),
      seq: wireInt(m['seq']),
    );
  }
}

/// `AgentDirectoryPageInfoSchema` (messages.ts:5127).
class DirectoryPageInfo {
  const DirectoryPageInfo({
    this.nextCursor,
    this.prevCursor,
    required this.hasMore,
    this.totalCount,
  });

  final String? nextCursor;
  final String? prevCursor;
  final bool hasMore;
  final int? totalCount;

  factory DirectoryPageInfo.fromWire(Object? v) {
    final m = wireMap(v);
    return DirectoryPageInfo(
      nextCursor: wireStringOrNull(m['nextCursor']),
      prevCursor: wireStringOrNull(m['prevCursor']),
      hasMore: wireBool(m['hasMore']),
      totalCount: wireIntOrNull(m['totalCount']),
    );
  }
}
