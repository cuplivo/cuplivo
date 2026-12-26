// Presence is two measurements, and the panel's two surfaces read one each:
//
// * the online dot is an authenticated `POST /sync/ping` over the peer's
//   tailcat address — reachable *and* still paired. A `ping_busy` is forgiven
//   (it is the peer's load, not the peer), a 401 still proves the peer is there,
//   and it takes two consecutive misses to darken a dot that was green, because
//   a tunnel that is still traversing NAT can lose one race.
// * the path chip is the tunnel's own `discoPing` — direct or relayed and the
//   round trip. A single failed measurement keeps the last reading while it is
//   younger than its TTL (`kSyncPathReadingTtl`): a tunnel that loses one
//   `discoPing` while it re-traverses NAT is not a different path, and a chip
//   that blinks away every ten seconds reads as "no path at all". Past the TTL
//   it is dropped, because a figure that old is not a current figure either.
//
// The peers are seeded into the store instead of being paired, because pairing
// is covered by its own file: here the subject is what a tick does with a peer
// that is already in the record.

import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/sync/sync_admission.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/sync_transport.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../services/sync/sync_test_support.dart';
import 'sync_provider_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late SyncProviderHarness harness;
  late SyncPeerRecord peer;
  late LoopbackPeerServer server;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_presence_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakeSyncPathProvider(root.path);
    harness = SyncProviderHarness(root: root, label: 'presence', hasKeys: true);
    await harness.setUp();
    peer = testPeerRecord(
      deviceId: testDeviceId(11),
      address: testTailcatAddress('peer'),
    );
    await harness.seedPeer(peer);
    server = await LoopbackPeerServer.start();
    harness.service.reach(peer.address, server.port);
  });

  tearDown(() async {
    await server.close();
    await harness.dispose();
    PathProviderPlatform.instance = previousPathProvider;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('an answered ping and the measured path light the card', () async {
    await harness.provider.refreshPresence();

    expect(harness.provider.isPeerOnline(peer.deviceId), isTrue);
    expect(
      harness.provider.peerPresenceSource(peer.deviceId),
      PresenceSource.probe,
      reason: 'the dot follows the last thing that saw the peer',
    );
    final path = harness.provider.peerPath(peer.deviceId);
    expect(path, isNotNull);
    expect(path!.isDirect, isTrue);
    expect(path.latencyMs, 12);
    expect(path.relayRegion, isNull);
    expect(harness.service.transport.lastProbedAddress, peer.address);
  });

  test('a stalled path does not delay or duplicate heartbeats', () async {
    final gate = Completer<void>();
    final transport = harness.service.transport;
    transport.pathGate = gate.future;
    final ports = <int>[];
    server.onRequest = (request) async {
      ports.add(request.connectionInfo!.remotePort);
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    };
    final provider = harness.provider;
    final first = provider.refreshPresence();
    expect(provider.checkingPresence(peer.deviceId), isTrue);
    try {
      await waitUntil(
        () async => provider.isPeerOnline(peer.deviceId),
        what: 'ping published before the blocked path',
      );
      expect(provider.peerPath(peer.deviceId), isNull);
      final second = provider.refreshPresence();
      await waitUntil(
        () async => ports.length == 2,
        what: 'next ping while the same path is pending',
      );
      expect(ports.toSet(), hasLength(1));
      expect(transport.probeCount, 1);
      gate.complete();
      await second;
    } finally {
      if (!gate.isCompleted) gate.complete();
      await first;
    }
    expect(provider.peerPath(peer.deviceId), isNotNull);
  });

  test('a late path cannot restore an unpaired card', () async {
    final gate = Completer<void>();
    harness.service.transport.pathGate = gate.future;
    final provider = harness.provider;
    final pending = provider.refreshPresence();
    try {
      await waitUntil(
        () async => provider.isPeerOnline(peer.deviceId),
        what: 'ping answered while path is pending',
      );
      await provider.unpair(peer.deviceId);
    } finally {
      gate.complete();
      await pending;
    }
    expect(provider.peerPath(peer.deviceId), isNull);
    expect(provider.isPeerOnline(peer.deviceId), isFalse);
  });

  test('one slow peer does not hold back another card', () async {
    final slow = await LoopbackPeerServer.start();
    addTearDown(slow.close);
    final other = testPeerRecord(
      deviceId: testDeviceId(12),
      address: testTailcatAddress('slow'),
    );
    await harness.seedPeer(other);
    harness.service.reach(other.address, slow.port);
    final gate = Completer<void>();
    slow.onRequest = (request) async {
      await gate.future;
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    };
    final provider = harness.provider;
    final pending = provider.refreshPresence();
    try {
      await waitUntil(
        () async =>
            provider.isPeerOnline(peer.deviceId) &&
            provider.peerPath(other.deviceId) != null,
        what: 'fast card and slow peer path before delayed ping',
      );
      expect(provider.checkingPresence(other.deviceId), isTrue);
    } finally {
      gate.complete();
      await pending;
    }
    expect(provider.isPeerOnline(other.deviceId), isTrue);
  });

  test('a relayed path is the chip, with the relay named', () async {
    harness.service.transport.pathFor = (address) => const SyncTunnelPath(
      isDirect: false,
      latencyMs: 48,
      relayRegion: 'nyc',
    );
    await harness.provider.refreshPresence();

    final path = harness.provider.peerPath(peer.deviceId);
    expect(path, isNotNull);
    expect(path!.isDirect, isFalse);
    expect(path.relayRegion, 'nyc');
    expect(path.latencyMs, 48);
  });

  test(
    'a failed path probe keeps the last reading until it outlives its TTL',
    () async {
      var clock = DateTime(2026, 12, 10, 9);
      harness.now = () => clock;
      await harness.provider.refreshPresence();
      expect(harness.provider.peerPath(peer.deviceId), isNotNull);

      // The ping still answers; only the tunnel's own measurement fails.
      harness.service.transport.probeError = StateError('no path');

      clock = clock.add(kSyncPathReadingTtl - const Duration(seconds: 5));
      await harness.provider.refreshPresence();
      expect(
        harness.provider.peerPath(peer.deviceId),
        isNotNull,
        reason:
            'one lost measurement inside the TTL is not a different path — '
            'the chip keeps the reading it had',
      );

      clock = clock.add(const Duration(seconds: 10));
      await harness.provider.refreshPresence();
      expect(
        harness.provider.peerPath(peer.deviceId),
        isNull,
        reason: 'a reading past its TTL is a stale figure, not a current one',
      );
      expect(
        harness.provider.isPeerOnline(peer.deviceId),
        isTrue,
        reason: 'the dot is the ping, and the ping answered',
      );
    },
  );

  test('a busy listener is forgiven, not reported as offline', () async {
    await harness.provider.refreshPresence();
    expect(harness.provider.isPeerOnline(peer.deviceId), isTrue);

    // 503 `ping_busy`: the peer answered and said "not now". Its load is not
    // its reachability, so nothing here may darken the dot.
    server.onRequest = LoopbackPeerServer.jsonError(503, 'ping_busy');
    await harness.provider.refreshPresence();

    expect(harness.provider.isPeerOnline(peer.deviceId), isTrue);
  });

  test('a 401 is an answer: the peer is there, the pairing is gone', () async {
    // Reachability and permission to sync have separate answers.
    server.onRequest = LoopbackPeerServer.jsonError(401, 'not_paired');
    await harness.provider.refreshPresence();

    expect(harness.provider.isPeerOnline(peer.deviceId), isTrue);
    expect(harness.provider.pairingConfirmed(peer.deviceId), isFalse);
    server.onRequest = LoopbackPeerServer.jsonError(503, 'ping_busy');
    await harness.provider.refreshPresence();
    expect(harness.provider.pairingConfirmed(peer.deviceId), isFalse);
    server.onRequest = null;
    await harness.provider.refreshPresence();
    expect(harness.provider.pairingConfirmed(peer.deviceId), isTrue);
  });

  test('two misses in a row darken the dot; one miss does not', () async {
    await harness.provider.refreshPresence();
    expect(harness.provider.isPeerOnline(peer.deviceId), isTrue);

    // The peer goes away: its listener closes and the tunnel cannot be
    // measured either.
    await server.close();
    harness.service.transport.probeError = StateError('no path');

    await harness.provider.refreshPresence();
    expect(
      harness.provider.isPeerOnline(peer.deviceId),
      isTrue,
      reason:
          'one lost race is not a verdict — a dot that flickers is worse '
          'than one tick stale',
    );

    await harness.provider.refreshPresence();
    expect(harness.provider.isPeerOnline(peer.deviceId), isFalse);
    expect(
      harness.provider.peerPresenceSource(peer.deviceId),
      PresenceSource.unknown,
    );
    expect(
      harness.provider.peerPath(peer.deviceId),
      isNotNull,
      reason:
          'the dot has its own rule; the chip keeps a reading inside its TTL',
    );
  });

  test('a peer mid-session is not probed', () async {
    final before = harness.service.transport.probeCount;
    final engine = harness.provider.engine!;
    // A session this device *answers* is exactly the half the provider used to
    // know nothing about: install one through the production hello handler and
    // assert the derived busy state, not a set the test wrote itself.
    await engine.handleHello(
      peer.deviceId,
      SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: engine.dataPlane.schemaVersion,
        deviceId: peer.deviceId,
        deviceName: peer.name,
        platform: peer.platform,
        manifest: const SyncManifest(<String, SyncManifestEntry>{}),
      ),
      admission: SyncAdmission(budget: const Duration(minutes: 1)),
    );
    expect(harness.provider.progressFor(peer.deviceId), isNotNull);
    expect(harness.provider.busyDeviceIds, contains(peer.deviceId));

    await harness.provider.refreshPresence();

    expect(
      harness.service.transport.probeCount,
      before,
      reason: 'a session in flight files the verdict; the probe would race it',
    );
    expect(harness.provider.peerPath(peer.deviceId), isNull);

    // Ending it clears both the progress entry and the derived busy state.
    await engine.cancelSession(peer.deviceId);
    expect(harness.provider.progressFor(peer.deviceId), isNull);
    expect(harness.provider.busyDeviceIds, isNot(contains(peer.deviceId)));
  });

  test('a stopped provider does not measure anything', () async {
    await harness.provider.stop();
    final before = harness.service.transport.probeCount;

    await harness.provider.refreshPresence();

    expect(harness.service.transport.probeCount, before);
  });

  test(
    'an answered session measures the path at once, not on the next tick',
    () async {
      // The answering side starts nothing, so the presence tick is its only
      // clock — and the tick is ten seconds away. A session that just exchanged
      // bytes with the peer is the strongest moment there is to measure the path
      // it crossed on, so the session's own end files the verdict *and* kicks
      // the probe; waiting for the tick left the chip blank right after a sync.
      final answering = SyncProviderHarness(
        root: root,
        label: 'answering',
        autoStart: false,
      );
      final dialing = SyncProviderHarness(
        root: root,
        label: 'dialing',
        autoStart: false,
      );
      await answering.setUp();
      await dialing.setUp();
      addTearDown(answering.dispose);
      addTearDown(dialing.dispose);
      await answering.provider.ensureListening();
      await dialing.provider.ensureListening();
      answering.connect(dialing);

      final pin = answering.provider.openPairing()!;
      final outcome = await dialing.provider.pairWithAddress(
        address: answering.service.address!,
        pin: pin,
      );
      expect(outcome.success, isTrue, reason: outcome.errorDetail ?? '');
      final dialingId = dialing.provider.deviceId!;

      // The pairing kicks the first round; when it ends, the answering side must
      // already be measuring — well inside one presence tick.
      await waitUntil(
        () async => answering.provider.peerPath(dialingId) != null,
        timeout: const Duration(seconds: 5),
        what: 'the answering side measured the path when its session ended',
      );
    },
  );

  test('unpairing a peer takes its dot and path with it', () async {
    await harness.provider.refreshPresence();
    expect(harness.provider.isPeerOnline(peer.deviceId), isTrue);
    expect(harness.provider.peerPath(peer.deviceId), isNotNull);

    await harness.provider.unpair(peer.deviceId);

    expect(harness.provider.peers, isEmpty);
    expect(harness.provider.isPeerOnline(peer.deviceId), isFalse);
    expect(harness.provider.peerPath(peer.deviceId), isNull);
  });
}
