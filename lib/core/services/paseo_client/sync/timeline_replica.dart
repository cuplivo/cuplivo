import '../models/timeline_cursor.dart';
import '../models/timeline_item.dart';
import 'timeline_fetch_plan.dart';

/// Pure-Dart replica of one agent's timeline (timeline-sync.md semantics).
///
/// The replica holds canonical rows in source-seq order plus a set of
/// "pending live" rows (positioned live head + unechoed local submissions)
/// that have not been reconciled by an authoritative page yet. All methods
/// are synchronous and allocation-light; the caller (P2 connection layer)
/// owns fetching and decides *when* to call.
///
/// Coverage model:
/// * [endCursor] = head coverage: every source seq <= endCursor.seq in
///   [epoch] is considered applied (rows + retired ranges + retirement
///   positions). Forward gaps are detected against it.
/// * [startCursor] = oldest retained seq; `before` pages must be adjacent
///   to it to be accepted.
/// * A page with `reset=true`, a different epoch, or a true gap atomically
///   replaces the canonical range with the page's tail — never two
///   discontiguous canonical ranges.
class TimelineReplica {
  TimelineReplica();

  /// Current epoch identity; null before any page/live row establishes one.
  String? epoch;

  /// Highest source seq covered by canonical + retired ranges.
  int endSeq = 0;

  /// Oldest retained source seq (0 when history is empty/unknown).
  int startSeq = 0;

  bool hasOlderOnDaemon = false;
  bool hasNewerPending = false;

  /// Unsettled turn hold (see timeline-sync.md "Resume behavior"): set while
  /// a catch-up is owed during an open turn; cleared when the chat becomes
  /// current or a catch-up fails. Disconnect does not clear it.
  bool unsettledTurn = false;

  /// Epoch the unsettled turn belongs to (recorded with the replica cache).
  String? unsettledEpoch;

  final List<TimelineEntry> _rows = [];

  /// Live-head rows awaiting reconciliation: positioned by seq, kept apart
  /// from canonical rows until a page covers/overlaps them.
  final List<TimelineEntry> _liveHead = [];

  /// Unechoed local submissions (user_message rows with a clientMessageId
  /// and no timeline position). They cross continuity replacements but not
  /// epoch changes (acknowledged ones dropped; unacknowledged kept).
  ///
  /// Keys are clientMessageIds (or a synthetic key for rows without one).
  final Map<String, TimelineEntry> _localSubmissions = {};

  List<TimelineEntry> get rows => List.unmodifiable(_rows);
  List<TimelineEntry> get liveHead => List.unmodifiable(_liveHead);
  Map<String, TimelineEntry> get localSubmissions =>
      Map.unmodifiable(_localSubmissions);

  AgentTimelineCursor? get endCursor =>
      epoch == null ? null : AgentTimelineCursor(epoch: epoch!, seq: endSeq);

  AgentTimelineCursor? get startCursor =>
      epoch == null ? null : AgentTimelineCursor(epoch: epoch!, seq: startSeq);

  bool get isEmpty => _rows.isEmpty && _liveHead.isEmpty;
  int get length => _rows.length;

  // -------------------------------------------------------------------------
  // Cold open / resume planning (pure helpers live in timeline_fetch_plan)
  // -------------------------------------------------------------------------

  /// The forward fetch to issue next, or null when current.
  /// After direction only; tail is used when there is no cursor at all.
  TimelineFetchPlan? nextAfterPlan({bool wholeTurnsSupported = true}) {
    final ep = epoch;
    if (ep == null) {
      return TimelineFetchPlan.tail(wholeTurnsSupported: wholeTurnsSupported);
    }
    return TimelineFetchPlan.after(
      cursor: AgentTimelineCursor(epoch: ep, seq: endSeq),
      wholeTurnsSupported: wholeTurnsSupported,
    );
  }

  /// `before` plan anchored at the retained start (null when history start
  /// is unknown or the daemon already reported no older rows).
  TimelineFetchPlan? nextBeforePlan({bool wholeTurnsSupported = true}) {
    final ep = epoch;
    if (ep == null || !hasOlderOnDaemon) return null;
    return TimelineFetchPlan.before(
      cursor: AgentTimelineCursor(epoch: ep, seq: startSeq),
      wholeTurnsSupported: wholeTurnsSupported,
    );
  }

  // -------------------------------------------------------------------------
  // Page application
  // -------------------------------------------------------------------------

