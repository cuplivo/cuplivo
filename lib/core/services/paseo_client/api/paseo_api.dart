/// Typed API over one [PaseoConnection] (pure Dart).
///
/// The read-only + session subset of plan §4.1's `api/` surface that P1
/// needs end-to-end against a real daemon (plan §11 P1 验收：连接 →
/// `server_info` → 列 agents → 订阅一条 timeline → 断线重连恢复）：
///
/// * [fetchProvidersSnapshot] — provider catalogue readiness probe
///   (`get_providers_snapshot_request`; flat legacy name, dotted rename
///   pending upstream — messages.ts:2185);
/// * [fetchAgents] — directory page (`fetch_agents_request`) folded into
///   a [DirectorySync] replica;
/// * [createAgent] — `agent.create.request` (dotted new name,
///   messages.ts:2140) with the legacy flat fields;
/// * [sendAgentMessage] — `send_agent_message_request` (150 s budget);
/// * [respondToPermission] — `agent_permission_response`;
/// * [fetchTimeline] — one `fetch_agent_timeline_request` page;
/// * [subscribeTimeline] — `agent.timeline.set_subscription.request`
///   with a freshness cursor, returning a [TimelineSubscription] that
///   owns the live `agent_stream` feed into a [TimelineReplica];
/// * [waitForIdle] — poll `fetch_agents` until the agent reports `idle`
///   (the daemon pushes `agent_status` too; polling keeps the helper
///   free of subscription bookkeeping and is what the integration test
///   asserts on).
///
/// Everything else in §4.1's api list (workspaces/git/files/terminals/
/// daemon/schedules/plugins) arrives with the phase that consumes it —
/// no speculative wrappers.
///
/// Error policy: an `error` field in a response payload throws
/// [PaseoApiError]; transport/timeout failures propagate as the
/// correlator's typed errors. RPC names were verified against
/// `ref/paseo/packages/protocol/src/messages.ts` (0.20.3) on 2026-12-11;
/// live-daemon verification is the `integration_test/cupaseo/` suite.
library;

import '../connection/paseo_connection.dart';
import '../models/agent_snapshot.dart';
import '../models/json_wire.dart';
import '../models/timeline_cursor.dart';
import '../models/timeline_item.dart';
import '../rpc/rpc_correlator.dart';
import '../sync/directory_sync.dart';
import '../sync/timeline_fetch_plan.dart';
import '../sync/timeline_replica.dart';

/// A daemon-side failure reported in a response payload's `error` field.
class PaseoApiError implements Exception {
  PaseoApiError(this.message, {this.requestType});
  final String message;
  final String? requestType;
  @override
  String toString() => 'PaseoApiError($requestType): $message';
}

/// One provider row of a providers snapshot
/// (`ProviderSnapshotEntrySchema`, messages.ts:508). Only the fields the
/// readiness probe and P2 UI need are modelled; the rest stays on the wire.
class ProviderSnapshotEntry {
  const ProviderSnapshotEntry({
    required this.provider,
    required this.status,
    this.enabled = true,
    this.error,
    this.label,
    this.modelIds = const [],
    this.modeIds = const [],
  });

  /// Free-form provider id.
  final String provider;

  /// Wire status string (`ProviderStatusSchema`); kept raw.
  final String status;
  final bool enabled;
  final String? error;
  final String? label;
  final List<String> modelIds;
  final List<String> modeIds;

  bool get isReady => status != 'loading';

  factory ProviderSnapshotEntry.fromWire(Object? v) {
    final m = wireMap(v);
    List<String> idsOf(Object? list, String key) {
      if (list is! List) return const [];
      return [
        for (final e in list)
          if (e is Map && e[key] is String) e[key] as String,
      ];
    }

    return ProviderSnapshotEntry(
      provider: wireString(m['provider']),
      status: wireString(m['status']),
      enabled: wireBoolOrNull(m['enabled']) ?? true,
      error: wireStringOrNull(m['error']),
      label: wireStringOrNull(m['label']),
      modelIds: idsOf(m['models'], 'id'),
      modeIds: idsOf(m['modes'], 'id'),
    );
  }
}

