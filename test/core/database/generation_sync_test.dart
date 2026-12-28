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

  test('a batch retried in place keeps its pictures and its clock', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putItem('i1');
    final before = (await store.refs()).firstWhere(
      (ref) => ref.kindWire == GenerationSyncKind.batch.wireName,
    );

    // The real retry path: a chat-image retry re-queues the same batch id. It
    // must not clear `finished_at` — that is the clock the peer already agreed
    // on, and a clock that falls can never win last-write-wins.
    await media.requeueForRetry('b1');

    final refs = await store.refs();
    expect(refs.map((ref) => ref.id), containsAll(<String>['b1', 'i1']));
    final during = refs.firstWhere(
      (ref) => ref.kindWire == GenerationSyncKind.batch.wireName,
    );
    expect(
      during.updatedAtUs,
      before.updatedAtUs,
      reason: 'a retry is not a clock event',
    );
    final rows = await store.readRows(GenerationSyncKind.batch, {'b1'});
    final payload = jsonDecode(rows.single['payload'] as String) as Map;
    expect(
      payload['status'],
      'partial',
      reason: 'the peer must not be offered the retry as work',
    );
    expect(await store.ids(GenerationSyncKind.item), {'i1'});
  });

  test('a retry that ends badly keeps the published picture', () async {
    for (final failure in ['failed', 'cancelled', 'interrupted']) {
      await putTopic('t1');
      await putBatch('b1', status: 'partial');
      await putItem('i1');

      await db.customStatement(
        "UPDATE generation_batch_rows SET status=?, finished_at=5000 "
        "WHERE id='b1';",
        [failure],
      );

      final refs = await store.refs();
      expect(
        refs.map((ref) => ref.id),
        containsAll(<String>['b1', 'i1']),
        reason:
            'a batch that still holds a picture must not be withdrawn on '
            '$failure, or the peer reads it as a deletion',
      );
      final batchRef = refs.firstWhere(
        (ref) => ref.kindWire == GenerationSyncKind.batch.wireName,
      );
      expect(batchRef.updatedAtUs, 5000);
      final rows = await store.readRows(GenerationSyncKind.batch, {'b1'});
      final payload = jsonDecode(rows.single['payload'] as String) as Map;
      expect(payload['status'], 'partial');

      // A retry of a batch with no picture is still not offered: nothing to
      // show, and the failure is this device's business.
      await db.customStatement('DELETE FROM generation_item_rows;');
      expect(await store.ids(GenerationSyncKind.batch), isEmpty);

      await db.customStatement('DELETE FROM generation_batch_rows;');
      await db.customStatement('DELETE FROM generation_topic_rows;');
    }
  });

  test(
    'a failed batch that never produced a picture does not travel',
    () async {
      await putTopic('t1');
      await putBatch('b1', status: 'failed');
      expect(await store.ids(GenerationSyncKind.batch), isEmpty);
    },
  );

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

  test('two retries on the same ordinal settle on one owner', () async {
    await putTopic('t1');
    await putBatch('b1');
    // The local retry won the race first and took ordinal 1.
    await putItem('local', ordinal: 1, createdAt: 4000);

    // The peer's retry is newer and also names ordinal 1. A unique
    // (batch_id, ordinal) violation here used to abort the whole session.
    final newer = await store.apply(
      {
        GenerationSyncKind.item.wireName: [
          itemWire('peer-newer', batchId: 'b1', updatedAt: 9000)
            ..['payload'] = jsonEncode({
              'id': 'peer-newer',
              'batch_id': 'b1',
              'ordinal': 1,
              'mode': 'image',
              'path': 'kelivo-file:///generations/b1/peer-newer.png',
              'thumbnail_path': null,
              'width': 1,
              'height': 1,
              'duration_ms': null,
              'mime': 'image/png',
              'byte_size': 4,
              'revised_prompt': null,
              'status': 'ready',
              'created_at': 9000,
            }),
        ],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );
    expect(newer.rowsWritten, 1);
    // The newer row owns the slot; the older one moved to its deterministic
    // ordinal, which both devices compute from the id alone.
    final rows = await (db.select(db.generationItemRows)).get();
    final ordinals = {for (final row in rows) row.id: row.ordinal};
    expect(ordinals['peer-newer'], 1);
    expect(ordinals['local'], greaterThan(1000000));

    // The same verdict on the other device, expressed from the other side: an
    // older incoming row at the slot loses it and takes its own ordinal.
    final older = await store.apply(
      {
        GenerationSyncKind.item.wireName: [
          itemWire('peer-older', batchId: 'b1', updatedAt: 8000)
            ..['payload'] = jsonEncode({
              'id': 'peer-older',
              'batch_id': 'b1',
              'ordinal': 1,
              'mode': 'image',
              'path': 'kelivo-file:///generations/b1/peer-older.png',
              'thumbnail_path': null,
              'width': 1,
              'height': 1,
              'duration_ms': null,
              'mime': 'image/png',
              'byte_size': 4,
              'revised_prompt': null,
              'status': 'ready',
              'created_at': 3000,
            }),
        ],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );
    expect(older.rowsWritten, 1);
    expect(
      await store
          .readRows(GenerationSyncKind.item, {'peer-older'})
          .then(
            (rows) =>
                (jsonDecode(rows.single['payload'] as String)
                    as Map)['ordinal'],
          ),
      greaterThan(1000000),
    );
  });

  test('a nullable column with the wrong type never reaches a watch', () async {
    await putTopic('t1');
    await putBatch('b1');
    Map<String, dynamic> withPayload(
      Map<String, dynamic> row,
      Map<String, Object?> changes,
    ) {
      final payload =
          jsonDecode(row['payload'] as String) as Map<String, dynamic>;
      payload.addAll(changes);
      row['payload'] = jsonEncode(payload);
      return row;
    }

    final malformedBatches = <Map<String, dynamic>>[
      withPayload(batchWire('b-bad-topic'), {'topic_id': 42}),
      withPayload(batchWire('b-bad-negative'), {
        'negative_prompt': {'not': 'text'},
      }),
      withPayload(batchWire('b-bad-parent-item'), {
        'parent_item_id': ['not', 'text'],
      }),
      withPayload(batchWire('b-bad-conversation'), {'conversation_id': 42}),
      withPayload(batchWire('b-bad-message'), {'message_id': true}),
      withPayload(batchWire('b-bad-started'), {'started_at': 'not-a-time'}),
      withPayload(batchWire('b-bad-finished'), {'finished_at': 1.5}),
    ];
    final malformedItems = <Map<String, dynamic>>[
      withPayload(itemWire('i-bad-thumbnail'), {
        'thumbnail_path': {'not': 'text'},
      }),
      withPayload(itemWire('i-bad-width'), {'width': 'wide'}),
      withPayload(itemWire('i-bad-height'), {'height': 1.5}),
      withPayload(itemWire('i-bad-duration'), {
        'duration_ms': ['not', 'int'],
      }),
      withPayload(itemWire('i-bad-revised'), {'revised_prompt': true}),
    ];

    final outcome = await store.apply(
      {
        GenerationSyncKind.batch.wireName: [
          ...malformedBatches,
          batchWire('b-good'),
        ],
        GenerationSyncKind.item.wireName: [
          ...malformedItems,
          itemWire('i-good'),
        ],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );

    // apply then read/watch the tables a malformed row would poison. Drift's
    // generated row mapping is the reader that would throw, not SQLite.
    final batches = await media.watchBatches().first;
    expect(batches.map((batch) => batch.id), unorderedEquals(['b1', 'b-good']));
    final items = await media.watchItems().first;
    expect(items.map((item) => item.id), ['i-good']);
    expect(outcome.rowsWritten, 2, reason: 'only the two good rows may land');
    expect(await store.ids(GenerationSyncKind.batch), {
      'b1',
      'b-good',
    }, reason: 'no nullable-typed malformed batch was installed');
    expect(await store.ids(GenerationSyncKind.item), {'i-good'});
    expect(await media.batch('b-bad-started'), isNull);
    expect(await media.item('i-bad-width'), isNull);
  });

  test('malformed rows are refused without aborting the apply', () async {
    await putTopic('t1');
    await putBatch('b1');
    final goodTopic = topicWire('t9')
      ..['payload'] = jsonEncode({
        'id': 't9',
        'title': 'Good',
        'title_source': 'manual',
        'created_at': 7000,
      });
    final malformed = <String, List<Map<String, dynamic>>>{
      GenerationSyncKind.topic.wireName: [
        // Unknown enum value: SQLite would accept the text, the app would throw.
        topicWire('t-bad-source')
          ..['payload'] = jsonEncode({
            'id': 't-bad-source',
            'title': 'x',
            'title_source': 'not-a-source',
            'created_at': 7000,
          }),
      ],
      GenerationSyncKind.batch.wireName: [
        batchWire('b-empty-topic', topicId: ''),
        batchWire('b-bad-mode')
          ..['payload'] = jsonEncode({
            'id': 'b-bad-mode',
            'topic_id': 't1',
            'provider_id': 'p',
            'model_id': 'm',
            'mode': 'not-a-mode',
            'prompt': 'x',
            'negative_prompt': null,
            'params_json': '{}',
            'references_json': '[]',
            'status': 'succeeded',
            'error_json': null,
            'source': 'workbench',
            'parent_item_id': null,
            'conversation_id': null,
            'message_id': null,
            'created_at': 7000,
            'started_at': null,
            'finished_at': 7000,
          }),
        batchWire('b-bad-source')
          ..['payload'] = jsonEncode({
            'id': 'b-bad-source',
            'topic_id': 't1',
            'provider_id': 'p',
            'model_id': 'm',
            'mode': 'image',
            'prompt': 'x',
            'negative_prompt': null,
            'params_json': '{}',
            'references_json': '[]',
            'status': 'succeeded',
            'error_json': null,
            'source': 'not-a-source',
            'parent_item_id': null,
            'conversation_id': null,
            'message_id': null,
            'created_at': 7000,
            'started_at': null,
            'finished_at': 7000,
          }),
        // A crafted active row is refused too.
        batchWire('b-running', status: 'running'),
      ],
      GenerationSyncKind.item.wireName: [
        // Its batch does not exist (and an empty id must not bypass that).
        itemWire('i-ghost', batchId: 'ghost'),
        itemWire('i-empty-batch', batchId: ''),
        itemWire('i-pending')
          ..['payload'] = jsonEncode({
            'id': 'i-pending',
            'batch_id': 'b1',
            'ordinal': 7,
            'mode': 'image',
            'path': 'kelivo-file:///generations/b1/i-pending.png',
            'thumbnail_path': null,
            'width': 1,
            'height': 1,
            'duration_ms': null,
            'mime': 'image/png',
            'byte_size': 4,
            'revised_prompt': null,
            'status': 'pending',
            'created_at': 7000,
          }),
      ],
    };

    final outcome = await store.apply(
      {
        ...malformed,
        // A good row in the same payload proves the transaction was not
        // poisoned by the refused ones.
        GenerationSyncKind.topic.wireName: [
          ...malformed[GenerationSyncKind.topic.wireName]!,
          goodTopic,
        ],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );
    expect(outcome.rowsWritten, 1, reason: 'only the good topic may land');
    expect(outcome.acceptedKeys, hasLength(1));
    expect(await store.ids(GenerationSyncKind.topic), contains('t9'));
    expect(await store.ids(GenerationSyncKind.batch), {'b1'});
    expect(await store.ids(GenerationSyncKind.item), isEmpty);
  });

  test('an id list is chunked below SQLite\'s variable cap', () async {
    for (var i = 0; i < 250; i++) {
      await putTopic('t$i', createdAt: 1000 + i);
    }
    final ids = {for (var i = 0; i < 250; i++) 't$i'};
    final rows = await store.readRows(GenerationSyncKind.topic, ids);
    expect(rows, hasLength(250));
    expect((await store.refs()).length, 250);
  });

  test('deleting a batch never rewinds the topic edit clock', () async {
    await putTopic('t1', title: 'Old', updatedAt: 1000);
    await putBatch('b1', createdAt: 2000);
    await media.renameTopic('t1', 'Renamed', GenerationTitleSource.manual);
    final renamed = (await store.refs()).firstWhere(
      (ref) => ref.kindWire == GenerationSyncKind.topic.wireName,
    );

    await media.deleteBatch('b1');

    final after = (await store.refs()).firstWhere(
      (ref) => ref.kindWire == GenerationSyncKind.topic.wireName,
    );
    expect(
      after.updatedAtUs,
      renamed.updatedAtUs,
      reason:
          'a gallery-only delete must not stamp the topic older than the '
          'rename the peer has not seen yet',
    );
    expect(
      jsonDecode(
        (await store.readRows(GenerationSyncKind.topic, {
              't1',
            })).single['payload']
            as String,
      )['title'],
      'Renamed',
    );
  });

  test('a chat-image batch with no topic crosses', () async {
    // The chat image service enqueues without a topicId; its topic_id is NULL.
    final outcome = await store.apply(
      {
        GenerationSyncKind.batch.wireName: [
          batchWire('chat-batch', topicId: null, status: 'succeeded'),
        ],
        GenerationSyncKind.item.wireName: [
          itemWire('chat-item', batchId: 'chat-batch'),
        ],
      },
      myDeviceId: 'device-b',
      peerDeviceId: 'device-a',
    );

    expect(outcome.rowsWritten, 2);
    final batch = await media.batch('chat-batch');
    expect(batch, isNotNull);
    expect(batch!.topicId, isNull);
    expect(await media.item('chat-item'), isNotNull);
  });

  test('reading one batch id returns only that batch', () async {
    await putTopic('t1');
    await putBatch('b1');
    await putBatch('b2', topicId: 't1');

    final rows = await store.readRows(GenerationSyncKind.batch, {'b1'});
    expect(rows.map((row) => row['id']).toList(), [
      'b1',
    ], reason: 'the id filter must bind to the whole offer predicate');
  });

  test(
    'a received batch is marked; a local one is not; a delete clears it',
    () async {
      await putTopic('t1');
      await putBatch('b1');
      expect(await media.isBatchReceived('b1'), isFalse);

      await store.apply(
        {
          GenerationSyncKind.batch.wireName: [
            batchWire('chat-batch', topicId: null),
          ],
        },
        myDeviceId: 'device-b',
        peerDeviceId: 'device-a',
      );
      expect(await media.isBatchReceived('chat-batch'), isTrue);
      expect(await media.receivedBatchIds(), {'chat-batch'});

      await media.deleteBatch('chat-batch');
      expect(await media.isBatchReceived('chat-batch'), isFalse);
    },
  );

  test('a losing incoming item does not move the slot owner', () async {
    await putTopic('t1');
    await putBatch('b1');
    // The local copy of x is newer (created_at 9000) and sits at ordinal 2;
    // y owns ordinal 1.
    await putItem('x', ordinal: 2, createdAt: 9000);
    await putItem('y', ordinal: 1, createdAt: 5000);

    // The peer's copy of x is older (8000) and names ordinal 1. It loses
    // last-write-wins, so it must not touch y's slot on its way out.
    final losing = itemWire('x', batchId: 'b1', updatedAt: 8000);
    losing['payload'] = jsonEncode({
      'id': 'x',
      'batch_id': 'b1',
      'ordinal': 1,
      'mode': 'image',
      'path': 'kelivo-file:///generations/b1/x.png',
      'thumbnail_path': null,
      'width': 1,
      'height': 1,
      'duration_ms': null,
      'mime': 'image/png',
      'byte_size': 4,
      'revised_prompt': null,
      'status': 'ready',
      'created_at': 8000,
    });
    final outcome = await store.apply(
      {
        GenerationSyncKind.item.wireName: [losing],
      },
      myDeviceId: 'device-a',
      peerDeviceId: 'device-b',
    );

    expect(outcome.rowsWritten, 0);
    expect((await media.item('x'))!.ordinal, 2);
    expect(
      (await media.item('y'))!.ordinal,
      1,
      reason: 'a refused row must not renumber anything',
    );
  });
}
