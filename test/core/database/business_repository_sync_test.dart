import 'dart:convert';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/compression_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/models/compression_config.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// The business sync section at repository level: manifest refs, LWW apply and
/// the guarantees the engine relies on (the peer's clock is preserved, an older
/// row never overwrites a newer one, unknown kinds are inert).
void main() {
  late AppDatabase database;
  late BusinessRepository repository;
  late BusinessPreferences preferences;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = BusinessRepository(database);
    preferences = BusinessPreferences(repository);
    await preferences.load();
  });

  tearDown(() => database.close());

  Future<void> setAssistants(
    List<({String id, String name})> list,
  ) => preferences.setString(
    'assistants_v1',
    '[${[for (final item in list) '{"id":"${item.id}","name":"${item.name}"}'].join(',')}]',
  );

  test('refs cover entity rows and only synced preferences', () async {
    await setAssistants([(id: 'a1', name: 'One')]);
    await preferences.setString('user_name', 'Alice');
    await preferences.setString('current_assistant_id_v1', 'a1');

    final entityRefs = await repository.syncEntityRefs();
    expect(
      entityRefs
          .where((ref) => ref.kindWire == 'assistant_rows')
          .map((r) => r.id),
      contains('a1'),
    );
    expect(entityRefs.every((ref) => ref.updatedAtUs > 0), isTrue);

    final preferenceRefs = await repository.syncPreferenceRefs();
    expect(preferenceRefs.map((ref) => ref.key), contains('user_name'));
    expect(
      preferenceRefs.map((ref) => ref.key),
      isNot(contains('current_assistant_id_v1')),
      reason: 'device-local keys never reach the wire',
    );
  });

  test('a sync read returns only registry-synced preferences', () async {
    // The read answers fetch requests whose key list arrives from the wire;
    // a peer naming a device-local (or unclassified) key must not have its
    // value handed back, exactly as the manifest never advertises it.
    await preferences.setString('user_name', 'Alice');
    await preferences.setString('current_assistant_id_v1', 'a1');

    final rows = await repository.syncReadPreferenceRows({
      'user_name',
      'current_assistant_id_v1',
      'never_classified_key_v9',
    });

    expect(rows.map((row) => row['key']), ['user_name']);
    expect(rows.single['value'] as String, contains('Alice'));
  });

  test('an applied row keeps the peer clock and older rows never win', () async {
    await setAssistants([(id: 'a1', name: 'Mine')]);
    final mine = (await repository.readEntities(
      BusinessEntityKind.assistant,
    )).single;
    final mineAt = (await repository.syncEntityRefs())
        .firstWhere((ref) => ref.id == 'a1')
        .updatedAtUs;

    // An older row from the peer loses...
    await repository.syncApplyBusinessRows(
      entities: {
        'assistant_rows': [
          {
            'id': 'a1',
            'sort_order': 0,
            'payload': '{"id":"a1","name":"Older peer"}',
            'updated_at': mineAt - 1000,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(
      (await repository.readEntities(
        BusinessEntityKind.assistant,
      )).single.payload,
      mine.payload,
    );

    // ...a newer one wins, and carries the peer's timestamp rather than a fresh
    // local one — that clock is what the next session compares against.
    final peerAt = mineAt + 5000;
    final outcome = await repository.syncApplyBusinessRows(
      entities: {
        'assistant_rows': [
          {
            'id': 'a1',
            'sort_order': 0,
            'payload': '{"id":"a1","name":"Newer peer"}',
            'updated_at': peerAt,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.entityRowsWritten, 1);
    expect(outcome.changed, isTrue);
    final applied = (await repository.readEntities(
      BusinessEntityKind.assistant,
    )).single;
    expect(applied.payload, contains('Newer peer'));
    final appliedAt = (await repository.syncEntityRefs())
        .firstWhere((ref) => ref.id == 'a1')
        .updatedAtUs;
    expect(appliedAt, peerAt);
  });

  test('a loss is counted only when the local content changes', () async {
    await setAssistants([(id: 'a1', name: 'Mine')]);
    await preferences.setString('user_name', 'Mine');
    final mineAt = (await repository.syncEntityRefs())
        .firstWhere((ref) => ref.id == 'a1')
        .updatedAtUs;
    final minePrefAt = (await repository.syncPreferenceRefs())
        .firstWhere((ref) => ref.key == 'user_name')
        .updatedAtUs;

    // The bothSend echo: this device's own row comes back at a tied clock
    // (deviceId `peer` wins the tie). It is written — adopting the peer's clock
    // is what makes the next session's digests agree — but the content is
    // unchanged, so calling it a lost edit would be false.
    final echo = await repository.syncApplyBusinessRows(
      entities: {
        'assistant_rows': [
          {
            'id': 'a1',
            'sort_order': 0,
            'payload': '{"id":"a1","name":"Mine"}',
            'updated_at': mineAt,
          },
        ],
      },
      preferences: [
        // Preference values travel JSON-encoded, exactly as they are stored.
        {'key': 'user_name', 'value': '"Mine"', 'updated_at': minePrefAt},
      ],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(echo.entityRowsWritten, 1, reason: 'the clock is still adopted');
    expect(echo.entityRowsLost, 0);
    expect(echo.preferencesLost, 0);

    // A different row at the same tied clock does replace the local content,
    // and that is the case the report has to name.
    final replaced = await repository.syncApplyBusinessRows(
      entities: {
        'assistant_rows': [
          {
            'id': 'a1',
            'sort_order': 0,
            'payload': '{"id":"a1","name":"Peer"}',
            'updated_at': mineAt,
          },
        ],
      },
      preferences: [
        {'key': 'user_name', 'value': '"Peer"', 'updated_at': minePrefAt},
      ],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(replaced.entityRowsLost, 1);
    expect(replaced.preferencesLost, 1);
  });

  test('a preference is applied and deleted through the same rules', () async {
    await repository.syncApplyBusinessRows(
      entities: const {},
      preferences: [
        {'key': 'user_name', 'value': '"Alice"', 'updated_at': 5000},
      ],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect((await repository.syncPreferenceRefs()).single.key, 'user_name');

    // A device-local key cannot be pushed in, even by a peer.
    final ignored = await repository.syncApplyBusinessRows(
      entities: const {},
      preferences: [
        {
          'key': 'current_assistant_id_v1',
          'value': '"injected"',
          'updated_at': 9000,
        },
      ],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(ignored.preferencesWritten, 0);
    expect(await repository.getPreference('current_assistant_id_v1'), isNull);

    expect(await repository.syncDeletePreference('user_name'), isTrue);
    expect(await repository.getPreference('user_name'), isNull);
    // A device-local key is not deletable through the sync path either.
    expect(
      await repository.syncDeletePreference('current_assistant_id_v1'),
      isFalse,
    );
  });

  test('the organization keys travel to a peer (#1054, #1062)', () async {
    // Both issues are the same defect: the definition travelled and the
    // assignment did not, so a paired device showed every provider ungrouped and
    // every assistant with nothing enabled. Membership is what carries it, and
    // this test is the behaviour behind the registry pin.
    const keys = <String, String>{
      'provider_group_map_v1': '{"provider-a":"group-1"}',
      'assistant_tag_map_v1': '{"assistant-a":"tag-1"}',
      'instruction_injections_active_ids_by_assistant_v1':
          '{"assistant-a":["injection-1"]}',
      'world_books_active_ids_by_assistant_v1': '{"assistant-a":["book-1"]}',
      'provider_ungrouped_position_v1': '2',
    };
    for (final entry in keys.entries) {
      await preferences.setString(entry.key, entry.value);
    }
    expect(
      (await repository.syncPreferenceRefs()).map((ref) => ref.key),
      containsAll(keys.keys),
      reason: 'the manifest has to advertise them before a peer can ask',
    );

    // The fetch side: a peer naming them is served exactly the stored values.
    final rows = await repository.syncReadPreferenceRows(keys.keys.toSet());
    expect(rows.map((row) => row['key']), containsAll(keys.keys));
    for (final row in rows) {
      expect(jsonDecode(row['value'] as String), keys[row['key']]);
    }

    // The apply side: a peer may write them back, which is the half that used to
    // be refused because the key was not a synced preference.
    final applied = await repository.syncApplyBusinessRows(
      entities: const {},
      preferences: [
        for (final row in rows)
          {
            ...row,
            'updated_at': DateTime.now().toUtc().microsecondsSinceEpoch + 1000,
          },
      ],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(applied.preferencesWritten, keys.length);
    for (final entry in keys.entries) {
      expect(await repository.getPreference(entry.key), entry.value);
    }
  });

  test('unknown kinds and rows without an id are inert', () async {
    final outcome = await repository.syncApplyBusinessRows(
      entities: {
        'future_rows': [
          {'id': 'x', 'payload': '{}', 'updated_at': 1},
        ],
        'assistant_rows': [
          {'sort_order': 0, 'payload': '{}', 'updated_at': 1},
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(outcome.entityRowsWritten, 0);
    expect(outcome.changed, isFalse);
  });

  group('workspace rows are filtered one by one', () {
    Future<void> put(String id, {required String kind, String? hostPath}) =>
        ExtensionEntityStore(database).upsert('workspace', id, {
          'id': id,
          'name': id,
          'kind': kind,
          'hostPath': hostPath,
          'shellNeedsApproval': false,
          'defaultCwd': '',
          'disabledTools': const <String>[],
          'createdAt': '2026-01-01T00:00:00.000Z',
          'updatedAt': '2026-01-01T00:00:00.000Z',
          'lastUsedAt': null,
        });

    Map<String, Object?> wireRow(String id, String kind) => {
      'id': id,
      'kind': 'workspace',
      'sort_order': 0,
      'owner_id': null,
      'payload': jsonEncode({
        'id': id,
        'name': id,
        'kind': kind,
        'hostPath': kind == 'linked' ? '/home/me/notes' : null,
      }),
      'updated_at': 9000,
    };

    /// A wire row whose two identities are chosen independently, so a test can
    /// make them disagree.
    Map<String, Object?> wireRowWithPayload(String rowId, Object? payload) => {
      'id': rowId,
      'kind': 'workspace',
      'sort_order': 0,
      'owner_id': null,
      'payload': payload,
      'updated_at': 9000,
    };

    String payloadNaming(String payloadId) => jsonEncode({
      'id': payloadId,
      'name': 'Notes',
      'kind': 'managed',
      'hostPath': null,
      'shellNeedsApproval': false,
      'defaultCwd': '',
      'disabledTools': const <String>[],
      'createdAt': '2026-01-01T00:00:00.000Z',
      'updatedAt': '2026-01-01T00:00:00.000Z',
      'lastUsedAt': null,
    });

    test('the identity predicate reads the payload\'s own id', () {
      expect(workspacePayloadNamesId({'id': 'w-1'}, 'w-1'), isTrue);
      expect(workspacePayloadNamesId({'id': 'w-1'}, 'w-2'), isFalse);
      expect(workspacePayloadNamesId({'id': '..'}, '..'), isFalse);
      expect(workspacePayloadNamesId(const {}, 'w-1'), isFalse);
      expect(workspacePayloadNamesId({'id': ''}, ''), isFalse);
      expect(decodePayloadObject('not json at all'), isNull);
      expect(decodePayloadObject('[1,2]'), isNull);
      expect(decodePayloadObject('{"id":"w-1"}'), {'id': 'w-1'});
    });

    test('the predicate reads a payload and tolerates a broken one', () {
      expect(isLinkedWorkspace('{"kind":"linked"}'), isTrue);
      expect(isLinkedWorkspace('{"kind":"managed"}'), isFalse);
      expect(isLinkedWorkspace('not json at all'), isFalse);
      expect(isLinkedWorkspace('[1,2]'), isFalse);
    });

    test('a managed workspace is offered, a linked folder is not', () async {
      await put('managed-1', kind: 'managed');
      await put('linked-1', kind: 'linked', hostPath: '/home/me/notes');

      expect(
        (await repository.syncEntityRefs())
            .where((ref) => ref.kindWire == 'workspace')
            .map((ref) => ref.id),
        ['managed-1'],
      );
      // The id set is what the delete plan diffs against and the read is what
      // answers a fetch: both must agree with the manifest, or a linked folder
      // could still be asked for by name.
      expect(await repository.syncEntityIds('workspace'), {'managed-1'});
      expect(
        await repository.syncReadEntityRows('workspace', {'linked-1'}),
        isEmpty,
      );
      expect(
        (await repository.syncReadEntityRows('workspace', {
          'managed-1',
        })).single['id'],
        'managed-1',
      );
    });

    test('a peer can neither plant nor delete a linked folder', () async {
      final planted = await repository.syncApplyBusinessRows(
        entities: {
          'workspace': [wireRow('planted', 'linked')],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );
      expect(planted.entityRowsWritten, 0);
      expect(planted.changed, isFalse);
      expect(
        await ExtensionEntityStore(database).get('workspace', 'planted'),
        isNull,
        reason: 'the row names a path on this device that the peer chose',
      );

      // The same batch with a managed row lands: the filter is per row, not a
      // blanket refusal of the kind.
      final accepted = await repository.syncApplyBusinessRows(
        entities: {
          'workspace': [wireRow('from-peer', 'managed')],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );
      expect(accepted.entityRowsWritten, 1);

      await put('local-linked', kind: 'linked', hostPath: '/home/me/notes');
      expect(
        await repository.syncDeleteEntity('workspace', 'local-linked'),
        isFalse,
      );
      expect(
        await ExtensionEntityStore(database).get('workspace', 'local-linked'),
        isNotNull,
        reason: 'nothing about that row was ever announced',
      );
      // A managed row is deleted like any other row.
      expect(
        await repository.syncDeleteEntity('workspace', 'from-peer'),
        isTrue,
      );
      expect(
        await ExtensionEntityStore(database).get('workspace', 'from-peer'),
        isNull,
      );
    });
    test('a workspace id that is a path is offered by nobody', () async {
      // The id is what `AppDirectories.workspaceFilesDir` joins onto the app
      // data root, so a row carrying one is invisible in *both* directions: it
      // is not announced, not served by name, not deletable through sync, and
      // not acceptable from the wire. The file path inside a workspace has had
      // four gates since slice 18; this is the segment that precedes it.
      await put('..', kind: 'managed');

      expect(await repository.syncEntityIds('workspace'), isEmpty);
      expect(
        (await repository.syncEntityRefs()).where(
          (ref) => ref.kindWire == 'workspace',
        ),
        isEmpty,
        reason: 'an id nobody may name is not announced either',
      );
      expect(
        await repository.syncReadEntityRows('workspace', {'..'}),
        isEmpty,
        reason: 'a fetch that names the traversal is served nothing',
      );
      expect(await repository.syncDeleteEntity('workspace', '..'), isFalse);

      final applied = await repository.syncApplyBusinessRows(
        entities: {
          'workspace': [wireRow('..', 'managed')],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );
      expect(applied.entityRowsWritten, 0);
      expect(applied.changed, isFalse);
    });

    test('a payload that names another id is inert in both directions', () async {
      // A workspace is identified twice: the `id` column says what the row is,
      // and the payload's own `id` is what `Workspace.fromJson` reads — what the
      // provider lists, an update writes and a delete removes. Only the column
      // was ever checked, so a payload naming `..` under a safe column was a
      // second identity nothing validated: the list showed it and a delete with
      // files removed `<appData>` itself. The halves must agree, and a row where
      // they do not is not offered, not served, not deletable and not accepted.
      await ExtensionEntityStore(database).upsert(
        'workspace',
        'w-1',
        jsonDecode(payloadNaming('..')) as Map<String, dynamic>,
      );

      expect(await repository.syncEntityIds('workspace'), isEmpty);
      expect(
        (await repository.syncEntityRefs()).where(
          (ref) => ref.kindWire == 'workspace',
        ),
        isEmpty,
      );
      expect(
        await repository.syncReadEntityRows('workspace', {'w-1'}),
        isEmpty,
      );
      expect(await repository.syncDeleteEntity('workspace', 'w-1'), isFalse);
      expect(
        await ExtensionEntityStore(database).get('workspace', 'w-1'),
        isNotNull,
        reason: 'a row this device does not offer is not deleted through sync',
      );
    });

    test('a peer cannot plant a row whose payload names another id', () async {
      final applied = await repository.syncApplyBusinessRows(
        entities: {
          'workspace': [
            {...wireRow('w-1', 'managed'), 'payload': payloadNaming('..')},
          ],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );
      expect(applied.entityRowsWritten, 0);
      expect(applied.changed, isFalse);
      expect(
        await ExtensionEntityStore(database).get('workspace', 'w-1'),
        isNull,
        reason: 'the payload would have been listed under ".."',
      );
    });

    test('a payload that is not a JSON object is not a workspace row '
        'either', () async {
      final applied = await repository.syncApplyBusinessRows(
        entities: {
          'workspace': [
            wireRowWithPayload('w-notjson', 'not json at all'),
            wireRowWithPayload('w-array', '[1,2]'),
            wireRowWithPayload('w-nullid', jsonEncode({'id': null})),
            wireRowWithPayload('w-int', 7),
            // The control: a matching object lands, so the rule is per row.
            wireRowWithPayload('w-good', payloadNaming('w-good')),
          ],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );
      expect(applied.entityRowsWritten, 1);
      final store = ExtensionEntityStore(database);
      expect(await store.get('workspace', 'w-good'), isNotNull);
      for (final id in ['w-notjson', 'w-array', 'w-nullid', 'w-int']) {
        expect(await store.get('workspace', id), isNull, reason: id);
      }
    });

    test('a peer cannot replace a linked folder with a managed row', () async {
      await put('linked-1', kind: 'linked', hostPath: '/home/me/notes');

      final applied = await repository.syncApplyBusinessRows(
        entities: {
          // A hostile (or merely buggy) peer that knows the id: a *managed*
          // payload so the incoming-payload filter passes, and a clock far
          // ahead so LWW sends it through. Only the local payload says the
          // user's own folder lives at this id, so only the local half can
          // refuse it.
          'workspace': [
            {...wireRow('linked-1', 'managed'), 'updated_at': 4102444800000000},
          ],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );

      expect(applied.entityRowsWritten, 0);
      expect(applied.entityRowsLost, 0);
      final after = await ExtensionEntityStore(
        database,
      ).get('workspace', 'linked-1');
      expect(
        after!.payload['kind'],
        'linked',
        reason: 'the user\'s link is not the peer\'s to replace',
      );
      expect(after.payload['hostPath'], '/home/me/notes');
    });
  });

  test('the reload picks up writes that bypassed the view', () async {
    await preferences.setString('user_name', 'Local');
    await repository.syncApplyBusinessRows(
      entities: const {},
      preferences: [
        {'key': 'theme_mode_v1', 'value': '"dark"', 'updated_at': 10},
      ],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    // Written straight to the repository: the in-memory view does not know yet.
    expect(preferences.getString('theme_mode_v1'), isNull);
    await preferences.reload();
    expect(preferences.getString('theme_mode_v1'), 'dark');
    expect(preferences.getString('user_name'), 'Local');
  });

  test('the compression library travels as a business kind', () async {
    // A template is a prompt the user wrote for the summariser and a recipe is
    // that template plus its settings: both are global, shared by every
    // conversation that names one, so they ride the business face like a world
    // book. Until they did, a new device showed `compressionTemplateMissing` for
    // conversations whose template only ever existed on the other one.
    final at = DateTime.now().microsecondsSinceEpoch;
    final applied = await repository.syncApplyBusinessRows(
      entities: {
        'compressionTemplate': [
          {
            'kind': 'compressionTemplate',
            'id': 't1',
            'sort_order': 0,
            'owner_id': null,
            'payload': jsonEncode({
              'formatVersion': 1,
              'id': 't1',
              'name': 'Brief',
              'prompt': 'Summarise in five lines.',
            }),
            'updated_at': at,
          },
        ],
        'compressionRecipe': [
          {
            'kind': 'compressionRecipe',
            'id': 'r1',
            'sort_order': 0,
            'owner_id': null,
            'payload': jsonEncode({
              'formatVersion': 1,
              'id': 'r1',
              'name': 'Tight',
              // A whole template: `CompressionRecipe.fromJson` parses this map
              // with `CompressionTemplate.fromJson`, so a reference would be a
              // row the library cannot read back once it lands.
              'template': {
                'formatVersion': 1,
                'id': 't1',
                'name': 'Brief',
                'prompt': 'Summarise in five lines.',
              },
              'settings': {'keepRecentUserTurns': 2},
            }),
            'updated_at': at,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );

    expect(applied.entityRowsWritten, 2);
    // The manifest is what makes the next session plan them: a row that lands but
    // is not in the refs would be re-sent forever, and one in the refs but not
    // written would be planned against nothing.
    final refs = await repository.syncEntityRefs();
    expect(
      refs
          .where((ref) => ref.kindWire == 'compressionTemplate')
          .map((ref) => ref.id),
      ['t1'],
    );
    expect(
      refs
          .where((ref) => ref.kindWire == 'compressionRecipe')
          .map((ref) => ref.id),
      ['r1'],
    );
    final read = await repository.syncReadEntityRows('compressionTemplate', {
      't1',
    });
    expect(jsonDecode(read.single['payload'] as String)['name'], 'Brief');
  });

  test('a row this build cannot read back is refused, not deleted', () async {
    // `CompressionRepository` decodes every template of the kind in one loop, so
    // one unreadable row is an unlistable library — and the page that would let
    // the user delete it reads that same list. The row is refused on apply, but it
    // stays in the manifest: hiding it there is how a peer reads "deleted", and
    // the peer's copy may still be readable. Refused-but-unacknowledged leaves the
    // peer offering it instead of deleting its own.
    final store = ExtensionEntityStore(database);
    await store.upsert(CompressionTemplate.entityKind, 'bad', {
      'id': 'bad',
      'name': 'Mine',
      'prompt': '',
    });
    expect(
      (await repository.syncEntityRefs()).where((ref) => ref.id == 'bad'),
      hasLength(1),
      reason: 'the manifest still names it, so no peer reads a deletion',
    );
    await store.delete(CompressionTemplate.entityKind, 'bad');

    final at = DateTime.now().microsecondsSinceEpoch;
    final applied = await repository.syncApplyBusinessRows(
      entities: {
        'compressionTemplate': [
          {
            'kind': 'compressionTemplate',
            'id': 'bad2',
            'sort_order': 0,
            'owner_id': null,
            'payload': jsonEncode({'id': 'bad2', 'name': 'Mine', 'prompt': ''}),
            'updated_at': at,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'me',
      peerDeviceId: 'peer',
    );
    expect(applied.entityRowsWritten, 0);
    expect(
      applied.acceptedKeys,
      isNot(contains('compressionTemplate\u0000bad2')),
    );

    // The refusal is what keeps the library listable: the row never landed.
    final templates = await CompressionRepository(store).templates();
    expect(templates.map((template) => template.id), isNot(contains('bad2')));
  });

  group('a provider row no user has written (#1152)', () {
    // The first launch seeds provider rows for the whole built-in list and
    // stamps them now. They are the app's arrangement, not a choice the user
    // made, and a first sync must not offer them: the peer's configured row is
    // newer content-wise only in the sense that it is real.
    const deepSeek = {
      'id': 'DeepSeek',
      'name': 'DeepSeek',
      'enabled': true,
      'apiKey': 'sk-live',
      'models': ['deepseek-chat'],
    };

    Future<void> seedOrder(List<String> order) =>
        preferences.setString('providers_order_v1', jsonEncode(order));

    Future<void> seedConfigs(Map<String, Object?> configs) =>
        preferences.setString('provider_configs_v1', jsonEncode(configs));

    String keyOf(String id) =>
        syncBusinessKey(BusinessEntityKind.provider.wireName, id);

    test('is held back on every face and announced as withheld', () async {
      await seedOrder(['DeepSeek', 'Gemini']);

      expect(
        (await repository.syncEntityRefs()).map((ref) => ref.id),
        isEmpty,
        reason: 'the manifest must not offer factory rows',
      );
      expect(
        await repository.syncEntityIds(BusinessEntityKind.provider.wireName),
        isEmpty,
        reason: 'the id list a fetch reads must agree with the manifest',
      );
      expect(
        await repository.syncReadEntityRows(
          BusinessEntityKind.provider.wireName,
          {'DeepSeek', 'Gemini'},
        ),
        isEmpty,
        reason: 'a fetch that names the id must not be served either',
      );
      expect(await repository.syncWithheldBusinessKeys(), {
        keyOf('DeepSeek'),
        keyOf('Gemini'),
      }, reason: 'the absence from the manifest has to be announced');
    });

    test('is offered once the user writes it', () async {
      await seedOrder(['DeepSeek', 'Gemini']);
      await seedConfigs({'DeepSeek': deepSeek});
      await repository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);

      expect((await repository.syncEntityRefs()).map((ref) => ref.id), [
        'DeepSeek',
      ], reason: 'the written row is offered; the untouched order row is not');
      expect(
        await repository.syncEntityIds(BusinessEntityKind.provider.wireName),
        {'DeepSeek'},
      );
      expect(
        (await repository.syncReadEntityRows(
          BusinessEntityKind.provider.wireName,
          {'DeepSeek', 'Gemini'},
        )).map((row) => row['provider_key']),
        ['DeepSeek'],
      );
      expect(await repository.syncWithheldBusinessKeys(), {
        keyOf('Gemini'),
      }, reason: 'only the row no user has written stays held');
    });

    test('is recorded when it arrives over the wire', () async {
      // The sender offered it, which is how this device learns the row is user
      // content: a factory row is withheld there and never arrives. Recording it
      // keeps it offered from here on instead of announcing the peer's own
      // content back as held.
      final at = DateTime.now().microsecondsSinceEpoch;
      await repository.syncApplyBusinessRows(
        entities: {
          BusinessEntityKind.provider.wireName: [
            {
              'provider_key': 'DeepSeek',
              'sort_order': 0,
              'payload': jsonEncode(deepSeek),
              'updated_at': at,
            },
          ],
        },
        preferences: const [],
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );

      expect(await repository.readUserWrittenKeys(), {
        keyOf('DeepSeek'),
      }, reason: 'the applied row must not be withheld by its new owner');
      expect(await repository.syncWithheldBusinessKeys(), isEmpty);
    });

    test('is not deletable through sync while it is held back', () async {
      await seedOrder(['DeepSeek']);

      expect(
        await repository.syncDeleteEntity(
          BusinessEntityKind.provider.wireName,
          'DeepSeek',
        ),
        isFalse,
        reason: 'a row this device never offered is not a peer removal target',
      );
      expect(
        (await repository.readEntities(
          BusinessEntityKind.provider,
        )).map((row) => row.id),
        ['DeepSeek'],
      );

      await repository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      expect(
        await repository.syncDeleteEntity(
          BusinessEntityKind.provider.wireName,
          'DeepSeek',
        ),
        isTrue,
        reason: 'an offered row is the peer\'s to have agreed to',
      );
    });

    test(
      'a restored archive records configs, never order placeholders',
      () async {
        // A restore re-creates an order row for every provider key the archive's
        // order names, including the ones it carries no config for. Those are
        // factory state; only the configs the archive actually carried are the
        // user's.
        await repository.markSnapshotUserWritten(
          BusinessSnapshot(
            entities: {
              BusinessEntityKind.provider: [
                BusinessEntityValue(
                  id: 'DeepSeek',
                  sortOrder: 0,
                  payload: jsonEncode(deepSeek),
                ),
                const BusinessEntityValue(
                  id: 'Gemini',
                  sortOrder: 1,
                  payload: '{"enabled":"__kelivo_provider_order_only__"}',
                ),
              ],
            },
            preferences: const {},
          ),
        );

        expect(await repository.readUserWrittenKeys(), {keyOf('DeepSeek')});
      },
    );
  });
}
