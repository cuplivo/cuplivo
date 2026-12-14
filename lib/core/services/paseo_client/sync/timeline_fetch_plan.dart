import '../models/timeline_cursor.dart';

/// Fetch planning for timeline pages (port of
/// `ref/paseo/packages/app/src/timeline/timeline-sync-plan.ts` +
/// `timeline-fetch-policy.ts`).
///
/// * Page limits are projected-item targets: [timelineFetchPageSize] = 40,
///   the cold-open tail soft target. A large run may exceed it (whole turns
///   are never capped).
/// * `wholeTurns` is only sent when the host advertises
///   `features.wholeTurnTimeline`; older hosts get item-based pages that may
///   split turns. Forward catch-up stays incremental, but its reset
///   snapshot honors the same request.
/// * Catch-up is complete only when an `after` page reports
///   `hasNewer == false` (and no error).

/// `TIMELINE_FETCH_PAGE_SIZE` (timeline-fetch-policy.ts).
const int timelineFetchPageSize = 40;

/// One planned `fetch_agent_timeline_request`.
class TimelineFetchPlan {
  const TimelineFetchPlan({
    required this.direction,
    required this.limit,
    required this.projection,
    required this.wholeTurns,
    this.cursor,
    this.mergeWindow = false,
  });

  /// `tail | before | after`.
  final String direction;
  final int limit;

  /// Always `projected` for app timeline loading.
  final String projection;
  final bool wholeTurns;
  final AgentTimelineCursor? cursor;
  final bool mergeWindow;

  factory TimelineFetchPlan.tail({bool wholeTurnsSupported = true}) =>
      TimelineFetchPlan(
        direction: 'tail',
        limit: timelineFetchPageSize,
        projection: 'projected',
        wholeTurns: wholeTurnsSupported,
      );

  factory TimelineFetchPlan.after({
    required AgentTimelineCursor cursor,
    bool wholeTurnsSupported = true,
    int limit = timelineFetchPageSize,
  }) => TimelineFetchPlan(
    direction: 'after',
    limit: limit,
    projection: 'projected',
    wholeTurns: wholeTurnsSupported,
    cursor: cursor,
  );

  factory TimelineFetchPlan.before({
    required AgentTimelineCursor cursor,
    bool wholeTurnsSupported = true,
  }) => TimelineFetchPlan(
    direction: 'before',
    limit: timelineFetchPageSize,
    projection: 'projected',
    wholeTurns: wholeTurnsSupported,
    cursor: cursor,
  );

  /// Prompt-jump window: `before` a cursor past the target, merge window.
  factory TimelineFetchPlan.promptJump({
    required AgentTimelineCursor target,
    bool wholeTurnsSupported = true,
  }) {
    final newerRows = timelineFetchPageSize ~/ 2;
    return TimelineFetchPlan(
      direction: 'before',
      limit: timelineFetchPageSize,
      projection: 'projected',
      wholeTurns: wholeTurnsSupported,
      cursor: AgentTimelineCursor(
        epoch: target.epoch,
        seq: target.seq + newerRows + 1,
      ),
      mergeWindow: true,
    );
  }

  Map<String, Object?> toWire(String agentId, String requestId) => {
    'type': 'fetch_agent_timeline_request',
    'agentId': agentId,
    'requestId': requestId,
    'direction': direction,
    'limit': limit,
    'projection': projection,
    if (wholeTurns) 'wholeTurns': true,
    if (cursor != null) 'cursor': {'epoch': cursor!.epoch, 'seq': cursor!.seq},
    if (mergeWindow) 'mergeWindow': true,
  };
}

/// A catch-up that waited behind another starts after the rows applied
/// meanwhile (a forward page applies row by row; re-asking repeats rows).
TimelineFetchPlan planCatchUpPastApplied(
  TimelineFetchPlan request, {
  required String? appliedEpoch,
  required int appliedEndSeq,
}) {
  if (request.direction != 'after' || request.cursor == null) return request;
  if (appliedEpoch == null || appliedEpoch != request.cursor!.epoch) {
    return request;
  }
  if (appliedEndSeq <= request.cursor!.seq) return request;
  return TimelineFetchPlan.after(
    cursor: AgentTimelineCursor(epoch: appliedEpoch, seq: appliedEndSeq),
    wholeTurnsSupported: request.wholeTurns,
    limit: request.limit,
  );
}

/// `isTimelineCatchUpComplete` (timeline-sync-plan.ts:104): complete iff no
/// error and (not an `after` page or `hasNewer` is false).
bool isTimelineCatchUpComplete({
  required String direction,
  required bool hasNewer,
  required String? error,
}) {
  if (error != null && error.isNotEmpty) return false;
  return direction != 'after' || !hasNewer;
}

/// `isTimelineResumeSnapshotAuthoritative` (:116): a tail snapshot is
/// authoritative immediately; an `after` page only once complete; `before`
/// never.
bool isTimelineResumeSnapshotAuthoritative({
  required String direction,
  required bool hasNewer,
  required String? error,
}) {
  if (error != null && error.isNotEmpty) return false;
  if (direction == 'before') return false;
  return direction == 'tail' || !hasNewer;
}

/// Deterministic catch-up retry schedule (timeline-sync.md §Gap recovery):
/// 1s doubling to a 30s ceiling, reset on success / reconnect / visibility
/// change. Re-publishing the same visibility set is a no-op and never
/// bypasses backoff.
class CatchUpRetryPolicy {
  CatchUpRetryPolicy();

  final Duration initial = const Duration(seconds: 1);
  final Duration ceiling = const Duration(seconds: 30);

  int _failures = 0;
  Set<String>? _lastVisibility;

  /// Delay before the next retry (grows per consecutive failure).
  Duration get nextDelay {
    final factor = 1 << _failures.clamp(0, 5);
    final d = Duration(milliseconds: initial.inMilliseconds * factor);
    return d > ceiling ? ceiling : d;
  }

  void recordFailure() => _failures++;

  void recordSuccess() => _failures = 0;

  /// Visibility change resets the backoff; re-publishing the identical set
  /// does nothing.
  void onVisibilityChanged(Set<String> visibleAgentIds) {
    final last = _lastVisibility;
    if (last != null &&
        last.length == visibleAgentIds.length &&
        last.containsAll(visibleAgentIds)) {
      return;
    }
    _lastVisibility = Set.of(visibleAgentIds);
    _failures = 0;
  }
}
