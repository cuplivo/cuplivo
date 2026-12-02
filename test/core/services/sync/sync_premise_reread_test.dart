// A premise is re-read where it is used.
//
// One sync write or delete may only be judged by the state it was computed
// from. The half that changes — local rows, local files, the workspace switch,
// the history — is read again at the moment the write happens; the half that
// cannot change mid-session (the peer's manifest, which came with its hello,
// and the checkpoint, which came from disk) travels with the plan instead.
//
// Both faces of that rule are the same function asked a second time:
// `planRowSync` / `planWorkspaceContent` re-run against fresh local state. What
// the two faces are *not* allowed to do is share a reading: "the payload we
// sent" names a checkpoint entry, and "the row that is here now" names an
// action.
//
// One case per cell of the state table in the plan. Each case is here rather
// than in sync_engine_integration_test.dart because that file is the one place
// PR1-PR4 all land in.

import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_merge.dart';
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

/// One device: its own database, its own sync directory, a real listener.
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

  /// This device's loopback transport and the address peers dial it by. The
  /// address is the fake tunnel's, never a real tailcat one.
  late final LoopbackTailcatTransport transport;
  late final String address;
  late final ServerSocket listener;

  /// Runs once, at the one moment a session has packed its business rows and
  /// has not yet advanced the checkpoint for them — the window in which a user
  /// edit is invisible to the payload that is already on its way.
  Future<void> Function()? editAfterPlan;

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
    dataPlane = _PremisePlane(this);
    transport = LoopbackTailcatTransport();
    address = testTailcatAddress(label);
    engine = SyncEngine(
      identity: identity,
      store: store,
      dataPlane: dataPlane,
      transport: transport,
      onStateChanged: () {},
    );
    // In production the provider sets this from the running service; a pairing
    // request advertises it so the responder can dial back.
    engine.localAddress = address;
    listener = await bindTestListener();
    transport.registerListener(address, listener);
    await engine.start(listener);
  }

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

/// The data plane with one seam: a hook between "the rows are packed" and
/// "the checkpoint describes them".
class _PremisePlane extends SyncDataPlane {
  _PremisePlane(this.side)
    : super(
        repository: side.repository,
        chatService: side.chatService,
        businessRepository: side.businessRepository,
        businessPreferences: side.businessPreferences,
      );

  final _Side side;

  @override
  Future<({SyncBusinessPayload payload, Set<String> keys})> readBusinessRows({
    required Map<String, Set<String>> entityIds,
    required Set<String> preferenceKeys,
    Set<String> skipKeys = const {},
  }) async {
    final read = await super.readBusinessRows(
      entityIds: entityIds,
      preferenceKeys: preferenceKeys,
      skipKeys: skipKeys,
    );
    final edit = side.editAfterPlan;
    if (edit != null) {
      side.editAfterPlan = null;
      await edit();
    }
    return read;
  }
}

/// The value this device currently holds for [key], decoded.
///
/// A preference's stored string is its JSON form, so these assertions compare
/// the value and not its encoding.
Future<Object?> _preferenceValue(_Side side, String key) async {
  final rows = await side.businessRepository.syncReadPreferenceRows({key});
  if (rows.isEmpty) return null;
  return jsonDecode(rows.first['value'] as String);
}

/// The checkpoint digest this device's stored row for [key] produces.
///
/// Derived from the stored string rather than from the value written through the
/// API, so the assertion is about *which row* the entry names and not about how
/// a preference happens to be encoded on disk.
Future<String> _storedDigest(_Side side, String key) async {
  final row = (await side.businessRepository.syncReadPreferenceRows({
    key,
  })).single;
  return businessContentDigest(row['value'] as String);
}