  /// Applies a fetched page. Returns an outcome describing what happened.
  TimelineApplyOutcome applyPage(FetchTimelinePage page) {
    if (page.error != null && page.error!.isNotEmpty) {
      return const TimelineApplyOutcome(kind: TimelineApplyKind.failed);
    }
    final direction = page.direction;

    // Retirements first, always, when the page carries them (only for pages
    // in the current epoch; a reset page's retirements describe its own
    // span and are applied against the fresh range below).
    if (!page.reset && epoch != null && page.epoch == epoch) {
      for (final r in page.retirements) {
        _applyRetirement(r);
      }
    }

    if (page.reset || epoch == null || page.epoch != epoch) {
      return _applyReset(page);
    }

    switch (direction) {
      case 'before':
        return _applyBefore(page);
      case 'after':
      case 'tail':
        return _applyForward(page);
      default:
        return const TimelineApplyOutcome(kind: TimelineApplyKind.ignored);
    }
  }

  // --- reset: atomic replacement -------------------------------------------

  TimelineApplyOutcome _applyReset(FetchTimelinePage page) {
    final previousEpoch = epoch;
    final epochChanged = previousEpoch != null && page.epoch != previousEpoch;

    // Retirements inside the reset span apply to the incoming rows.
    final incoming = <TimelineEntry>[];
    for (final e in page.entries) {
      if (_isRetiredBy(e, page.retirements)) continue;
      incoming.add(e);
    }

    // Reconcile positioned live rows beyond the page coverage.
    final pageEnd = page.endCursor?.seq ?? page.window.maxSeq;
    final keptLive = <TimelineEntry>[];
    for (final live in _liveHead) {
      if (live.maxSourceSeq > pageEnd &&
          !_isRetiredBy(live, page.retirements)) {
        keptLive.add(live);
      }
    }

    _rows
      ..clear()
      ..addAll(incoming);
    _liveHead
      ..clear()
      ..addAll(keptLive);

    epoch = page.epoch;
    endSeq = pageEnd;
    startSeq = page.startCursor?.seq ?? page.window.minSeq;
    hasOlderOnDaemon = page.hasOlder;
    hasNewerPending = page.hasNewer;

    if (epochChanged) {
      // Acknowledged local rows are dropped; unacknowledged submissions
      // survive the destructive boundary (timeline-sync.md §canonical
      // replacement). In this pure replica every local submission is by
      // definition unechoed, so all survive.
    }
    return TimelineApplyOutcome(
      kind: epochChanged
          ? TimelineApplyKind.replacedEpoch
          : TimelineApplyKind.installedTail,
      appliedCount: incoming.length,
    );
  }

  // --- forward: tail / after -----------------------------------------------

  TimelineApplyOutcome _applyForward(FetchTimelinePage page) {
    // Exact display no-op: same epoch (checked by caller) and window.maxSeq
    // == local end. Only sync bookkeeping advances; the row list identity
    // is preserved so an upward-scrolled viewport is not disturbed.
    if (page.window.maxSeq == endSeq && page.window.minSeq <= endSeq) {
      hasNewerPending = page.hasNewer;
      hasOlderOnDaemon = page.hasOlder;
      return const TimelineApplyOutcome(kind: TimelineApplyKind.exactNoOp);
    }

    final windowMin = page.window.minSeq;
    final overlapsOrAdjacent = windowMin <= endSeq + 1;

    if (!overlapsOrAdjacent || page.gap) {
      // True middle gap: atomic replacement with the latest tail.
      return _applyReset(page);
    }

    // Overlap/adjacent: apply only entries newer than the local cursor.
    // An entry is covered when its max source seq <= endSeq; partially
    // covered merged projections (sourceSeqRanges straddling endSeq)
    // replace the covered overlap: drop local rows whose seqs fall inside
    // the incoming ranges, then insert the incoming entry.
    var applied = 0;
    for (final e in page.entries) {
      final entryEnd = e.maxSourceSeq;
      if (entryEnd <= endSeq) continue; // already covered: not replayed
      _dropOverlapping(e);
      _insertSorted(e);
      if (entryEnd > endSeq) endSeq = entryEnd;
      applied++;
    }
    // The page window may advance coverage past the last entry (retired
    // ranges / collapse-only spans).
    if (page.endCursor != null && page.endCursor!.seq > endSeq) {
      endSeq = page.endCursor!.seq;
    }
    hasNewerPending = page.hasNewer;
    hasOlderOnDaemon = page.hasOlder;
    // Reconcile live head rows now covered by the canonical range.
    _liveHead.removeWhere((l) => l.maxSourceSeq <= endSeq);
    return TimelineApplyOutcome(
      kind: TimelineApplyKind.forwardApplied,
      appliedCount: applied,
    );
  }

