// A peer record is written by two owners at once: the panel (a rename) and a
// session (`lastSyncedAt`, `lastReport`). Every write used to be a whole-record
// `savePeer` of a copy read earlier, so the last writer won and the other's
// field was silently dropped — the post-session write erasing a successful
// session's own outcome, and a rename made while a session ran being erased by
// it.
//
// The fix has one choke point: `SyncStore.mutatePeer` reads the record *inside*
// a per-peer section and writes it back, so a mutation applies to what is on
// disk now. This test parks the responder inside its hello so the session is
// provably open, makes the panel's write land mid-session, and then asserts
// that both writes survive: the rename *and* the session's outcome.

import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'sync_test_support.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

/// A data plane whose manifest build can be parked, so the responder's hello
/// stays unanswered while the test acts on the initiator.
class _GatedManifestPlane extends SyncDataPlane {
  _GatedManifestPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
  });

  Completer<void>? gate;
  Completer<void>? entered;

  void arm() {
    gate = Completer<void>();
    entered = Completer<void>();
  }

  @override
  Future<SyncManifest> buildManifest({
    Set<String> withheldKeys = const {},
  }) async {
    final parked = gate;
    if (parked != null) {
      entered?.complete();
      await parked.future;
    }
    return super.buildManifest(withheldKeys: withheldKeys);
  }
}

/// One device: its own database, sync directory, loopback transport and
/// listener, exactly the pieces the app builds around an engine.
class _Side {
  _Side(this.label);

  final String label;
  late final Directory dir;
  late final AppDatabase database;
  late final ChatDatabaseRepository repository;
  late final ChatService chatService;
  late final BusinessRepository businessRepository;
  late final BusinessPreferences businessPreferences;
  late final SyncDeviceIdentity identity;
  late final SyncStore store;
  late final SyncDataPlane dataPlane;
  late final SyncEngine engine;
  late final LoopbackTailcatTransport transport;
  late final String address;
  late final ServerSocket listener;

  Future<void> start(Directory root) async {
    dir = Directory('${root.path}/$label');
    await dir.create(recursive: true);
    database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    await repository.ensureReady();
    businessRepository = BusinessRepository(database);
    businessPreferences = BusinessPreferences(businessRepository);
    await businessPreferences.load();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    identity = await SyncDeviceIdentity.loadOrCreate(dir, fallbackName: label);
    store = SyncStore(dir);
    dataPlane = _GatedManifestPlane(
      repository: repository,
      chatService: chatService,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
    );
    transport = LoopbackTailcatTransport();
    address = testTailcatAddress(label);
    engine = SyncEngine(
      identity: identity,
      store: store,
      dataPlane: dataPlane,
      transport: transport,
      onStateChanged: () {},
    );
    // The provider sets this from the running tailcat service in production; a
    // pairing request advertises it so the responder can dial back.
    engine.localAddress = address;
    listener = await bindTestListener();
    transport.registerListener(address, listener);
    await engine.start(listener);
  }

  /// Makes [other] reachable over this side's end of the fake tunnel.
  void dial(_Side other) =>
      transport.registerListener(other.address, other.listener);

  Future<SyncPeerRecord> peer(_Side other) async {
    final record = await store.findPeer(other.identity.deviceId);
    if (record == null) {
      throw StateError('$label has no record for ${other.label}');
    }
    return record;
  }

  Future<void> dispose() async {
    await engine.stop();
    await chatService.close();
    await repository.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory root;
  late PathProviderPlatform previousPathProvider;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_peer_record_race_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPathProvider;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'a rename during a session and the session\'s own outcome both survive',
    () async {
      final b = _Side('b');
      await b.start(root);
      final a = _Side('a');
      await a.start(root);
      a.dial(b);
      b.dial(a);

      try {
        final pin = b.engine.openPairing();
        await a.engine.pairWithAddress(address: b.address, pin: pin);
        await waitUntil(
          () async => (await a.store.readPeer(b.identity.deviceId)) != null,
          what: 'the pairing record landed on the initiator',
        );

        final peerId = b.identity.deviceId;
        expect((await a.store.readPeer(peerId))!.customName, isNull);

        // Park the responder inside its hello, so the initiator's round is
        // provably still open when the panel's write lands.
        final plane = b.dataPlane as _GatedManifestPlane;
        plane.arm();
        final pending = a.engine.syncWithPeer(await a.peer(b));
        await plane.entered!.future.timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw StateError('the round never reached the peer'),
        );

        // The panel's own write, through the same merge path a rename uses:
        // the record is read inside the write section, not from a snapshot
        // taken before the session started.
        final renamed = await a.store.mutatePeer(peerId, (peer) {
          peer.customName = 'renamed-during-session';
          return true;
        });
        expect(renamed?.customName, 'renamed-during-session');

        plane.gate!.complete();
        final report = await pending;
        expect(report.success, isTrue, reason: report.summary);

        // Both writes, in one record: the session's outcome is durable and the
        // rename the user made mid-session is still there.
        final after = (await a.store.readPeer(peerId))!;
        expect(
          after.lastSyncedAt,
          isNotNull,
          reason:
              'a successful session must not come back saying "never synced"',
        );
        expect(after.lastReport?.success, isTrue);
        expect(after.customName, 'renamed-during-session');
      } finally {
        await a.dispose();
        await b.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
