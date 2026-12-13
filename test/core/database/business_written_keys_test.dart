import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/business_written_keys.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// The device-local ledger of rows the user has written (ADR-0003, #1152).
///
/// Two things are pinned here: the ledger itself, and the rule that every site
/// that writes a provider row records it. A write that forgets the record
/// produces no error and no warning — the row simply stays on its device and is
/// never offered to a peer, which is the same silence as a working row — so the
/// scan is the guard, in the style of `business_key_registry_sync_test.dart`.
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
