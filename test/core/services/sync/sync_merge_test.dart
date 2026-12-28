import 'package:Cuplivo/core/database/message_favorite_sync.dart';
import 'package:Cuplivo/core/services/sync/sync_family_registry.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_merge.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:flutter_test/flutter_test.dart';

final SyncFamily _messageFamily = syncFamilyOfTable('message_rows');

SyncManifestEntry _entry(int updatedAtUs, Map<String, int> rows) =>
    SyncManifestEntry(
      updatedAtUs: updatedAtUs,
      messageCount: rows.length,
      digest: composeConversationDigest({
        _messageFamily.name: syncFamilyDigestInput(_messageFamily, [
          for (final entry in rows.entries)
            {'id': entry.key, 'updated_at': entry.value},
        ]),
      }),
    );

SyncManifest _manifest(Map<String, SyncManifestEntry> conversations) =>
    SyncManifest(conversations);

SyncCheckpoint _checkpoint(Map<String, SyncManifestEntry> like) =>
    SyncCheckpoint({
      for (final entry in like.entries)
        entry.key: SyncCheckpointConversation(
          updatedAtUs: entry.value.updatedAtUs,
          digest: entry.value.digest,
          rows: const {},
        ),
    });

Map<String, dynamic> _msg(
  String id,
  int timestampUs, {
  int? updatedAtUs,
  int messageOrder = 0,
}) => {
  'id': id,
  'timestamp': timestampUs,
  'message_order': messageOrder,
  if (updatedAtUs != null) 'updated_at': updatedAtUs,
};

