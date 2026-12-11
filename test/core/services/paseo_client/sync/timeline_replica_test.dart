import 'package:Cuplivo/core/services/paseo_client/models/timeline_cursor.dart';
import 'package:Cuplivo/core/services/paseo_client/models/timeline_item.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/timeline_fetch_plan.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/timeline_replica.dart';
import 'package:flutter_test/flutter_test.dart';

TimelineEntry entry(
  int start,
  int end, {
  String kind = 'assistant_message',
  List<TimelineSeqRange> ranges = const [],
  List<String> collapsed = const [],
}) {
  final stats = PaseoParseStats();
  final item = AgentTimelineItem.fromWire(
    kind == 'user_message'
        ? {'type': kind, 'text': 'u$start', 'clientMessageId': 'c$start'}
        : kind == 'tool_call'
        ? {
            'type': kind,
            'callId': 'call$start',
            'name': 'Bash',
            'status': 'completed',
            'error': null,
            'detail': {'type': 'shell', 'command': 'ls'},
          }
        : {'type': kind, 'text': 't$start'},
    stats,
  );
  return TimelineEntry(
    provider: 'claude',
    item: item,
    timestamp: '2026-01-01T00:00:00Z',
    seqStart: start,
    seqEnd: end,
    sourceSeqRanges: ranges,
    collapsed: collapsed,
  );
}

FetchTimelinePage page({
  String direction = 'tail',
  bool reset = false,
  String epoch = 'e1',
  int minSeq = 1,
  int maxSeq = 0,
  int nextSeq = 0,
  bool hasOlder = false,
  bool hasNewer = false,
  bool gap = false,
  List<TimelineEntry> entries = const [],
  List<TimelineRetirement> retirements = const [],
  String? error,
}) {
  final lastEnd = entries.isEmpty ? maxSeq : entries.last.maxSourceSeq;
  return FetchTimelinePage(
    direction: direction,
    epoch: epoch,
    reset: reset,
    gap: gap,
    window: TimelineWindow(minSeq: minSeq, maxSeq: maxSeq, nextSeq: nextSeq),
    startCursor: AgentTimelineCursor(epoch: epoch, seq: minSeq),
    endCursor: AgentTimelineCursor(epoch: epoch, seq: lastEnd),
    hasOlder: hasOlder,
    hasNewer: hasNewer,
    entries: entries,
    retirements: retirements,
    error: error,
  );
}

