// A `kelivo-file` blob reaches the paired device only if the sender can turn
// the content hash it advertised back into a file. Two paths in that session
// decide it, and this suite is about the two of them — plus the guards that the
// resolution may not serve the wrong bytes, in either direction:
//
//  * the *empty-push* first beat — a push whose only payload is a business row
//    (a chat background is one) builds its blob manifest outside the page loop,
//    and what that branch advertises has to be remembered for the peer's own
//    pull to be answered in the same session;
//  * a *retry from an earlier launch* — the receiver keeps the entry it owes in
//    `checkpoint.pendingBlobs` and asks again every session, but nothing
//    durable records which local path that hash came from, so the ask has to
//    be resolved through the URI the entry still carries;
//  * and the guards on that resolution: the file at the URI has to still hash
//    to the requested value, and the URI has to name a root the blob plane may
//    serve — otherwise the entry stays owed instead of landing content nobody
//    asked for, or a path the peer was never entitled to name;
//  * and the same rule on the *serving* side: the published map is written from
//    a peer's manifest too, so a digest a peer named is not evidence about the
//    bytes at the path it named — a `GET` for it must not hand them over. The
//    durable asset registry carries the same kind of claim, so the rule holds
//    there as well, including across a relaunch.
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
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/skills/skill_directory_sync.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_server.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/sync_file_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_file_root_sources.dart';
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