/// Result of one `fetch_agents_request` page.
class FetchAgentsPage {
  const FetchAgentsPage({
    required this.entries,
    required this.pageInfo,
    this.sync,
  });

  /// Snapshots with `syncSeq` folded in from their entry wrappers.
  final List<AgentSnapshot> entries;
  final DirectoryPageInfo pageInfo;
  final DirectorySyncMetadata? sync;
}

/// Parameters for [PaseoApi.createAgent]
/// (`AgentCreateRequestSchema`, messages.ts:2136).
class CreateAgentParams {
  const CreateAgentParams({
    required this.provider,
    required this.cwd,
    this.model,
    this.modeId,
    this.title,
    this.initialPrompt,
    this.clientMessageId,
    this.agentId,
    this.labels = const {},
  });

  final String provider;
  final String cwd;
  final String? model;
  final String? modeId;
  final String? title;
  final String? initialPrompt;
  final String? clientMessageId;

  /// Optional client-chosen agent id (uuid on the wire); omit to let the
  /// daemon assign one.
  final String? agentId;
  final Map<String, String> labels;
}

/// A live agent-timeline subscription: [replica] receives authoritative
/// pages via [PaseoApi.fetchTimelineInto] and live rows from the owned
/// subscription feed; [close] releases the server-side subscription.
class TimelineSubscription {
  TimelineSubscription._(this.replica, this._release);

  final TimelineReplica replica;
  final Future<void> Function() _release;
  bool _closed = false;

  bool get isClosed => _closed;

  /// Releases the server-side subscription (idempotent).
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _release();
  }
}

/// Session freshness verdict for one agent
/// (`TimelineFreshnessSchema`: `current | behind`).
enum TimelineFreshness { current, behind }

/// Typed facade over one [PaseoConnection].
class PaseoApi {
  PaseoApi(this.connection);

  final PaseoConnection connection;

  /// `get_providers_snapshot_request` → `get_providers_snapshot_response`.
  Future<List<ProviderSnapshotEntry>> fetchProvidersSnapshot({
    String? cwd,
  }) async {
    final payload = await connection.sendRequest(
      message: <String, dynamic>{
        'type': 'get_providers_snapshot_request',
        if (cwd != null) 'cwd': cwd,
      },
      responseType: 'get_providers_snapshot_response',
    );
    final entries = payload['entries'];
    if (entries is! List) return const [];
    return [for (final e in entries) ProviderSnapshotEntry.fromWire(e)];
  }

