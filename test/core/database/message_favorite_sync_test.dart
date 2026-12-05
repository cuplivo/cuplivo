import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/database/message_favorite_sync.dart';
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/sync/sync_merge.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/sync_payload.dart';

/// The star's business-face host: identity, LWW and the delete rules.
void main() {
  final day = DateTime.utc(2026, 12, 17, 12);

  late Directory binRoot;
  late AppDatabase database;
  late ChatDatabaseRepository chat;
  late BusinessRepository business;
  late RecycleService recycle;
  late BusinessRepository businessWithRecycle;

  setUp(() async {
    binRoot = await Directory.systemTemp.createTemp('message_favorite_sync_');
    database = AppDatabase(
      NativeDatabase.memory(setup: AppDatabase.installSearchFunctions),
    );
    chat = ChatDatabaseRepository(database);
    business = BusinessRepository(database);
    recycle = RecycleService(
      database,
      store: RecycleStore(directory: () async => binRoot),
    );
    businessWithRecycle = BusinessRepository(database, recycle: recycle);
    await chat.ensureReady();
  });

  tearDown(() async {
    await chat.close();
    if (await binRoot.exists()) await binRoot.delete(recursive: true);
  });

  Future<void> seedConversation() => chat.putMigrationBatch(
    conversations: [
      Conversation(
        id: 'c1',
        title: 'Chat',
      ).copyWith(messageIds: const ['u1', 'a1']),
    ],
    messages: [
      (
        message: ChatMessage(
          id: 'u1',
          conversationId: 'c1',
          role: 'user',
          content: 'question',
          timestamp: day,
        ),
        messageOrder: 0,
      ),
      (
        message: ChatMessage(
          id: 'a1',
          conversationId: 'c1',
          role: 'assistant',
          content: 'answer',
          timestamp: day,
        ),
        messageOrder: 1,
      ),
    ],
    toolEventsByMessageId: const {},
    geminiSignaturesByMessageId: const {},
  );

  Map<String, dynamic> favoriteRow({
    String id = 'a1',
    String ownerId = 'c1',
    String payload = '{}',
    required int updatedAt,
    int? sortOrder,
  }) => {
    'kind': MessageFavoriteSyncStore.wireName,
    'id': id,
    'owner_id': ownerId,
    'payload': payload,
    'sort_order': sortOrder ?? updatedAt,
    'updated_at': updatedAt,
  };

  test('a star is a business row with the message identity', () async {
    await seedConversation();
    final starredAt = day.add(const Duration(minutes: 1));
    final at = starredAt.microsecondsSinceEpoch;
    await chat.favorites.add('a1', at: starredAt);

    final refs = await business.syncEntityRefs();
    final ref = refs.singleWhere(
      (ref) => ref.kindWire == MessageFavoriteSyncStore.wireName,
    );
    expect(ref.id, 'a1');
    expect(ref.updatedAtUs, at);
    expect(ref.digest, entityRowDigest('{}', at));
    expect(await business.syncEntityIds(MessageFavoriteSyncStore.wireName), {
      'a1',
    });
    expect(
      BusinessRepository.isSyncedEntityWire(MessageFavoriteSyncStore.wireName),
      isTrue,
    );
    expect(
      BusinessRepository.syncedEntityIdColumn(
        MessageFavoriteSyncStore.wireName,
      ),
      MessageFavoriteSyncStore.idColumn,
    );

    final row = (await business.syncReadEntityRows(
      MessageFavoriteSyncStore.wireName,
      {'a1'},
    )).single;
    expect(row['id'], 'a1');
    expect(row['owner_id'], 'c1');
    expect(row['payload'], '{}');
    expect(row['sort_order'], at);
    expect(row['updated_at'], at);
  });

  test('an incoming star merges by the business clock', () async {
    await seedConversation();
    final first = day.add(const Duration(minutes: 1)).microsecondsSinceEpoch;
    final older = first - 1000;
    final newer = first + 1000;
    await chat.favorites.add(
      'a1',
      at: DateTime.fromMicrosecondsSinceEpoch(first),
    );

    var outcome = await business.syncApplyBusinessRows(
      entities: {
        MessageFavoriteSyncStore.wireName: [
          favoriteRow(
            ownerId: 'c1',
            payload: '{"source":"older"}',
            updatedAt: older,
          ),
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.acceptedKeys, {
      syncBusinessKey(MessageFavoriteSyncStore.wireName, 'a1'),
    });
    expect(outcome.entityRowsWritten, 0);
    var row = (await business.syncReadEntityRows(
      MessageFavoriteSyncStore.wireName,
      {'a1'},
    )).single;
    expect(row['sort_order'], first);
    expect(row['payload'], '{}');

    outcome = await business.syncApplyBusinessRows(
      entities: {
        MessageFavoriteSyncStore.wireName: [
          favoriteRow(
            ownerId: 'c1',
            payload: '{"source":"newer"}',
            updatedAt: newer,
          ),
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.acceptedKeys, {
      syncBusinessKey(MessageFavoriteSyncStore.wireName, 'a1'),
    });
    expect(outcome.entityRowsWritten, 1);
    row = (await business.syncReadEntityRows(
      MessageFavoriteSyncStore.wireName,
      {'a1'},
    )).single;
    expect(row['sort_order'], newer);
    expect(row['updated_at'], newer);
    expect(row['payload'], '{"source":"newer"}');
  });

  test('a star for a message not here yet is refused, then lands', () async {
    final at = day.microsecondsSinceEpoch;
    final row = favoriteRow(updatedAt: at);
    var outcome = await business.syncApplyBusinessRows(
      entities: {
        MessageFavoriteSyncStore.wireName: [row],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.acceptedKeys, isEmpty);
    expect(outcome.entityRowsWritten, 0);
    expect(
      await business.syncReadEntityRows(MessageFavoriteSyncStore.wireName, {
        'a1',
      }),
      isEmpty,
    );

    await seedConversation();
    outcome = await business.syncApplyBusinessRows(
      entities: {
        MessageFavoriteSyncStore.wireName: [
          favoriteRow(ownerId: 'other', updatedAt: at),
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.acceptedKeys, isEmpty);
    expect(
      await business.syncReadEntityRows(MessageFavoriteSyncStore.wireName, {
        'a1',
      }),
      isEmpty,
    );

    outcome = await business.syncApplyBusinessRows(
      entities: {
        MessageFavoriteSyncStore.wireName: [row],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.acceptedKeys, {
      syncBusinessKey(MessageFavoriteSyncStore.wireName, 'a1'),
    });
    expect(outcome.entityRowsWritten, 1);
    final stored = (await business.syncReadEntityRows(
      MessageFavoriteSyncStore.wireName,
      {'a1'},
    )).single;
    expect(stored['owner_id'], 'c1');
  });

  test('every required wire column is enforced', () async {
    await seedConversation();
    final base = favoriteRow(updatedAt: day.microsecondsSinceEpoch);
    for (final column in MessageFavoriteSyncStore.requiredColumns) {
      final row = Map<String, dynamic>.of(base)..remove(column);
      final outcome = await business.syncApplyBusinessRows(
        entities: {
          MessageFavoriteSyncStore.wireName: [row],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );
      expect(
        outcome.acceptedKeys,
        isEmpty,
        reason: 'a row without $column is not held',
      );
      expect(
        await business.syncReadEntityRows(MessageFavoriteSyncStore.wireName, {
          'a1',
        }),
        isEmpty,
        reason: 'a row without $column is not written',
      );
    }
  });

  test(
    'a peer delete removes the row without a bin entry or tombstone',
    () async {
      await seedConversation();
      await chat.favorites.add('a1', at: day);
      expect(await recycle.list(), isEmpty);

      expect(
        await businessWithRecycle.syncDeleteEntity(
          MessageFavoriteSyncStore.wireName,
          'a1',
        ),
        isTrue,
      );
      await recycle.settle();
      expect(await recycle.list(), isEmpty);
      expect(
        await businessWithRecycle.syncReadEntityRows(
          MessageFavoriteSyncStore.wireName,
          {'a1'},
        ),
        isEmpty,
      );
      expect(await chat.readTombstones(), isEmpty);
      expect(
        await businessWithRecycle.syncDeleteEntity(
          MessageFavoriteSyncStore.wireName,
          'a1',
        ),
        isTrue,
        reason: 'deleting an absent favorite is the requested absence',
      );
    },
  );

  test('a negative star position is refused, not thrown', () async {
    await seedConversation();
    final at = day.microsecondsSinceEpoch;
    final outcome = await business.syncApplyBusinessRows(
      entities: {
        MessageFavoriteSyncStore.wireName: [
          favoriteRow(updatedAt: at, sortOrder: -1),
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.acceptedKeys, isEmpty);
    expect(
      await business.syncReadEntityRows(MessageFavoriteSyncStore.wireName, {
        'a1',
      }),
      isEmpty,
    );
  });

  test('a peer message deletion removes its star locally', () async {
    await seedConversation();
    await chat.favorites.add('a1', at: day);
    final conversation = await chat.syncReadConversationRow('c1');
    final messages = await chat.syncReadMessageRows('c1');
    final user = messages.singleWhere((row) => row['id'] == 'u1');
    final mutation = await database
        .customSelect(
          'SELECT COALESCE(updated_at, timestamp) AS mutation_us '
          'FROM message_rows WHERE id = ?;',
          variables: const [Variable<String>('a1')],
        )
        .getSingle();

    final outcome = await chat.syncApplySubtree(
      payload: subtreePayload(conversation: conversation!, messages: [user]),
      myDeviceId: 'me',
      peerDeviceId: 'peer',
      checkpointRows: {'a1': mutation.read<int>('mutation_us')},
    );
    expect(outcome.deferred, isFalse);
    expect(outcome.deletedMessages, 1);
    expect(
      (await chat.syncReadMessageRows('c1')).map((row) => row['id']),
      isNot(contains('a1')),
    );
    expect(
      await business.syncReadEntityRows(MessageFavoriteSyncStore.wireName, {
        'a1',
      }),
      isEmpty,
    );
  });
}