void main() {
  group('cold open: tail installs', () {
    test('tail page installs rows, epoch, cursors; hasOlder retained', () {
      final r = TimelineReplica();
      final out = r.applyPage(
        page(
          hasOlder: true,
          entries: [
            entry(1, 1, kind: 'user_message'),
            entry(2, 2),
          ],
        ),
      );
      expect(out.kind, TimelineApplyKind.installedTail);
      expect(r.length, 2);
      expect(r.endSeq, 2);
      expect(r.startSeq, 1);
      expect(r.hasOlderOnDaemon, isTrue);
      expect(r.endCursor, const AgentTimelineCursor(epoch: 'e1', seq: 2));
    });

    test('tail plan: 40 projected items, wholeTurns only when supported', () {
      final supported = TimelineFetchPlan.tail();
      expect(supported.limit, timelineFetchPageSize);
      expect(supported.wholeTurns, isTrue);
      final legacy = TimelineFetchPlan.tail(wholeTurnsSupported: false);
      expect(legacy.wholeTurns, isFalse);
      expect(legacy.toWire('a', 'r').containsKey('wholeTurns'), isFalse);
    });
  });

  group('forward after: overlap, exact no-op, gap chase', () {
    test('overlapping page applies only rows newer than cursor', () {
      final r = TimelineReplica();
      r.applyPage(
        page(
          entries: [
            entry(1, 1, kind: 'user_message'),
            entry(2, 2),
          ],
        ),
      );
      final out = r.applyPage(
        page(
          direction: 'after',
          minSeq: 2,
          maxSeq: 3,
          entries: [entry(2, 2), entry(3, 3)],
        ),
      );
      expect(out.kind, TimelineApplyKind.forwardApplied);
      expect(out.appliedCount, 1);
      expect(r.length, 3);
      expect(r.endSeq, 3);
    });

    test('same epoch + same maxSeq is an exact display no-op', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1), entry(2, 2)]));
      final before = r.rows;
      final out = r.applyPage(
        page(
          direction: 'after',
          minSeq: 1,
          maxSeq: 2,
          entries: [entry(1, 1), entry(2, 2)],
        ),
      );
      expect(out.kind, TimelineApplyKind.exactNoOp);
      // Row list content unchanged (no replay, no replacement).
      expect(r.rows.map((e) => e.seqStart), before.map((e) => e.seqStart));
    });

    test('hasNewer chase: complete only when hasNewer false', () {
      expect(
        isTimelineCatchUpComplete(
          direction: 'after',
          hasNewer: true,
          error: null,
        ),
        isFalse,
      );
      expect(
        isTimelineCatchUpComplete(
          direction: 'after',
          hasNewer: false,
          error: null,
        ),
        isTrue,
      );
      expect(
        isTimelineCatchUpComplete(
          direction: 'after',
          hasNewer: false,
          error: 'x',
        ),
        isFalse,
      );
      expect(
        isTimelineCatchUpComplete(
          direction: 'tail',
          hasNewer: true,
          error: null,
        ),
        isTrue,
      );
    });

    test('true middle gap atomically replaces with latest tail', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1), entry(2, 2)]));
      final out = r.applyPage(
        page(
          direction: 'after',
          reset: false,
          minSeq: 10,
          maxSeq: 11,
          entries: [entry(10, 10), entry(11, 11)],
        ),
      );
      expect(out.kind, TimelineApplyKind.installedTail);
      expect(r.rows.map((e) => e.seqStart), [10, 11]);
      expect(r.endSeq, 11);
    });
  });

  group('epoch change / reset', () {
    test('epoch change replaces history atomically', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1), entry(2, 2)]));
      final out = r.applyPage(
        page(
          epoch: 'e2',
          entries: [entry(1, 1, kind: 'user_message')],
        ),
      );
      expect(out.kind, TimelineApplyKind.replacedEpoch);
      expect(r.epoch, 'e2');
      expect(r.length, 1);
    });

    test('reset keeps positioned live rows beyond page coverage', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1)]));
      // Buffer a live row beyond coverage via offerLiveRow gap path:
      // install e1 coverage then offer a far-future row.
      r.offerLiveRow(entry(50, 50));
      expect(r.liveHead.length, 1);
      r.applyPage(page(reset: true, entries: [entry(1, 1), entry(2, 2)]));
      // The live row at 50 is beyond the page end (2) and survives in head.
      expect(r.liveHead.single.seqStart, 50);
      expect(r.displayRows.map((e) => e.seqStart), contains(50));
    });

    test('page error leaves replica untouched', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1)]));
      final out = r.applyPage(page(error: 'boom', entries: [entry(2, 2)]));
      expect(out.kind, TimelineApplyKind.failed);
      expect(r.length, 1);
    });
  });

  group('before pages: adjacency required', () {
    test('adjacent before page prepends older rows', () {
      final r = TimelineReplica();
      r.applyPage(
        page(minSeq: 5, entries: [entry(5, 5), entry(6, 6)], hasOlder: true),
      );
      final out = r.applyPage(
        page(
          direction: 'before',
          minSeq: 3,
          entries: [entry(3, 3), entry(4, 4)],
        ),
      );
      expect(out.kind, TimelineApplyKind.beforeApplied);
      expect(r.rows.map((e) => e.seqStart), [3, 4, 5, 6]);
      expect(r.startSeq, 3);
    });

    test('non-adjacent (stale pre-replacement) before page discarded', () {
      final r = TimelineReplica();
      // Retained history starts at seq 5 (a tail installed after a reset).
      r.applyPage(page(minSeq: 5, entries: [entry(5, 5), entry(6, 6)]));
      // A before page ending at seq 2 leaves a gap (3..4) before the
      // retained start: it was requested from a pre-replacement range and
      // must be discarded without touching the replica.
      final out = r.applyPage(
        page(
          direction: 'before',
          minSeq: 1,
          entries: [entry(1, 1), entry(2, 2)],
        ),
      );
      expect(out.kind, TimelineApplyKind.staleDiscarded);
      expect(r.rows.map((e) => e.seqStart), [5, 6]);
      expect(r.startSeq, 5);
    });
  });

  group('live rows', () {
    test('empty replica: first row seq 1 starts coverage', () {
      final r = TimelineReplica();
      final v = r.offerLiveRow(
        entry(1, 1, kind: 'user_message'),
        rowEpoch: 'e1',
      );
      expect(v, isA<LiveRowVerdictApplied>());
      expect(r.endSeq, 1);
    });

    test('empty replica: later first row is dropped + recovery (seq 0)', () {
      final r = TimelineReplica();
      final v = r.offerLiveRow(entry(7, 7), rowEpoch: 'e1');
      expect(v, isA<LiveRowVerdictNeedsRecovery>());
      expect(r.length, 0);
    });

    test('epoch mismatch is gap semantics, never a silent drop', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1)]));
      final v = r.offerLiveRow(entry(2, 2), rowEpoch: 'e-other');
      expect(v, isA<LiveRowVerdictNeedsRecovery>());
      expect(r.length, 1); // untouched, not overwritten by the foreign row
    });

    test('duplicate live row is a no-op verdict', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1), entry(2, 2)]));
      final v = r.offerLiveRow(entry(2, 2));
      expect(v, isA<LiveRowVerdictDuplicate>());
      expect(r.length, 2);
    });

    test('seq gap buffers into live head', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1)]));
      final v = r.offerLiveRow(entry(5, 5));
      expect(v, isA<LiveRowVerdictBufferedGap>());
      expect(r.liveHead.single.seqStart, 5);
    });
  });

  group('rewind retirements', () {
    test('applyRewind drops [retireFromSeq, seq) and advances coverage', () {
      final r = TimelineReplica();
      r.applyPage(
        page(entries: [entry(1, 1), entry(2, 2), entry(3, 3), entry(4, 4)]),
      );
      r.applyRewind(evtEpoch: 'e1', seq: 4, retireFromSeq: 2);
      expect(r.rows.map((e) => e.seqStart), [1, 4]);
      expect(r.endSeq, 4);
    });

    test('page retirements apply before entries', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1), entry(2, 2), entry(3, 3)]));
      final out = r.applyPage(
        page(
          direction: 'after',
          minSeq: 3,
          maxSeq: 5,
          retirements: [const TimelineRetirement(seq: 4, retireFromSeq: 2)],
          entries: [entry(5, 5)],
        ),
      );
      expect(out.kind, TimelineApplyKind.forwardApplied);
      // Rows 2..3 retired; row 5 appended.
      expect(r.rows.map((e) => e.seqStart), [1, 5]);
      expect(r.endSeq, 5);
    });

    test('rewind in a foreign epoch is ignored', () {
      final r = TimelineReplica();
      r.applyPage(page(entries: [entry(1, 1), entry(2, 2)]));
      r.applyRewind(evtEpoch: 'nope', seq: 9, retireFromSeq: 1);
      expect(r.length, 2);
      expect(r.endSeq, 2);
    });
  });

  group('local submissions + merged projections', () {
    test(
      'unechoed local submission survives reset, listed after canonical',
      () {
        final r = TimelineReplica();
        r.applyPage(page(entries: [entry(1, 1)]));
        r.registerLocalSubmission(
          entry(900, 900, kind: 'user_message'),
          clientMessageId: 'c900',
        );
        expect(r.displayRows.last.seqStart, 900);
        r.applyPage(page(reset: true, entries: [entry(1, 1), entry(2, 2)]));
        expect(r.localSubmissions.containsKey('c900'), isTrue);
        expect(r.displayRows.map((e) => e.seqStart), [1, 2, 900]);
        r.acknowledgeLocalSubmission('c900');
        expect(r.localSubmissions, isEmpty);
      },
    );

    test('merged projection replaces overlapping source ranges', () {
      final r = TimelineReplica();
      r.applyPage(
        page(
          entries: [
            entry(1, 1, kind: 'user_message'),
            entry(2, 2),
          ],
        ),
      );
      // Merged assistant covering source seqs 2..4 arrives as one entry;
      // the covered local row (seqStart 2) is replaced, not duplicated.
      final out = r.applyPage(
        page(
          direction: 'after',
          minSeq: 2,
          maxSeq: 4,
          entries: [
            entry(
              2,
              4,
              ranges: [const TimelineSeqRange(startSeq: 2, endSeq: 4)],
              collapsed: ['assistant_merge'],
            ),
          ],
        ),
      );
      expect(out.appliedCount, 1);
      expect(r.rows.map((e) => e.seqStart), [1, 2]);
      expect(r.rows.last.maxSourceSeq, 4);
      expect(r.endSeq, 4);
    });
  });

  group('fetch plans', () {
    test('after plan carries cursor and is incremental', () {
      final p = TimelineFetchPlan.after(
        cursor: const AgentTimelineCursor(epoch: 'e1', seq: 9),
      );
      expect(p.direction, 'after');
      expect(p.cursor, const AgentTimelineCursor(epoch: 'e1', seq: 9));
      expect(p.toWire('a', 'r')['cursor'], {'epoch': 'e1', 'seq': 9});
    });

    test('catchUpPastApplied rebases onto rows applied meanwhile', () {
      final req = TimelineFetchPlan.after(
        cursor: const AgentTimelineCursor(epoch: 'e1', seq: 5),
      );
      final rebased = planCatchUpPastApplied(
        req,
        appliedEpoch: 'e1',
        appliedEndSeq: 9,
      );
      expect(rebased.cursor!.seq, 9);
      final same = planCatchUpPastApplied(
        req,
        appliedEpoch: 'e1',
        appliedEndSeq: 5,
      );
      expect(same.cursor!.seq, 5);
    });

    test('resume authoritative: tail immediate, after only when complete', () {
      expect(
        isTimelineResumeSnapshotAuthoritative(
          direction: 'tail',
          hasNewer: true,
          error: null,
        ),
        isTrue,
      );
      expect(
        isTimelineResumeSnapshotAuthoritative(
          direction: 'after',
          hasNewer: true,
          error: null,
        ),
        isFalse,
      );
      expect(
        isTimelineResumeSnapshotAuthoritative(
          direction: 'before',
          hasNewer: false,
          error: null,
        ),
        isFalse,
      );
    });

    test('prompt jump uses mergeWindow before target', () {
      final p = TimelineFetchPlan.promptJump(
        target: const AgentTimelineCursor(epoch: 'e1', seq: 100),
      );
      expect(p.mergeWindow, isTrue);
      expect(p.direction, 'before');
      expect(p.cursor!.seq, 100 + timelineFetchPageSize ~/ 2 + 1);
    });
  });

  group('retry backoff', () {
    test('1s doubling to 30s ceiling; success resets', () {
      final p = CatchUpRetryPolicy();
      expect(p.nextDelay, const Duration(seconds: 1));
      p.recordFailure();
      expect(p.nextDelay, const Duration(seconds: 2));
      p.recordFailure();
      p.recordFailure();
      p.recordFailure();
      p.recordFailure();
      expect(p.nextDelay, const Duration(seconds: 30));
      p.recordSuccess();
      expect(p.nextDelay, const Duration(seconds: 1));
    });

    test('same visibility set is a no-op; changed set resets', () {
      final p = CatchUpRetryPolicy();
      p.recordFailure();
      p.recordFailure();
      p.onVisibilityChanged({'a'});
      expect(p.nextDelay, const Duration(seconds: 1));
      p.recordFailure();
      p.onVisibilityChanged({'a'}); // republish: no bypass
      expect(p.nextDelay, const Duration(seconds: 2));
      p.onVisibilityChanged({'a', 'b'}); // change: reset
      expect(p.nextDelay, const Duration(seconds: 1));
    });
  });
}
