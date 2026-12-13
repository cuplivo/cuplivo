import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_migration_engine.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/business_restore_service.dart';
import 'package:Cuplivo/core/database/business_startup_gate.dart';
import 'package:Cuplivo/core/database/business_written_keys.dart';
import 'package:Cuplivo/core/models/backup_scope.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// The device-local ledger of rows the user has written (ADR-0003, #1152).
///
/// Three things are pinned here: the ledger itself, the first-run seed that
/// backfills it for the installs that already hold rows, the restore's treatment
/// of the rows it preserves, and the rule that every site that writes a provider
/// row records it. A write that forgets the record produces no error and no
/// warning — the row simply stays on its device and is never offered to a peer,
/// which is the same silence as a working row — so the scan is the guard, in the
/// style of `business_key_registry_sync_test.dart`.
void main() {
  group('the ledger', () {
    late AppDatabase database;
    late BusinessRepository repository;

    setUp(() {
      database = AppDatabase(NativeDatabase.memory());
      repository = BusinessRepository(database);
    });

    tearDown(() => database.close());

    test('records a key once and reads it back', () async {
      expect(await repository.readUserWrittenKeys(), isEmpty);

      await repository.markUserWritten(BusinessEntityKind.provider, [
        'OpenAI',
        'DeepSeek',
      ]);
      await repository.markUserWritten(BusinessEntityKind.provider, ['OpenAI']);

      expect(await repository.readUserWrittenKeys(), {
        syncBusinessKey(BusinessEntityKind.provider.wireName, 'DeepSeek'),
        syncBusinessKey(BusinessEntityKind.provider.wireName, 'OpenAI'),
      });
    });

    test('an unreadable value holds every covered row', () async {
      // Fail closed: reading it as "nothing recorded" withholds the rows, and a
      // withheld row is announced. Reading it as "everything recorded" would
      // offer factory state over a peer's real settings, which is the defect.
      await database.customStatement(
        'INSERT INTO chat_storage_meta_rows (key, value) VALUES (?, ?);',
        [BusinessWrittenKeys.storageKey, 'not json'],
      );

      expect(await repository.readUserWrittenKeys(), isEmpty);
    });
  });

  group('the first-run seed (an install that already holds rows)', () {
    // The state every install upgrading to this build is in: the business store
    // wrote its receipt on some earlier launch, so the legacy migration's own
    // recording never runs again, and the ledger is empty because it did not
    // exist. Without the seed every provider row of that install counts as
    // factory state: withheld, announced as held, and replaced by any peer's
    // row whatever the clocks say, with no loss counted and nothing in the bin.
    late Directory root;
    late AppDatabase database;
    late RecycleService recycle;
    late BusinessRepository repository;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kelivo_written_keys_seed_');
      database = AppDatabase(NativeDatabase.memory());
      recycle = RecycleService(
        database,
        store: RecycleStore(directory: () async => root),
      );
      repository = BusinessRepository(database, recycle: recycle);
    });

    tearDown(() async {
      await database.close();
      if (await root.exists()) await root.delete(recursive: true);
    });

    String keyOf(String id) =>
        syncBusinessKey(BusinessEntityKind.provider.wireName, id);

    Map<String, Object?> config(String id, {String apiKey = 'sk-configured'}) =>
        <String, Object?>{
          'id': id,
          'name': id,
          'enabled': true,
          'apiKey': apiKey,
          'models': <String>['$id-model'],
        };

    const placeholder = <String, Object?>{
      'enabled': '__kelivo_provider_order_only__',
    };

    Future<void> insertProvider(
      String id,
      Map<String, Object?> payload, {
      int? updatedAtUs,
    }) => database.customStatement(
      'INSERT INTO provider_rows (provider_key, sort_order, payload, '
      'updated_at) VALUES (?, ?, ?, ?);',
      <Object?>[
        id,
        0,
        jsonEncode(payload),
        updatedAtUs ?? DateTime.utc(2025, 1, 1).microsecondsSinceEpoch,
      ],
    );

    Future<void> startUpgradedInstall() async {
      await repository.writeMigrationReceipt();
      await BusinessStartupGate.migrateAndLoad(
        repository: repository,
        legacyPreferences: _EmptyLegacyPreferences(),
      );
    }

    test('records the provider rows the install already held', () async {
      await repository.writeMigrationReceipt();
      await insertProvider('DeepSeek', config('DeepSeek'));
      expect(
        await repository.readUserWrittenKeys(),
        isEmpty,
        reason: 'the defect state the seed exists for',
      );

      await BusinessStartupGate.migrateAndLoad(
        repository: repository,
        legacyPreferences: _EmptyLegacyPreferences(),
      );

      expect(await repository.readUserWrittenKeys(), {keyOf('DeepSeek')});
      expect(
        (await repository.syncEntityRefs()).where(
          (ref) => ref.id == 'DeepSeek',
        ),
        hasLength(1),
        reason: 'a row the user configured is offered',
      );
      expect(
        await repository.syncReadEntityRows(
          BusinessEntityKind.provider.wireName,
          {'DeepSeek'},
        ),
        hasLength(1),
        reason: 'and served to a peer that asks for it',
      );
      expect(
        await repository.syncWithheldBusinessKeys(),
        isNot(contains(keyOf('DeepSeek'))),
        reason: 'it is not announced as factory state',
      );
    });

    test('leaves the order-only placeholders factory state', () async {
      await repository.writeMigrationReceipt();
      await insertProvider('DeepSeek', config('DeepSeek'));
      await insertProvider('Gemini', placeholder);

      await BusinessStartupGate.migrateAndLoad(
        repository: repository,
        legacyPreferences: _EmptyLegacyPreferences(),
      );

      expect(await repository.readUserWrittenKeys(), {keyOf('DeepSeek')});
      expect(await repository.syncWithheldBusinessKeys(), {
        keyOf('Gemini'),
      }, reason: 'recording a placeholder would bring the overwrite back');
      expect((await repository.syncEntityRefs()).map((ref) => ref.id), [
        'DeepSeek',
      ]);
    });

    test('runs once, so a later first-launch default stays factory', () async {
      await startUpgradedInstall();
      // The first launch writes its default configs *after* the gate; a second
      // launch must not mistake them for rows the user wrote.
      await insertProvider('Tensdaq', config('Tensdaq', apiKey: ''));
      await repository.seedUserWrittenKeys();

      expect(await repository.readUserWrittenKeys(), isEmpty);
      expect(await repository.syncWithheldBusinessKeys(), {keyOf('Tensdaq')});
    });

    test('an older incoming row does not replace a seeded config', () async {
      await repository.writeMigrationReceipt();
      await insertProvider('DeepSeek', config('DeepSeek'));
      await BusinessStartupGate.migrateAndLoad(
        repository: repository,
        legacyPreferences: _EmptyLegacyPreferences(),
      );

      final outcome = await repository.syncApplyBusinessRows(
        entities: {
          'provider_rows': [
            {
              'provider_key': 'DeepSeek',
              'sort_order': 0,
              'payload': jsonEncode(config('DeepSeek', apiKey: 'sk-peer')),
              'updated_at': DateTime.utc(2024, 1, 1).microsecondsSinceEpoch,
            },
          ],
        },
        preferences: const [],
        myDeviceId: 'device-a',
        peerDeviceId: 'device-b',
      );

      final rows = await repository.readEntities(BusinessEntityKind.provider);
      expect(
        (jsonDecode(rows.single.payload) as Map)['apiKey'],
        'sk-configured',
        reason: 'a seeded row takes part in last-write-wins normally',
      );
      expect(outcome.entityRowsLost, 0);
      await recycle.settle();
      expect(
        await recycle.list(),
        isEmpty,
        reason: 'nothing was overwritten, so nothing is staged',
      );
    });
  });

  group('a restore that keeps the local providers', () {
    late AppDatabase database;
    late BusinessRepository repository;

    setUp(() {
      database = AppDatabase(NativeDatabase.memory());
      repository = BusinessRepository(database);
    });

    tearDown(() => database.close());

    test('records the rows it preserved, and only the content ones', () async {
      // A device whose ledger is empty (a pre-seed state) with one configured
      // provider and one order-only placeholder. The restore says nothing about
      // providers, so both rows stay — and the configured one is user state that
      // must not end up withheld.
      await database.customStatement(
        'INSERT INTO provider_rows (provider_key, sort_order, payload, '
        'updated_at) VALUES (?, ?, ?, ?);',
        <Object?>[
          'DeepSeek',
          0,
          jsonEncode(<String, Object?>{
            'id': 'DeepSeek',
            'name': 'DeepSeek',
            'enabled': true,
            'apiKey': 'sk-configured',
            'models': <String>['deepseek-model'],
          }),
          DateTime.utc(2025, 1, 1).microsecondsSinceEpoch,
        ],
      );
      await database.customStatement(
        'INSERT INTO provider_rows (provider_key, sort_order, payload, '
        'updated_at) VALUES (?, ?, ?, ?);',
        <Object?>[
          'Gemini',
          1,
          jsonEncode(<String, Object?>{
            'enabled': '__kelivo_provider_order_only__',
          }),
          DateTime.utc(2025, 1, 1).microsecondsSinceEpoch,
        ],
      );

      await BusinessRestoreService(repository).overwrite({
        'assistants_v1': '[]',
      }, scope: const BackupScope(excluded: {BackupCategory.providers}));

      final key = syncBusinessKey(
        BusinessEntityKind.provider.wireName,
        'DeepSeek',
      );
      expect(await repository.readUserWrittenKeys(), {
        key,
      }, reason: 'a preserved provider is the device\'s own state');
      expect((await repository.syncEntityRefs()).map((ref) => ref.id), [
        'DeepSeek',
      ]);
      expect(await repository.syncWithheldBusinessKeys(), {
        syncBusinessKey(BusinessEntityKind.provider.wireName, 'Gemini'),
      }, reason: 'the preserved placeholder is still factory state');
    });

    /// One provider row the way a build leaves it: a config, or the order-only
    /// placeholder.
    Future<void> putProvider(String id, Map<String, Object?> payload) =>
        database.customStatement(
          'INSERT INTO provider_rows (provider_key, sort_order, payload, '
          'updated_at) VALUES (?, ?, ?, ?);',
          <Object?>[
            id,
            0,
            jsonEncode(payload),
            DateTime.utc(2025, 1, 1).microsecondsSinceEpoch,
          ],
        );

    Map<String, Object?> config(String id) => <String, Object?>{
      'id': id,
      'name': id,
      'enabled': true,
      'apiKey': 'sk-configured',
      'models': <String>['$id-model'],
    };

    const placeholder = <String, Object?>{
      'enabled': '__kelivo_provider_order_only__',
    };

    String keyOf(String id) =>
        syncBusinessKey(BusinessEntityKind.provider.wireName, id);

    test('a restore that demotes a written provider puts the row back to '
        'factory state', () async {
      // The user wrote Gemini, so the ledger knows the key. A restore from an
      // archive that carries the order but no config re-creates the order-only
      // placeholder. The key has to go with it: the offer face decides by key
      // alone, so keeping it would offer the blank row and let its restore clock
      // win over a peer's real configuration.
      await putProvider('Gemini', config('Gemini'));
      await repository.markUserWritten(BusinessEntityKind.provider, ['Gemini']);
      expect((await repository.syncEntityRefs()).map((ref) => ref.id), [
        'Gemini',
      ]);

      await BusinessRestoreService(repository).overwrite({
        'assistants_v1': '[]',
        'provider_configs_v1': '{}',
        'providers_order_v1': jsonEncode(['Gemini']),
      });

      final rows = await repository.readEntities(BusinessEntityKind.provider);
      expect(
        (jsonDecode(rows.single.payload) as Map)['enabled'],
        '__kelivo_provider_order_only__',
      );
      expect(
        await repository.readUserWrittenKeys(),
        isNot(contains(keyOf('Gemini'))),
      );
      expect((await repository.syncEntityRefs()).map((ref) => ref.id), isEmpty);
      expect(await repository.syncWithheldBusinessKeys(), {keyOf('Gemini')});

      // The peer's real config can land now — even stamped older, because a
      // factory row does not take part in last-write-wins.
      final outcome = await repository.syncApplyBusinessRows(
        entities: {
          'provider_rows': [
            {
              'provider_key': 'Gemini',
              'sort_order': 0,
              'payload': jsonEncode({...config('Gemini'), 'apiKey': 'sk-peer'}),
              'updated_at': DateTime.utc(2024, 1, 1).microsecondsSinceEpoch,
            },
          ],
        },
        preferences: const [],
        myDeviceId: 'device-a',
        peerDeviceId: 'device-b',
      );
      expect(outcome.entityRowsWritten, 1);
      final after = await repository.readEntities(BusinessEntityKind.provider);
      expect((jsonDecode(after.single.payload) as Map)['apiKey'], 'sk-peer');
    });

    test('a clear keeps its key, so the cleared row keeps competing', () async {
      // The counterpart the restore rule must not break: a user's clear writes
      // exactly the same placeholder shape, but it *is* a user write. The key
      // stays, the row is offered, and last-write-wins carries the clear to the
      // peer (the end-to-end case is
      // `a written provider travels, and a later clear propagates`).
      await putProvider('Gemini', config('Gemini'));
      await repository.markUserWritten(BusinessEntityKind.provider, ['Gemini']);
      await database.customStatement(
        'UPDATE provider_rows SET payload = ? WHERE provider_key = ?;',
        [jsonEncode(placeholder), 'Gemini'],
      );

      expect(await repository.readUserWrittenKeys(), contains(keyOf('Gemini')));
      expect((await repository.syncEntityRefs()).map((ref) => ref.id), [
        'Gemini',
      ]);
      expect(await repository.syncWithheldBusinessKeys(), isEmpty);
    });
  });

  test('every provider write site records the fact', () {
    final sources = <String, String>{};
    // Sorted: `listSync` returns filesystem order, and the same scan has to give
    // the same answer on every machine.
    final paths = [
      for (final entity in Directory('lib').listSync(recursive: true))
        if (entity is File && entity.path.endsWith('.dart'))
          entity.path.replaceAll(r'\', '/'),
    ]..sort();
    for (final path in paths) {
      if (path.contains('/l10n/') || path.endsWith('.g.dart')) continue;
      sources[path] = File(path).readAsStringSync();
    }
    expect(sources, isNotEmpty, reason: 'run this test from the package root');

    // ---- the settings blob, the one writer of provider rows from the UI ----
    //
    // `SettingsProvider.setProviderConfig` is the save path for every provider
    // edit in the app (the settings panes, the import sheet, the OAuth login and
    // the model fetch), and it is the site that must record. The other writers
    // of the same blob are the first-launch seed and the order projection: both
    // are the app arranging factory state, never a user's choice.
    const providerBlobKeys = {'provider_configs_v1', 'providers_order_v1'};
    const factoryWriters = <String, String>{
      '_load': 'seeds the first-launch providers and cleans up the order',
      'setProvidersOrder':
          'projects the stored order and seeds configs for its keys',
      '_persistProviderGrouping':
          'writes the order projection beside the group settings',
      'removeProviderConfig':
          'a clear: the key is already recorded by the write it clears',
    };
    final writePattern = RegExp(r'\.(?:setString|setStringList|remove)\(');
    final argumentPattern = RegExp(r'^\s*([^,()]+?)\s*[,)]');
    final constantsByFile = <String, Map<String, String>>{
      for (final entry in sources.entries)
        entry.key: {
          for (final match in RegExp(
            r"static\s+const\s+(?:String\s+)?(\w+)\s*=\s*'([^']+)'",
          ).allMatches(entry.value))
            match.group(1)!: match.group(2)!,
        },
    };

    final writeSites = <({String file, String member, bool recorded})>[];
    for (final entry in sources.entries) {
      for (final match in writePattern.allMatches(entry.value)) {
        final argument = argumentPattern
            .firstMatch(entry.value.substring(match.end))
            ?.group(1);
        if (argument == null) continue;
        final resolved = _resolveKey(argument, constantsByFile[entry.key]!);
        if (resolved == null || !providerBlobKeys.contains(resolved)) continue;
        final member = _memberAt(entry.value, match.start);
        writeSites.add((
          file: entry.key,
          member: member.name,
          recorded: _recordsUserWrite(entry.value, member),
        ));
      }
    }

    // A scan that matched nothing would guard nothing: pin the sites it has to
    // see, including the one that records.
    expect(
      {for (final site in writeSites) site.member},
      containsAll(<String>[
        '_load',
        'setProviderConfig',
        'setProvidersOrder',
        '_persistProviderGrouping',
        'removeProviderConfig',
      ]),
      reason: 'the provider blob writers moved; update this scan with them',
    );

    final unrecorded = [
      for (final site in writeSites)
        if (!site.recorded && !factoryWriters.containsKey(site.member))
          '${site.member} (${site.file})',
    ]..sort();
    expect(
      unrecorded,
      isEmpty,
      reason:
          'A provider write that does not record the key leaves the row on this '
          'device forever: sync withholds it, and the peer never learns it was a '
          'user choice (#1152). Record it with '
          '`BusinessPreferences.markUserWritten`, or pin it above with the '
          'reason it is factory state.',
    );

    // ---- the snapshot writers: import, restore and the legacy migration ----
    //
    // A whole-snapshot write is the other way a provider row is written. Each
    // caller is either an import/restore that records what the archive carried,
    // or one pinned path that is not the user's write.
    final snapshotWriters = <String>{
      for (final entry in sources.entries)
        if (entry.value.contains('transformSnapshot(') ||
            entry.value.contains('replaceSnapshotForMigration('))
          entry.key,
    };
    const notUserWrites = <String, String>{
      'lib/core/database/backup_portability.dart':
          'sanitizes the disposable archive copy; the ledger is deleted there',
      'lib/core/services/backup/restore_bundle_staging.dart':
          'preserves the device\'s own state; the archive was recorded by '
          'BusinessRestoreService',
      'lib/core/database/chat_database_repository.dart':
          'commits a transform its importing caller recorded',
      'lib/core/database/business_migration_engine.dart':
          'replaceSnapshotForMigration records inside the repository',
    };
    expect(
      snapshotWriters,
      {
        'lib/core/database/backup_portability.dart',
        'lib/core/database/business_migration_engine.dart',
        'lib/core/database/business_repository.dart',
        'lib/core/database/business_restore_service.dart',
        'lib/core/database/chat_database_repository.dart',
        'lib/core/services/backup/chatbox_importer.dart',
        'lib/core/services/backup/cherry_importer.dart',
        'lib/core/services/backup/restore_bundle_staging.dart',
      },
      reason:
          'a new snapshot write path must say whether it writes user content '
          'and record it, or be pinned above',
    );
    final unrecordedSnapshots = [
      for (final path in snapshotWriters)
        if (!notUserWrites.containsKey(path) &&
            !sources[path]!.contains('markUserWritten') &&
            !sources[path]!.contains('markSnapshotUserWritten'))
          path,
    ]..sort();
    expect(
      unrecordedSnapshots,
      isEmpty,
      reason:
          'an import or restore writes the user\'s own rows; it has to record '
          'them or the restored providers stay on this device forever',
    );
  });
}

