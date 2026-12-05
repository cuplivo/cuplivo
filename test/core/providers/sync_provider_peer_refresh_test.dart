// The peer list the panels draw is refreshed from the engine's own state
// callback — a session progress beat fires `unawaited(refreshPeers())` — so a
// refresh is a fire-and-forget UI update, not a job. A store that cannot be
// read at that moment (a directory being torn down, a volume gone) must not be
// read as "this device has no peers": the cards keep the list they have, the
// notification still happens, and the failure goes no further than the log.
// Otherwise the throw escapes as an unhandled async error, which lands against
// whatever test or frame is running when it does.

import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../services/sync/sync_test_support.dart';
import 'sync_provider_test_support.dart';

/// The real store with one switch: after it is set, every peer read fails the
/// way a directory disappearing does.
///
/// Everything else — the write path, the records, the provider's own refresh —
/// is the production code. A read failure cannot be produced by the filesystem
/// here: the store treats a vanished peers directory as an empty one by design
/// (see `SyncStore.listPeers`), and the provider's refresh is tested against
/// the store itself failing.
class _FailingPeerStore extends SyncStore {
  _FailingPeerStore(super.root);

  bool failReads = false;

  @override
  Future<List<SyncPeerRecord>> listPeers() {
    if (failReads) {
      return Future<List<SyncPeerRecord>>.error(
        const FileSystemException('the peers directory is gone'),
      );
    }
    return super.listPeers();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late _FailingPeerStore store;
  late SyncProviderHarness harness;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_peer_refresh_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakeSyncPathProvider(root.path);
    harness = SyncProviderHarness(
      root: root,
      label: 'refresh',
      storeFactory: (directory) => store = _FailingPeerStore(directory),
    );
    await harness.setUp();
  });

  tearDown(() async {
    await harness.dispose();
    PathProviderPlatform.instance = previousPathProvider;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('a refresh that cannot read the store keeps the cards it has', () async {
    final peer = testPeerRecord(deviceId: testDeviceId(12), name: 'laptop');
    await store.savePeer(peer);
    await harness.provider.refreshPeers();
    expect(harness.provider.peers.single.deviceId, peer.deviceId);

    var notifications = 0;
    harness.provider.addListener(() => notifications++);
    store.failReads = true;

    // Fire-and-forget, exactly as [SyncProvider._onEngineStateChanged] runs
    // it: nothing awaits the future, so a throw would reach the zone.
    Object? unhandled;
    await runZonedGuarded(() async {
      unawaited(harness.provider.refreshPeers());
      await Future<void>.delayed(Duration.zero);
    }, (error, stack) => unhandled = error);

    expect(unhandled, isNull, reason: 'a refresh must not throw');
    expect(
      harness.provider.peers.single.deviceId,
      peer.deviceId,
      reason: 'an unreadable store is not an empty one',
    );
    expect(
      notifications,
      1,
      reason: 'the refresh still notifies, so the panel repaints',
    );
  });

  test('a refresh recovers when the store answers again', () async {
    final peer = testPeerRecord(deviceId: testDeviceId(13), name: 'phone');
    await store.savePeer(peer);
    await harness.provider.refreshPeers();

    store.failReads = true;
    await harness.provider.refreshPeers();
    expect(harness.provider.peers, hasLength(1));
    expect(harness.provider.peers.single.deviceId, peer.deviceId);

    store.failReads = false;
    await harness.provider.refreshPeers();
    expect(harness.provider.peers, hasLength(1));
    expect(harness.provider.peers.single.deviceId, peer.deviceId);
  });
}
