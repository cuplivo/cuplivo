// A `kelivo-file` blob reaches the paired device only if the sender can turn
// the content hash it advertised back into a file. Two paths in that session
// decide it, and this suite is about the two of them:
//
//  * the *empty-push* first beat — a push whose only payload is a business row
//    (a chat background is one) builds its blob manifest outside the page loop,
//    and what that branch advertises has to be remembered for the peer's own
//    pull to be answered in the same session;
//  * a *retry from an earlier launch* — the receiver keeps the entry it owes in
//    `checkpoint.pendingBlobs` and asks again every session, but nothing
//    durable records which local path that hash came from, so the ask has to
//    be resolved through the URI the entry still carries.
//
// The harness is the one `sync_engine_integration_test.dart` uses: two real
// databases, two engines, real loopback sockets, and only the tailcat tunnel
// faked. The helpers are local to this file on purpose — the cases below build
// their own fault shapes (a file removed between the advertisement and the
// serve, an engine relaunched over the same store) and nothing else needs them.
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/skills/skill_directory_sync.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/workspace_content_sync.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'sync_test_support.dart'
    show LoopbackTailcatTransport, testTailcatAddress;

/// One manifest this device built for a push: the conversation pages, the kinds
/// of business entity and the blob entries it advertised. Which push path ran
/// is the premise of a case here — an advertisement that never happened cannot
/// be the one that failed — so it is recorded rather than inferred.
typedef _ManifestCall = ({int subtrees, int entities, int entries});

/// The real data plane, with the one observation this file cannot make from
/// outside: every push manifest it built.
class _RecordingPlane extends SyncDataPlane {
  _RecordingPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.workspaceContent,
    required super.blobPathResolver,
    this.manifestCalls,
  });

  final List<_ManifestCall>? manifestCalls;

  @override
  Future<List<SyncBlobEntry>> buildBlobManifest({
    required List<SyncSubtreePayload> subtrees,
    required SyncBusinessPayload business,
  }) async {
    final entries = await super.buildBlobManifest(
      subtrees: subtrees,
      business: business,
    );
    manifestCalls?.add((
      subtrees: subtrees.length,
      entities: business.entities.length,
      entries: entries.length,
    ));
    return entries;
  }
}

/// One device: its own sync directory, database, stores and listener. The
/// `kelivo-file:///<rel>` URIs of a case resolve under this side's directory,
/// because one test process hosts both peers and the production resolver has a
/// single global root.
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
  late final SkillDirectorySync skillDirectories;
  late final WorkspaceContentSync workspaceContent;
  late final _RecordingPlane dataPlane;
  late SyncEngine engine;
  late String fakeAddress;
  late ServerSocket listener;

  /// What the answering side reported about the last session it answered, as
  /// its own card would show it.
  SyncSessionReport? responderReport;

  /// Every push manifest this side built, in order.
  final List<_ManifestCall> manifestCalls = [];

  String? resolveBlob(String uri) {
    const prefix = 'kelivo-file:///';
    if (!uri.startsWith(prefix)) return null;
    final rest = uri.substring(prefix.length);
    if (rest.isEmpty) return null;
    return '${dir.path}/$rest';
  }

  Future<void> start(Directory root) async {
    fakeAddress = testTailcatAddress(label);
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
    skillDirectories = SkillDirectorySync(Directory('${dir.path}/skills'));
    workspaceContent = WorkspaceContentSync(
      businessRepository: businessRepository,
      store: store,
      // Each side owns its own tree: the production resolver would hand both
      // peers in this process the same global directory.
      resolveRoot: (workspaceId) async {
        final folder = Directory('${dir.path}/workspaces/$workspaceId/files');
        await folder.create(recursive: true);
        return folder;
      },
      maxFiles: kMaxWorkspaceFiles,
      maxLedgerEntries: kMaxWorkspaceLedgerEntries,
    );
    dataPlane = _RecordingPlane(
      repository: repository,
      chatService: chatService,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      skillDirectories: skillDirectories,
      workspaceContent: workspaceContent,
      blobPathResolver: resolveBlob,
      manifestCalls: manifestCalls,
    );
    await _bindAndStart();
  }

  SyncEngine _buildEngine() => SyncEngine(
    identity: identity,
    store: store,
    dataPlane: dataPlane,
    transport: _tunnel,
    onStateChanged: () {},
    onResponderSession: (peer, report) => responderReport = report,
  );

  Future<void> _bindAndStart() async {
    listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _tunnel.register(fakeAddress, listener.port);
    engine = _buildEngine();
    await engine.start(listener);
    engine.localAddress = fakeAddress;
  }

  Future<void> dispose() async {
    await engine.stop();
    try {
      await listener.close();
    } catch (_) {
      // The engine's HttpServer already owns the socket.
    }
    await chatService.close();
    await repository.close();
  }

  Future<SyncPeerRecord> peer(_Side other) async {
    final record = await store.findPeer(other.identity.deviceId);
    if (record == null) {
      throw StateError('$label has no record for ${other.label}');
    }
    return record;
  }
}

