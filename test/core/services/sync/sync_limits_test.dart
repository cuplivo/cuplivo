import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:flutter_test/flutter_test.dart';

/// The bounds the sync pieces impose on each other, and the ones that are
/// deliberately standalone.
///
/// The LAN transport's endpoint cap and probe fan-out (`kMaxPeerEndpoints`,
/// `kSyncProbeConcurrency`, `kMaxReverseDialCandidates`) used to live here and
/// were derived from each other; tailcat replaced that connection layer with
/// one address per pair, so those constants are deleted and nothing in this
/// file may reference them again. What remains is about pairing, transfers and
/// files (`sync_limits.dart` names this file as the proof).
void main() {
  group('body and page', () {
    test('one page is the documented share of the body cap', () {
      expect(
        kSyncPageBytes,
        kSyncMaxBodyBytes * kSyncPageBudgetPercent ~/ 100,
        reason: 'the page budget is derived from the body cap, not restated',
      );
      expect(
        kSyncPageBytes,
        lessThan(kSyncMaxBodyBytes),
        reason: 'the receiving side must accept any body a page can build',
      );
      expect(
        kSyncPageBudgetPercent,
        inInclusiveRange(1, 99),
        reason: 'a share of 0 or 100 makes one of the two bounds meaningless',
      );
      expect(kSyncPageBytes, greaterThan(0));
      expect(kSyncMaxBodyBytes, greaterThan(0));
    });

    test('a page is small enough to be held several times over', () {
      // The send path holds the page's row maps, its JSON text, its UTF-8
      // buffer and its gzip buffer at once; a page that could not be copied a
      // few times would not be a page.
      expect(
        kSyncPageBytes * 8,
        lessThanOrEqualTo(kSyncMaxBodyBytes * 2),
        reason: 'eight pages must cost no more than two body caps of memory',
      );
    });
  });

  group('listener caps', () {
    test('a liveness cap exists and is a plain device-wide bound', () {
      // It used to be derived from the per-peer endpoint cap because the
      // probing side could fan out over a peer's whole address memory. One
      // tunnel per peer means the value is unrelated to any other constant:
      // there is no `+ 2` derivation left to assert, only the bound itself.
      expect(kMaxPingsInFlight, greaterThan(0));
      expect(
        kMaxPingsInFlight,
        greaterThanOrEqualTo(2),
        reason: 'a presence tick probes every peer at once, so one is too few',
      );
    });

    test('pairing has its own small cap', () {
      // Pairing is bounded by a human standing in front of two devices, so it
      // is a small plain number rather than one derived from another bound.
      expect(kMaxPairRequestsInFlight, greaterThan(0));
      expect(kMaxPairRequestsInFlight, lessThanOrEqualTo(8));
    });

    test('the blob request list is bounded', () {
      // A peer's ask list costs the initiator a registry lookup and a scan per
      // entry, so it is capped and truncated rather than refused.
      expect(kMaxBlobRequestsPerSession, greaterThan(0));
    });
  });

  group('workspace bounds', () {
    test('the ledger cap is ten workspaces at the per-workspace file cap', () {
      expect(kMaxWorkspaceLedgerEntries, 10 * kMaxWorkspaceFiles);
    });

    test('the per-workspace cap is the documented 2,000 files', () {
      // A workspace past it is not transferred at all and the panel says so;
      // there is no byte cap beside it any more.
      expect(kMaxWorkspaceFiles, 2000);
      expect(kMaxWorkspaceLedgerEntries, greaterThan(kMaxWorkspaceFiles));
    });

    test('the workspace ask list is capped by the per-workspace file cap', () {
      // One admitted workspace is already at most `kMaxWorkspaceFiles` entries,
      // so an ask longer than that names entries no advertisement could have
      // produced. Derived, not restated: raising the file cap raises this.
      expect(kMaxWorkspaceRequestsPerSession, kMaxWorkspaceFiles);
    });

    test('an ask list merges up to the cap and says what it dropped', () {
      final into = <String, int>{'kept': 1};
      final dropped = mergeCappedRequests(into, {
        'second': 2,
        'third': 3,
        'kept': 9,
      }, 2);
      expect(into, {'kept': 1, 'second': 2});
      expect(
        dropped,
        1,
        reason: 'the entry that fell off is counted, not silently lost',
      );
    });

    test(
      'the file plane keeps a small, bounded number of transfers in flight',
      () {
        // The bound hides the relay's round trip without multiplying peak
        // memory: a walk is thousands of files, each staged on disk while it
        // lands, and this runs on phones. It is a plain number rather than one
        // derived from another bound, so what is asserted is the shape: more than
        // the serial walk it replaced, and small enough to keep the staging peak
        // flat.
        expect(kMaxFileTransfersInFlight, greaterThan(1));
        expect(kMaxFileTransfersInFlight, lessThanOrEqualTo(8));
      },
    );
  });

  group('one session', () {
    test('the stall window is derived from the two longest silent beats', () {
      // A session is not capped by its total length: it is ended only when it
      // stops publishing. The silence a legitimate beat can produce is bounded
      // by the two longest request budgets (the responder's data beat and the
      // initiator's), so the window is their sum — not the sum of every budget,
      // which is what the old whole-session cap mistakenly measured.
      expect(
        kSyncSessionStallWindow,
        kSyncServerDataDeadline + kSyncDataDeadline,
      );
      expect(
        kSyncSessionStallWindow,
        isNot(
          kSyncHelloDeadline +
              kSyncDataDeadline +
              kSyncBlobDeadline +
              kSyncServerDataDeadline,
        ),
        reason: 'total transfer time is not what the backstop measures',
      );
      for (final beat in [
        kSyncHelloDeadline,
        kSyncDataDeadline,
        kSyncBlobDeadline,
        kSyncServerDataDeadline,
      ]) {
        expect(
          kSyncSessionStallWindow,
          greaterThan(beat),
          reason: 'a silent beat always gets to finish before it is a stall',
        );
      }
    });

    test(
      'staleness is the window since the last frame, not the session age',
      () {
        final t0 = DateTime(2026, 12, 10, 8);
        const window = Duration(minutes: 50);

        // Silence: exactly at the window is not yet stalled; past it is.
        expect(
          syncSessionStalled(
            lastActivityAt: t0,
            now: t0.add(window),
            window: window,
          ),
          isFalse,
        );
        expect(
          syncSessionStalled(
            lastActivityAt: t0,
            now: t0.add(window).add(const Duration(seconds: 1)),
            window: window,
          ),
          isTrue,
        );

        // Activity: frames every 49 minutes for three hours. The session is two
        // whole old budgets old, and it is never stalled, because every gap is
        // inside the window.
        var last = t0;
        var now = t0;
        for (var i = 0; i < 4; i++) {
          now = now.add(const Duration(minutes: 49));
          last = now; // a frame at this instant
          expect(
            syncSessionStalled(lastActivityAt: last, now: now, window: window),
            isFalse,
          );
        }
        expect(now.difference(t0), greaterThan(const Duration(hours: 2)));
      },
    );
  });

  group('a stopped round', () {
    test('the cancel grace is short and positive', () {
      // This bound is only for the initiator's side: a stop the user asked for
      // normally unwinds at the round's next await, and this is the ceiling for
      // the one that does not. It is not a session deadline — the answering side
      // ends locally in the call — so anything near the idle window would put
      // the stuck card back.
      expect(kSyncCancelGrace, greaterThan(Duration.zero));
      expect(
        kSyncCancelGrace,
        lessThanOrEqualTo(const Duration(minutes: 1)),
        reason: 'a stopped round must not wait like an abandoned session',
      );
    });

    test('the grace expires after it, not at it', () {
      final t0 = DateTime(2026, 12, 10, 9);
      expect(
        syncCancelGraceExpired(stoppedAt: t0, now: t0.add(kSyncCancelGrace)),
        isFalse,
        reason: 'the last instant of the grace is still inside it',
      );
      expect(
        syncCancelGraceExpired(
          stoppedAt: t0,
          now: t0.add(kSyncCancelGrace).add(const Duration(seconds: 1)),
        ),
        isTrue,
      );
      // The predicate takes the grace so a caller cannot silently restate it.
      expect(
        syncCancelGraceExpired(
          stoppedAt: t0,
          now: t0.add(const Duration(seconds: 2)),
          grace: const Duration(seconds: 1),
        ),
        isTrue,
      );
    });
  });

  group('path readings', () {
    test('a reading is forgiven for several presence ticks', () {
      // One lost `discoPing` is the same kind of event as one lost ping, which
      // the online dot forgives; the chip keeps the reading across a few ticks
      // and stops being a claim about the present inside a minute or two.
      expect(kSyncPathReadingTtl, greaterThan(Duration.zero));
      expect(
        kSyncPathReadingTtl,
        greaterThanOrEqualTo(const Duration(seconds: 30)),
        reason: 'a transient miss must not blink the chip away',
      );
      expect(
        kSyncPathReadingTtl,
        lessThanOrEqualTo(const Duration(minutes: 2)),
        reason: 'an old figure is not a current one either',
      );
    });
  });
}