  // --- before: adjacent older page ------------------------------------------

  TimelineApplyOutcome _applyBefore(FetchTimelinePage page) {
    final pageEnd = page.endCursor?.seq ?? page.window.maxSeq;
    // Accepted only when adjacent to the current history start: the page
    // must reach the retained start (pageEnd == startSeq, adjacent overlap)
    // or end exactly one seq before it (pageEnd == startSeq - 1) while
    // still beginning below the start. Anything else — a page ending far
    // below the start (requested from a pre-replacement range) or starting
    // at/after it without reaching it — is stale and discarded untouched.
    final adjacent =
        (pageEnd == startSeq || pageEnd == startSeq - 1) &&
        page.window.minSeq < startSeq;
    if (!adjacent) {
      return const TimelineApplyOutcome(kind: TimelineApplyKind.staleDiscarded);
    }
    var applied = 0;
    for (final e in page.entries) {
      if (e.maxSourceSeq >= startSeq &&
          _rows.any((r) => r.seqStart == e.seqStart)) {
        continue;
      }
      if (_isRetiredBy(e, page.retirements)) continue;
      _insertSorted(e);
      applied++;
    }
    if (page.startCursor != null && page.startCursor!.seq < startSeq) {
      startSeq = page.startCursor!.seq;
    } else if (page.window.minSeq < startSeq) {
      startSeq = page.window.minSeq;
    }
    hasOlderOnDaemon = page.hasOlder;
    return TimelineApplyOutcome(
      kind: TimelineApplyKind.beforeApplied,
      appliedCount: applied,
    );
  }

  // -------------------------------------------------------------------------
  // Live rows
  // -------------------------------------------------------------------------

  /// Offers a live-stream row to the replica.
  ///
  /// * Same epoch, contiguous (seqStart == endSeq+1 or overlapping): applied.
  /// * Empty replica: only the epoch's first row (seq 1) starts coverage;
  ///   a later first row means earlier rows were missed while offline —
  ///   dropped, caller recovers with `after seq 0`.
  /// * Epoch mismatch or a seq gap: NOT applied and NOT dropped silently —
  ///   the caller must run gap recovery (`after` its own cursor; the daemon
  ///   answers a stale epoch with a reset tail).
  LiveRowVerdict offerLiveRow(TimelineEntry row, {String? rowEpoch}) {
    final rowEp = rowEpoch ?? epoch;
    if (epoch == null) {
      if (rowEp == null) {
        return const LiveRowVerdictBuffer();
      }
      if (row.seqStart == 1 || row.maxSourceSeq == 1) {
        epoch = rowEp;
        startSeq = row.seqStart;
        _insertSorted(row);
        endSeq = row.maxSourceSeq;
        return const LiveRowVerdictApplied();
      }
      // Missed the head of the epoch: drop and recover from seq 0.
      epoch = rowEp;
      return const LiveRowVerdictNeedsRecovery();
    }
    if (rowEp != epoch) {
      // Unseen rewind/replacement: gap semantics, never a silent drop.
      return const LiveRowVerdictNeedsRecovery();
    }
    if (row.maxSourceSeq <= endSeq) {
      return const LiveRowVerdictDuplicate();
    }
    final contiguous = row.seqStart <= endSeq + 1;
    if (!contiguous) {
      _liveHead.add(row);
      return const LiveRowVerdictBufferedGap();
    }
    _dropOverlapping(row);
    _insertSorted(row);
    if (row.maxSourceSeq > endSeq) endSeq = row.maxSourceSeq;
    return const LiveRowVerdictApplied();
  }

  // -------------------------------------------------------------------------
  // Rewind / replacement invalidation
  // -------------------------------------------------------------------------

  /// Applies a live `agent.timeline.rewind` event
  /// `{epoch, seq, retireFromSeq}`. Rows in `[retireFromSeq, seq)` leave the
  /// view but stay in the same epoch; coverage advances through the range
  /// and the retirement's own seq.
  void applyRewind({
    required String evtEpoch,
    required int seq,
    required int retireFromSeq,
  }) {
    if (epoch != null && evtEpoch != epoch) return; // stale epoch: ignore
    epoch ??= evtEpoch;
    _rows.removeWhere((r) => _anchoredInRange(r, retireFromSeq, seq));
    _liveHead.removeWhere((r) => _anchoredInRange(r, retireFromSeq, seq));
    if (seq > endSeq) endSeq = seq;
  }

