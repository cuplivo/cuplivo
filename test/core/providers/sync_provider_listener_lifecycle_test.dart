// The tailcat listener belongs to the running process, not to a window (#1036).
//
// Two invariants a regression broke once, and the repair paths that keep them
// true:
//
// * an exit *flush* drains writes and leaves the listener up — the window
//   hiding to the tray is not proof the process is going away (`stop` is
//   registered with `AppShutdown`, not `AppExitFlush`);
// * a listener that is down can be started again by the moments the app is
//   usable again (a resume, the panel opening, the pairing dialog), and a start
//   requested twice joins the first instead of binding twice.
//
// A third rule is at the launch edge: a device that has never paired keeps its
// listener down — minting keys and joining a relay is the user's opt-in, and
// opening the panel or scanning a code is where that opt-in happens.

import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/app_exit_flush.dart';
import 'package:flutter/widgets.dart';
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

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_listener_life_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakeSyncPathProvider(root.path);
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPathProvider;
    AppExitFlush.debugReset();
    AppShutdown.debugReset();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('a device that has never paired stays down at launch', () async {
    final harness = SyncProviderHarness(root: root, label: 'fresh');
    await harness.setUp();
    addTearDown(harness.dispose);

    // `start()` ran: it resolved the identity and built the service, and asked
    // whether this device ever started tailcat. It did not mint keys or join a
    // relay for an app that has not opted into sync.
    expect(harness.provider.started, isFalse);
    expect(harness.provider.starting, isFalse);
    expect(harness.provider.startError, isNull);
    expect(harness.service.hasIdentityCalls, 1);
    expect(harness.service.startCalls, 0);
    expect(harness.provider.remoteAddress, isNull);
  });

  test('a device with keys is listening from launch', () async {
    final harness = SyncProviderHarness(
      root: root,
      label: 'paired',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);

    expect(harness.provider.started, isTrue);
    expect(harness.provider.remoteAddress, isNotNull);
    expect(harness.service.startCalls, 1);
    expect(await listenerAnswers(harness.service.port!), isTrue);
    // The engine advertises this address in every pairing request and dials
    // peers through the service's transport; both come from the running epoch.
    expect(
      harness.provider.engine!.localAddress,
      harness.provider.remoteAddress,
    );
  });

  test('an exit flush leaves the listener running', () async {
    final harness = SyncProviderHarness(
      root: root,
      label: 'flush',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);
    final address = harness.provider.remoteAddress;
    expect(harness.provider.started, isTrue);

    // Exactly what `AppLifecycleListener.onExitRequested` runs for a close that
    // only hides the window.
    await AppExitFlush.flushAll();

    expect(
      harness.provider.started,
      isTrue,
      reason: 'a flush drains writes; it must not tear the listener down',
    );
    expect(harness.provider.remoteAddress, address);
    expect(harness.service.stopCalls, 0);
    expect(await listenerAnswers(harness.service.port!), isTrue);
  });

  test('opening the panel brings a first-time device up', () async {
    // The panel is where the pairing QR is opened; that is the user's opt-in,
    // so unlike the launch path it is allowed to mint the keys.
    final harness = SyncProviderHarness(root: root, label: 'panel-first');
    await harness.setUp();
    addTearDown(harness.dispose);
    expect(harness.provider.started, isFalse);

    await harness.provider.ensureListening();

    expect(harness.provider.started, isTrue);
    expect(harness.service.startCalls, 1);
    expect(harness.provider.remoteAddress, isNotNull);
  });

  test(
    'ensureListening does not start a listener that is already up',
    () async {
      final harness = SyncProviderHarness(
        root: root,
        label: 'ensure',
        hasKeys: true,
      );
      await harness.setUp();
      addTearDown(harness.dispose);
      expect(harness.service.startCalls, 1);

      await harness.provider.ensureListening();
      await harness.provider.ensureListening();

      expect(harness.service.startCalls, 1);
      expect(harness.provider.started, isTrue);
    },
  );

  test('the listener can be started again after a stop', () async {
    final harness = SyncProviderHarness(
      root: root,
      label: 'restart',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);
    expect(harness.provider.started, isTrue);

    await harness.provider.stop();
    expect(harness.provider.started, isFalse);
    expect(harness.provider.remoteAddress, isNull);
    expect(harness.provider.engine, isNull);
    expect(harness.service.stopCalls, 1);

    await harness.provider.start();

    expect(
      harness.provider.started,
      isTrue,
      reason: 'a real stop must not make the provider unstartable forever',
    );
    expect(harness.provider.remoteAddress, isNotNull);
    expect(harness.service.startCalls, 2);
    expect(await listenerAnswers(harness.service.port!), isTrue);
  });

  test('a resume restarts a listener that is down', () async {
    final harness = SyncProviderHarness(
      root: root,
      label: 'resume-down',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);
    await harness.provider.stop();
    expect(harness.provider.started, isFalse);

    // The tray restore path: the window is shown again and the engine reports
    // `resumed`.
    harness.provider.didChangeAppLifecycleState(AppLifecycleState.resumed);

    await waitUntil(
      () async => harness.provider.started,
      what: 'the resume brought the listener back',
    );
    expect(harness.provider.remoteAddress, isNotNull);
    expect(await listenerAnswers(harness.service.port!), isTrue);
  });

  test('a resume leaves a running listener alone', () async {
    final harness = SyncProviderHarness(
      root: root,
      label: 'resume-up',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);
    final address = harness.provider.remoteAddress;

    harness.provider.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(Duration.zero);

    expect(
      harness.provider.remoteAddress,
      address,
      reason: 'no rebind on focus',
    );
    expect(harness.service.startCalls, 1);
  });

  // `start()` is called from more than one moment (the launch callback, a
  // resume, the panel opening, a pairing dialog), so two of them can land
  // together. This covers the `_setupFuture` join: the second call arrives after
  // the first start's future exists, so it waits on that future instead of
  // beginning its own.
  test('a second start while one is in flight does not begin another', () async {
    var directoryReads = 0;
    final gate = Completer<Directory>();
    final harness = SyncProviderHarness(
      root: root,
      label: 'join',
      autoStart: false,
      syncDirectory: () {
        directoryReads++;
        return gate.future;
      },
    );
    await harness.setUp();
    addTearDown(harness.dispose);

    final first = harness.provider.start();
    // `_setup`'s synchronous prefix is what sets these, so the first start is in
    // flight without any pumping.
    expect(directoryReads, 1);
    expect(harness.provider.starting, isTrue);

    final second = harness.provider.start();
    await Future<void>.delayed(Duration.zero);
    expect(
      directoryReads,
      1,
      reason: 'the second start must join the first, not begin its own',
    );
    expect(harness.provider.starting, isTrue);

    gate.complete(harness.dir);
    await Future.wait([first, second]);

    // A concurrent caller is one of the "app is usable" moments (a resume, a
    // panel, the pairing dialog), so the joined start brings the listener up on
    // a first-time device — but the setup ran exactly once.
    expect(directoryReads, 1);
    expect(harness.provider.started, isTrue);
    expect(harness.provider.starting, isFalse);
    expect(harness.provider.startError, isNull);
    expect(harness.service.startCalls, 1);
  });

  // The other guard, and the one the test above cannot reach: `_setup` notifies
  // its listeners *before* its first `await`, which is before `_setupFuture`
  // exists. A listener that asks for a start from inside that notification is
  // stopped by `starting` alone; delete that term and this records two starts.
  test(
    'a start requested from a listener mid-start does not start twice',
    () async {
      var directoryReads = 0;
      final gate = Completer<Directory>();
      final harness = SyncProviderHarness(
        root: root,
        label: 'reentrant',
        autoStart: false,
        syncDirectory: () {
          directoryReads++;
          return gate.future;
        },
      );
      await harness.setUp();
      addTearDown(harness.dispose);

      var reentered = false;
      harness.provider.addListener(() {
        if (reentered || !harness.provider.starting) return;
        reentered = true;
        unawaited(harness.provider.start());
      });

      final first = harness.provider.start();

      expect(
        reentered,
        isTrue,
        reason: 'the listener has to run inside the start to test the guard',
      );
      expect(directoryReads, 1);

      gate.complete(harness.dir);
      await first;

      expect(
        directoryReads,
        1,
        reason: 'the re-entrant request must not begin a second start',
      );
      expect(
        harness.service.hasIdentityCalls,
        1,
        reason: 'a second setup would ask the service about its keys again',
      );
      expect(harness.provider.startError, isNull);
    },
  );

  test('opening the panel restarts a listener that is down', () async {
    final harness = SyncProviderHarness(
      root: root,
      label: 'panel-repair',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);
    await harness.provider.stop();
    expect(harness.provider.started, isFalse);

    harness.provider.panelOpened();

    await waitUntil(
      () async => harness.provider.started,
      what: 'opening the panel repaired the listener',
    );
    harness.provider.panelClosed();
    expect(harness.service.startCalls, 2);
  });

  test('opening the panel measures the cards it was opened to show', () async {
    // The presence probe and the listener repair are one gesture, not two: a
    // probe fired against a provider whose listener is still down measures
    // nothing, and the panel then shows grey cards. The probe waits for
    // [ensureListening] to finish.
    final harness = SyncProviderHarness(
      root: root,
      label: 'panel-probe',
      hasKeys: true,
    );
    await harness.setUp();
    addTearDown(harness.dispose);
    final peer = testPeerRecord(
      deviceId: testDeviceId(21),
      address: testTailcatAddress('panel'),
    );
    await harness.seedPeer(peer);
    final server = await LoopbackPeerServer.start();
    addTearDown(server.close);
    harness.service.reach(peer.address, server.port);
    await harness.provider.stop();
    expect(harness.provider.started, isFalse);
    expect(harness.provider.peerPath(peer.deviceId), isNull);
    final probesBefore = harness.service.transport.probeCount;

    harness.provider.panelOpened();

    await waitUntil(
      () async => harness.provider.peerPath(peer.deviceId) != null,
      what: 'the panel measured the peer whose card it opened to show',
    );
    expect(
      harness.service.transport.probeCount,
      greaterThan(probesBefore),
      reason: 'the probe ran, and it ran after the listener came up',
    );
    harness.provider.panelClosed();
  });

  test('a store that could not be opened is opened again, not cached', () async {
    // The store is created once and shared, which is what keeps the MCP form and
    // a session on one write queue — but caching the *failure* would make one
    // unresolvable directory permanent: `start()` after a start error, the
    // panel's repair path, and every later hold write would keep getting the
    // same rejected future. The retry is the whole point of the repair path.
    var directoryReads = 0;
    final harness = SyncProviderHarness(
      root: root,
      label: 'store-retry',
      syncDirectory: () async {
        directoryReads++;
        throw const FileSystemException('no directory');
      },
    );
    await harness.setUp();
    addTearDown(harness.dispose);

    expect(harness.provider.started, isFalse);
    expect(harness.provider.startError, isNotNull);

    await expectLater(
      harness.provider.readLocalOnlyKeys(),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      harness.provider.setLocalOnly('mcp_server_rows\u0000m1', true),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      directoryReads,
      3,
      reason: 'each attempt has to resolve the root again',
    );
  });
}