/// The real data plane, with the observations this file cannot make from
/// outside: every manifest it built, every keyless resolution that fell through
/// to the durable asset registry, and a one-shot fault seam.
class _RecordingPlane extends SyncDataPlane {
  _RecordingPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    this.manifestCalls,
    this.registryLookups,
    this.vanish,
  });

  final List<_ManifestCall>? manifestCalls;

  /// Hashes whose resolution reached the durable asset registry, i.e. every
  /// resolution that did not return at an earlier branch. A *file* entry whose
  /// key is allowed and whose bytes still hash to the request returns before
  /// this point; a keyless `GET`, a file entry with a refused key and a skill
  /// entry (`_blobToPush` passes those with no key) all fall through to here. So
  /// the list distinguishes a push that was served at its key from one that had
  /// to fall back — and it is how the suite sees the peer's own pull being
  /// attempted, and answered with nothing.
  final List<String>? registryLookups;

  /// Runs once, after a manifest that advertises something has been built and
  /// before any of it can be served — the "advertised, never landed" state a
  /// pending-blob retry has to survive.
  final Future<void> Function()? vanish;
  var _vanished = false;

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
    if (!_vanished && entries.isNotEmpty) {
      _vanished = true;
      final fault = vanish;
      if (fault != null) await fault();
    }
    return entries;
  }

  @override
  Future<File?> assetFileForContentHash(String contentHash) {
    registryLookups?.add(contentHash);
    return super.assetFileForContentHash(contentHash);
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
  late final SyncFilePlane workspaceContent;
  late final _RecordingPlane dataPlane;
  late SyncEngine engine;
  late String fakeAddress;
  late ServerSocket listener;

  /// What the answering side reported about the last session it answered, as
  /// its own card would show it.
  SyncSessionReport? responderReport;

  /// Every push manifest this side built, in order.
  final List<_ManifestCall> manifestCalls = [];

  /// Every hash whose resolution reached this side's durable asset registry —
  /// i.e. every keyless `GET` for a blob this device was asked to serve.
  final List<String> registryLookups = [];

  String? resolveBlob(String uri) {
    const prefix = 'kelivo-file:///';
    if (!uri.startsWith(prefix)) return null;
    final rest = uri.substring(prefix.length);
    if (rest.isEmpty) return null;
    return '${dir.path}/$rest';
  }

  Future<void> start(
    Directory root, {
    Future<void> Function()? vanishBlob,
  }) async {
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
    workspaceContent = SyncFilePlane(
      source: WorkspaceFileRootSource(
        businessRepository: businessRepository,
        store: store,
        // Each side owns its own tree: the production resolver would hand both
        // peers in this process the same global directory.
        rootOf: (workspaceId) async {
          final folder = Directory('${dir.path}/workspaces/$workspaceId/files');
          await folder.create(recursive: true);
          return folder;
        },
      ),
      store: store,
      maxFiles: kMaxWorkspaceFiles,
      maxLedgerEntries: kMaxWorkspaceLedgerEntries,
    );
    dataPlane = _RecordingPlane(
      repository: repository,
      chatService: chatService,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      skillDirectories: skillDirectories,
      filePlanes: {SyncFileRootKind.workspace: workspaceContent},
      blobPathResolver: resolveBlob,
      manifestCalls: manifestCalls,
      registryLookups: registryLookups,
      vanish: vanishBlob,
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

  /// A new [SyncEngine] over the same store, database and data plane, on a
  /// fresh listener under the same fake tailcat address — an app relaunch as
  /// the pair sees it. This is what empties the published set production clears
  /// in `SyncEngine.stop()`, and nothing durable replaces it for a file blob.
  Future<void> restartEngine() async {
    await engine.stop();
    try {
      await listener.close();
    } catch (_) {
      // The engine's HttpServer already owns the socket.
    }
    await _bindAndStart();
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

/// The bytes of a blob fixture. Two contents of one length differ only in their
/// digest, which is what the guard case needs: nothing but the hash can tell
/// them apart.
List<int> _blobContent({int byte = 7}) => List<int>.filled(4096, byte);

/// The next mtime a fixture write stamps.
///
/// [BlobFileHasher] memoises by (path, length, mtime), so rewriting a file with
/// new bytes of the same length inside one timestamp tick would be answered
/// from the old digest. Every write moves the stamp on purpose, which is also
/// what keeps this suite's outcome independent of the filesystem's clock
/// granularity.
int _mtimeCounter = 1700000000000;

/// Writes a blob the way an upload does: bytes on disk under the root the URI
/// names.
Future<void> _writeBlob(_Side side, String rel, List<int> bytes) async {
  final file = File('${side.dir.path}/$rel');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
  _mtimeCounter += 1000;
  await file.setLastModified(
    DateTime.fromMillisecondsSinceEpoch(_mtimeCounter),
  );
}

/// Whether [rel] is on [side]'s disk, and with which bytes.
Future<List<int>?> _blobBytes(_Side side, String rel) async {
  final file = File('${side.dir.path}/$rel');
  return await file.exists() ? file.readAsBytes() : null;
}

/// The digest this device advertises for [rel], computed by its own hasher.
Future<String?> _blobHash(_Side side, String rel) =>
    side.dataPlane.fileHasher.hashOf(File('${side.dir.path}/$rel'));

/// The blob [holder] still owes [peerDeviceId] for [uri], as its checkpoint
/// keeps the debt between sessions.
Future<SyncBlobEntry?> _owed(
  _Side holder,
  String peerDeviceId,
  String uri,
) async {
  final checkpoint = await holder.store.loadCheckpoint(peerDeviceId);
  return checkpoint.pendingBlobs[SyncBlobEntry.targetOf(
    SyncBlobEntry.kindFile,
    uri,
  )];
}

/// One authenticated `GET /sync/blob/<hash>` against [holder]'s listener, with
/// [from]'s device id and secret — the request a paired peer's own client sends.
/// It returns the status and the body, so a case asserts the 404 itself instead
/// of trusting a log line.
Future<(int, List<int>)> _getBlob(
  _Side holder, {
  required _Side from,
  required String hash,
}) async {
  final record = await holder.peer(from);
  final client = HttpClient();
  try {
    final request = await client.getUrl(
      Uri.parse(
        'http://127.0.0.1:${holder.listener.port}'
        '${SyncServer.blobPathPrefix}$hash',
      ),
    );
    request.headers.set(SyncServer.deviceHeader, from.identity.deviceId);
    request.headers.set(SyncServer.tokenHeader, record.secret);
    final response = await request.close();
    final body = <int>[];
    await for (final chunk in response) {
      body.addAll(chunk);
    }
    return (response.statusCode, body);
  } finally {
    client.close(force: true);
  }
}

/// An assistant list carrying a `background`, written the way the provider
/// writes it: one whole-list rewrite of the `assistants_v1` entity key.
///
/// [id] exists because the entity is identified by it: a case that needs a
/// *local* row while a peer's row for the same list has already been applied
/// must not reuse the peer's id, or the rewrite is indistinguishable from what
/// the apply left behind and there is nothing new to advertise.
Future<void> _seedAssistant(
  _Side side, {
  required String uri,
  String id = 'a1',
  String name = 'A',
}) => side.businessPreferences.setString(
  'assistants_v1',
  jsonEncode([
    {'id': id, 'name': name, 'background': uri},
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

/// A conversation whose only message carries an attachment part pointing at
/// [uri] — the row shape that makes the blob a message's, so the manifest that
/// advertises it comes from the page loop rather than the business payload.
Future<void> _seedConversationWithImage(
  _Side side, {
  required String id,
  required String uri,
}) async {
  final message = ChatMessage(
    id: '$id-m0',
    conversationId: id,
    role: 'user',
    content: '',
    parts: [ImagePart(uri: uri, mime: 'image/png')],
  );
  await side.repository.putMigrationBatch(
    conversations: [
      Conversation(id: id, title: id).copyWith(messageIds: [message.id]),
    ],
    messages: [(message: message, messageOrder: 0)],
    toolEventsByMessageId: const {},
    geminiSignaturesByMessageId: const {},
  );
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
      await _writeBlob(a, 'images/bg.png', _blobContent());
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

  test(
    'a blob owed from an earlier launch is served after the sender relaunches',
    () async {
      // The first transfer dies the way a disk that hiccups does: the manifest
      // advertises a hash, then the bytes are gone before the peer can pull
      // them. The receiver keeps the entry it owes in its checkpoint and asks
      // again every session, and the sender has the file back — but the next
      // session is a relaunch, so the published set is empty and nothing
      // durable maps that hash to a path. The entry's own URI is the only thing
      // left that can, and resolving by the hash alone loses the file for ever.
      final a = _Side('a');
      final b = _Side('b');
      File? blob;
      await a.start(
        root,
        vanishBlob: () async {
          final target = blob;
          if (target != null && await target.exists()) await target.delete();
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      await a.engine.pairWithAddress(
        address: b.fakeAddress,
        pin: b.engine.openPairing(),
      );

      final content = _blobContent();
      blob = File('${a.dir.path}/images/bg.png');
      await blob.parent.create(recursive: true);
      await blob.writeAsBytes(content, flush: true);
      _mtimeCounter += 1000;
      await blob.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(_mtimeCounter),
      );
      await _seedConversationWithImage(a, id: 'c1', uri: background);
      final hash = await _blobHash(a, 'images/bg.png');

      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      expect(
        a.manifestCalls.single,
        (subtrees: 1, entities: 0, entries: 1),
        reason:
            'the page loop advertised the attachment, and the fault took the '
            'bytes away right after it',
      );
      expect(await _blobBytes(b, 'images/bg.png'), isNull);
      expect(
        (await _owed(b, a.identity.deviceId, background))?.contentHash,
        hash,
        reason: 'the receiver recorded the debt the failed transfer left',
      );

      // The sender has the bytes again and relaunches: a new engine over the
      // same store and address, which is what clears the published set.
      await _writeBlob(a, 'images/bg.png', content);
      await a.restartEngine();
      a.manifestCalls.clear();
      a.registryLookups.clear();
      expect(
        await _owed(b, a.identity.deviceId, background),
        isNotNull,
        reason: 'the entry is still owed going into the retry session',
      );

      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      expect(
        a.manifestCalls.single.entries,
        0,
        reason:
            'nothing was re-advertised: the retry came from the debt itself',
      );
      // The sequence, before the claim that it ended well: the receiver pulled
      // by hash first, and that keyless resolution is the only one that reaches
      // the durable registry — a push resolves through its key and returns
      // before it. One lookup means one failed `GET`, and it happened before
      // the file landed.
      expect(
        a.registryLookups,
        [hash],
        reason:
            'the receiver pulled by hash and the sender had nothing to answer '
            'it with — the GET failed before the acknowledgement asked',
      );
      expect(
        second.summary,
        contains('blobs pushed 1'),
        reason: 'the sender answered the acknowledgement with the file',
      );
      expect(second.blobsPushFailed, 0);
      expect(await _blobBytes(b, 'images/bg.png'), content);
      expect(
        await _owed(b, a.identity.deviceId, background),
        isNull,
        reason: 'settled, not owed for ever',
      );
      expect(
        b.responderReport?.blobsMoved,
        1,
        reason: 'the receiver landed the bytes it could not fetch for itself',
      );
    },
  );

  test(
    'a retry whose file no longer hashes to the request is not served',
    () async {
      // The guard on the resolution above: the entry names a URI, and the file
      // at that URI must still be the content the receiver asked for. The
      // replacement bytes have the advertised *length* on purpose, so the byte
      // count cannot be what refuses them — only the digest can.
      final a = _Side('a');
      final b = _Side('b');
      File? blob;
      await a.start(
        root,
        vanishBlob: () async {
          final target = blob;
          if (target != null && await target.exists()) await target.delete();
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      await a.engine.pairWithAddress(
        address: b.fakeAddress,
        pin: b.engine.openPairing(),
      );

      final original = _blobContent();
      final replaced = _blobContent(byte: 9);
      expect(
        replaced.length,
        original.length,
        reason: 'only the digest distinguishes the two contents',
      );
      blob = File('${a.dir.path}/images/bg.png');
      await blob.parent.create(recursive: true);
      await blob.writeAsBytes(original, flush: true);
      _mtimeCounter += 1000;
      await blob.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(_mtimeCounter),
      );
      await _seedConversationWithImage(a, id: 'c1', uri: background);

      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      expect(
        await _owed(b, a.identity.deviceId, background),
        isNotNull,
        reason: 'the failed transfer left a debt to retry',
      );

      // The path comes back with different bytes, and the sender relaunches, so
      // the published set cannot answer for it either.
      await _writeBlob(a, 'images/bg.png', replaced);
      await a.restartEngine();

      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      expect(
        second.summary,
        contains('blob pushes failed 1'),
        reason:
            'the receiver asked for the advertised bytes and the sender '
            'would not back that hash with the file it now holds',
      );
      expect(
        await _blobBytes(b, 'images/bg.png'),
        isNull,
        reason: 'bytes that do not hash to the request must not land',
      );
      expect(
        await _owed(b, a.identity.deviceId, background),
        isNotNull,
        reason: 'the entry stays owed rather than being settled by wrong bytes',
      );

      // Restoring the advertised bytes serves the very same debt: the refusal
      // above was the digest, not a mechanism that never runs.
      await _writeBlob(a, 'images/bg.png', original);
      final third = await a.engine.syncWithPeer(await a.peer(b));
      expect(third.success, isTrue, reason: third.summary);
      expect(third.summary, contains('blobs pushed 1'));
      expect(await _blobBytes(b, 'images/bg.png'), original);
      expect(await _owed(b, a.identity.deviceId, background), isNull);
    },
  );

  test('a requested URI outside the managed roots is never served', () async {
    // The new resolution turns a peer-supplied URI into a local path, so its
    // allowlist has to be load-bearing. `drafts/` is the shape the review
    // asked for: a managed root the app writes and sync must not carry —
    // `KelivoFileUri` decodes it, `kSyncBlobAllowedRoots` excludes it — so a
    // file entry naming it must never resolve, even though the hash really is
    // the file's. `skills/` is the other shape: not a managed root at all, so
    // the URI does not even decode. The allowed entry beside them is the
    // control: same push, same hash condition, only the key differs.
    final (a, b) = await pair();
    await _writeBlob(a, 'images/ok.png', _blobContent());
    await _writeBlob(a, 'drafts/scratch.png', _blobContent(byte: 9));
    await _writeBlob(a, 'skills/scratch.md', _blobContent(byte: 11));

    final allowed = SyncBlobEntry(
      kind: SyncBlobEntry.kindFile,
      key: 'kelivo-file:///images/ok.png',
      contentHash: (await _blobHash(a, 'images/ok.png'))!,
      byteSize: _blobContent().length,
    );
    final excludedRoot = SyncBlobEntry(
      kind: SyncBlobEntry.kindFile,
      key: 'kelivo-file:///drafts/scratch.png',
      contentHash: (await _blobHash(a, 'drafts/scratch.png'))!,
      byteSize: _blobContent().length,
    );
    final unknownRoot = SyncBlobEntry(
      kind: SyncBlobEntry.kindFile,
      key: 'kelivo-file:///skills/scratch.md',
      contentHash: (await _blobHash(a, 'skills/scratch.md'))!,
      byteSize: _blobContent().length,
    );

    // This tree cannot record such a debt from a peer: `neededFileBlobs` runs
    // the same allowlist before an entry can become pending, and the manifest
    // builder never advertises an out-of-roots URI in the first place. So the
    // case below is defense-in-depth for a build whose allowlist differs from
    // this one's — and the guard that actually protects this tree is asserted
    // beside it.
    expect(
      await b.dataPlane.neededFileBlobs([excludedRoot, unknownRoot]),
      isEmpty,
      reason: 'the plan refuses both keys, so neither could become a debt here',
    );
    expect(
      (await b.dataPlane.neededFileBlobs([allowed])).map((entry) => entry.key),
      [allowed.key],
      reason: 'the allowed entry is the one the plan does ask for',
    );
    final checkpoint = await b.store.loadCheckpoint(a.identity.deviceId);
    await b.store.saveCheckpoint(
      a.identity.deviceId,
      SyncCheckpoint(
        checkpoint.conversations,
        entities: checkpoint.entities,
        preferences: checkpoint.preferences,
        pendingBlobs: {
          allowed.target: allowed,
          excludedRoot.target: excludedRoot,
          unknownRoot.target: unknownRoot,
        },
        skillHashes: checkpoint.skillHashes,
        workspaceFiles: checkpoint.workspaceFiles,
        unappliedConversations: checkpoint.unappliedConversations,
        unappliedBusiness: checkpoint.unappliedBusiness,
        peerEpoch: checkpoint.peerEpoch,
      ),
    );

    a.registryLookups.clear();
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(
      report.summary,
      contains('blobs pushed 1'),
      reason: 'the allowed entry was served, so the push path itself works',
    );
    expect(
      report.summary,
      contains('blob pushes failed 2'),
      reason:
          'the entry outside the sync roots and the one that is not a '
          'managed root at all were both refused',
    );
    // The refusal is this device's, and not only the receiver's placement rule
    // — that is the half that matters: a root it may not serve must never
    // become a path it reads. Each pending entry is pulled once, and a keyless
    // resolution reaches the registry; both refused entries' own pushes reached
    // it again, because the allowed one returned at its key.
    expect(
      a.registryLookups.where((h) => h == excludedRoot.contentHash).length,
      2,
      reason:
          'the peer pulled the excluded-root hash and this device then fell '
          'back past its own root check for it',
    );
    expect(
      a.registryLookups.where((h) => h == unknownRoot.contentHash).length,
      2,
      reason:
          'the same for the URI that does not decode: the key never became a '
          'path, so the resolution fell through',
    );
    expect(
      a.registryLookups.where((h) => h == allowed.contentHash).length,
      1,
      reason:
          "the allowed entry's push resolved at the key, so only the peer's "
          'pull reached the registry',
    );
    expect(
      await _blobBytes(b, 'images/ok.png'),
      _blobContent(),
      reason: 'the allowed sibling landed',
    );
    for (final rel in ['drafts/scratch.png', 'skills/scratch.md']) {
      expect(
        await _blobBytes(b, rel),
        isNull,
        reason: 'a root the blob plane may not serve is never resolved',
      );
    }
    for (final entry in [excludedRoot, unknownRoot]) {
      expect(
        await _owed(b, a.identity.deviceId, entry.key),
        isNotNull,
        reason: 'refused, not settled: the entry stays owed',
      );
    }
    expect(await _owed(b, a.identity.deviceId, allowed.key), isNull);
  });

  test('a peer cannot make this device serve a local file it named', () async {
    // The published map is written from peer-supplied manifests too, and it
    // stores the digest the peer sent for the URI it named — resolved against
    // *this* device's roots. So without a digest check, a paired peer could read
    // any file of its choosing under a managed root with one authenticated GET:
    // name the path, pick a hash. This is the reviewer's probe as a case. The
    // attacker advertises its own copy of the URI and makes it unavailable, so
    // the victim's pull 404s and the victim's own file is never overwritten —
    // the two files stay different content at one path.
    final victim = _Side('a');
    final attacker = _Side('b');
    File? attackerBlob;
    await victim.start(root);
    await attacker.start(
      root,
      vanishBlob: () async {
        final target = attackerBlob;
        if (target != null && await target.exists()) await target.delete();
      },
    );
    sides.addAll([victim, attacker]);
    await victim.engine.pairWithAddress(
      address: attacker.fakeAddress,
      pin: attacker.engine.openPairing(),
    );
    const uri = 'kelivo-file:///images/private.png';

    // The victim's file, in a managed root, referenced by no row of its own in
    // this first session — bytes a peer has no business reading.
    final private = _blobContent(byte: 42);
    await _writeBlob(victim, 'images/private.png', private);
    final privateHash = await _blobHash(victim, 'images/private.png');

    // The attacker's own bytes at the same relative path, advertised through its
    // ordinary row, and then taken away.
    attackerBlob = File('${attacker.dir.path}/images/private.png');
    await attackerBlob.parent.create(recursive: true);
    await attackerBlob.writeAsBytes(_blobContent(), flush: true);
    final claimedHash = await _blobHash(attacker, 'images/private.png');
    expect(claimedHash, isNot(privateHash));
    await _seedAssistant(attacker, uri: uri);

    // Session 1: the attacker's manifest is the only one naming the URI, so the
    // victim remembers the attacker's digest for its *own* path — and its pull
    // of that digest fails, leaving its bytes where they are.
    final first = await victim.engine.syncWithPeer(await victim.peer(attacker));
    expect(first.success, isTrue, reason: first.summary);
    expect(
      (await _owed(victim, attacker.identity.deviceId, uri))?.contentHash,
      claimedHash,
      reason: 'the trigger: the victim took up the digest the attacker named',
    );
    expect(await _blobBytes(victim, 'images/private.png'), private);

    // The victim's own row now names the same path — a row of its own, not the
    // attacker's re-written, so there is something new to advertise — and that
    // advertisement is what makes the *true* digest resolvable on this device:
    // the control for the GET below.
    await _seedAssistant(victim, uri: uri, id: 'a2', name: 'V');
    victim.manifestCalls.clear();
    final second = await victim.engine.syncWithPeer(
      await victim.peer(attacker),
    );
    expect(second.success, isTrue, reason: second.summary);
    expect(
      victim.manifestCalls.single.entries,
      1,
      reason: 'the true digest really was advertised this session',
    );
    expect(
      await _blobBytes(victim, 'images/private.png'),
      private,
      reason: 'nothing overwrote the victim file',
    );

    // What the attacker can send: an authenticated GET for the digest it chose.
    // It must not be answered with the victim's bytes.
    final (claimedStatus, claimedBody) = await _getBlob(
      victim,
      from: attacker,
      hash: claimedHash!,
    );
    expect(
      claimedStatus,
      HttpStatus.notFound,
      reason: 'a file whose bytes do not hash to the request is never served',
    );
    expect(
      claimedBody,
      isNot(private),
      reason: 'and its body is not the file the URI happens to name',
    );

    // The control: the same path, its true digest, is served — so the 404 above
    // is the verification, not a route that stopped answering.
    final (trueStatus, trueBody) = await _getBlob(
      victim,
      from: attacker,
      hash: privateHash!,
    );
    expect(trueStatus, HttpStatus.ok, reason: 'the true digest still serves');
    expect(trueBody, private);
  });

  test('a poisoned registry entry is not a read primitive after a relaunch', () async {
    // The durable variant of the case above. `registerLandedAssets` writes
    // `asset_<peer hash> → peer URI` from the peer's advertisement alone, and
    // that row is on disk, so unlike the published map it outlives a relaunch:
    // the map is cleared by `stop()` and the registry is not. That is what made
    // this the exfiltration path that survives a restart.
    final victim = _Side('a');
    final attacker = _Side('b');
    File? attackerBlob;
    await victim.start(root);
    await attacker.start(
      root,
      vanishBlob: () async {
        final target = attackerBlob;
        if (target != null && await target.exists()) await target.delete();
      },
    );
    sides.addAll([victim, attacker]);
    await victim.engine.pairWithAddress(
      address: attacker.fakeAddress,
      pin: attacker.engine.openPairing(),
    );
    const uri = 'kelivo-file:///images/private.png';

    // The victim's file, and this device's own registration for it — the row the
    // app writes when it stores content it hashed. It is the control for the GET
    // below, which runs after the published map is gone.
    final private = _blobContent(byte: 42);
    await _writeBlob(victim, 'images/private.png', private);
    final privateHash = (await _blobHash(victim, 'images/private.png'))!;
    await victim.repository.registerAsset(
      id: 'asset_$privateHash',
      contentHash: privateHash,
      path: uri,
      byteSize: private.length,
    );

    // The attacker's copy at the same relative path, referenced by a message
    // part (which is what the registration reads) and then removed, so the
    // victim's pull 404s and its own file is never overwritten.
    attackerBlob = File('${attacker.dir.path}/images/private.png');
    await attackerBlob.parent.create(recursive: true);
    await attackerBlob.writeAsBytes(_blobContent(), flush: true);
    final claimedHash = (await _blobHash(attacker, 'images/private.png'))!;
    expect(claimedHash, isNot(privateHash));
    await _seedConversationWithImage(attacker, id: 'c1', uri: uri);

    final session = await victim.engine.syncWithPeer(
      await victim.peer(attacker),
    );
    expect(session.success, isTrue, reason: session.summary);

    // The trigger, before the claim: the peer's digest is now in the durable
    // registry pointing at this device's URI, and the victim's file is intact.
    expect(
      await victim.repository.assetPathForContentHash(claimedHash),
      uri,
      reason: 'the peer wrote its own digest into the durable registry',
    );
    expect(await _blobBytes(victim, 'images/private.png'), private);

    // A relaunch: the published map is gone, the registry row is not.
    await victim.restartEngine();
    victim.registryLookups.clear();

    final (claimedStatus, claimedBody) = await _getBlob(
      victim,
      from: attacker,
      hash: claimedHash,
    );
    // The mechanism, before the verdict: the request reached the durable
    // registry — so what answers below is that branch, not a published entry
    // that survived the relaunch (which would make this case pass on the wrong
    // mechanism, or, before the fix, serve the file).
    expect(
      victim.registryLookups,
      contains(claimedHash),
      reason: 'the poisoned hash was resolved out of the durable registry',
    );
    expect(
      claimedStatus,
      HttpStatus.notFound,
      reason:
          'the registry maps a hash to a path; it does not prove the path holds '
          'that content, so the claim is verified like every other one',
    );
    expect(claimedBody, isNot(private));

    // The control: this device's own registration still serves, so the 404 is
    // the verification and not a registry that stopped answering.
    final (trueStatus, trueBody) = await _getBlob(
      victim,
      from: attacker,
      hash: privateHash,
    );
    expect(trueStatus, HttpStatus.ok, reason: 'its own content still serves');
    expect(trueBody, private);
  });
}