void main() {
  group('planSync', () {
    test('identical states need no transfer', () {
      final a = _manifest({
        'c1': _entry(10, {'m1': 5}),
      });
      final plan = planSync(
        mine: a,
        peers: a,
        checkpoint: _checkpoint(a.conversations),
      );
      expect(plan.single.action, SyncConvAction.none);
    });

    test('a conversation-row-only change still transfers', () {
      // The message rows agree, so the digests are equal: a rename, a pin or a
      // version selection moves only the conversation row, and its clock is
      // the one place that change is visible to the plan.
      final peers = _manifest({
        'c1': _entry(10, {'m1': 5}),
      });
      final plan = planSync(
        mine: _manifest({
          'c1': _entry(20, {'m1': 5}),
        }),
        peers: peers,
        checkpoint: _checkpoint(peers.conversations),
      );
      expect(plan.single.action, SyncConvAction.bothSend);
    });

    test('one-sided change routes to the sender', () {
      final base = {
        'c1': _entry(10, {'m1': 5}),
      };
      final changed = {
        'c1': _entry(20, {'m1': 5, 'm2': 6}),
      };
      final cp = _checkpoint(base);
      expect(
        planSync(
          mine: _manifest(changed),
          peers: _manifest(base),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.iSend,
      );
      expect(
        planSync(
          mine: _manifest(base),
          peers: _manifest(changed),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.peerSends,
      );
    });

    test('both changed since checkpoint makes both send', () {
      final base = {
        'c1': _entry(10, {'m1': 5}),
      };
      final cp = _checkpoint(base);
      final left = {
        'c1': _entry(20, {'m1': 5, 'm2': 6}),
      };
      final right = {
        'c1': _entry(30, {'m1': 5, 'm3': 7}),
      };
      final plan = planSync(
        mine: _manifest(left),
        peers: _manifest(right),
        checkpoint: cp,
      );
      expect(plan.single.action, SyncConvAction.bothSend);
    });

    test('first sync with no checkpoint sends the haves', () {
      final mine = _manifest({
        'c1': _entry(10, {'m1': 5}),
      });
      final empty = _manifest({});
      expect(
        planSync(
          mine: mine,
          peers: empty,
          checkpoint: SyncCheckpoint.empty,
        ).single.action,
        SyncConvAction.iSend,
      );
      expect(
        planSync(
          mine: empty,
          peers: mine,
          checkpoint: SyncCheckpoint.empty,
        ).single.action,
        SyncConvAction.peerSends,
      );
    });

    test('deletion propagates only to the unmodified side', () {
      final base = {
        'c1': _entry(10, {'m1': 5}),
      };
      final cp = _checkpoint(base);
      final modified = {
        'c1': _entry(20, {'m1': 5, 'm2': 6}),
      };
      // Deleted here, peer unmodified: peer must delete.
      expect(
        planSync(
          mine: _manifest({}),
          peers: _manifest(base),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.peerDeletes,
      );
      // Deleted here, peer modified: peer keeps and sends (edit beats delete).
      expect(
        planSync(
          mine: _manifest({}),
          peers: _manifest(modified),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.peerSends,
      );
    });

    test('deleted on both sides collapses to nothing', () {
      final cp = _checkpoint({
        'c1': _entry(10, {'m1': 5}),
      });
      expect(
        planSync(
          mine: _manifest({}),
          peers: _manifest({}),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.bothDeleted,
      );
    });

    // The recycle bin's restore is a row-only write: the conversation row goes
    // back with `now()` and every message row comes back with the clock it had,
    // so the digest still matches the agreement. A digest-only delete branch
    // removes that copy again at the next session — silently, and only once,
    // because the entry the plan kept is gone by then.
    test('a copy written since the agreement survives a deletion', () {
      const agreed = 10;
      final base = {
        'c1': _entry(agreed, {'m1': 5}),
      };
      final cp = _checkpoint(base);
      // Restored: same messages, row clock moved.
      final restored = {
        'c1': _entry(agreed + 1, {'m1': 5}),
      };
      expect(
        planSync(
          mine: _manifest(restored),
          peers: _manifest({}),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.iSend,
        reason: 'a copy this device wrote since the agreement is an edit',
      );
      // Unchanged since the agreement (same row clock): the delete stands.
      expect(
        planSync(
          mine: _manifest(base),
          peers: _manifest({}),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.iDelete,
      );
      // A clock exactly at the agreement is "no newer": the delete stands, which
      // is the same `<=` the announcement applies.
      expect(
        planSync(
          mine: _manifest({
            'c1': _entry(agreed, {'m1': 5}),
          }),
          peers: _manifest({}),
          checkpoint: cp,
        ).single.action,
        SyncConvAction.iDelete,
      );
      // An empty conversation has a constant digest, so the clock is the only
      // signal it has — and it is enough.
      final emptyAgreed = {'c1': _entry(agreed, const {})};
      expect(
        planSync(
          mine: _manifest({'c1': _entry(agreed + 1, const {})}),
          peers: _manifest({}),
          checkpoint: _checkpoint(emptyAgreed),
        ).single.action,
        SyncConvAction.iSend,
        reason:
            'nothing in the message rows can move for an empty conversation',
      );
    });

    test('plan is symmetric under role swap', () {
      final base = {
        'c1': _entry(10, {'m1': 5}),
      };
      final cp = _checkpoint(base);
      final left = _manifest({
        'c1': _entry(20, {'m1': 5, 'm2': 6}),
        'gone-here': _entry(11, {'x': 1}),
      });
      final right = _manifest({
        'c1': _entry(25, {'m1': 5, 'm3': 7}),
        'new-there': _entry(30, {'y': 1}),
      });
      final mine = planSync(mine: left, peers: right, checkpoint: cp);
      final theirs = planSync(mine: right, peers: left, checkpoint: cp);
      final mineById = {
        for (final plan in mine) plan.conversationId: plan.action,
      };
      final theirsById = {
        for (final plan in theirs) plan.conversationId: plan.action,
      };
      SyncConvAction mirror(SyncConvAction action) => switch (action) {
        SyncConvAction.iSend => SyncConvAction.peerSends,
        SyncConvAction.peerSends => SyncConvAction.iSend,
        SyncConvAction.peerDeletes => SyncConvAction.iDelete,
        SyncConvAction.iDelete => SyncConvAction.peerDeletes,
        _ => action,
      };
      expect(mineById.keys.toSet(), equals(theirsById.keys.toSet()));
      for (final entry in mineById.entries) {
        expect(
          mirror(entry.value),
          theirsById[entry.key],
          reason: '${entry.key}: ${entry.value} must mirror',
        );
      }
    });
  });

  group('mergeConversationRow', () {
    test('newer updated_at wins on either side', () {
      final local = {'id': 'c1', 'updated_at': 10};
      final incoming = {'id': 'c1', 'updated_at': 20};
      expect(
        mergeConversationRow(
          local: local,
          incoming: incoming,
          myDeviceId: 'a',
          peerDeviceId: 'b',
        ).incomingWon,
        isTrue,
      );
      expect(
        mergeConversationRow(
          local: incoming,
          incoming: local,
          myDeviceId: 'a',
          peerDeviceId: 'b',
        ).incomingWon,
        isFalse,
      );
    });

    test('timestamp tie falls deterministically to the higher deviceId', () {
      final local = {'id': 'c1', 'updated_at': 10};
      final incoming = {'id': 'c1', 'updated_at': 10};
      expect(
        mergeConversationRow(
          local: local,
          incoming: incoming,
          myDeviceId: 'z-device',
          peerDeviceId: 'a-device',
        ).incomingWon,
        isFalse,
      );
      expect(
        mergeConversationRow(
          local: local,
          incoming: incoming,
          myDeviceId: 'a-device',
          peerDeviceId: 'z-device',
        ).incomingWon,
        isTrue,
      );
    });
  });

  group('mergeMessageRows', () {
    test('unknown rows insert, newer rows overwrite, older rows stay', () {
      final plan = mergeMessageRows(
        local: {
          'm1': _msg('m1', 5, updatedAtUs: 5),
          'm2': _msg('m2', 6, updatedAtUs: 50),
        },
        incoming: {
          'm1': _msg('m1', 5, updatedAtUs: 9),
          'm2': _msg('m2', 6, updatedAtUs: 40),
          'm3': _msg('m3', 7),
        },
        checkpointRows: const {},
        myDeviceId: 'a',
        peerDeviceId: 'b',
      );
      expect(
        plan.upserts.map((row) => row['id']),
        unorderedEquals(['m1', 'm3']),
      );
      expect(plan.deletes, isEmpty);
    });

    test('tie falls to the higher deviceId, identically on both peers', () {
      Map<String, Map<String, dynamic>> asMap(
        List<Map<String, dynamic>> rows,
      ) => {for (final row in rows) row['id'] as String: row};
      final tie = [_msg('m1', 5, updatedAtUs: 9)];
      // Peer 'z' wins over me 'a' …
      expect(
        mergeMessageRows(
          local: asMap(tie),
          incoming: asMap(tie),
          checkpointRows: const {},
          myDeviceId: 'a',
          peerDeviceId: 'z',
        ).upserts,
        isNotEmpty,
      );
      // …and 'z' also wins when it is the local side against peer 'a'.
      expect(
        mergeMessageRows(
          local: asMap(tie),
          incoming: asMap(tie),
          checkpointRows: const {},
          myDeviceId: 'z',
          peerDeviceId: 'a',
        ).upserts,
        isEmpty,
      );
    });

    test('peer deletion removes only untouched rows; edited rows survive', () {
      final plan = mergeMessageRows(
        local: {
          'kept-new': _msg('kept-new', 1),
          'edited': _msg('edited', 2, updatedAtUs: 99),
        },
        incoming: {},
        checkpointRows: const {'kept-new': 1, 'edited': 2},
        myDeviceId: 'a',
        peerDeviceId: 'b',
      );
      expect(plan.deletes, ['kept-new']);
      expect(plan.upserts, isEmpty);
    });

    test('rows created here since the last sync are never deleted', () {
      final plan = mergeMessageRows(
        local: {'fresh': _msg('fresh', 3)},
        incoming: {},
        checkpointRows: const {},
        myDeviceId: 'a',
        peerDeviceId: 'b',
      );
      expect(plan.deletes, isEmpty);
    });
  });

  group('rederiveMessageOrder', () {
    test('the carried slot leads; a tie falls to timestamp then id', () {
      final order = rederiveMessageOrder([
        _msg('b2', 20, messageOrder: 2),
        _msg('b1', 20, messageOrder: 1),
        _msg('a1', 10, messageOrder: 0),
        _msg('a2', 12, messageOrder: 1),
      ]);
      expect(order, {'a1': 0, 'a2': 1, 'b1': 2, 'b2': 3});
    });

    test('a deliberate anchor slot survives a later change', () {
      // m3 is a regeneration of m0 that the app moved back onto the slot its
      // deleted sibling held, so it belongs before m2 even though its own
      // timestamp is newer. Deriving from (timestamp, id) alone would move it
      // after m2 and lose the placement for good.
      final order = rederiveMessageOrder([
        _msg('m5', 500, messageOrder: 3),
        _msg('m3', 300, messageOrder: 1),
        _msg('m0', 100, messageOrder: 0),
        _msg('m2', 200, messageOrder: 2),
      ]);
      expect(order, {'m0': 0, 'm3': 1, 'm2': 2, 'm5': 3});
    });

    test('the assignment stays dense and unique', () {
      // Two rows claim one slot: the result is still 0..n-1 with no repeats.
      final order = rederiveMessageOrder([
        _msg('x', 10, messageOrder: 7),
        _msg('y', 20, messageOrder: 7),
        _msg('z', 30, messageOrder: 9),
      ]);
      expect(order.values.toSet(), {0, 1, 2});
      expect(order['x'], 0);
      expect(order['y'], 1);
      expect(order['z'], 2);
    });
  });

  group('buildCheckpointConversation', () {
    test('the family input is order-independent and edit-sensitive', () {
      Map<String, dynamic> row(String id, int ts, {int? up}) =>
          _msg(id, ts, updatedAtUs: up);
      final first = syncFamilyDigestInput(_messageFamily, [
        row('m1', 5),
        row('m2', 6),
      ]);
      final reordered = syncFamilyDigestInput(_messageFamily, [
        row('m2', 6),
        row('m1', 5),
      ]);
      final edited = syncFamilyDigestInput(_messageFamily, [
        row('m1', 5, up: 9),
        row('m2', 6),
      ]);
      expect(first, reordered);
      expect(first, isNot(equals(edited)));
    });

    test('the entry carries the composed digest and the row map', () {
      Map<String, dynamic> row(String id, int ts, {int? up}) =>
          _msg(id, ts, updatedAtUs: up);
      final digest = composeConversationDigest({
        _messageFamily.name: syncFamilyDigestInput(_messageFamily, [
          row('m1', 5),
          row('m2', 6),
        ]),
      });
      final entry = buildCheckpointConversation(
        conversationRow: {'updated_at': 1},
        messageRows: [row('m1', 5), row('m2', 6)],
        digest: digest,
      );
      expect(entry.digest, digest);
      expect(entry.updatedAtUs, 1);
      expect(entry.rows, {'m1': 5, 'm2': 6});
    });
  });

  group('planRowSync', () {
    // The decision table both faces share. One row, three views of it.
    test('agreement is nothing to do', () {
      expect(
        planRowSync(mineDigest: 'd', peerDigest: 'd', checkpointDigest: 'd'),
        SyncConvAction.none,
      );
      expect(
        planRowSync(mineDigest: 'd', peerDigest: 'd', checkpointDigest: null),
        SyncConvAction.none,
      );
    });

    test('a row only one side has travels that way', () {
      expect(
        planRowSync(mineDigest: 'd', peerDigest: null, checkpointDigest: null),
        SyncConvAction.iSend,
      );
      expect(
        planRowSync(mineDigest: null, peerDigest: 'd', checkpointDigest: null),
        SyncConvAction.peerSends,
      );
    });

    test('deletions propagate only when the other side is unmodified', () {
      // Peer deleted it; we still hold exactly what the checkpoint recorded. A
      // business row passes no clocks, so the digest is the whole answer for it.
      expect(
        planRowSync(mineDigest: 'd', peerDigest: null, checkpointDigest: 'd'),
        SyncConvAction.iDelete,
      );
      // The conversation face passes them, and a row written since the agreement
      // is an edit: the delete does not stand.
      expect(
        planRowSync(
          mineDigest: 'd',
          peerDigest: null,
          checkpointDigest: 'd',
          mineClock: 20,
          checkpointClock: 10,
        ),
        SyncConvAction.iSend,
      );
      expect(
        planRowSync(
          mineDigest: 'd',
          peerDigest: null,
          checkpointDigest: 'd',
          mineClock: 10,
          checkpointClock: 10,
        ),
        SyncConvAction.iDelete,
      );
      // A digest that moved is an edit with or without clocks.
      expect(
        planRowSync(
          mineDigest: 'edited',
          peerDigest: null,
          checkpointDigest: 'd',
        ),
        SyncConvAction.iSend,
      );
      // We deleted it; the peer is unmodified, so it must delete too.
      expect(
        planRowSync(mineDigest: null, peerDigest: 'd', checkpointDigest: 'd'),
        SyncConvAction.peerDeletes,
      );
      expect(
        planRowSync(
          mineDigest: null,
          peerDigest: 'edited',
          checkpointDigest: 'd',
        ),
        SyncConvAction.peerSends,
      );
      expect(
        planRowSync(mineDigest: null, peerDigest: null, checkpointDigest: 'd'),
        SyncConvAction.bothDeleted,
      );
    });

    test('divergence since the checkpoint exchanges both ways', () {
      expect(
        planRowSync(mineDigest: 'a', peerDigest: 'b', checkpointDigest: 'c'),
        SyncConvAction.bothSend,
      );
      expect(
        planRowSync(mineDigest: 'a', peerDigest: 'b', checkpointDigest: null),
        SyncConvAction.bothSend,
      );
      expect(
        planRowSync(
          mineDigest: 'mine',
          peerDigest: 'cp',
          checkpointDigest: 'cp',
        ),
        SyncConvAction.iSend,
      );
      expect(
        planRowSync(
          mineDigest: 'cp',
          peerDigest: 'theirs',
          checkpointDigest: 'cp',
        ),
        SyncConvAction.peerSends,
      );
    });
  });

  group('planBusinessSync', () {
    SyncManifestEntry entry(String digest) =>
        SyncManifestEntry(updatedAtUs: 1, messageCount: 0, digest: digest);

    test('covers entity kinds and preference keys with one table', () {
      final mine = SyncManifest(
        const {},
        entities: {
          'assistant_rows': {'a1': entry('x')},
        },
        preferences: {'user_name': entry('y')},
      );
      final peers = SyncManifest(
        const {},
        entities: {
          'world_book_rows': {'w1': entry('z')},
        },
      );
      final plan = planBusinessSync(
        mine: mine,
        peers: peers,
        checkpoint: SyncCheckpoint.empty,
      );
      final byId = {
        for (final item in plan) syncBusinessKey(item.kindWire, item.id): item,
      };
      expect(
        byId[syncBusinessKey('assistant_rows', 'a1')]!.action,
        SyncConvAction.iSend,
      );
      expect(
        byId[syncBusinessKey('world_book_rows', 'w1')]!.action,
        SyncConvAction.peerSends,
      );
      expect(
        byId[syncBusinessKey(kSyncPreferenceWire, 'user_name')]!.action,
        SyncConvAction.iSend,
      );
    });

    test('a peer-missing favorite is a business iDelete', () {
      const kind = MessageFavoriteSyncStore.wireName;
      final checkpoint = SyncCheckpoint(
        const {},
        entities: {
          kind: {'a1': const SyncCheckpointEntry(updatedAtUs: 1, digest: 'x')},
        },
      );
      final plan = planBusinessSync(
        mine: SyncManifest(
          const {},
          entities: {
            kind: {'a1': entry('x')},
          },
        ),
        peers: const SyncManifest({}),
        checkpoint: checkpoint,
      );
      expect(plan.single.kindWire, kind);
      expect(plan.single.id, 'a1');
      expect(plan.single.action, SyncConvAction.iDelete);
    });

    test('a key the peer dropped since the checkpoint is deleted here', () {
      final mine = SyncManifest(
        const {},
        preferences: {'user_name': entry('y')},
      );
      final checkpoint = SyncCheckpoint(
        const {},
        preferences: {
          'user_name': const SyncCheckpointEntry(updatedAtUs: 1, digest: 'y'),
        },
      );
      final plan = planBusinessSync(
        mine: mine,
        peers: const SyncManifest({}),
        checkpoint: checkpoint,
      );
      expect(plan.single.action, SyncConvAction.iDelete);
    });

    // The defect round 3 fixed for conversations and left live on the second
    // caller of the same rule: a row restored here writes the same *content*
    // back with a new clock, so its digest still matches the agreement, and a
    // digest-only delete branch plans `iDelete` for a row the user just
    // recovered. The plan is what this test pins; the checkpoint now keeps its
    // delete entry on both `iDelete` and `peerDeletes` (it is dropped only when
    // both manifests lack the key), so the agreement the clock is compared
    // against survives the session that applied the deletion.
    test('a row written here since the agreement survives its deletion', () {
      SyncManifestEntry row(int clockUs, String digest) => SyncManifestEntry(
        updatedAtUs: clockUs,
        messageCount: 0,
        digest: digest,
      );
      final checkpoint = SyncCheckpoint(
        const {},
        entities: {
          'assistant_rows': {
            'a1': const SyncCheckpointEntry(updatedAtUs: 10, digest: 'same'),
          },
        },
        preferences: {
          'user_name': const SyncCheckpointEntry(
            updatedAtUs: 10,
            digest: 'same',
          ),
        },
      );
      // Restored: identical content, a row clock written here since.
      final restored = SyncManifest(
        const {},
        entities: {
          'assistant_rows': {'a1': row(20, 'same')},
        },
        preferences: {'user_name': row(20, 'same')},
      );
      final plan = planBusinessSync(
        mine: restored,
        peers: const SyncManifest({}),
        checkpoint: checkpoint,
      );
      final byId = {
        for (final item in plan) syncBusinessKey(item.kindWire, item.id): item,
      };
      expect(
        byId[syncBusinessKey('assistant_rows', 'a1')]!.action,
        SyncConvAction.iSend,
        reason: 'a restored entity is an edit, not a deletion',
      );
      expect(
        byId[syncBusinessKey(kSyncPreferenceWire, 'user_name')]!.action,
        SyncConvAction.iSend,
        reason: 'the preference face has the same clock and the same rule',
      );
      // Nothing written here since: the peer's deletion stands.
      final unchanged = SyncManifest(
        const {},
        entities: {
          'assistant_rows': {'a1': row(10, 'same')},
        },
        preferences: {'user_name': row(10, 'same')},
      );
      final deletePlan = planBusinessSync(
        mine: unchanged,
        peers: const SyncManifest({}),
        checkpoint: checkpoint,
      );
      expect(
        deletePlan.map((item) => item.action),
        everyElement(SyncConvAction.iDelete),
      );
    });

    test('the two faces still disagree the way they should', () {
      // The business face passes no peer clock: a clock-only difference between
      // two sides holding the same content is not something to exchange, so the
      // equal-digest branch stays a conversation rule. Pinned here so a future
      // caller that passes all three clocks is a decision rather than an
      // accident.
      expect(
        planRowSync(
          mineDigest: 'd',
          peerDigest: 'd',
          checkpointDigest: 'd',
          mineClock: 20,
          checkpointClock: 10,
        ),
        SyncConvAction.none,
      );
      expect(
        planRowSync(
          mineDigest: 'd',
          peerDigest: 'd',
          checkpointDigest: 'd',
          mineClock: 20,
          peerClock: 10,
          checkpointClock: 10,
        ),
        SyncConvAction.bothSend,
      );
    });
  });

  group('planBusinessSync: a row held on this device', () {
    SyncManifestEntry entry(String digest) =>
        SyncManifestEntry(updatedAtUs: 1, messageCount: 0, digest: digest);

    // The key is what the store writes and what the hello announces, so the
    // tests name the row the same way every other face does.
    final held = syncBusinessKey('mcp_server_rows', 'm1');

    test('a held row plans nothing, and says why', () {
      // The shape that used to lose the peer's copy: this device has the row,
      // the peer does not, and "the peer lacks it" reads as "the peer deleted
      // it". Held, the plan is not a verdict at all.
      final plan = planBusinessSync(
        mine: SyncManifest(
          const {},
          entities: {
            'mcp_server_rows': {'m1': entry('a')},
          },
        ),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint.empty,
        localOnly: {held},
      );
      final item = plan.singleWhere((item) => item.id == 'm1');
      expect(item.action, SyncConvAction.none);
      expect(
        item.withheld,
        isTrue,
        reason:
            '`none` here is not an agreement, and the checkpoint must not '
            'record one',
      );
    });

    test('the peer announcing the key holds this side back too', () {
      // The mirror case: the *peer* holds the row, this device has its own
      // copy of the same id, and sending would overwrite the peer's. The plan
      // takes the union, so the peer's announcement is enough.
      final plan = planBusinessSync(
        mine: SyncManifest(
          const {},
          entities: {
            'mcp_server_rows': {'m1': entry('mine')},
          },
        ),
        peers: SyncManifest(
          const {},
          entities: {
            'mcp_server_rows': {'m1': entry('theirs')},
          },
        ),
        checkpoint: SyncCheckpoint(
          const {},
          entities: {
            'mcp_server_rows': {
              'm1': const SyncCheckpointEntry(updatedAtUs: 1, digest: 'agreed'),
            },
          },
        ),
        localOnly: {held},
      );
      expect(plan.single.action, SyncConvAction.none);
      expect(plan.single.withheld, isTrue);
    });

    test('a held row that exists on neither side is not a deletion', () {
      // Deleted here after being marked: the checkpoint still knows the row,
      // the manifest does not. Without the held flag this is `iDelete` — the
      // exact announcement the feature exists to withhold.
      final plan = planBusinessSync(
        mine: const SyncManifest({}),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint(
          const {},
          entities: {
            'mcp_server_rows': {
              'm1': const SyncCheckpointEntry(updatedAtUs: 1, digest: 'agreed'),
            },
          },
        ),
        localOnly: {held},
      );
      expect(plan.single.action, SyncConvAction.none);
      expect(plan.single.withheld, isTrue);
    });

    test('every other row keeps its verdict', () {
      final plan = planBusinessSync(
        mine: SyncManifest(
          const {},
          entities: {
            'mcp_server_rows': {'m1': entry('a'), 'm2': entry('b')},
          },
          preferences: {'user_name': entry('c')},
        ),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint.empty,
        localOnly: {held},
      );
      final byId = {
        for (final item in plan) syncBusinessKey(item.kindWire, item.id): item,
      };
      expect(byId[held]!.withheld, isTrue);
      expect(
        byId[syncBusinessKey('mcp_server_rows', 'm2')]!.action,
        SyncConvAction.iSend,
      );
      expect(
        byId[syncBusinessKey(kSyncPreferenceWire, 'user_name')]!.action,
        SyncConvAction.iSend,
      );
      expect(
        byId.values.where((item) => item.withheld),
        hasLength(1),
        reason: 'the hold names one key, not a kind',
      );
    });
  });

  group('a factory row no user has written', () {
    // #1152's second half: a factory-held row is send side only, so the plan is
    // asymmetric. The side that holds one does not offer it, but it still
    // adopts the peer's real row; the side with a real row sends it.
    final key = syncBusinessKey('provider_rows', 'DeepSeek');
    SyncManifestEntry row(String digest) =>
        SyncManifestEntry(updatedAtUs: 5, messageCount: 0, digest: digest);

    test(
      'this side holds it: not sent, and the peer\'s row is still taken',
      () {
        final plan = planBusinessSync(
          mine: const SyncManifest({}),
          peers: SyncManifest(
            const {},
            entities: {
              'provider_rows': {'DeepSeek': row('theirs')},
            },
          ),
          checkpoint: SyncCheckpoint.empty,
          mineNotOffered: {key},
        );
        final item = plan.single;
        expect(item.action, SyncConvAction.peerSends);
        expect(item.notOffered, isTrue);
        expect(
          item.withheld,
          isFalse,
          reason: 'send side only: the peer\'s row is accepted',
        );
      },
    );

    test(
      'the peer holds it: this side sends, and the absence is no deletion',
      () {
        // The peer's manifest lacks the row and this device has a real one — the
        // factory side adopts it. Without the not-offered set this is `iSend`
        // anyway in the first session, but with a checkpoint entry it would be
        // `iDelete`, which is the whole reason the key is announced.
        final plan = planBusinessSync(
          mine: SyncManifest(
            const {},
            entities: {
              'provider_rows': {'DeepSeek': row('mine')},
            },
          ),
          peers: const SyncManifest({}),
          checkpoint: SyncCheckpoint(
            const {},
            entities: {
              'provider_rows': {
                'DeepSeek': const SyncCheckpointEntry(
                  updatedAtUs: 5,
                  digest: 'mine',
                ),
              },
            },
          ),
          peersNotOffered: {key},
        );
        final item = plan.single;
        expect(item.action, SyncConvAction.iSend);
        expect(item.notOffered, isTrue);
        expect(item.withheld, isFalse);
      },
    );

    test('both sides hold it: nothing moves and nothing is deleted', () {
      final plan = planBusinessSync(
        mine: const SyncManifest({}),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint(
          const {},
          entities: {
            'provider_rows': {
              'DeepSeek': const SyncCheckpointEntry(
                updatedAtUs: 1,
                digest: 'agreed',
              ),
            },
          },
        ),
        mineNotOffered: {key},
        peersNotOffered: {key},
      );
      expect(plan.single.action, SyncConvAction.none);
      expect(plan.single.notOffered, isTrue);
      expect(plan.single.withheld, isFalse);
    });

    test('a manual hold still wins over a factory hold', () {
      // The user's own hold is bilateral and must never be weakened into the
      // send-side rule by a factory announcement for the same key.
      final plan = planBusinessSync(
        mine: SyncManifest(
          const {},
          entities: {
            'provider_rows': {'DeepSeek': row('mine')},
          },
        ),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint.empty,
        localOnly: {key},
        peersNotOffered: {key},
      );
      expect(plan.single.action, SyncConvAction.none);
      expect(plan.single.withheld, isTrue);
      expect(plan.single.notOffered, isFalse);
    });
  });

  group('incomingBusinessRowWins', () {
    test('the newer clock wins', () {
      expect(
        incomingBusinessRowWins(
          localUpdatedAtUs: 10,
          incomingUpdatedAtUs: 11,
          myDeviceId: 'aaa',
          peerDeviceId: 'bbb',
        ),
        isTrue,
      );
      expect(
        incomingBusinessRowWins(
          localUpdatedAtUs: 11,
          incomingUpdatedAtUs: 10,
          myDeviceId: 'aaa',
          peerDeviceId: 'bbb',
        ),
        isFalse,
      );
    });

    test('a tie falls to the higher deviceId, on both sides', () {
      // The peer has the higher id: it wins here...
      expect(
        incomingBusinessRowWins(
          localUpdatedAtUs: 10,
          incomingUpdatedAtUs: 10,
          myDeviceId: 'aaa',
          peerDeviceId: 'bbb',
        ),
        isTrue,
      );
      // ...and on the peer, the same comparison is evaluated from its side with
      // the same verdict (its own id is higher, so it keeps its row).
      expect(
        incomingBusinessRowWins(
          localUpdatedAtUs: 10,
          incomingUpdatedAtUs: 10,
          myDeviceId: 'bbb',
          peerDeviceId: 'aaa',
        ),
        isFalse,
      );
    });
  });

  group('businessContentDigest', () {
    test('is content-sensitive and stable', () {
      expect(
        businessContentDigest('{"a":1}'),
        businessContentDigest('{"a":1}'),
      );
      expect(
        businessContentDigest('{"a":1}'),
        isNot(businessContentDigest('{"a":2}')),
      );
    });
  });

  group('skill content planning (slice 3)', () {
    const skillWire = 'skill';
    const payloadDigest = 'payload-digest';

    SyncManifest skillManifest(String id, int clockUs, String dirHash) =>
        SyncManifest(
          const {},
          entities: {
            skillWire: {
              id: SyncManifestEntry(
                updatedAtUs: clockUs,
                messageCount: 0,
                digest: combineSkillDigest(payloadDigest, dirHash),
              ),
            },
          },
        );

    test('a content-only edit is visible even though the record clock is '
        'unchanged', () {
      const clock = 1000;
      final mine = skillManifest('s', clock, 'hash-a');
      // Same record clock, same payload digest, a different body: without the
      // directory hash in the digest this would read as "nothing changed".
      final peers = skillManifest('s', clock, 'hash-b');
      final checkpoint = SyncCheckpoint(
        const {},
        entities: {
          skillWire: {
            's': SyncCheckpointEntry(
              updatedAtUs: clock,
              digest: combineSkillDigest(payloadDigest, 'hash-a'),
            ),
          },
        },
      );

      final plan = planSkillContentSync(
        mine: mine,
        peers: peers,
        checkpoint: checkpoint,
        skillWire: skillWire,
      );

      // The unchanged side adopts the changed side.
      expect(plan.single.action, SyncConvAction.peerSends);
    });

    test('both sides changed the body with different clocks', () {
      const mine = SyncManifestEntry(
        updatedAtUs: 2000,
        messageCount: 0,
        digest: 'mine',
      );
      const peer = SyncManifestEntry(
        updatedAtUs: 3000,
        messageCount: 0,
        digest: 'peer',
      );
      final plan = planSkillContentSync(
        mine: SyncManifest(
          const {},
          entities: {
            skillWire: {'s': mine},
          },
        ),
        peers: SyncManifest(
          const {},
          entities: {
            skillWire: {'s': peer},
          },
        ),
        checkpoint: SyncCheckpoint(
          const {},
          entities: {
            skillWire: {
              's': const SyncCheckpointEntry(updatedAtUs: 1000, digest: 'old'),
            },
          },
        ),
        skillWire: skillWire,
      );

      expect(plan.single.action, SyncConvAction.bothSend);
      // The one LWW rule decides the winner: the newer record clock, then the
      // higher deviceId — evaluated symmetrically by both peers.
      expect(
        incomingBusinessRowWins(
          localUpdatedAtUs: mine.updatedAtUs,
          incomingUpdatedAtUs: peer.updatedAtUs,
          myDeviceId: 'aaa',
          peerDeviceId: 'bbb',
        ),
        isTrue,
      );
      expect(
        incomingBusinessRowWins(
          localUpdatedAtUs: peer.updatedAtUs,
          incomingUpdatedAtUs: mine.updatedAtUs,
          myDeviceId: 'bbb',
          peerDeviceId: 'aaa',
        ),
        isFalse,
      );
    });

    test('an untouched skill deleted on the peer is deleted here', () {
      final plan = planSkillContentSync(
        mine: skillManifest('s', 1000, 'hash-a'),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint(
          const {},
          entities: {
            skillWire: {
              's': SyncCheckpointEntry(
                updatedAtUs: 1000,
                digest: combineSkillDigest(payloadDigest, 'hash-a'),
              ),
            },
          },
        ),
        skillWire: skillWire,
      );
      expect(plan.single.action, SyncConvAction.iDelete);
    });

    test('a skill local to one device is offered to the other', () {
      final plan = planSkillContentSync(
        mine: skillManifest('s', 1000, 'hash-a'),
        peers: const SyncManifest({}),
        checkpoint: SyncCheckpoint.empty,
        skillWire: skillWire,
      );
      expect(plan.single.action, SyncConvAction.iSend);
    });

    test('a record without a body compares unequal to one with a body', () {
      // The sentinel is a legal digest value, so "no directory here" cannot
      // silently equal a real directory hash.
      expect(
        combineSkillDigest(payloadDigest, 'missing'),
        isNot(combineSkillDigest(payloadDigest, 'hash-a')),
      );
    });
  });

  group('blob wire shapes (slice 3)', () {
    test('a blob entry round-trips and keys its retry by target', () {
      const entry = SyncBlobEntry(
        kind: SyncBlobEntry.kindSkillDir,
        key: 'writer',
        contentHash: 'abc123',
      );
      final decoded = SyncBlobEntry.fromJson(entry.toJson());
      expect(decoded.kind, entry.kind);
      expect(decoded.key, entry.key);
      expect(decoded.contentHash, entry.contentHash);
      expect(decoded.target, entry.target);
      expect(decoded, entry, reason: 'equality ignores byteSize');

      expect(entry.withSize(42).byteSize, 42);
      expect(entry.withSize(42), entry);
    });

    test('hello no longer advertises a listener port or candidates', () {
      // Protocol 12: a session crosses the tailcat tunnel to the one address
      // pairing stored, so there is no LAN listener to dial back and no
      // candidate set to advertise. The hello carries content only — protocol
      // 13 added `heldNotOffered` beside `localOnly`; 14 is master's session
      // outputs; 16 moves plugin folders onto the file plane.
      // Nothing on the connection layer came back with either.
      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 7,
        deviceId: 'd1',
        deviceName: 'laptop',
        platform: 'windows',
        manifest: const SyncManifest({}),
      );
      final json = hello.toJson();
      expect(json.containsKey('listenPort'), isFalse);
      expect(json.containsKey('candidateHosts'), isFalse);

      final decoded = SyncHello.fromJson(json);
      expect(decoded.protocolVersion, kSyncProtocolVersion);
      expect(decoded.protocolVersion, 17);
      expect(decoded.deviceName, 'laptop');
      expect(decoded.manifest.conversations, isEmpty);
    });

    test('hello carries the clock reading the skew warning comes from', () {
      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 7,
        deviceId: 'd1',
        deviceName: 'laptop',
        platform: 'windows',
        manifest: const SyncManifest({}),
        clockUs: 1700000000000000,
      );
      expect(SyncHello.fromJson(hello.toJson()).clockUs, 1700000000000000);
      // A body without the reading degrades to "no reading", not an error.
      expect(
        SyncHello.fromJson(
          SyncHello(
            protocolVersion: kSyncProtocolVersion,
            schemaVersion: 7,
            deviceId: 'd1',
            deviceName: 'laptop',
            platform: 'windows',
            manifest: const SyncManifest({}),
          ).toJson(),
        ).clockUs,
        isNull,
      );
    });

    test('a peer report round-trips the lost-row counters and the skew', () {
      const report = SyncPeerReport(
        success: true,
        entityRowsLost: 2,
        preferencesLost: 1,
        clockSkewMs: -420000,
      );
      final decoded = SyncPeerReport.fromJson(report.toJson());
      expect(decoded.entityRowsLost, 2);
      expect(decoded.preferencesLost, 1);
      expect(decoded.clockSkewMs, -420000);

      // No warning is an absent field, never an invented zero: "not measured"
      // and "measured, perfectly aligned" must stay distinguishable.
      const clean = SyncPeerReport(success: true);
      expect(clean.toJson().containsKey('clockSkewMs'), isFalse);
      expect(SyncPeerReport.fromJson(clean.toJson()).clockSkewMs, isNull);
      expect(SyncPeerReport.fromJson(clean.toJson()).entityRowsLost, 0);
    });

    test('a peer report round-trips the structured failure reason', () {
      const report = SyncPeerReport(
        success: false,
        failure: SyncFailureReason.timeout,
      );
      expect(report.toJson()['failure'], 'timeout');
      expect(
        SyncPeerReport.fromJson(report.toJson()).failure,
        SyncFailureReason.timeout,
      );
      // An unknown or absent value is no reason at all: the panel falls back
      // to a generic line instead of rendering whatever was stored.
      expect(
        SyncPeerReport.fromJson(const {
          'success': false,
          'failure': 'mystery',
        }).failure,
        isNull,
      );
      expect(SyncPeerReport.fromJson(const {'success': false}).failure, isNull);
    });

    test('a delta batch round-trips its manifest and skill hashes', () {
      final batch = SyncDeltaBatch(
        const [],
        assets: const [
          SyncBlobEntry(
            kind: SyncBlobEntry.kindFile,
            key: 'kelivo-file:///images/a.png',
            contentHash: 'h1',
            byteSize: 12,
          ),
        ],
        skillHashes: const {'writer': 'dirhash'},
      );
      final decoded = SyncDeltaBatch.decodeJson(batch.encodeJson());
      expect(decoded.assets.single.key, 'kelivo-file:///images/a.png');
      expect(decoded.assets.single.byteSize, 12);
      expect(decoded.skillHashes, {'writer': 'dirhash'});
    });

    test('a checkpoint round-trips pending blobs and skill baselines', () {
      final checkpoint = SyncCheckpoint(
        const {},
        pendingBlobs: const {
          'file\u0000kelivo-file:///images/a.png': SyncBlobEntry(
            kind: SyncBlobEntry.kindFile,
            key: 'kelivo-file:///images/a.png',
            contentHash: 'h1',
          ),
        },
        skillHashes: const {'writer': 'dirhash'},
      );
      final decoded = SyncCheckpoint.fromJson(checkpoint.toJson());
      expect(decoded.pendingBlobs.keys.single, contains('images/a.png'));
      expect(decoded.pendingBlobs.values.single.contentHash, 'h1');
      expect(decoded.skillHashes, {'writer': 'dirhash'});
      // A checkpoint written before slice 3 simply has neither map.
      final legacy = SyncCheckpoint.fromJson(const {'version': 1});
      expect(legacy.pendingBlobs, isEmpty);
      expect(legacy.skillHashes, isEmpty);
      expect(legacy.unappliedConversations, isEmpty);
      expect(legacy.unappliedBusiness, isFalse);
    });

    test('hello and checkpoint round-trip the deferred-apply report', () {
      // A device that could not apply what it received must be able to say so:
      // without it the peer reads the silence as a deletion.
      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 3,
        deviceId: 'd1',
        deviceName: 'one',
        platform: 'test',
        manifest: const SyncManifest({}),
        unappliedConversations: const ['conv-1', 'conv-2'],
        unappliedBusiness: true,
      );
      final decodedHello = SyncHello.fromJson(hello.toJson());
      expect(decodedHello.unappliedConversations, ['conv-1', 'conv-2']);
      expect(decodedHello.unappliedBusiness, isTrue);

      final checkpoint = SyncCheckpoint(
        const {},
        unappliedConversations: const ['conv-1'],
        unappliedBusiness: true,
      );
      final decoded = SyncCheckpoint.fromJson(checkpoint.toJson());
      expect(decoded.unappliedConversations, ['conv-1']);
      expect(decoded.unappliedBusiness, isTrue);
      // Both fields are omitted when there is nothing to report, so an
      // untouched checkpoint file stays the shape it always was.
      final quiet = SyncCheckpoint.fromJson(SyncCheckpoint(const {}).toJson());
      expect(quiet.unappliedConversations, isEmpty);
      expect(quiet.unappliedBusiness, isFalse);
    });

    test('a legacy workspace ledger reads back by the canonical key', () {
      // A checkpoint written before the identity existed spells the path the way
      // that device's disk did. Reading it raw would miss the ledger entry for
      // the same file walked as `bank/c001.md` — and a missed entry reads as
      // "never agreed", which re-transfers instead of deleting (#1161).
      const legacyJson = {
        'version': 1,
        'workspaceFiles': {
          'w1': {
            'bank/C001.md': [3, 100, 3, 140],
          },
        },
      };

      final legacy = SyncCheckpoint.fromJson(legacyJson);

      expect(legacy.workspaceFiles['w1']!.keys, ['bank/c001.md']);
      expect(legacy.workspaceFiles['w1']!['bank/c001.md']!.mine.size, 3);
      expect(legacy.workspaceFiles['w1']!['bank/c001.md']!.peer.mtimeMs, 140);

      // Writing is canonical from now on, so the folded checkpoint round-trips
      // unchanged rather than growing the legacy spelling back.
      final decoded = SyncCheckpoint.fromJson(legacy.toJson());
      expect(decoded.workspaceFiles['w1']!.keys, ['bank/c001.md']);
    });

    test('a legacy ledger with both spellings keeps one entry', () {
      // One file under two spellings: both cannot describe the bytes the ledger
      // is for. Without a local spelling to prefer at this layer, the choice is
      // deterministic (the lexicographically smaller spelling), never map order.
      final collided = SyncCheckpoint.fromJson(const {
        'version': 1,
        'workspaceFiles': {
          'w1': {
            'a.md': [1, 1, 1, 1],
            'A.md': [2, 2, 2, 2],
          },
        },
      });

      expect(collided.workspaceFiles['w1']!.keys, ['a.md']);
      expect(
        collided.workspaceFiles['w1']!['a.md']!.mine.size,
        2,
        reason: 'A.md sorts first, so its entry is the one kept',
      );
    });

    test('an apply acknowledgement round-trips what it deferred', () {
      final entry = SyncBlobEntry(
        kind: SyncBlobEntry.kindSkillDir,
        key: 'skill-1',
        contentHash: 'a' * 64,
      );
      final ack = SyncApplyAck(
        applied: 2,
        deferred: const {'conv-2'},
        businessDeferred: true,
        deferredSkills: const {'skill-1'},
        blobRequests: [entry],
      );
      final decoded = SyncApplyAck.fromJson(ack.toJson());
      expect(decoded.applied, 2);
      expect(decoded.deferred, {'conv-2'});
      expect(decoded.businessDeferred, isTrue);
      expect(decoded.deferredSkills, {'skill-1'});
      expect(decoded.blobRequests, [entry]);
      // Nothing deferred: the fields are absent, and both mean "confirmed".
      final empty = SyncApplyAck.fromJson(const {'applied': 0});
      expect(empty.deferred, isEmpty);
      expect(empty.businessDeferred, isFalse);
      expect(empty.deferredSkills, isEmpty);
      expect(empty.blobRequests, isEmpty);
      expect(
        SyncApplyAck(applied: 0).toJson().containsKey('blobRequests'),
        isFalse,
        reason: 'an empty ask is not a field',
      );
    });

    test(
      'a blob request list is peer input: bad entries drop, long ones cut',
      () {
        Map<String, dynamic> entry(String hash, {String kind = 'file'}) => {
          'k': kind,
          't': 'kelivo-file:///images/$hash.png',
          'h': hash,
          's': 4,
        };
        final good = 'b' * 64;
        final decoded = SyncApplyAck.fromJson({
          'applied': 0,
          'blobRequests': [
            entry(good),
            // Then, in order: a bare string, an unknown kind, an empty key, a
            // hash that is not a sha256, and a negative size. Each is one blob
            // that stays owed rather than a session that throws.
            'not-a-map',
            entry(good, kind: 'skill-dir-x'),
            {'k': 'file', 't': '', 'h': good, 's': 4},
            entry('c' * 63),
            {
              'k': 'file',
              't': 'kelivo-file:///images/x.png',
              'h': good,
              's': -1,
            },
          ],
        });
        expect(decoded.blobRequests, hasLength(1));
        expect(decoded.blobRequests.single.contentHash, good);

        // Past the session's bound the list is cut, not refused: what falls off
        // is asked for again next session.
        final long = SyncApplyAck.fromJson({
          'applied': 0,
          'blobRequests': [
            for (var i = 0; i < kMaxBlobRequestsPerSession + 10; i++)
              entry(i.toRadixString(16).padLeft(64, '0')),
          ],
        });
        expect(long.blobRequests, hasLength(kMaxBlobRequestsPerSession));
      },
    );

    test('a hello round-trips its announced deletions, digest and clock', () {
      // A deleted conversation is announced by name, by the digest both sides
      // last agreed on, and by the conversation row's clock: the digest tells a
      // deletion from a message edit, the clock from a row write that left the
      // messages untouched — which is what a restore from the recycle bin is.
      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 3,
        deviceId: 'd1',
        deviceName: 'one',
        platform: 'test',
        manifest: const SyncManifest({}),
        deletedConversations: const {
          'conv-1': SyncAnnouncedDeletion(digest: 'digest-a', updatedAtUs: 11),
          'conv-2': SyncAnnouncedDeletion(digest: 'digest-b', updatedAtUs: 22),
        },
      );
      final decoded = SyncHello.fromJson(hello.toJson());
      expect(decoded.deletedConversations, {
        'conv-1': const SyncAnnouncedDeletion(
          digest: 'digest-a',
          updatedAtUs: 11,
        ),
        'conv-2': const SyncAnnouncedDeletion(
          digest: 'digest-b',
          updatedAtUs: 22,
        ),
      });
      // A v7-shaped announcement — a bare digest, no clock — still parses. The
      // version gate refuses that pair; this keeps the refusal a gate verdict
      // rather than a parse error on the way to it.
      final legacy = SyncHello.fromJson({
        ...hello.toJson(),
        'deleted': {'conv-3': 'digest-c'},
      });
      expect(
        legacy.deletedConversations['conv-3'],
        const SyncAnnouncedDeletion(digest: 'digest-c'),
      );
      // Omitted when there is nothing to announce.
      final quiet = SyncHello.fromJson(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: 3,
          deviceId: 'd1',
          deviceName: 'one',
          platform: 'test',
          manifest: const SyncManifest({}),
        ).toJson(),
      );
      expect(quiet.deletedConversations, isEmpty);
    });

    test('hello announces the rows this device holds without offering', () {
      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 3,
        deviceId: 'd1',
        deviceName: 'one',
        platform: 'test',
        manifest: const SyncManifest({}),
        localOnly: const ['mcp_server_rows\u0000m1', 'mcp_server_rows\u0000m2'],
      );
      expect(SyncHello.fromJson(hello.toJson()).localOnly, hello.localOnly);
      // Omitted when nothing is held, like the epoch: a pair that shares
      // everything pays no bytes for the mechanism.
      final quiet = SyncHello.fromJson(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: 3,
          deviceId: 'd1',
          deviceName: 'one',
          platform: 'test',
          manifest: const SyncManifest({}),
        ).toJson(),
      );
      expect(quiet.localOnly, isEmpty);
    });
  });
}