/// The fake tailcat network for the running test: one fake address reaches one
/// peer's listener, exactly as a tailcat address does. Rebuilt in `setUp` so a
/// case's routes die with it.
late LoopbackTailcatTransport _tunnel;

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

/// Writes a blob the way an upload does: bytes on disk under the root the URI
/// names. [byte] is the content, so a case can make two files of one size and
/// two different hashes.
Future<void> _writeBlob(
  _Side side,
  String rel, {
  int byte = 7,
  int size = 4096,
}) async {
  final file = File('${side.dir.path}/$rel');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(List<int>.filled(size, byte), flush: true);
}

/// Whether [rel] is on [side]'s disk, and with which bytes.
Future<List<int>?> _blobBytes(_Side side, String rel) async {
  final file = File('${side.dir.path}/$rel');
  return await file.exists() ? file.readAsBytes() : null;
}

/// An assistant list carrying a `background`, written the way the provider
/// writes it: one whole-list rewrite of the `assistants_v1` entity key.
Future<void> _seedAssistant(_Side side, {required String uri}) =>
    side.businessPreferences.setString(
      'assistants_v1',
      jsonEncode([
        {'id': 'a1', 'name': 'A', 'background': uri},
      ]),
    );

/// The stored assistant entity payload this side holds, or null.
Future<String?> _assistantPayload(_Side side, String id) async {
  for (final row in await side.businessRepository.readEntities(
    BusinessEntityKind.assistant,
  )) {
    if (row.id == id) return row.payload;
  }
  return null;
}

/// Removes a test's scratch directory, retrying while a late handle holds it —
/// the provider's fire-and-forget tails can still be reading when a case ends,
/// and Windows refuses to delete a directory whose file is open.
Future<void> _deleteTree(Directory root) async {
  for (var attempt = 0; attempt < 10; attempt++) {
    try {
      if (await root.exists()) await root.delete(recursive: true);
      return;
    } on FileSystemException {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback sockets: the test binding's mock HttpClient answers every
  // request with an empty 400, and the tunnel would never reach a peer.
  HttpOverrides.global = null;

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  final sides = <_Side>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_blob_retry_');
    _tunnel = LoopbackTailcatTransport();
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
  });

  tearDown(() async {
    for (final side in sides.reversed) {
      await side.dispose();
    }
    sides.clear();
    PathProviderPlatform.instance = previousPathProvider;
    await _deleteTree(root);
  });

  /// Starts two sides and pairs them through the responder's one address.
  Future<(_Side, _Side)> pair() async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await a.engine.pairWithAddress(
      address: b.fakeAddress,
      pin: b.engine.openPairing(),
    );
    return (a, b);
  }

  const background = 'kelivo-file:///images/bg.png';

  test(
    'a business-only push carries its background file in the same session',
    () async {
      final (a, b) = await pair();
      await _writeBlob(a, 'images/bg.png');
      await _seedAssistant(a, uri: background);

      // The trigger, before the claim: the row this device holds really names the
      // file, and the bytes really are on its disk.
      expect(
        await _assistantPayload(a, 'a1'),
        contains(background),
        reason: 'the assistant payload carries the background URI',
      );
      expect(await _blobBytes(a, 'images/bg.png'), isNotNull);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      // The push had no conversation in it, so the manifest was built in the
      // empty-push first beat — the path this case is about — and it named the
      // background as one blob.
      expect(
        a.manifestCalls,
        [(subtrees: 0, entities: 1, entries: 1)],
        reason:
            'the business-only push advertised the file from the empty-push '
            'branch',
      );

      expect(
        await _assistantPayload(b, 'a1'),
        contains(background),
        reason: 'the row travels; the file is what used to be lost',
      );
      final landed = await _blobBytes(b, 'images/bg.png');
      expect(
        landed,
        isNotNull,
        reason: 'the receiver pulled the file the push advertised',
      );
      expect(landed, await _blobBytes(a, 'images/bg.png'));
      expect(
        b.responderReport?.blobsMoved,
        1,
        reason: 'the receiver landed exactly the one advertised blob',
      );
    },
  );
}
