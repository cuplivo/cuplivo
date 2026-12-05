// Pairing is the one moment two devices agree on a capability, and the provider
// is where that ceremony meets the app: it mints/boots the listener on demand,
// advertises this device's address in the request, persists the peer record,
// kicks the first sync, and maps every refusal onto a line the form can render.
//
// The two devices here are two real providers with two real engines over
// loopback sockets — the tunnel is the only fake — so the pair answer, the
// persisted records, the first session and the unpair revocation all cross the
// production router.

import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/sync/tailcat_pair_qr.dart';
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
  late SyncProviderHarness a;
  late SyncProviderHarness b;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_pairing_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakeSyncPathProvider(root.path);
    a = SyncProviderHarness(root: root, label: 'a');
    b = SyncProviderHarness(root: root, label: 'b');
    await a.setUp();
    await b.setUp();
    // A first-time device starts down; opening the panel / pairing dialog is
    // the opt-in, and a pairing request needs a listener to advertise.
    await a.provider.ensureListening();
    await b.provider.ensureListening();
    a.connect(b);
  });

  tearDown(() async {
    await a.dispose();
    await b.dispose();
    PathProviderPlatform.instance = previousPathProvider;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  Future<String> pairFromA() async {
    final pin = b.provider.openPairing();
    expect(pin, isNotNull, reason: 'b is listening with a pairing window');
    expect(RegExp(r'^\d{6}$').hasMatch(pin!), isTrue);
    final outcome = await a.provider.pairWithAddress(
      address: b.service.address!,
      pin: pin,
    );
    expect(outcome.success, isTrue, reason: outcome.errorDetail ?? '');
    return pin;
  }

  test('pairing writes both records and kicks the first sync', () async {
    await pairFromA();

    // The initiator writes the record from the answer; the responder writes it
    // from the request. Both have to end up in the panel's list.
    await waitUntil(
      () async =>
          a.provider.peers.any(
            (peer) => peer.deviceId == b.provider.deviceId,
          ) &&
          b.provider.peers.any((peer) => peer.deviceId == a.provider.deviceId),
      what: 'both sides list the pairing',
    );
    expect(a.provider.peers.single.address, b.service.address);
    expect(b.provider.peers.single.address, a.service.address);
    expect(a.provider.peers.single.secret, isNotEmpty);

    // Pairing proved reachability, so the provider starts the first session
    // without waiting for a resume: the card's "last synced" fills in.
    await waitUntil(
      () async => a.provider.peers.single.lastSyncedAt != null,
      what: 'the post-pairing round recorded a successful sync',
    );
    expect(a.provider.peers.single.lastReport?.success, isTrue);
  });

  test('a manual round from the provider records its report', () async {
    await pairFromA();
    await waitUntil(
      () async =>
          a.provider.peers.isNotEmpty &&
          a.provider.peers.single.lastSyncedAt != null,
      what: 'the post-pairing round finished',
    );
    final peerId = b.provider.deviceId!;

    final report = await a.provider.syncNow(peerId);

    expect(report, isNotNull);
    expect(report!.success, isTrue, reason: report.summary);
    expect(a.provider.lastReport?.success, isTrue);
    expect(a.provider.busyDeviceIds, isEmpty);
  });

  test('a wrong PIN is an invalid PIN, and the window stays open', () async {
    final pin = b.provider.openPairing()!;
    final wrong = pin == '000000' ? '000001' : '000000';

    final outcome = await a.provider.pairWithAddress(
      address: b.service.address!,
      pin: wrong,
    );

    expect(outcome.success, isFalse);
    expect(outcome.errorCode, 'invalid_pin');
    // One mistyped code is not a verdict on the window: the user can retry.
    expect(b.provider.isPairingOpen, isTrue);
    expect(a.provider.peers, isEmpty);
  });

  test('a code pasted as a QR carries the same pairing', () async {
    final pin = b.provider.openPairing()!;
    final payload = TailcatPairQrPayload(
      deviceId: b.provider.deviceId!,
      name: 'b',
      address: b.service.address!,
      pin: pin,
    );

    final first = await a.provider.pairWithQr(payload);

    expect(first.outcome.success, isTrue);
    expect(
      first.wasKnownPeer,
      isFalse,
      reason: 'the first scan of a device is not a re-pair',
    );
    await waitUntil(
      () async => a.provider.peers.length == 1,
      what: 'the scanned pairing landed',
    );
    final firstSecret = a.provider.peers.single.secret;

    // Re-scanning is the repair: the address is refreshed and the per-peer
    // secret rotated, and the provider says so.
    final secondPin = b.provider.openPairing()!;
    final second = await a.provider.pairWithQr(
      TailcatPairQrPayload(
        deviceId: b.provider.deviceId!,
        name: 'b',
        address: b.service.address!,
        pin: secondPin,
      ),
    );

    expect(second.outcome.success, isTrue);
    expect(second.wasKnownPeer, isTrue);
    await waitUntil(
      () async => a.provider.peers.single.secret != firstSecret,
      what: 're-pairing rotated the per-peer secret',
    );
    expect(a.provider.peers.length, 1);
  });

  test('a scanned code answered by another device is not a pairing', () async {
    final pin = b.provider.openPairing()!;
    final outcome = await a.provider.pairWithAddress(
      address: b.service.address!,
      pin: pin,
      // The code named a different device than the address answered as.
      expectedDeviceId: testDeviceId(77),
    );

    expect(outcome.success, isFalse);
    expect(outcome.errorCode, 'unknown');
    expect(outcome.errorDetail, 'pair_identity_mismatch');
    expect(a.provider.peers, isEmpty);
  });

  test('an address that is not a tailcat address never dials', () async {
    final startCalls = a.service.startCalls;

    final outcome = await a.provider.pairWithAddress(
      address: '192.168.1.5:9527',
      pin: '123456',
    );

    expect(outcome.success, isFalse);
    expect(outcome.errorCode, 'invalid_remote_address');
    expect(
      a.service.startCalls,
      startCalls,
      reason: 'the address is rejected before the listener is touched',
    );
  });

  test(
    'a listener that could not start is this device, not the peer',
    () async {
      final failing = SyncProviderHarness(root: root, label: 'no-listener');
      await failing.setUp();
      failing.service.failStartReason = 'relay unreachable';
      addTearDown(failing.dispose);
      // The setup start already ran and failed; a pairing attempt retries it.
      await failing.provider.start();
      expect(failing.provider.started, isFalse);
      expect(failing.provider.startError, contains('relay unreachable'));

      final outcome = await failing.provider.pairWithAddress(
        address: testTailcatAddress('peer'),
        pin: '123456',
      );

      expect(outcome.success, isFalse);
      expect(outcome.errorCode, 'remote_unavailable');
      expect(outcome.errorDetail, contains('relay unreachable'));
    },
  );

  test('a rename survives a re-pairing', () async {
    await pairFromA();
    await waitUntil(
      () async => a.provider.peers.length == 1,
      what: 'the pairing record landed',
    );
    final peerId = b.provider.deviceId!;

    await a.provider.renamePeer(peerId, 'Studio desktop');
    expect(a.provider.peers.single.displayName, 'Studio desktop');

    // Re-pairing rotates the secret and refreshes the address; the name the
    // user chose is a local fact about the peer, not a property of the pairing.
    await pairFromA();

    expect(a.provider.peers.single.customName, 'Studio desktop');
    expect(a.provider.peers.single.displayName, 'Studio desktop');
  });

  test('an empty rename keeps the current name', () async {
    await pairFromA();
    await waitUntil(
      () async => a.provider.peers.length == 1,
      what: 'the pairing record landed',
    );
    final peerId = b.provider.deviceId!;
    await a.provider.renamePeer(peerId, 'Studio desktop');

    await a.provider.renamePeer(peerId, '   ');

    expect(a.provider.peers.single.displayName, 'Studio desktop');
  });

  test(
    'resetting the key unpairs every device and rotates the address',
    () async {
      await pairFromA();
      await waitUntil(
        () async => a.provider.peers.isNotEmpty,
        what: 'the pairing record landed',
      );
      final oldAddress = a.provider.remoteAddress;
      expect(oldAddress, isNotNull);

      await a.provider.resetKeys();

      expect(a.service.resetKeysCalls, 1);
      expect(a.provider.peers, isEmpty);
      expect(a.provider.started, isTrue);
      expect(
        a.provider.remoteAddress,
        isNot(oldAddress),
        reason: 'the address names the new keys; the old capability is dead',
      );
      // The listener really came back on the new address.
      expect(await listenerAnswers(a.service.port!), isTrue);
    },
  );

  test(
    'a reset that cannot restart reports the failure and can be retried',
    () async {
      await pairFromA();
      // Let the pair's first session settle before touching the keys: its
      // record write would otherwise still be in flight when the retry start
      // reads the store, and that race is not what this test is about.
      await waitUntil(() async {
        final peers = a.provider.peers;
        return peers.isNotEmpty && peers.single.lastSyncedAt != null;
      }, what: 'the post-pairing round finished');

      // The fake fails the restart after stop, the shape of a relay that is
      // unreachable after the key file was already removed.
      a.service.failStartReason = 'relay unreachable';
      await expectLater(
        a.provider.resetKeys(),
        throwsA(isA<StateError>()),
        reason: 'the reset has to fail loudly, not report success',
      );

      expect(a.provider.started, isFalse);
      expect(a.provider.startError, contains('relay unreachable'));
      expect(
        a.provider.peers,
        isNotEmpty,
        reason: 'a rotation that never reached a new address does not unpair',
      );

      // The finally in resetKeys clears the in-flight marker even on this path:
      // a later start must actually run rather than return early forever.
      a.service.failStartReason = null;
      await a.provider.start();

      expect(a.provider.started, isTrue);
      expect(a.provider.startError, isNull);
      expect(a.provider.peers, isNotEmpty);
    },
  );

  test('a stop during a reset does not wedge later starts', () async {
    await pairFromA();
    await waitUntil(
      () async => a.provider.peers.isNotEmpty,
      what: 'the pairing record landed',
    );

    final gate = Completer<void>();
    a.service.resetGate = gate;
    final reset = a.provider.resetKeys();
    await waitUntil(
      () async => a.service.resetKeysCalls == 1 && !a.service.isRunning,
      what: 'the reset is waiting between stop and start',
    );

    // A stop in that window owns the service cycle and bumps the generation.
    // The reset's finally must still clear the in-flight marker, or every
    // later start returns early forever.
    await a.provider.stop();
    gate.complete();
    await reset;

    a.service.resetGate = null;
    await a.provider.start();

    expect(a.provider.started, isTrue);
  });

  test(
    'unpairing removes the record here and, best effort, over there',
    () async {
      await pairFromA();
      await waitUntil(
        () async => a.provider.peers.isNotEmpty && b.provider.peers.isNotEmpty,
        what: 'both sides listed the pairing',
      );
      final peerId = b.provider.deviceId!;

      await a.provider.unpair(peerId);

      expect(a.provider.peers, isEmpty);
      // The revoke notice is fire-and-forget; b drops its record for a when it
      // lands, so the fallback (b's next session refuses as `not_paired`) is not
      // the only path.
      await waitUntil(
        () async => b.provider.peers.isEmpty,
        what: 'the peer revoked its side of the pairing',
      );
    },
  );
}
