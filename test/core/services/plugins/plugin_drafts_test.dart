import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_drafts.dart';
import 'package:Cuplivo/core/services/plugins/plugin_install_record.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A plugin folder as both the installer and an installed copy lay it out.
///
/// [hostFiles] adds what the host keeps beside the code — `data/`, the install
/// record, the disabled marker and the two stashes — which a seeded draft must
/// not copy.
Future<Directory> writePluginFolder(
  Directory dir, {
  String id = 'daily-tokens',
  String version = '1.2.0',
  bool hostFiles = false,
}) async {
  await dir.create(recursive: true);
  await Directory(p.join(dir.path, 'ui')).create(recursive: true);
  await File(p.join(dir.path, 'plugin.json')).writeAsString(
    jsonEncode(<String, Object?>{
      'schema': 1,
      'id': id,
      'name': 'Daily tokens',
      'description': 'Today in one page',
      'version': version,
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      'capabilities': <String>['panel', 'storage'],
      'ui': 'ui/index.html',
    }),
  );
  await File(p.join(dir.path, 'main.js')).writeAsString('// installed\n');
  await File(
    p.join(dir.path, 'ui', 'index.html'),
  ).writeAsString('<!doctype html>');
  await File(p.join(dir.path, 'ui', 'app.css')).writeAsString('body {}');
  if (hostFiles) {
    await Directory(p.join(dir.path, 'data')).create(recursive: true);
    await File(p.join(dir.path, 'data', 'ledger.json')).writeAsString('{}');
    await File(
      p.join(dir.path, PluginInstallRecord.fileName),
    ).writeAsString('{}');
    await File(p.join(dir.path, '.disabled')).writeAsString('');
    await Directory(p.join(dir.path, '.trash', 'old')).create(recursive: true);
    await File(
      p.join(dir.path, '.trash', 'old', 'main.js'),
    ).writeAsString('// old\n');
    await Directory(p.join(dir.path, '.superseded')).create(recursive: true);
    await File(
      p.join(dir.path, '.superseded', 'main.js'),
    ).writeAsString('// peer\n');
  }
  return dir;
}

