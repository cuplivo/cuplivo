import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/backup_portability.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/generation_sync.dart';
import 'package:Cuplivo/core/database/kelivo_vocabulary.dart';
import 'package:Cuplivo/core/models/backup.dart';
import 'package:Cuplivo/core/services/backup/backup_archive_format.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';

/// Holds the reverse-import contract still true.
///
/// A Cuplivo backup carries two entity-keyed maps — `settings.json` and the
/// manifest's `businessEntityRowIds` — and a reader that meets a source key it
/// has no kind for does not ignore it: `BusinessSettingsRouter` throws
/// `FormatException` on the key, after every compatibility check on the archive
/// has already passed. `group_chats_v1` did exactly that to Kelivo v1.3.4.
///
/// So adding a business kind is not a storage decision, it is a decision about
/// which readers the archive is for. These tests make that decision unavoidable:
/// a new kind fails here until someone writes down what happens to it.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final pinned = KelivoVocabulary.v1_3_11;

  test('every business kind is readable by the pinned release or dispositioned', () {
    final unreadable = unreadableEntitySourceKeys(BackupTarget.kelivo);

    expect(
      unreadable,
      unreadableKindDispositions.keys.toSet(),
      reason:
          'A BusinessEntityKind that Kelivo ${pinned.release} cannot read must be '
          'listed in unreadableKindDispositions with what its users lose. Adding '
          'a kind without an entry here is how #1052 shipped a backup no Kelivo '
          'build could restore (the manifest named group_chats_v1 and '
          'BusinessSettingsRouter threw on it), and no gate noticed.',
    );
  });

  test('every unreadable kind can actually be dropped', () {
    // The sanitizer removes unreadable kinds from `extension_entity_rows`. A kind
    // stored in its own table would instead leave a table the older reader
    // rejects structurally, which is a different repair than this one — so the
    // sanitizer refuses such a kind instead of silently keeping its rows.
    final unreadable = unreadableEntitySourceKeys(BackupTarget.kelivo);
    for (final kind in BusinessEntityKind.values) {
      if (!unreadable.contains(kind.sourceKey)) continue;
      expect(droppableExtensionKind(kind), kind.extensionKind);
    }
    final tableBacked = BusinessEntityKind.values.firstWhere(
      (kind) => kind.extensionKind == null,
    );
    expect(() => droppableExtensionKind(tableBacked), throwsStateError);
  });

  test('the link strip follows the table, not one hardcoded kind', () {
    final unreadable = unreadableEntitySourceKeys(BackupTarget.kelivo);
    final dropped = [
      for (final kind in BusinessEntityKind.values)
        if (unreadable.contains(kind.sourceKey)) kind,
    ];
    // The compression library has no conversation link; a group topic points
    // at its group through `extras['groupChat.id']`, so that link leaves with
    // the row.
    expect(conversationLinksToStrip(dropped), ['groupChat.id']);

    // A kind the table says nothing about is refused rather than answered with
    // an empty list: its rows and its settings key would leave while every chat
    // kept pointing at them.
    expect(
      () => conversationLinksToStrip([BusinessEntityKind.assistant]),
      throwsStateError,
    );
  });

  test(
    'the pinned release reads every entity key this build writes minus the listed ones',
    () {
      final written = {
        for (final kind in BusinessEntityKind.values) kind.sourceKey,
      };
      expect(
        written.difference(pinned.entitySourceKeys),
        {
          'compression_templates_v1',
          'compression_recipes_v1',
          'group_chats_v1',
          // Plugins are this build's own idea; a Kelivo reader has no name
          // for them, and `unreadableKindDispositions` records what a
          // Kelivo-target archive drops in exchange.
          'plugins_v1',
        },
        reason:
            'Update KelivoVocabulary with a new frozen constant for a newer '
            'Kelivo release rather than editing a pin in place, and move the '
            'label floor with it.',
      );
    },
  );

  test('the v1.3.11 pin carries the expected vocabulary shape', () {
    expect(pinned.release, '1.3.11');
    expect(pinned.schemaVersion, 9);
    expect(pinned.archiveFormatVersion, 3);
    expect(pinned.entitySourceKeys, hasLength(15));
    expect(pinned.categories, hasLength(16));
    expect(pinned.manifestRootKeys, hasLength(14));
    expect(AppDatabase.currentSchemaVersion, 9);
    expect(AppDatabase.publishedSchemaVersions, {1, 2, 3, 5, 6, 7, 8, 9});
  });

  test('v1.3.10 and v1.3.8 stay frozen beside the current pin', () {
    expect(KelivoVocabulary.v1_3_10.release, '1.3.10');
    expect(KelivoVocabulary.v1_3_10.schemaVersion, 9);
    expect(KelivoVocabulary.v1_3_10.archiveFormatVersion, 3);
    expect(KelivoVocabulary.v1_3_10.entitySourceKeys, hasLength(15));
    expect(KelivoVocabulary.v1_3_10.categories, hasLength(16));
    expect(KelivoVocabulary.v1_3_10.manifestRootKeys, hasLength(14));
    expect(KelivoVocabulary.v1_3_8.release, '1.3.8');
    expect(KelivoVocabulary.v1_3_8.schemaVersion, 8);
    expect(KelivoVocabulary.v1_3_8.archiveFormatVersion, 3);
    expect(KelivoVocabulary.v1_3_8.entitySourceKeys, hasLength(15));
    expect(KelivoVocabulary.v1_3_8.categories, hasLength(16));
    expect(KelivoVocabulary.v1_3_8.manifestRootKeys, hasLength(14));
  });

  test('a pinned release reads no format this build cannot write', () {
    // Rule 17 has the next person pin a vocabulary per Kelivo release. A
    // release *ahead* of us would have the export stamp an archive with a
    // format this build cannot produce and declare a readability floor for a
    // format it has never parsed — and the forward-compatibility path would
    // then accept that archive as one of its own.
    for (final target in BackupTarget.values) {
      final vocabulary = target.vocabulary;
      if (vocabulary == null) continue;
      expect(
        vocabulary.archiveFormatVersion,
        lessThanOrEqualTo(BackupArchiveFormat.current),
        reason:
            '${target.name} declares archive format '
            '${vocabulary.archiveFormatVersion}, which this build cannot write.',
      );
    }
  });

  test('this build writes no schema the floor release cannot open', () {
    // The one axis the pin did not carry. The Kelivo target stamps every
    // archive with the schema this build writes, so the day that number moves
    // past what the floor release opens, the label "${pinned.release}+" becomes
    // false — for every archive the target writes, not just the ones with new
    // content. The failure is the decision point: keep writing the pinned
    // schema, move the floor (and the label, which is derived from it), or
    // retire the target.
    expect(
      AppDatabase.currentSchemaVersion,
      lessThanOrEqualTo(pinned.schemaVersion),
      reason:
          'The Kelivo target writes schema ${AppDatabase.currentSchemaVersion}, '
          'which Kelivo ${pinned.release} (schema ${pinned.schemaVersion}) '
          'cannot open. Raising pinned.schemaVersion alone would make the '
          'label lie: a floor release must open every schema this build writes.',
    );
  });

  test('the label floor is derived from the pin, not restated in the UI', () {
    // The tile builds its row from this string; 4.7.0 shipped a literal that
    // stopped at 1.3.4 while the archive worked through 1.3.6. Asserting the
    // pin's release here keeps the label honest without pinning the ARB text.
    expect(pinned.release, '1.3.11');
    expect(BackupTarget.kelivo.vocabulary, same(pinned));
  });

  test('a newer pin reads everything the one before it read', () {
    // This is how a pin is added: a newer release reads at least what the
    // previous pin read. A pin that dropped an entity key or a category would
    // make an archive written for it unreadable in the one way a restore cannot
    // report — a key the reader silently cannot route.
    for (final (older, newer) in [
      (KelivoVocabulary.v1_3_2, KelivoVocabulary.v1_3_8),
      (KelivoVocabulary.v1_3_8, KelivoVocabulary.v1_3_10),
      (KelivoVocabulary.v1_3_10, KelivoVocabulary.v1_3_11),
    ]) {
      expect(newer.entitySourceKeys, containsAll(older.entitySourceKeys));
      expect(newer.categories, containsAll(older.categories));
      expect(newer.manifestRootKeys, containsAll(older.manifestRootKeys));
      expect(newer.schemaVersion, greaterThanOrEqualTo(older.schemaVersion));
      expect(
        newer.archiveFormatVersion,
        greaterThanOrEqualTo(older.archiveFormatVersion),
      );
    }
  });

  test('the token 4.7.0 persisted still reads as the Kelivo target', () {
    // 4.7.0 wrote `target.name`, which was `kelivoV1_3_4`, into every WebDAV and
    // S3 config. An unrecognised token falls back to cuplivo, so without the
    // alias the user's standing choice would silently flip and their next
    // backup would gain the group chats Kelivo cannot read.
    expect(BackupTarget.fromName('kelivoV1_3_4'), BackupTarget.kelivo);
    for (final target in BackupTarget.values) {
      expect(BackupTarget.fromName(target.name), target);
      expect(
        WebDavConfig.fromJson(
          jsonDecode(WebDavConfig(target: target).toJsonString()),
        ).target,
        target,
      );
      expect(
        S3Config.fromJson(
          jsonDecode(S3Config(target: target).toJsonString()),
        ).target,
        target,
      );
    }
  });

  test('the backup scope names only categories the pinned release declares', () {
    final declared = {
      for (final category in BackupCategory.values) category.name,
    };
    expect(
      declared.difference(pinned.categories),
      isEmpty,
      reason:
          'A new BackupCategory becomes a key of manifest["scope"]. That axis is '
          'tolerated by an older reader, so this is a pin rather than a gate — '
          'but an archive that names a category its reader cannot see is a claim '
          'the archive cannot keep.',
    );
  });

  test('a Kelivo-target export names no entity key that release lacks', () {
    const entityKeys = {
      'assistants_v1',
      'group_chats_v1',
      'compression_templates_v1',
    };
    const otherKeys = {'selected_model_v1', 'display_theme_v1', 'scope'};

    final kept = withoutUnreadableEntityKeys(<String, Object>{
      for (final key in {...entityKeys, ...otherKeys}) key: key,
    }, BackupTarget.kelivo);

    expect(kept.keys, isNot(contains('group_chats_v1')));
    expect(kept.keys, isNot(contains('compression_templates_v1')));
    // Preference keys are not entity keys: they must survive untouched, or the
    // filter would silently empty a backup of everything that is not a row set.
    expect(kept.keys, containsAll(otherKeys));
    expect(kept.keys, contains('assistants_v1'));
  });

  test('this build keeps every key it writes', () {
    const keys = {
      'assistants_v1',
      'group_chats_v1',
      'compression_templates_v1',
    };
    expect(
      withoutUnreadableEntityKeys(<String, Object>{
        for (final key in keys) key: key,
      }, BackupTarget.cuplivo).keys,
      containsAll(keys),
    );
  });

  test(
    'the Create tables travel in the snapshot, not in the entity vocabulary',
    () async {
      // The Create rows are upstream tables, not `BusinessEntityKind`s. That enum
      // is also the settings vocabulary, and its rows are read through
      // id/payload/sort_order/updated_at — a table-backed member fails that read
      // and, on a Kelivo-target export, reaches `droppableExtensionKind`, which
      // throws for exactly this shape (the #1052 class of failure, one layer
      // down). They need no entity key because the snapshot carries them whole,
      // and the pinned release opens the schema that has them.
      final entityWires = {
        for (final kind in BusinessEntityKind.values) kind.wireName,
      };
      for (final kind in GenerationSyncKind.values) {
        expect(entityWires, isNot(contains(kind.wireName)));
        expect(
          unreadableEntitySourceKeys(BackupTarget.kelivo),
          isNot(contains(kind.wireName)),
          reason: 'a Create table must never become a settings key',
        );
      }
      expect(pinned.categories, contains('creations'));
      expect(
        pinned.schemaVersion,
        AppDatabase.currentSchemaVersion,
        reason: 'the pinned reader opens the schema the Create tables live in',
      );

      Future<void> seed(AppDatabase db, {required String batchStatus}) async {
        await db.customStatement(
          'INSERT INTO generation_topic_rows '
          '(id, title, title_source, created_at, updated_at) '
          "VALUES ('t1', 'Topic', 'manual', 1, 1);",
        );
        await db.customStatement(
          'INSERT INTO generation_batch_rows '
          '(id, topic_id, provider_id, model_id, mode, prompt, negative_prompt, '
          'params_json, references_json, status, error_json, source, '
          'parent_item_id, conversation_id, message_id, created_at, started_at, '
          'finished_at) '
          "VALUES ('b1', 't1', 'p', 'm', 'image', 'prompt', NULL, '{}', '[]', ?, "
          "NULL, 'workbench', NULL, NULL, NULL, 2, 2, 3);",
          [batchStatus],
        );
        await db.customStatement(
          'INSERT INTO generation_item_rows '
          '(id, batch_id, ordinal, mode, path, thumbnail_path, width, height, '
          'duration_ms, mime, byte_size, revised_prompt, favorite, status, '
          'created_at) '
          "VALUES ('i1', 'b1', 0, 'image', "
          "'kelivo-file:///generations/b1/i1.png', NULL, 1, 1, NULL, "
          "'image/png', 4, NULL, 0, 'ready', 4);",
        );
      }

      Future<int> count(AppDatabase db, String table) async =>
          (await db
                  .customSelect('SELECT COUNT(*) AS c FROM $table;')
                  .getSingle())
              .read<int>('c');

      for (final target in BackupTarget.values) {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        // A job still running when the archive is written is not work for the
        // reader: sanitization stamps it interrupted, which is terminal.
        await seed(db, batchStatus: 'running');

        await BackupPortability.sanitizeDatabase(
          db,
          scope: const BackupScope(),
          target: target,
        );

        expect(await count(db, 'generation_topic_rows'), 1);
        expect(await count(db, 'generation_batch_rows'), 1);
        expect(await count(db, 'generation_item_rows'), 1);
        expect(
          (await db
                  .customSelect('SELECT status FROM generation_batch_rows;')
                  .getSingle())
              .read<String>('status'),
          'interrupted',
          reason: 'no archive may carry a job in flight',
        );
      }
    },
  );
}
