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
  });

  group('one session', () {
    test('the whole-session backstop is the sum of the beats it contains', () {
      // Derived, not restated: raising a beat budget raises the session
      // backstop, so a session can never be cut shorter than one of its own
      // requests.
      expect(
        kSyncSessionDeadline,
        kSyncHelloDeadline +
            kSyncDataDeadline +
            kSyncBlobDeadline +
            kSyncServerDataDeadline,
      );
      for (final beat in [
        kSyncHelloDeadline,
        kSyncDataDeadline,
        kSyncBlobDeadline,
        kSyncServerDataDeadline,
      ]) {
        expect(
          kSyncSessionDeadline,
          greaterThanOrEqualTo(beat),
          reason: 'a session may not expire before one of its beats can',
        );
      }
    });
  });
}