  /// Polls the providers snapshot until every requested [providers]
  /// reports ready (`status != loading`), or [timeout] elapses.
  /// ACP/custom providers probe asynchronously (5–15 s); this is the
  /// readiness lap the integration suite stands on. Throws
  /// [TimeoutException] naming the providers still loading.
  Future<List<ProviderSnapshotEntry>> awaitProvidersReady({
    required Set<String> providers,
    Duration timeout = const Duration(seconds: 60),
    Duration pollInterval = const Duration(seconds: 1),
  }) async {
    final deadline = DateTime.now().add(timeout);
    var last = const <ProviderSnapshotEntry>[];
    while (true) {
      last = await fetchProvidersSnapshot();
      final byId = {for (final e in last) e.provider: e};
      final pending = [
        for (final id in providers)
          if (byId[id] == null || !byId[id]!.isReady) id,
      ];
      if (pending.isEmpty) return last;
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutExceptionShim(
          'providers never became ready: $pending (last statuses: '
          '${[for (final id in pending) '$id=${byId[id]?.status}']})',
          timeout,
        );
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  /// One `fetch_agents_request` page. [cursor] is the page cursor
  /// (`pageInfo.nextCursor` of the previous page); [syncCursor] is the
  /// directory-sync cursor (`{generation, afterSeq}`) — omit both for a
  /// cold snapshot.
  Future<FetchAgentsPage> fetchAgents({
    String? cursor,
    ({String generation, int afterSeq})? syncCursor,
    int? pageSize,
  }) async {
    final payload = await connection.sendRequest(
      message: <String, dynamic>{
        'type': 'fetch_agents_request',
        if (syncCursor != null) ...<String, dynamic>{
          'generation': syncCursor.generation,
          'afterSeq': syncCursor.afterSeq,
        },
        if (cursor != null) 'page': <String, dynamic>{'cursor': cursor},
        if (pageSize != null)
          'page': <String, dynamic>{
            if (cursor != null) 'cursor': cursor,
            'limit': pageSize,
          },
      },
      responseType: 'fetch_agents_response',
    );
    final stats = PaseoParseStats();
    final entries = <AgentSnapshot>[];
    final raw = payload['entries'];
    if (raw is List) {
      for (final e in raw) {
        if (e is! Map) continue;
        final map = Map<String, dynamic>.from(e);
        final snapshot = AgentSnapshot.fromWire(map['agent'], stats: stats);
        final seq = wireIntOrNull(map['syncSeq']);
        entries.add(seq == null ? snapshot : snapshot.withSyncSeq(seq));
      }
    }
    return FetchAgentsPage(
      entries: entries,
      pageInfo: DirectoryPageInfo.fromWire(payload['pageInfo']),
      sync: payload['sync'] == null
          ? null
          : DirectorySyncMetadata.fromWire(payload['sync']),
    );
  }

  /// Folds one [fetchAgents] page into [sync] (first page replaces on
  /// snapshot mode; continuation pages upsert). Returns the page.
  Future<FetchAgentsPage> fetchAgentsInto(
    DirectorySync<AgentSnapshot> sync, {
    bool firstPage = true,
    String? cursor,
    int? pageSize,
  }) async {
    final page = await fetchAgents(
      cursor: cursor,
      syncCursor: sync.requestCursor,
      pageSize: pageSize,
    );
    sync.applyPage(
      entries: page.entries,
      sync: page.sync,
      firstPage: firstPage,
    );
    return page;
  }

  /// `agent.create.request` → `agent.create.response`. Throws
  /// [PaseoApiError] when the payload carries an `error`.
  Future<AgentSnapshot> createAgent(CreateAgentParams params) async {
    final payload = await connection.sendRequest(
      message: <String, dynamic>{
        'type': 'agent.create.request',
        'config': <String, dynamic>{
          'provider': params.provider,
          'cwd': params.cwd,
          if (params.model != null) 'model': params.model,
          if (params.modeId != null) 'modeId': params.modeId,
          if (params.title != null) 'title': params.title,
        },
        'labels': params.labels,
        if (params.initialPrompt != null) 'initialPrompt': params.initialPrompt,
        if (params.clientMessageId != null)
          'clientMessageId': params.clientMessageId,
        if (params.agentId != null) 'agentId': params.agentId,
      },
      responseType: 'agent.create.response',
    );
    final error = wireStringOrNull(payload['error']);
    if (error != null && error.isNotEmpty) {
      throw PaseoApiError(error, requestType: 'agent.create.request');
    }
    return AgentSnapshot.fromWire(payload['agent']);
  }

  /// `send_agent_message_request` (150 s budget, [RpcTimeouts]).
  /// Sends one user turn; [messageId] is the client dedupe id.
  Future<({bool accepted, String? error})> sendAgentMessage({
    required String agentId,
    required String text,
    String? messageId,
  }) async {
    final payload = await connection.sendRequest(
      message: <String, dynamic>{
        'type': 'send_agent_message_request',
        'agentId': agentId,
        'text': text,
        if (messageId != null) 'messageId': messageId,
      },
      responseType: 'send_agent_message_response',
      timeout: RpcTimeouts.sendAgentMessage,
    );
    return (
      accepted: wireBool(payload['accepted']),
      error: wireStringOrNull(payload['error']),
    );
  }

  /// Answers a pending permission (`permission_requested` push).
  /// Fire-and-forget session message — the daemon pushes
  /// `agent_permission_resolved` back.
  void respondToPermission({
    required String agentId,
    required String permissionRequestId,
    required bool allow,
    String? message,
  }) {
    connection.sendSessionMessage(<String, dynamic>{
      'type': 'agent_permission_response',
      'agentId': agentId,
      'requestId': permissionRequestId,
      'response': allow
          ? <String, dynamic>{'behavior': 'allow'}
          : <String, dynamic>{
              'behavior': 'deny',
              if (message != null) 'message': message,
            },
    });
  }

  /// One `fetch_agent_timeline_request` page, applied into [replica].
  /// Returns the parsed page (the replica reports its own outcome via
  /// `applyPage`'s return inside).
  Future<FetchTimelinePage> fetchTimelineInto(
    TimelineReplica replica,
    TimelineFetchPlan plan, {
    required String agentId,
  }) async {
    final payload = await connection.sendRequest(
      message: plan.toWire(agentId, ''),
      responseType: 'fetch_agent_timeline_response',
    );
    final page = FetchTimelinePage.fromWire(<String, dynamic>{
      ...payload,
      'direction': plan.direction,
    }, PaseoParseStats());
    replica.applyPage(page);
    return page;
  }

  /// Subscribes to one agent's timeline (`set_subscription` with a
  /// freshness cursor) and returns a [TimelineSubscription] whose
  /// [TimelineSubscription.replica] is fed by live `agent_stream`
  /// timeline events until closed.
  ///
  /// [cursor] seeds the freshness check: `current` means the daemon has
  /// the agent loaded at that cursor; `behind` means the caller should
  /// [fetchTimelineInto] a catch-up page (the replica reconciles live
  /// rows against authoritative pages either way).
  Future<({TimelineSubscription subscription, TimelineFreshness freshness})>
  subscribeTimeline({
    required String agentId,
    AgentTimelineCursor? cursor,
  }) async {
    final replica = TimelineReplica();
    final payload = await connection.sendRequest(
      message: <String, dynamic>{
        'type': 'agent.timeline.set_subscription.request',
        'agentIds': <String>[agentId],
        if (cursor != null)
          'cursors': <String, dynamic>{
            agentId: <String, dynamic>{
              'epoch': cursor.epoch,
              'seq': cursor.seq,
            },
          },
      },
      responseType: 'agent.timeline.set_subscription.response',
    );
    final subscriptionId = wireStringOrNull(payload['subscriptionId']);

    final timelines = payload['timelines'];
    var freshness = TimelineFreshness.behind;
    if (timelines is Map) {
      final verdict = timelines[agentId];
      if (verdict == 'current') freshness = TimelineFreshness.current;
    }

    // Live feed: the owned-subscription router delivers session pushes
    // through onPushMessage; timeline rows arrive as agent_stream
    // timeline events carrying seq/epoch. Non-timeline events (status,
    // permission, attention) belong to higher layers (P4) and are
    // ignored here.
    late final TimelineSubscription subscription;
    subscription = TimelineSubscription._(replica, () async {
      final id = subscriptionId;
      if (id != null && id.isNotEmpty) {
        await connection.release(id);
      }
    });
    _liveFeedDisposers.add((
      agentId: agentId,
      subscription: subscription,
      handler: (message) => _applyLiveStreamMessage(replica, agentId, message),
    ));
    return (subscription: subscription, freshness: freshness);
  }

  final List<
    ({
      String agentId,
      TimelineSubscription subscription,
      bool Function(Map<String, dynamic> message) handler,
    })
  >
  _liveFeedDisposers = [];

  /// Routes one push message to every live timeline feed. Called by the
  /// caller's `onPushMessage` wiring: `PaseoConnection(onPushMessage:
  /// api.handlePushMessage)`.
  bool handlePushMessage(Map<String, dynamic> message) {
    var handled = false;
    for (final feed in List.of(_liveFeedDisposers)) {
      if (feed.subscription.isClosed) {
        _liveFeedDisposers.remove(feed);
        continue;
      }
      if (feed.handler(message)) handled = true;
    }
    return handled;
  }

  bool _applyLiveStreamMessage(
    TimelineReplica replica,
    String agentId,
    Map<String, dynamic> message,
  ) {
    if (message['type'] != 'agent_stream') return false;
    final payload = message['payload'];
    if (payload is! Map) return false;
    final map = Map<String, dynamic>.from(payload);
    if (map['agentId'] != agentId) return false;
    final event = map['event'];
    if (event is! Map) return false;
    final eventMap = Map<String, dynamic>.from(event);
    if (eventMap['type'] != 'timeline') return false;
    final item = eventMap['item'];
    if (item is! Map) return false;
    final stats = PaseoParseStats();
    final entry = TimelineEntry.fromWire(<String, dynamic>{
      'provider': eventMap['provider'] ?? '',
      'item': item,
      'timestamp': map['timestamp'] ?? '',
      'seqStart': map['seq'] ?? 0,
      'seqEnd': map['seq'] ?? 0,
    }, stats);
    replica.offerLiveRow(entry, rowEpoch: wireStringOrNull(map['epoch']));
    return true;
  }

  /// Polls `fetch_agents` until [agentId] reports `idle` (or [timeout]
  /// elapses). The daemon also pushes `agent_status`; polling keeps this
  /// helper free of subscription bookkeeping.
  Future<AgentSnapshot> waitForIdle({
    required String agentId,
    Duration timeout = const Duration(seconds: 60),
    Duration pollInterval = const Duration(milliseconds: 500),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final page = await fetchAgents();
      AgentSnapshot? found;
      for (final e in page.entries) {
        if (e.id == agentId) found = e;
      }
      if (found != null && found.status == 'idle') return found;
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutExceptionShim(
          'agent $agentId never became idle '
          '(last status: ${found?.status ?? 'not listed'})',
          timeout,
        );
      }
      await Future<void>.delayed(pollInterval);
    }
  }
}

/// [AgentSnapshot] with the directory `syncSeq` folded in.
extension AgentSnapshotSyncSeq on AgentSnapshot {
  AgentSnapshot withSyncSeq(int seq) => AgentSnapshot(
    id: id,
    provider: provider,
    cwd: cwd,
    workspaceId: workspaceId,
    model: model,
    createdAt: createdAt,
    updatedAt: updatedAt,
    lastUserMessageAt: lastUserMessageAt,
    status: status,
    isKnownStatus: isKnownStatus,
    backgroundWork: backgroundWork,
    waitingOn: waitingOn,
    activeTurn: activeTurn,
    nextTurnPending: nextTurnPending,
    currentModeId: currentModeId,
    availableModes: availableModes,
    pendingPermissionCount: pendingPermissionCount,
    persistenceSessionId: persistenceSessionId,
    usageScopeKey: usageScopeKey,
    lastUsage: lastUsage,
    sessionMetrics: sessionMetrics,
    lastError: lastError,
    title: title,
    labels: labels,
    requiresAttention: requiresAttention,
    attentionReason: attentionReason,
    attentionTimestamp: attentionTimestamp,
    archivedAt: archivedAt,
    providerUnavailable: providerUnavailable,
    internal: internal,
    background: background,
    thinkingOptionId: thinkingOptionId,
    effectiveThinkingOptionId: effectiveThinkingOptionId,
    syncSeq: seq,
  );
}

/// Local timeout error carrying a message (avoids importing dart:async's
/// `TimeoutException` clash with the correlator's own in rpc_errors).
class TimeoutExceptionShim implements Exception {
  TimeoutExceptionShim(this.message, this.timeout);
  final String message;
  final Duration timeout;
  @override
  String toString() => 'TimeoutException: $message (after $timeout)';
}
