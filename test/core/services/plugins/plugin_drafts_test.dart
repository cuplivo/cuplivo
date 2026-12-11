import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_drafts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
      expect(manifest.slots.single.slot, 'chat.footer');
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

  test('writing plugin.json runs the manifest rules first', () async {
    final draft = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );

    final written = await drafts.write(
      draft,
      'main.js',
      'async function render() { return "root = Text(text=\\"hi\\")"; }',
    );
    expect(written.path, 'main.js');
    expect(written.lines, 1);
    expect(await drafts.readFile(draft, 'main.js'), contains('root = Text'));

    // A declared capability that the manifest does not satisfy is refused with
    // the validator's own sentence, and the old manifest stays on disk.
    await expectLater(
      drafts.write(
        draft,
        'plugin.json',
        '{"schema":1,"id":"daily-tokens","name":"Daily tokens",'
            '"description":"x","version":"0.1.0","api":1,"runtime":"js",'
            '"entry":"main.js","capabilities":["footer"]}',
      ),
      throwsA(
        isA<PluginDraftException>().having(
          (error) => error.message,
          'message',
          contains('requires the "storage" capability'),
        ),
      ),
    );
    final manifest = await drafts.manifest(draft);
    expect(manifest.has('storage'), isTrue);
  });

  test('only the four plugin files may be written', () async {
    final draft = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );

    await expectLater(
      drafts.write(draft, 'notes.txt', 'hello'),
      throwsA(
        isA<PluginDraftException>().having(
          (error) => error.reason,
          'reason',
          PluginDraftFailure.pathNotAllowed,
        ),
      ),
    );
    await expectLater(
      drafts.write(draft, '../escape.js', 'x'),
      throwsA(isA<PluginDraftException>()),
    );
  });

  test('a file over the cap is refused before it is written', () async {
    final draft = await drafts.create(
      conversationId: 'c1',
      template: 'footer',
      id: 'daily-tokens',
      name: 'Daily tokens',
    );

    await expectLater(
      drafts.write(draft, 'main.js', 'x' * (PluginDrafts.maxFileBytes + 1)),
      throwsA(
        isA<PluginDraftException>().having(
          (error) => error.reason,
          'reason',
          PluginDraftFailure.tooLarge,
        ),
      ),
    );
    expect(
      await drafts.readFile(draft, 'main.js'),
      contains('async function render'),
    );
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
}