void main() {
  late Directory root;
  late PluginDrafts drafts;
  late DateTime now;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_drafts_test');
    now = DateTime.utc(2026, 12, 1, 12);
    drafts = PluginDrafts(root: root, clock: () => now);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'a footer draft is a valid plugin with the four-file vocabulary',
    () async {
      final draft = await drafts.create(
        conversationId: 'c1',
        template: 'footer',
        id: 'daily-tokens',
        name: 'Daily tokens',
      );

      expect(draft.id, matches(RegExp(r'^d-[0-9a-f]{8}$')));
      expect(draft.pluginId, 'daily-tokens');
      expect(
        await File(p.join(draft.directory.path, 'plugin.json')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(draft.directory.path, 'main.js')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(draft.directory.path, 'ui', 'index.html')).exists(),
        isFalse,
      );

      final manifest = await drafts.manifest(draft);
      expect(manifest.id, 'daily-tokens');
      expect(manifest.has('footer'), isTrue);
      expect(manifest.has('storage'), isTrue);
      expect(manifest.slots.single.slot, 'sidebar.footer');
      expect(manifest.slots.single.scope, PluginSlotScope.global);
      final entry = await drafts.readFile(draft, 'main.js');
      expect(entry, contains('"scope": "global"'));
      expect(entry, contains('no conversationId/conversationTitle'));
      expect(entry, isNot(contains('inputs carry conversationId')));
    },
  );

  test('a panel draft ships a page', () async {
    final draft = await drafts.create(
      conversationId: 'c1',
      template: 'panel',
      id: 'flashcards',
      name: 'Flashcards',
    );
    final manifest = await drafts.manifest(draft);
    expect(manifest.ui, 'ui/index.html');
    expect(manifest.has('panel'), isTrue);
    final page = await drafts.readFile(draft, 'ui/index.html');
    expect(page, contains('--cpl-bg'));
  });

  test('another conversation cannot open the draft', () async {
    final draft = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );

    await expectLater(
      drafts.open(draft.id, conversationId: 'c2'),
      throwsA(
        isA<PluginDraftException>().having(
          (error) => error.reason,
          'reason',
          PluginDraftFailure.notFound,
        ),
      ),
    );
  });

  test('readFile reads inside the draft and refuses an escape', () async {
    final draft = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );
    await File(
      p.join(draft.directory.path, 'notes.txt'),
    ).writeAsString('hello');

    expect(await drafts.readFile(draft, 'notes.txt'), 'hello');
    expect(await drafts.readFile(draft, 'missing.txt'), isNull);
    expect(await drafts.readFile(draft, '../escape.js'), isNull);
    expect(await drafts.readFile(draft, p.join(root.path, 'x')), isNull);
  });

  test('a new draft for the same plugin id replaces the old one', () async {
    final first = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );
    final second = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens v2',
    );

    expect(await first.directory.exists(), isFalse);
    expect(await second.directory.exists(), isTrue);
  });

  test(
    'a fourth draft in one conversation deletes the oldest at once',
    () async {
      final created = <PluginDraft>[];
      for (var i = 0; i < 4; i++) {
        now = now.add(const Duration(minutes: 1));
        created.add(
          await drafts.create(
            conversationId: 'c1',
            template: 'footer',
            id: 'plugin-$i',
            name: 'Plugin $i',
          ),
        );
      }

      expect(
        await created[0].directory.exists(),
        isFalse,
        reason: 'the oldest goes',
      );
      for (final draft in created.skip(1)) {
        expect(await draft.directory.exists(), isTrue);
      }
    },
  );

  test(
    'a draft older than a week is swept when the next one is made',
    () async {
      final old = await drafts.create(
        conversationId: 'c1',
        template: 'footer',
        id: 'old-plugin',
        name: 'Old',
      );
      now = now.add(const Duration(days: 8));
      await drafts.create(
        conversationId: 'c2',
        template: 'footer',
        id: 'new-plugin',
        name: 'New',
      );

      expect(await old.directory.exists(), isFalse);
    },
  );

  test('the total number of drafts is capped', () async {
    for (var i = 0; i < PluginDrafts.maxDrafts + 1; i++) {
      now = now.add(const Duration(minutes: 1));
      await drafts.create(
        conversationId: 'conversation-$i',
        template: 'footer',
        id: 'plugin-$i',
        name: 'Plugin $i',
      );
    }
    final entries = await root
        .list(followLinks: false)
        .where((entity) => entity is Directory)
        .length;
    expect(entries, PluginDrafts.maxDrafts);
  });

  test(
    'a draft whose manifest is broken reads as an invalid manifest',
    () async {
      final draft = await drafts.create(
        conversationId: 'c1',
        template: 'footer',
        id: 'daily-tokens',
        name: 'Daily tokens',
      );
      await File(
        p.join(draft.directory.path, 'plugin.json'),
      ).writeAsString('{}');

      await expectLater(
        drafts.manifest(draft),
        throwsA(
          isA<PluginDraftException>().having(
            (error) => error.reason,
            'reason',
            PluginDraftFailure.invalidManifest,
          ),
        ),
      );
    },
  );

  test('draft-relative paths accept only .drafts/<draftId>/...', () {
    expect(
      PluginDrafts.isDraftRelativePath('.drafts/d-1234abcd/main.js'),
      isTrue,
    );
    expect(
      PluginDrafts.isDraftRelativePath(r'.drafts\d-1234abcd\main.js'),
      isTrue,
    );
    expect(PluginDrafts.isDraftRelativePath('.drafts/d-1234abcd'), isFalse);
    expect(PluginDrafts.isDraftRelativePath('.drafts/notes/main.js'), isFalse);
    expect(
      PluginDrafts.isDraftRelativePath('.trash/d-1234abcd/main.js'),
      isFalse,
    );
    expect(PluginDrafts.isDraftRelativePath('d-1234abcd/main.js'), isFalse);
  });

  test(
    'a draft under plugins/.drafts is invisible to the installed scan',
    () async {
      final plugins = await Directory.systemTemp.createTemp('plugin_scan_test');
      addTearDown(() async {
        if (await plugins.exists()) await plugins.delete(recursive: true);
      });
      final store = PluginDrafts(
        root: Directory(p.join(plugins.path, PluginDrafts.draftsDirName)),
        clock: () => now,
      );
      final draft = await store.create(
        conversationId: 'c1',
        template: 'footer',
        id: 'daily-tokens',
        name: 'Daily tokens',
      );
      expect(
        p.split(p.relative(draft.directory.path, from: plugins.path)).first,
        PluginDrafts.draftsDirName,
      );
      expect(await PluginCatalog(directory: plugins).scan(), isEmpty);
    },
  );

  test('installing a draft does not carry its .draft.json', () async {
    final plugins = await Directory.systemTemp.createTemp(
      'plugin_install_test',
    );
    addTearDown(() async {
      if (await plugins.exists()) await plugins.delete(recursive: true);
    });
    final store = PluginDrafts(
      root: Directory(p.join(plugins.path, PluginDrafts.draftsDirName)),
      clock: () => now,
    );
    final draft = await store.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );

    final manifest = await PluginCatalog(
      directory: plugins,
    ).install(draft.directory, source: 'creator');

    expect(manifest.id, 'daily-tokens');
    final installed = Directory(p.join(plugins.path, 'daily-tokens'));
    expect(await File(p.join(installed.path, 'plugin.json')).exists(), isTrue);
    expect(
      await File(p.join(installed.path, PluginDrafts.metaName)).exists(),
      isFalse,
    );
  });

  group('seeding a draft from an installed copy', () {
    late Directory plugins;
    late Directory draftsRoot;
    late PluginDrafts store;

    setUp(() async {
      plugins = await Directory.systemTemp.createTemp('plugin_seed_test');
      draftsRoot = Directory(p.join(plugins.path, PluginDrafts.draftsDirName));
      store = PluginDrafts(root: draftsRoot, clock: () => now);
    });

    tearDown(() async {
      if (await plugins.exists()) await plugins.delete(recursive: true);
    });

    test(
      'copies code and manifest, keeps id and version, skips host state',
      () async {
        final source = await writePluginFolder(
          Directory(p.join(plugins.path, 'daily-tokens')),
          hostFiles: true,
        );

        final seeded = await store.seedFromInstalled(
          source,
          conversationId: 'c1',
        );

        expect(seeded.draft.pluginId, 'daily-tokens');
        expect(seeded.draft.template, PluginDrafts.installedTemplate);
        expect(seeded.files, <String>[
          'main.js',
          'plugin.json',
          'ui/app.css',
          'ui/index.html',
        ]);
        final manifest = await store.manifest(seeded.draft);
        expect(manifest.id, 'daily-tokens');
        expect(manifest.version, '1.2.0');
        expect(manifest.ui, 'ui/index.html');

        final draft = seeded.draft.directory;
        expect(
          await File(p.join(draft.path, 'ui', 'index.html')).exists(),
          isTrue,
        );
        expect(
          await File(p.join(draft.path, 'data', 'ledger.json')).exists(),
          isFalse,
          reason: 'the installed data/ stays with the installed copy',
        );
        expect(
          await File(p.join(draft.path, PluginInstallRecord.fileName)).exists(),
          isFalse,
          reason: 'the draft must not carry the old install record',
        );
        expect(await File(p.join(draft.path, '.disabled')).exists(), isFalse);
        expect(
          await File(p.join(draft.path, '.trash', 'old', 'main.js')).exists(),
          isFalse,
        );
        expect(
          await File(p.join(draft.path, '.superseded', 'main.js')).exists(),
          isFalse,
        );

        final meta =
            jsonDecode(
                  await File(
                    p.join(draft.path, PluginDrafts.metaName),
                  ).readAsString(),
                )
                as Map;
        expect(meta['conversationId'], 'c1');
        expect(meta['pluginId'], 'daily-tokens');
        expect(meta['template'], PluginDrafts.installedTemplate);
      },
    );

    test(
      'replaces an older draft of the same plugin in this conversation',
      () async {
        final source = await writePluginFolder(
          Directory(p.join(plugins.path, 'daily-tokens')),
        );
        final older = await store.create(
          conversationId: 'c1',
          template: 'footer',
          id: 'daily-tokens',
          name: 'Daily tokens',
        );

        final seeded = await store.seedFromInstalled(
          source,
          conversationId: 'c1',
        );

        expect(await older.directory.exists(), isFalse);
        expect(await seeded.draft.directory.exists(), isTrue);
      },
    );

    test('an unknown folder is a sentence, not a throw', () async {
      final missing = Directory(p.join(plugins.path, 'missing'));

      await expectLater(
        store.seedFromInstalled(missing, conversationId: 'c1'),
        throwsA(
          isA<PluginDraftException>()
              .having(
                (error) => error.reason,
                'reason',
                PluginDraftFailure.notInstalled,
              )
              .having(
                (error) => error.message,
                'message',
                contains('no installed plugin'),
              ),
        ),
      );
      expect(
        await draftsRoot.exists(),
        isFalse,
        reason: 'nothing is created for a source that does not exist',
      );
    });

    test('a folder without plugin.json is refused', () async {
      final source = Directory(p.join(plugins.path, 'daily-tokens'));
      await source.create(recursive: true);
      await File(p.join(source.path, 'main.js')).writeAsString('// code\n');

      await expectLater(
        store.seedFromInstalled(source, conversationId: 'c1'),
        throwsA(
          isA<PluginDraftException>()
              .having(
                (error) => error.reason,
                'reason',
                PluginDraftFailure.notInstalled,
              )
              .having(
                (error) => error.message,
                'message',
                contains('no plugin.json'),
              ),
        ),
      );
    });

    test('a broken manifest returns the validator sentence', () async {
      final source = await writePluginFolder(
        Directory(p.join(plugins.path, 'daily-tokens')),
      );
      await File(p.join(source.path, 'plugin.json')).writeAsString('{}');

      await expectLater(
        store.seedFromInstalled(source, conversationId: 'c1'),
        throwsA(
          isA<PluginDraftException>()
              .having(
                (error) => error.reason,
                'reason',
                PluginDraftFailure.invalidManifest,
              )
              .having(
                (error) => error.message,
                'message',
                contains('name is required'),
              ),
        ),
      );
    });

    test('a manifest whose entry file is missing is refused', () async {
      final source = await writePluginFolder(
        Directory(p.join(plugins.path, 'daily-tokens')),
      );
      await File(p.join(source.path, 'main.js')).delete();

      await expectLater(
        store.seedFromInstalled(source, conversationId: 'c1'),
        throwsA(
          isA<PluginDraftException>()
              .having(
                (error) => error.reason,
                'reason',
                PluginDraftFailure.invalidManifest,
              )
              .having(
                (error) => error.message,
                'message',
                contains('the folder has no main.js'),
              ),
        ),
      );
    });

    test('a seeded draft installs over the copy: data stays, code and the '
        'install record are replaced', () async {
      final fixture = await writePluginFolder(
        Directory(p.join(plugins.path, '.fixture')),
      );
      // The catalog runs with the bin the app always wires: this test's premise
      // is that the user edited the installed copy, and an update over a copy
      // the package did not write keeps that copy instead of deleting it.
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final bin = await Directory.systemTemp.createTemp('plugin_seed_bin');
      addTearDown(() async {
        if (await bin.exists()) await bin.delete(recursive: true);
      });
      final recycle = RecycleService(
        database,
        store: RecycleStore(directory: () async => bin),
        pluginsRoot: () async => plugins,
      );
      final catalog = PluginCatalog(directory: plugins, recycle: recycle);
      await catalog.install(fixture, source: 'folder');
      final installed = Directory(p.join(plugins.path, 'daily-tokens'));
      await File(
        p.join(installed.path, 'data', 'ledger.json'),
      ).create(recursive: true);
      await File(
        p.join(installed.path, 'data', 'ledger.json'),
      ).writeAsString('kept');

      // The user edited the installed copy, which is what a redraft repairs.
      await File(
        p.join(installed.path, 'main.js'),
      ).writeAsString('// user edit\n');
      expect(await catalog.isModified('daily-tokens'), isTrue);

      final seeded = await store.seedFromInstalled(
        installed,
        conversationId: 'c1',
      );
      expect((await store.manifest(seeded.draft)).version, '1.2.0');
      await File(
        p.join(seeded.draft.directory.path, 'main.js'),
      ).writeAsString('// fixed\n');

      await catalog.install(seeded.draft.directory, source: 'creator');

      expect(
        await File(p.join(installed.path, 'main.js')).readAsString(),
        '// fixed\n',
      );
      expect(
        await File(
          p.join(installed.path, 'data', 'ledger.json'),
        ).readAsString(),
        'kept',
      );
      expect(
        await catalog.isModified('daily-tokens'),
        isFalse,
        reason: 'the install re-baselines .install.json',
      );
      final record = await catalog.installRecord('daily-tokens');
      expect(record, isNotNull);
      expect(record!.version, '1.2.0');
      expect(record.source, 'creator');
      expect(
        await File(p.join(installed.path, PluginDrafts.metaName)).exists(),
        isFalse,
      );
      final kept = await recycle.list();
      expect(kept, hasLength(1));
      expect(kept.single.type, RecycleEntryType.pluginFolder);
      expect(kept.single.key, 'daily-tokens');
    });
  });
}