  /// Marks that an `agent.timeline.replacement` invalidation arrived: the
  /// next page is a reset tail. Returns the tail fetch plan (whole-turns
  /// per host support).
  TimelineFetchPlan replacementRefetchPlan({bool wholeTurnsSupported = true}) {
    return TimelineFetchPlan.tail(wholeTurnsSupported: wholeTurnsSupported);
  }

  // -------------------------------------------------------------------------
  // Local submissions
  // -------------------------------------------------------------------------

  /// Registers an unechoed local submission (composer send). Keyed by
  /// clientMessageId when present, else a synthetic key.
  void registerLocalSubmission(TimelineEntry row, {String? clientMessageId}) {
    final item = row.item;
    final key =
        clientMessageId ??
        (item is UserMessageItem ? item.clientMessageId : null) ??
        'local-${row.seqStart}-${row.timestamp}';
    _localSubmissions[key] = row;
  }

  /// Removes a local submission once its canonical row arrives.
  void acknowledgeLocalSubmission(String clientMessageId) {
    _localSubmissions.remove(clientMessageId);
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  bool _anchoredInRange(TimelineEntry e, int from, int toExclusive) =>
      e.seqStart >= from && e.seqStart < toExclusive;

  bool _isRetiredBy(TimelineEntry e, List<TimelineRetirement> retirements) {
    for (final r in retirements) {
      if (_anchoredInRange(e, r.retireFromSeq, r.seq)) return true;
    }
    return false;
  }

  void _applyRetirement(TimelineRetirement r) {
    _rows.removeWhere((e) => _anchoredInRange(e, r.retireFromSeq, r.seq));
    _liveHead.removeWhere((e) => _anchoredInRange(e, r.retireFromSeq, r.seq));
    // Retired ranges and the retirement's own seq count as covered.
    if (r.seq > endSeq) endSeq = r.seq;
  }

  void _dropOverlapping(TimelineEntry incoming) {
    final ranges = incoming.sourceSeqRanges;
    bool overlaps(TimelineEntry e) {
      if (ranges.isNotEmpty) {
        for (final r in ranges) {
          if (e.seqStart <= r.endSeq && e.maxSourceSeq >= r.startSeq) {
            return true;
          }
        }
        return false;
      }
      return e.seqStart <= incoming.seqEnd &&
          e.maxSourceSeq >= incoming.seqStart;
    }

    _rows.removeWhere(overlaps);
  }

  void _insertSorted(TimelineEntry e) {
    var lo = 0;
    var hi = _rows.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_rows[mid].seqStart < e.seqStart) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    _rows.insert(lo, e);
  }

  /// Rows in display order: canonical rows, then live-head rows beyond
  /// coverage, then unechoed local submissions (appended after canonical
  /// rows; never ordered by cross-machine timestamps).
  List<TimelineEntry> get displayRows {
    final out = <TimelineEntry>[..._rows];
    for (final l in _liveHead) {
      if (!out.any((r) => identical(r, l))) out.add(l);
    }
    out.addAll(_localSubmissions.values);
    return out;
  }
}

/// What [TimelineReplica.applyPage] did.
enum TimelineApplyKind {
  installedTail,
  replacedEpoch,
  forwardApplied,
  beforeApplied,
  exactNoOp,
  staleDiscarded,
  failed,
  ignored,
}

class TimelineApplyOutcome {
  const TimelineApplyOutcome({required this.kind, this.appliedCount = 0});
  final TimelineApplyKind kind;
  final int appliedCount;
}

sealed class LiveRowVerdict {
  const LiveRowVerdict();
}

class LiveRowVerdictApplied extends LiveRowVerdict {
  const LiveRowVerdictApplied();
}

class LiveRowVerdictDuplicate extends LiveRowVerdict {
  const LiveRowVerdictDuplicate();
}

class LiveRowVerdictBufferedGap extends LiveRowVerdict {
  const LiveRowVerdictBufferedGap();
}

class LiveRowVerdictNeedsRecovery extends LiveRowVerdict {
  const LiveRowVerdictNeedsRecovery();
}

class LiveRowVerdictBuffer extends LiveRowVerdict {
  const LiveRowVerdictBuffer();
}