/// A conversation on [side] with one message per entry in [contents].
Future<void> _seedConversation(
  _Side side, {
  required String id,
  required List<String> contents,
}) async {
  final messages = [
    for (final (index, content) in contents.indexed)
      ChatMessage(
        id: '$id-m$index',
        conversationId: id,
        role: index.isEven ? 'user' : 'assistant',
        content: content,
      ),
  ];
  await side.repository.putMigrationBatch(
    conversations: [
      Conversation(
        id: id,
        title: id,
      ).copyWith(messageIds: [for (final message in messages) message.id]),
    ],
    messages: [
      for (final (index, message) in messages.indexed)
        (message: message, messageOrder: index),
    ],
    toolEventsByMessageId: const {},
    geminiSignaturesByMessageId: const {},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory root;
  late PathProviderPlatform previousPathProvider;

  /// Two paired devices: [a] initiates, [b] answers.
  Future<({_Side a, _Side b})> pair() async {
    final a = _Side('a');
    await a.start(root);
    final b = _Side('b');
    await b.start(root);
    // Both directions of the loopback tunnel: the pairing dials b's address,
    // and b's reverse dial (blob and workspace pulls) comes back to a's.
    a.transport.registerListener(b.address, b.listener);
    b.transport.registerListener(a.address, a.listener);
    final pin = b.engine.openPairing();
    await a.engine.pairWithAddress(address: b.address, pin: pin);
    addTearDown(() async {
      await a.dispose();
      await b.dispose();
    });
    return (a: a, b: b);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_premise_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPathProvider;
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  group('a premise is re-read where it is used', () {
    test(
      'a sent business row is checkpointed as sent, not as it now stands',
      () async {
        final (:a, :b) = await pair();
        await a.businessPreferences.setString('user_name', 'sent-value');
        final sentDigest = await _storedDigest(a, 'user_name');

        // The edit lands after the push read the row and before the checkpoint
        // describes it: the row that travelled is 'sent-value', the row that is
        // here is 'edited-value'.
        a.editAfterPlan = () =>
            a.businessPreferences.setString('user_name', 'edited-value');

        final first = await a.engine.syncWithPeer(await a.peer(b));
        expect(first.success, isTrue, reason: first.summary);
        final editedDigest = await _storedDigest(a, 'user_name');
        expect(sentDigest, isNot(editedDigest));

        // The evidence face: the entry names what crossed the wire.
        final entry = (await a.store.loadCheckpoint(
          b.identity.deviceId,
        )).preferences['user_name'];
        expect(
          entry?.digest,
          sentDigest,
          reason:
              'a checkpoint entry claims what the peer holds, and the peer '
              'holds the row that was pushed',
        );
        expect(
          entry?.digest,
          isNot(editedDigest),
          reason: 'an unsent edit must never be recorded as peer-seen',
        );
        expect(await _preferenceValue(b, 'user_name'), 'sent-value');

        // The damage the old reading did is not a missed send, it is a pull:
        // with the edit in the checkpoint, the next session plans
        // `mine == checkpoint` and concludes the peer has newer content.
        await a.engine.syncWithPeer(await a.peer(b));
        expect(
          await _preferenceValue(b, 'user_name'),
          'edited-value',
          reason: 'the next session must deliver the edit the first one missed',
        );
        expect(
          await _preferenceValue(a, 'user_name'),
          'edited-value',
          reason: "the peer's older row must not replace the local edit",
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'a conversation deletion does not run on a copy written since the plan',
      () async {
        final (:a, :b) = await pair();
        await _seedConversation(a, id: 'conv-1', contents: ['hello']);
        // The two sides agree on it, so a checkpoint entry exists.
        final agreed = await a.engine.syncWithPeer(await a.peer(b));
        expect(agreed.success, isTrue, reason: agreed.summary);

        // The peer removes its copy: the next plan is a deletion of ours.
        await b.repository.deleteConversation('conv-1');

        // The write lands after the plan was computed and before the deletion
        // loop reaches it: a message the user typed while the session ran, which
        // is the same shape as a rename to the plan's delete branch (an edit
        // beats a delete) and changes the digest as well as the row clock.
        a.editAfterPlan = () => _seedConversation(
          a,
          id: 'conv-1',
          contents: ['hello', 'written while the session ran'],
        );

        final report = await a.engine.syncWithPeer(await a.peer(b));
        expect(report.success, isTrue, reason: report.summary);
        expect(
          await a.repository.syncReadConversationRow('conv-1'),
          isNotNull,
          reason:
              'an edit beats the deletion, and this one was made after it '
              'was planned',
        );
        expect(
          report.deletedBlocked,
          1,
          reason: 'the skip has to be visible: the row is still here',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'a business deletion does not run on a row written since the plan',
      () async {
        final (:a, :b) = await pair();
        await a.businessPreferences.setString('user_name', 'agreed');
        final agreed = await a.engine.syncWithPeer(await a.peer(b));
        expect(agreed.success, isTrue, reason: agreed.summary);

        await b.businessRepository.syncDeletePreference('user_name');

        a.editAfterPlan = () =>
            a.businessPreferences.setString('user_name', 'written-now');

        final report = await a.engine.syncWithPeer(await a.peer(b));
        expect(report.success, isTrue, reason: report.summary);
        expect(
          await _preferenceValue(a, 'user_name'),
          'written-now',
          reason: 'the row the user just wrote into must survive the deletion',
        );
        expect(report.deletedBlocked, 1);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });
}
