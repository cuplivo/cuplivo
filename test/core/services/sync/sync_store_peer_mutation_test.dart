import 'dart:io';

import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_test_support.dart';

/// `SyncStore.mutatePeer` is the one merge path for a peer record. Two owners
/// write it concurrently — the panel (a rename) and a session (`lastSyncedAt`,
/// `lastReport`) — and a whole-record write from a copy read earlier drops
/// whatever the other one wrote.
///
/// The record now holds one tailcat address rather than an endpoint set, but
/// the merge rule and its write chain are unchanged.
void main() {
  late Directory root;
  late SyncStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_sync_store_peer_');
    store = SyncStore(root);
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  final peerId = testDeviceId(1);
  SyncPeerRecord record() => testPeerRecord(deviceId: peerId, name: 'Peer');

  test('two writers of one record both land', () async {
    await store.savePeer(record());

    // Issued together and not awaited in between: each mutation reads the
    // record inside its own section, so neither can overwrite the other's
    // field with a copy taken before it.
    final rename = store.mutatePeer(peerId, (peer) {
      peer.customName = 'renamed';
      return true;
    });
    final outcome = store.mutatePeer(peerId, (peer) {
      peer.lastSyncedAt = DateTime.now();
      peer.lastReport = const SyncPeerReport(success: true);
      return true;
    });
    await Future.wait([rename, outcome]);

    final after = (await store.readPeer(peerId))!;
    expect(after.customName, 'renamed');
    expect(after.lastSyncedAt, isNotNull);
    expect(after.lastReport?.success, isTrue);
  });

  test('a mutation that changes nothing does not rewrite the record', () async {
    final file = File(
      '${root.path}${Platform.pathSeparator}peers'
      '${Platform.pathSeparator}$peerId.json',
    );
    await store.savePeer(record());
    final before = await file.readAsBytes();

    // The callback says "nothing changed" after touching the copy it was given:
    // the record is not written, so the change is discarded rather than saved —
    // which is what keeps a no-op probe round from moving a stamp it did not
    // measure.
    final kept = await store.mutatePeer(peerId, (peer) {
      peer.customName = 'discarded';
      return false;
    });

    expect(kept, isNotNull);
    expect(await file.readAsBytes(), before);
    expect((await store.readPeer(peerId))!.customName, isNull);
  });

  test('an absent record is not created by a mutation', () async {
    final created = await store.mutatePeer(testDeviceId(9), (peer) {
      peer.customName = 'x';
      return true;
    });

    expect(created, isNull);
    expect(await store.readPeer(testDeviceId(9)), isNull);
  });

  test('a failed mutation does not block the next one', () async {
    await store.savePeer(record());

    await expectLater(
      store.mutatePeer(peerId, (peer) => throw StateError('write blew up')),
      throwsA(isA<StateError>()),
    );
    final after = await store.mutatePeer(peerId, (peer) {
      peer.customName = 'after-the-failure';
      return true;
    });

    expect(after?.customName, 'after-the-failure');
    expect((await store.readPeer(peerId))!.customName, 'after-the-failure');
  });

  test('a pairing write and a session mutation of one peer both land', () async {
    // Pairing writes the record whole (`savePeer` — the record's *origin*), and
    // it happens on its own lane, so it can be in flight beside a session that
    // is mutating the same record. Both go through one temporary path, and the
    // loser's rename is what Windows refuses — the record on disk kept the OLD
    // secret while memory held the new one, a paired device that answers 401
    // after the next launch.
    await store.savePeer(record());
    for (var round = 0; round < 40; round++) {
      final rePaired = testPeerRecord(
        deviceId: peerId,
        name: 'Peer',
        secret: 'secret-$round',
      );
      final pairing = store.savePeer(rePaired);
      final session = store.mutatePeer(peerId, (peer) {
        peer.lastSyncedAt = DateTime.now();
        return true;
      });
      // Neither may throw: a refusal here is a pairing answered 500 after the
      // PIN was spent, or a session that ends on a 500 after its checkpoint.
      await Future.wait([pairing, session]);

      final after = (await store.readPeer(peerId))!;
      expect(
        after.secret,
        'secret-$round',
        reason: 'the pairing record is what the listener authenticates with',
      );
      expect(after.lastSyncedAt, isNotNull, reason: 'the session write landed');
    }
  });

  test('a mutation issued after the pairing wins the field it set', () async {
    // The chain decides the order, so a mutation queued behind a pairing reads
    // what the pairing wrote — which is the point of reading inside the section.
    await store.savePeer(record());
    final pairing = store.savePeer(
      testPeerRecord(deviceId: peerId, name: 'Peer', secret: 'rotated'),
    );
    final session = store.mutatePeer(peerId, (peer) {
      peer.customName = 'named-later';
      return true;
    });
    await Future.wait([pairing, session]);

    final after = (await store.readPeer(peerId))!;
    expect(after.secret, 'rotated');
    expect(after.customName, 'named-later');
  });

  test(
    'a revocation queued after a session mutation still removes the record',
    () async {
      // The two are in one chain, so the delete cannot interleave with the
      // mutation and a write that started before it cannot re-create the file
      // afterwards.
      await store.savePeer(record());
      final session = store.mutatePeer(peerId, (peer) {
        peer.lastSyncedAt = DateTime.now();
        return true;
      });
      final revocation = store.deletePeer(peerId);
      await Future.wait([session, revocation]);

      expect(await store.readPeer(peerId), isNull);
    },
  );

  test('a peer save and delete wait out a reader holding the record', () async {
    // Windows refuses to delete a file another handle has open (errno 32) and
    // refuses to rename onto it (errno 5), so a panel refresh or a probe still
    // reading the record makes a pairing write and a revocation fail instead of
    // waiting for it. The per-peer chain orders writers, not readers. POSIX
    // removes an open file, so the same test passes there without reaching the
    // retry.
    await store.savePeer(record());
    final file = File(
      '${root.path}${Platform.pathSeparator}peers'
      '${Platform.pathSeparator}$peerId.json',
    );
    final reader = await file.open(mode: FileMode.read);
    final pairing = store.savePeer(
      testPeerRecord(deviceId: peerId, name: 'Peer', secret: 'rotated'),
    );
    final revocation = store.deletePeer(peerId);
    // Let both reach the held handle before releasing it. The assertions are
    // that neither throws and that absence is the end state.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await reader.close();
    await Future.wait([pairing, revocation]);

    expect(await store.readPeer(peerId), isNull);
  });

  test('a pairing write can rotate the address the session dials', () async {
    // Re-pairing overwrites the record whole (one peer is one address), so the
    // address a session reads has to be the one the last pairing stored.
    final oldAddress = testTailcatAddress('old');
    final newAddress = testTailcatAddress('new');
    final original = record();
    final first = SyncPeerRecord(
      deviceId: original.deviceId,
      secret: original.secret,
      address: oldAddress,
      name: original.name,
      platform: original.platform,
    );
    await store.savePeer(first);
    expect((await store.readPeer(peerId))!.hasAddress(oldAddress), isTrue);

    final rePaired = SyncPeerRecord(
      deviceId: original.deviceId,
      secret: 're-paired-secret',
      address: newAddress,
      name: original.name,
      platform: original.platform,
    );
    await store.savePeer(rePaired);

    final after = (await store.readPeer(peerId))!;
    expect(after.hasAddress(newAddress), isTrue);
    expect(after.hasAddress(oldAddress), isFalse);
    expect(after.secret, 're-paired-secret');
  });
}
