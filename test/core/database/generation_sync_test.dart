import 'dart:convert';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/generation_sync.dart';
import 'package:Cuplivo/core/database/media_repository.dart';
import 'package:Cuplivo/core/models/media_creation.dart';
import 'package:Cuplivo/core/services/sync/blob_sync.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Create tables as sync entities: what travels, what stays, and in what
/// order it lands.
void main() {
  late AppDatabase db;
  late MediaRepository media;
  late GenerationSyncStore store;

  setUp(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = AppDatabase(NativeDatabase.memory());
    media = MediaRepository(db);
    store = GenerationSyncStore(db);
  });

  tearDown(() => db.close());

  Future<void> putTopic(
    String id, {
    String title = 'A topic',
    String source = 'prompt',
    int createdAt = 1000,
    int? updatedAt,
  }) => db.customStatement(
    'INSERT INTO generation_topic_rows '
    '(id, title, title_source, created_at, updated_at) VALUES (?,?,?,?,?);',
    [id, title, source, createdAt, updatedAt ?? createdAt],
  );

  Future<void> putBatch(
    String id, {
    String? topicId = 't1',
    String status = 'succeeded',
    int createdAt = 2000,
    int? finishedAt = 3000,
    String source = 'workbench',
    String? conversationId,
    String? messageId,
  }) => db.customStatement(
    'INSERT INTO generation_batch_rows '
    '(id, topic_id, provider_id, model_id, mode, prompt, negative_prompt, '
    'params_json, references_json, status, error_json, source, parent_item_id, '
    'conversation_id, message_id, created_at, started_at, finished_at) '
    'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);',
    [
      id,
      topicId,
      'provider-1',
      'model-1',
      'image',
      'a prompt',
      null,
      '{}',
      '[]',
      status,
      null,
      source,
      null,
      conversationId,
      messageId,
      createdAt,
      createdAt,
      finishedAt,
    ],
  );

  Future<void> putItem(
    String id, {
    String batchId = 'b1',
    int ordinal = 0,
    String status = 'ready',
    String? path,
    String? thumbnailPath,
    int createdAt = 4000,
    bool favorite = false,
  }) => db.customStatement(
    'INSERT INTO generation_item_rows '
    '(id, batch_id, ordinal, mode, path, thumbnail_path, width, height, '
    'duration_ms, mime, byte_size, revised_prompt, favorite, status, created_at) '
    'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);',
    [
      id,
      batchId,
      ordinal,
      'image',
      path ?? 'kelivo-file:///generations/b1/$id.png',
      thumbnailPath,
      512,
      512,
      null,
      'image/png',
      10,
      null,
      favorite ? 1 : 0,
      status,
      createdAt,
    ],
  );

  Map<String, dynamic> topicWire(String id) => {
    'id': id,
    'payload': jsonEncode({
      'id': id,
      'title': 'Peer topic',
      'title_source': 'manual',
      'created_at': 5000,
    }),
    'updated_at': 5000,
    'sort_order': 0,
  };

  Map<String, dynamic> batchWire(
    String id, {
    String? topicId = 't1',
    String status = 'succeeded',
    String prompt = 'peer prompt',
  }) => {
    'id': id,
    'payload': jsonEncode({
      'id': id,
      'topic_id': topicId,
      'provider_id': 'peer-provider',
      'model_id': 'peer-model',
      'mode': 'image',
      'prompt': prompt,
      'negative_prompt': null,
      'params_json': '{"size":"1024"}',
      'references_json': '[]',
      'status': status,
      'error_json': null,
      'source': 'chat',
      'parent_item_id': null,
      'conversation_id': 'c1',
      'message_id': 'm1',
      'created_at': 6000,
      'started_at': 6000,
      'finished_at': 7000,
    }),
    'updated_at': 7000,
    'sort_order': 0,
  };

  Map<String, dynamic> itemWire(
    String id, {
    String batchId = 'b1',
    String? path,
    int updatedAt = 8000,
  }) => {
    'id': id,
    'payload': jsonEncode({
      'id': id,
      'batch_id': batchId,
      'ordinal': 0,
      'mode': 'image',
      'path': path ?? 'kelivo-file:///generations/b1/$id.png',
      'thumbnail_path': null,
      'width': 512,
      'height': 512,
      'duration_ms': null,
      'mime': 'image/png',
      'byte_size': 10,
      'revised_prompt': null,
      'status': 'ready',
      'created_at': 8000,
    }),
    'updated_at': updatedAt,
    'sort_order': 0,
  };

  test('only terminal state is offered, and an item needs its batch', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putBatch('b2', status: 'running', finishedAt: null);
    await putBatch('b3', topicId: null, status: 'failed');
    await putItem('i1');

    final refs = await store.refs();
    final byKind = <String, Set<String>>{};
    for (final ref in refs) {
      (byKind[ref.kindWire] ??= <String>{}).add(ref.id);
    }

    expect(byKind[GenerationSyncKind.topic.wireName], {'t1'});
    // b1 finished with pictures; b2 is still running on this device and has
    // produced nothing yet; b3 failed here and its retry belongs to this
    // device's provider call.
    expect(byKind[GenerationSyncKind.batch.wireName], {'b1'});
    expect(byKind[GenerationSyncKind.item.wireName], {'i1'});
  });

  test('a batch retried in place keeps its pictures offered', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putItem('i1');

    // A chat-image retry re-queues the same batch id and clears its finish time.
    // Withdrawing the row now would read to the peer as a deletion, and the
    // picture it already has would vanish until (or unless) the retry finished.
    await db.customStatement(
      "UPDATE generation_batch_rows SET status='queued', finished_at=NULL "
      "WHERE id='b1';",
    );

    final refs = await store.refs();
    expect(refs.map((ref) => ref.id), containsAll(<String>['b1', 'i1']));
    final rows = await store.readRows(GenerationSyncKind.batch, {'b1'});
    final payload = jsonDecode(rows.single['payload'] as String) as Map;
    expect(
      payload['status'],
      'partial',
      reason: 'a retried batch is published with the terminal face it had',
    );
    expect(await store.ids(GenerationSyncKind.item), {'i1'});
  });

  test('a finished batch that produced nothing still travels', () async {
    await putTopic('t1');
    await putBatch('b1', status: 'partial');
    expect(await store.ids(GenerationSyncKind.batch), {'b1'});
  });

  test('favorite stays device-local and survives an incoming apply', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putItem('i1', favorite: true);

    final rows = await store.readRows(GenerationSyncKind.item, {'i1'});
    final payload = jsonDecode(rows.single['payload'] as String) as Map;
    expect(payload.containsKey('favorite'), isFalse);

    // The peer's copy wins the clock, but it carries no favourite: the local
    // one is this device's taste and must survive the write.
    final outcome = await store.apply(
      {
        GenerationSyncKind.item.wireName: [itemWire('i1', updatedAt: 9000)],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );
    expect(outcome.rowsWritten, 1);
    expect(
      outcome.acceptedKeys,
      contains(syncBusinessKey(GenerationSyncKind.item.wireName, 'i1')),
    );
    final row = await (db.select(
      db.generationItemRows,
    )..where((row) => row.id.equals('i1'))).getSingle();
    expect(row.favorite, isTrue);
    expect(row.path, 'kelivo-file:///generations/b1/i1.png');
  });

  test(
    'a child landing before its parent is held, not a broken session',
    () async {
      final outcome = await store.apply(
        {
          GenerationSyncKind.item.wireName: [itemWire('i1')],
          GenerationSyncKind.batch.wireName: [batchWire('b1')],
          GenerationSyncKind.topic.wireName: [topicWire('t1')],
        },
        myDeviceId: 'device-a',
        peerDeviceId: 'device-b',
      );

      expect(outcome.rowsWritten, 3);
      expect(outcome.acceptedKeys, hasLength(3));
      expect(await store.ids(GenerationSyncKind.topic), {'t1'});
      expect(await store.ids(GenerationSyncKind.batch), {'b1'});
      expect(await store.ids(GenerationSyncKind.item), {'i1'});
      final batch = await media.batch('b1');
      expect(batch!.topicId, 't1');
      expect(batch.conversationId, 'c1');
    },
  );

  test(
    'a child whose parent never arrives is dropped without a receipt',
    () async {
      final outcome = await store.apply(
        {
          GenerationSyncKind.item.wireName: [itemWire('i1', batchId: 'ghost')],
        },
        myDeviceId: 'device-a',
        peerDeviceId: 'device-b',
      );

      expect(outcome.rowsWritten, 0);
      expect(outcome.acceptedKeys, isEmpty);
      expect(await store.ids(GenerationSyncKind.item), isEmpty);
    },
  );

  test('a non-terminal row cannot be planted by a peer', () async {
    await putTopic('t1');
    final outcome = await store.apply(
      {
        GenerationSyncKind.batch.wireName: [batchWire('b1', status: 'running')],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );

    expect(outcome.rowsWritten, 0);
    expect(outcome.acceptedKeys, isEmpty);
    expect(await store.ids(GenerationSyncKind.batch), isEmpty);
  });

  test('the newer clock wins and losing content is counted', () async {
    await putTopic('t1', title: 'Local', createdAt: 1000, updatedAt: 1000);
    final older = topicWire('t1')..['updated_at'] = 999;
    final olderOutcome = await store.apply(
      {
        GenerationSyncKind.topic.wireName: [older],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );
    expect(olderOutcome.rowsWritten, 0);
    expect(olderOutcome.rowsLost, 0);
    expect((await media.watchTopics().first).single.title, 'Local');

    final newer = topicWire('t1')..['updated_at'] = 5000;
    final newerOutcome = await store.apply(
      {
        GenerationSyncKind.topic.wireName: [newer],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );
    expect(newerOutcome.rowsWritten, 1);
    expect(newerOutcome.rowsLost, 1);
    // The gallery reads the tables through drift streams, so the apply has to
    // *notify* them: a write that bypassed the stream would leave the picture
    // invisible until some unrelated write happened.
    expect((await media.watchTopics().first).single.title, 'Peer topic');
  });

  test('a rename moves the clock and changes the manifest digest', () async {
    await putTopic('t1', title: 'Old', updatedAt: 1000);
    final before = (await store.refs()).single;

    await media.renameTopic('t1', 'Renamed', GenerationTitleSource.manual);
    final after = (await store.refs()).single;

    expect(after.updatedAtUs, greaterThan(before.updatedAtUs));
    expect(after.digest, isNot(before.digest));
  });

  test('deleting a topic or a batch takes the children with it', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putItem('i1');
    await putItem('i2', ordinal: 1);

    expect(await store.delete(GenerationSyncKind.item, 'i2'), isTrue);
    expect(await store.ids(GenerationSyncKind.item), {'i1'});

    expect(await store.delete(GenerationSyncKind.topic, 't1'), isTrue);
    expect(await store.ids(GenerationSyncKind.topic), isEmpty);
    expect(await store.ids(GenerationSyncKind.batch), isEmpty);
    expect(await store.ids(GenerationSyncKind.item), isEmpty);
  });

  test('the wire payload is what the blob plane scans', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putItem(
      'i1',
      thumbnailPath: 'kelivo-file:///generations/b1/thumbs/i1.png',
    );

    final rows = await store.readRows(GenerationSyncKind.item, {'i1'});
    expect(kelivoFileUrisInRows(rows, columns: const ['payload']), {
      'kelivo-file:///generations/b1/i1.png',
      'kelivo-file:///generations/b1/thumbs/i1.png',
    });
  });
}