/// The value of [argument] when it names a constant in the same file or is a
/// string literal; null when the scan cannot resolve it.
String? _resolveKey(String argument, Map<String, String> fileConstants) {
  final trimmed = argument.trim();
  final literal = RegExp(r"^'([^']*)'$").firstMatch(trimmed);
  if (literal != null) return literal.group(1);
  return fileConstants[trimmed];
}

typedef _Member = ({String name, int start, int end});

/// The class member (method or field) containing [offset], by the file's
/// two-space member indentation. Every member in `SettingsProvider` is declared
/// at two spaces, so the last such declaration before the write names it and
/// the next one ends it.
_Member _memberAt(String source, int offset) {
  final members = <({String name, int start})>[];
  var lineStart = 0;
  for (final line in source.split('\n')) {
    if (line.startsWith('  ') && !line.startsWith('   ')) {
      final declaration = RegExp(
        r'^  (?:@override\s+)?[\w<>,\s?\[\]]*?\b(\w+)\s*\(',
      ).firstMatch(line);
      if (declaration != null) {
        members.add((name: declaration.group(1)!, start: lineStart));
      }
    }
    lineStart += line.length + 1;
  }
  if (members.isEmpty) return (name: '<file>', start: 0, end: source.length);
  var index = 0;
  for (var i = 0; i < members.length; i++) {
    if (members[i].start <= offset) index = i;
  }
  return (
    name: members[index].name,
    start: members[index].start,
    end: index + 1 < members.length ? members[index + 1].start : source.length,
  );
}

bool _recordsUserWrite(String source, _Member member) {
  final text = source.substring(member.start, member.end);
  return text.contains('markUserWritten') ||
      text.contains('markSnapshotUserWritten');
}

/// The legacy snapshot a modern install has already emptied: the migration finds
/// its receipt and stops, which is exactly the path that leaves the ledger
/// empty for an install that already holds rows.
final class _EmptyLegacyPreferences implements LegacyBusinessPreferences {
  @override
  Future<Map<String, Object?>> snapshot() async => const {};

  @override
  Future<void> remove(String key) async {}
}
