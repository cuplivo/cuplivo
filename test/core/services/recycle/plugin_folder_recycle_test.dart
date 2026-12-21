import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_directory_sync.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A plugin's code folder in the recycle bin: one store for undo.
///
/// The unit under test is the seam between the catalog and the bin. Before it,
/// an update over a copy the package did not write went to `<plugins>/.trash/`
/// with its own five-run cap, an uninstall deleted the folder outright, and that
/// second store inferred which plugin a run belonged to from the `<id>-` prefix
/// of its directory name — so `cpl-a` could claim `cpl-a-b`'s runs (#1167). Here
/// the entry carries the id as data and the bin's retention is the only cap.
void main() {
  late Directory temp;
  late Directory plugins;
  late Directory bin;
  late AppDatabase database;
  late ExtensionEntityStore entities;
  late RecycleService recycle;
  late PluginCatalog catalog;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('cuplivo_plugin_bin_');
    plugins = Directory(p.join(temp.path, 'plugins'));
    bin = Directory(p.join(temp.path, 'bin'));
    await plugins.create(recursive: true);
    database = AppDatabase(NativeDatabase.memory());
    entities = ExtensionEntityStore(database);
    recycle = RecycleService(
      database,
      store: RecycleStore(directory: () async => bin),
      pluginsRoot: () async => plugins,
    );
    catalog = PluginCatalog(directory: plugins, recycle: recycle);
  });

  tearDown(() async {
    await database.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  /// A plugin folder ready to be imported, the shape `import` hands the catalog.
  Future<Directory> sourceFolder(
    String id, {
    required String version,
    required String code,
    String name = 'Test plugin',
    Map<String, String> files = const <String, String>{},
  }) async {
    final folder = Directory(p.join(temp.path, 'src', id, version));
    await folder.create(recursive: true);
    await File(p.join(folder.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': id,
        'name': name,
        'description': 'a test plugin',
        'version': version,
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>['storage'],
      }),
    );
    await File(p.join(folder.path, 'main.js')).writeAsString(code);
    for (final entry in files.entries) {
      final file = File(p.join(folder.path, entry.key));
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value);
    }
    return folder;
  }

  Future<void> install(
    String id, {
    required String version,
    required String code,
    String name = 'Test plugin',
  }) async {
    await catalog.install(
      await sourceFolder(id, version: version, code: code, name: name),
      source: 'folder',
    );
  }

  /// The record row the provider publishes for an installed plugin.
  Future<void> publishRow(String id, {String version = '1.0.0'}) =>
      entities.upsert(BusinessEntityKind.plugin.extensionKind!, id, {
        'id': id,
        'version': version,
        'api': '1',
        'enabled': true,
        'installedAt': DateTime.utc(2026, 1, 1).toIso8601String(),
        'updatedAt': DateTime.utc(2026, 1, 1).toIso8601String(),
        'dirHash': '',
      });

  File live(String id, String relative) =>
      File(p.join(plugins.path, id, relative));

  Directory liveDir(String id) => Directory(p.join(plugins.path, id));

  test('an update stages one entry with the id, name and version', () async {
    // The path that replaced `.trash`: a folder import owns its copy, so the
    // package must not delete it silently when a new version is installed.
    await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
    await live('cpl-a', 'data/notes.json').parent.create(recursive: true);
    await live('cpl-a', 'data/notes.json').writeAsString('["kept"]');
    await live(
      'cpl-a',
      '${PluginCatalog.supersededDirName}/run/old.js',
    ).parent.create(recursive: true);
    await live(
      'cpl-a',
      '${PluginCatalog.supersededDirName}/run/old.js',
    ).writeAsString('// the peer version');

    await install('cpl-a', version: '2.0.0', code: 'var v = 2;');

    final entries = await recycle.list();
    expect(entries, hasLength(1), reason: 'one update, one entry');
    final entry = entries.single;
    expect(entry.type, RecycleEntryType.pluginFolder);
    expect(entry.key, 'cpl-a', reason: 'the id is data, not a folder name');
    expect(entry.title, 'Test plugin');
    expect(entry.pluginVersion, '1.0.0');
    expect(entry.reason, RecycleReason.overwritten);

    // The code moved; the user's data and the sync stash never did.
    final body = (await recycle.bodyDirectory(entry))!;
    expect(
      await File(p.join(body.path, 'main.js')).readAsString(),
      'var v = 1;',
    );
    expect(
      await File(p.join(body.path, 'plugin.json')).readAsString(),
      contains('"version":"1.0.0"'),
    );
    expect(Directory(p.join(body.path, 'data')).existsSync(), isFalse);
    expect(
      File(p.join(body.path, '.install.json')).existsSync(),
      isFalse,
      reason: 'the install record describes this device, not the plugin',
    );
    expect(Directory(p.join(body.path, '.superseded')).existsSync(), isFalse);

    expect(await live('cpl-a', 'main.js').readAsString(), 'var v = 2;');
    expect(await live('cpl-a', 'data/notes.json').readAsString(), '["kept"]');
    expect(
      await live(
        'cpl-a',
        '${PluginCatalog.supersededDirName}/run/old.js',
      ).readAsString(),
      '// the peer version',
    );
    expect(
      Directory(p.join(plugins.path, '.trash')).existsSync(),
      isFalse,
      reason: 'the retired stash is not a second retention policy',
    );
  });

  test('an uninstall stages the folder and keeps the data', () async {
    await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
    await publishRow('cpl-a');
    await live('cpl-a', 'data/notes.json').parent.create(recursive: true);
    await live('cpl-a', 'data/notes.json').writeAsString('["kept"]');

    // What the provider does around the catalog call: the row goes with the
    // plugin, and the folder's data is the user's to keep.
    await catalog.remove('cpl-a');
    await entities.delete(BusinessEntityKind.plugin.extensionKind!, 'cpl-a');

    final entry = (await recycle.list()).single;
    expect(entry.type, RecycleEntryType.pluginFolder);
    expect(entry.key, 'cpl-a');
    expect(entry.reason, RecycleReason.deleted);
    expect(await live('cpl-a', 'plugin.json').exists(), isFalse);
    expect(await live('cpl-a', 'main.js').exists(), isFalse);
    expect(
      await live('cpl-a', 'data/notes.json').readAsString(),
      '["kept"]',
      reason: 'an uninstall keeps the plugin data by default',
    );
    // The record row travelled inside the entry, not as a second entry.
    final tables = await recycle.readTables(entry);
    expect(
      tables![BusinessEntityKind.plugin.tableName]!.single['kind'],
      'plugin',
    );
  });

  test('a restore without consent refuses and writes nothing', () async {
    await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
    await publishRow('cpl-a');
    await catalog.remove('cpl-a');
    await entities.delete(BusinessEntityKind.plugin.extensionKind!, 'cpl-a');
    final entry = (await recycle.list()).single;

    expect(
      await recycle.restore(entry),
      RecycleRestoreOutcome.consentRequired,
      reason: 'a folder is code, and code needs the capability card',
    );

    expect(await live('cpl-a', 'plugin.json').exists(), isFalse);
    expect(
      await entities.get(BusinessEntityKind.plugin.extensionKind!, 'cpl-a'),
      isNull,
    );
    expect(
      await recycle.list(),
      hasLength(1),
      reason: 'the entry is untouched',
    );
    expect((await recycle.bodyDirectory(entry))!.existsSync(), isTrue);
  });

  test(
    'an accepted restore puts the folder and the record back, and installs it',
    () async {
      await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
      await publishRow('cpl-a');
      await live('cpl-a', 'data/notes.json').parent.create(recursive: true);
      await live('cpl-a', 'data/notes.json').writeAsString('["kept"]');
      await catalog.remove('cpl-a');
      await entities.delete(BusinessEntityKind.plugin.extensionKind!, 'cpl-a');
      final entry = (await recycle.list()).single;

      expect(
        await recycle.restore(entry, pluginConsent: true),
        RecycleRestoreOutcome.restored,
      );

      expect(await live('cpl-a', 'main.js').readAsString(), 'var v = 1;');
      expect(
        await live('cpl-a', 'plugin.json').readAsString(),
        contains('"id":"cpl-a"'),
      );
      expect(
        await live('cpl-a', 'data/notes.json').readAsString(),
        '["kept"]',
        reason: 'the data the uninstall kept is around the code that came back',
      );
      final row = await entities.get(
        BusinessEntityKind.plugin.extensionKind!,
        'cpl-a',
      );
      expect(
        row,
        isNotNull,
        reason: 'the folder and the row come back together',
      );
      expect(await recycle.list(), isEmpty, reason: 'the entry is retired');
      // Installed, not merely present: the scan reads the manifest it moved in.
      final listed = await catalog.scan();
      expect(listed.map((entry) => entry.id), ['cpl-a']);
      expect(listed.single.manifest, isNotNull);
    },
  );

  test('a plugin that is back refuses the entry a delete staged', () async {
    await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
    await publishRow('cpl-a');
    await catalog.remove('cpl-a');
    await entities.delete(BusinessEntityKind.plugin.extensionKind!, 'cpl-a');
    final entry = (await recycle.list()).single;

    // Reinstalled since: this is not the entry's version to overwrite.
    await install('cpl-a', version: '3.0.0', code: 'var v = 3;');

    expect(
      await recycle.restore(entry, pluginConsent: true),
      RecycleRestoreOutcome.skippedExisting,
    );
    expect(await live('cpl-a', 'main.js').readAsString(), 'var v = 3;');
    expect(await recycle.list(), hasLength(1));
  });

  test(
    'a replaced copy is restorable, and the restore is undoable in turn',
    () async {
      await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
      await install('cpl-a', version: '2.0.0', code: 'var v = 2;');
      final replaced = (await recycle.list()).single;
      expect(replaced.pluginVersion, '1.0.0');

      expect(
        await recycle.restore(replaced, pluginConsent: true),
        RecycleRestoreOutcome.restored,
      );

      expect(
        await live('cpl-a', 'main.js').readAsString(),
        'var v = 1;',
        reason: 'the update is undone',
      );
      final displaced = (await recycle.list()).single;
      expect(displaced.key, 'cpl-a');
      expect(displaced.pluginVersion, '2.0.0');
      final body = (await recycle.bodyDirectory(displaced))!;
      expect(
        await File(p.join(body.path, 'main.js')).readAsString(),
        'var v = 2;',
        reason: 'the version the restore displaced went to the bin first',
      );
    },
  );

  test('purging one entry leaves a prefix-identical id alone (#1167)', () async {
    // The bug the retired stash could not avoid: it owned a run by the `<id>-`
    // prefix of its *folder name*, so pruning `cpl-a` could take `cpl-a-b`'s
    // runs. The entry's key is the id itself, so no name is ever read.
    for (final id in ['cpl-a', 'cpl-a-b']) {
      await install(id, version: '1.0.0', code: 'var id = "$id";');
      await publishRow(id);
      await catalog.remove(id);
      await entities.delete(BusinessEntityKind.plugin.extensionKind!, id);
    }
    final entries = await recycle.list();
    expect(entries, hasLength(2));
    final first = entries.firstWhere((entry) => entry.key == 'cpl-a');
    final second = entries.firstWhere((entry) => entry.key == 'cpl-a-b');

    await recycle.purge(first);

    final left = await recycle.list();
    expect(left.map((entry) => entry.key), ['cpl-a-b']);
    expect(
      (await recycle.bodyDirectory(left.single))!.existsSync(),
      isTrue,
      reason: 'the neighbour entry and its bytes are untouched',
    );
    final body = (await recycle.bodyDirectory(second))!;
    expect(
      await File(p.join(body.path, 'main.js')).readAsString(),
      'var id = "cpl-a-b";',
    );
    expect(
      await RecycleStore(
        directory: () async => bin,
      ).purgeKey(RecycleEntryType.pluginFolder, 'cpl-a', kindWire: null),
      0,
      reason: 'the record is matched exactly, never by prefix',
    );
  });

  test('eviction removes one plugin entry and nothing of the other', () async {
    // One retention policy: the bin's caps, not a five-run window. `keepId`
    // protects the entry the action just staged, so a bound of one holds from
    // the next staged entry on.
    final bounded = RecycleService(
      database,
      store: RecycleStore(directory: () async => bin, maxEntries: 1),
      pluginsRoot: () async => plugins,
    );
    final boundedCatalog = PluginCatalog(directory: plugins, recycle: bounded);
    for (final id in ['cpl-a', 'cpl-a-b']) {
      await boundedCatalog.install(
        await sourceFolder(id, version: '1.0.0', code: 'var id = "$id";'),
        source: 'folder',
      );
      await boundedCatalog.remove(id);
    }
    await bounded.settle();

    final entries = await bounded.list();
    expect(entries, hasLength(1));
    expect(entries.single.key, 'cpl-a-b');
    final body = (await bounded.bodyDirectory(entries.single))!;
    expect(
      await File(p.join(body.path, 'main.js')).readAsString(),
      'var id = "cpl-a-b";',
    );
    final directories = await bin
        .list(followLinks: false)
        .where((entity) => entity is Directory)
        .toList();
    expect(
      directories,
      hasLength(1),
      reason: 'the evicted entry took its bytes',
    );
  });

  test(
    'a sync row deletion stages the folder and leaves nothing behind',
    () async {
      final repository = ChatDatabaseRepository(database, recycle: recycle);
      await repository.ensureReady();
      final businessRepository = BusinessRepository(database, recycle: recycle);
      final chatService = ChatService(existingRepository: repository);
      final plane = SyncDataPlane(
        repository: repository,
        chatService: chatService,
        businessRepository: businessRepository,
        pluginDirectories: PluginDirectorySync(plugins),
        recycle: recycle,
      );
      await install('cpl-a', version: '1.0.0', code: 'var v = 1;');
      await publishRow('cpl-a');

      final outcome = await plane.deleteBusinessRow('plugin', 'cpl-a');

      expect(outcome.removed, isTrue);
      expect(
        await liveDir('cpl-a').exists(),
        isFalse,
        reason: 'the record is gone, so the folder cannot outlive it',
      );
      expect(
        await entities.get(BusinessEntityKind.plugin.extensionKind!, 'cpl-a'),
        isNull,
      );
      final entry = (await recycle.list()).single;
      expect(entry.type, RecycleEntryType.pluginFolder);
      expect(entry.key, 'cpl-a');
      expect(entry.origin, RecycleOrigin.remote);
      final body = (await recycle.bodyDirectory(entry))!;
      expect(
        await File(p.join(body.path, 'main.js')).readAsString(),
        'var v = 1;',
      );

      expect(
        await recycle.restore(entry, pluginConsent: true),
        RecycleRestoreOutcome.restored,
      );
      expect(await live('cpl-a', 'main.js').readAsString(), 'var v = 1;');
      expect(
        await entities.get(BusinessEntityKind.plugin.extensionKind!, 'cpl-a'),
        isNotNull,
      );
    },
  );

  group('the retired .trash folder is adopted once', () {
    /// The run's directory name is deliberately *not* the plugin id: the old
    /// build named it `<id>-<stamp>`, and a manifest is the only authority that
    /// can say which plugin a run is when the id itself contains a hyphen.
    Future<Directory> trashRun(String runName, String manifestId) async {
      final run = Directory(p.join(plugins.path, '.trash', runName));
      await run.create(recursive: true);
      await File(p.join(run.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': manifestId,
          'name': 'Recovered $manifestId',
          'description': 'a run the old build staged',
          'version': '0.9.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': <String>['storage'],
        }),
      );
      await File(p.join(run.path, 'main.js')).writeAsString('var old = 1;');
      return run;
    }

    test(
      'a readable run becomes one entry, a manifestless one is removed',
      () async {
        await trashRun('cpl-a-2026-01-01T00-00-00.000000Z', 'cpl-a');
        final orphan = await trashRun(
          'cpl-b-2026-01-01T00-00-00.000000Z',
          'cpl-b',
        );
        await File(p.join(orphan.path, 'plugin.json')).delete();

        await catalog.scan();

        final entry = (await recycle.list()).single;
        expect(entry.key, 'cpl-a');
        expect(entry.title, 'Recovered cpl-a');
        expect(entry.pluginVersion, '0.9.0');
        expect(entry.reason, RecycleReason.overwritten);
        final body = (await recycle.bodyDirectory(entry))!;
        expect(
          await File(p.join(body.path, 'main.js')).readAsString(),
          'var old = 1;',
        );
        expect(
          Directory(p.join(plugins.path, '.trash')).existsSync(),
          isFalse,
          reason: 'the directory goes once nothing restorable is left in it',
        );
      },
    );

    test('the id comes from the manifest, never from the run name', () async {
      // `cpl-a` is a prefix of `cpl-a-b`, and the run is named after the plugin
      // plus a stamp. Parsing the name takes the wrong id for both.
      await trashRun('cpl-a-b-2026-01-01T00-00-00.000000Z', 'cpl-a-b');

      await catalog.scan();

      final entry = (await recycle.list()).single;
      expect(entry.key, 'cpl-a-b');
    });

    test('a run the bin cannot take stays for the next scan', () async {
      final blocked = RecycleService(
        database,
        // A file where the bin's root should be: creating an entry directory
        // under it fails, which is the shape of an unwritable bin.
        store: RecycleStore(
          directory: () async => Directory(p.join(temp.path, 'not-a-dir')),
        ),
        pluginsRoot: () async => plugins,
      );
      await File(p.join(temp.path, 'not-a-dir')).writeAsString('x');
      final blockedCatalog = PluginCatalog(
        directory: plugins,
        recycle: blocked,
      );
      await trashRun('cpl-a-2026-01-01T00-00-00.000000Z', 'cpl-a');

      await blockedCatalog.scan();

      expect(await blocked.list(), isEmpty);
      expect(
        Directory(
          p.join(plugins.path, '.trash', 'cpl-a-2026-01-01T00-00-00.000000Z'),
        ).existsSync(),
        isTrue,
        reason: 'deleting it would lose the only copy the old build kept',
      );
    });
  });
}
