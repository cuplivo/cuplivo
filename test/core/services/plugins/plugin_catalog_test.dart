import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:Cuplivo/core/services/plugins/plugin_install_record.dart';

Future<void> writePlugin(
  Directory root,
  String id, {
  String runtime = 'js',
  List<String> capabilities = const ['storage'],
  bool writeEntry = true,
  Map<String, Object?>? extra,
}) async {
  final dir = Directory(p.join(root.path, id));
  await dir.create(recursive: true);
  await File(p.join(dir.path, 'plugin.json')).writeAsString(
    jsonEncode(<String, Object?>{
      'schema': 1,
      'id': id,
      'name': id,
      'description': '测试插件',
      'version': '0.1.0',
      'api': 1,
      'runtime': runtime,
      'entry': 'main.js',
      'capabilities': capabilities,
      ...?extra,
    }),
  );
  if (writeEntry) {
    await File(
      p.join(dir.path, 'main.js'),
    ).writeAsString('function panel_state() return {} end');
  }
}

/// A catalog over [root] wired to a temporary bin, which is what the app always
/// has: an update over a copy the package did not write needs somewhere to keep
/// that copy.
Future<PluginCatalog> catalogWithBin(Directory root) async {
  final database = AppDatabase(NativeDatabase.memory());
  addTearDown(database.close);
  final bin = await Directory.systemTemp.createTemp('catalog_bin_');
  addTearDown(() async {
    if (await bin.exists()) await bin.delete(recursive: true);
  });
  return PluginCatalog(
    directory: root,
    recycle: RecycleService(
      database,
      store: RecycleStore(directory: () async => bin),
      pluginsRoot: () async => root,
    ),
  );
}

void main() {
  // rootBundle needs the binding; the sample-install test reads assets.
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late Directory plugins;
  late Directory bin;
  late AppDatabase database;
  late RecycleService recycle;
  late PluginCatalog catalog;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('catalog_test');
    plugins = Directory(p.join(temp.path, 'plugins'));
    bin = Directory(p.join(temp.path, 'bin'));
    await plugins.create(recursive: true);
    database = AppDatabase(NativeDatabase.memory());
    // The catalog runs with the bin the app always wires: an update over a copy
    // the package did not write keeps that copy, and fails closed when it
    // cannot.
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

  test('scan lists valid plugins and keeps broken ones visible', () async {
    await writePlugin(plugins, 'cpl-good');
    await writePlugin(plugins, 'cpl-bad', runtime: 'wasm');

    final entries = await catalog.scan();
    expect(entries.map((e) => e.id), ['cpl-bad', 'cpl-good']);
    final broken = entries.firstWhere((e) => e.id == 'cpl-bad');
    expect(broken.isInstalled, isFalse);
    expect(broken.error, contains('runtime must be "js"'));
    expect(entries.last.isInstalled, isTrue);
  });

  test(
    'an id that does not match its folder is reported, not installed',
    () async {
      final dir = Directory(p.join(plugins.path, 'wrong-folder'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'plugin.json')).writeAsString(
        jsonEncode({
          'schema': 1,
          'id': 'cpl-other',
          'name': 'Other',
          'description': '测试插件',
          'version': '0.1.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': <String>[],
        }),
      );
      final entries = await catalog.scan();
      expect(entries.single.error, contains('does not match its folder'));
    },
  );

  test('the enabled marker round-trips', () async {
    await writePlugin(plugins, 'cpl-good');
    expect(await catalog.isEnabled('cpl-good'), isTrue);
    await catalog.setEnabled('cpl-good', false);
    expect(await catalog.isEnabled('cpl-good'), isFalse);
    expect(
      await File(p.join(plugins.path, 'cpl-good', '.disabled')).exists(),
      isTrue,
    );
    await catalog.setEnabled('cpl-good', true);
    expect(await catalog.isEnabled('cpl-good'), isTrue);
  });

  test(
    'the old disabled marker still disables and is migrated in place',
    () async {
      await writePlugin(plugins, 'cpl-good');
      final legacy = File(p.join(plugins.path, 'cpl-good', 'disabled'));
      await legacy.writeAsString('');

      expect(await catalog.isEnabled('cpl-good'), isFalse);
      expect(await legacy.exists(), isFalse);
      expect(
        await File(p.join(plugins.path, 'cpl-good', '.disabled')).exists(),
        isTrue,
      );

      await catalog.setEnabled('cpl-good', true);
      expect(await catalog.isEnabled('cpl-good'), isTrue);
    },
  );

  test('disabling or enabling does not count as editing the plugin', () async {
    await writePlugin(plugins, 'cpl-good');
    final dir = Directory(p.join(plugins.path, 'cpl-good'));
    final hash = await PluginInstallRecord.codeHashOf(dir);
    expect(hash, isNotNull);
    await PluginInstallRecord.write(
      dir,
      PluginInstallRecord(
        source: 'folder',
        version: '0.1.0',
        installedAt: DateTime(2026),
        codeHash: hash!,
      ),
    );

    expect(await catalog.isModified('cpl-good'), isFalse);
    await catalog.setEnabled('cpl-good', false);
    expect(await catalog.isModified('cpl-good'), isFalse);
    await catalog.setEnabled('cpl-good', true);
    expect(await catalog.isModified('cpl-good'), isFalse);
  });

  test(
    'install copies the folder and refuses a manifest without its entry',
    () async {
      final source = Directory(p.join(temp.path, 'download'));
      await writePlugin(temp, 'download');
      final manifest = await catalog.install(source, source: 'folder');
      expect(manifest.id, 'download');
      expect(
        await File(p.join(plugins.path, 'download', 'main.js')).exists(),
        isTrue,
      );

      final broken = Directory(p.join(temp.path, 'broken'));
      await writePlugin(temp, 'broken', writeEntry: false);
      expect(
        () => catalog.install(broken, source: 'folder'),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test('remove keeps data by default and can drop it', () async {
    await writePlugin(plugins, 'cpl-good');
    final data = Directory(p.join(plugins.path, 'cpl-good', 'data'));
    await data.create(recursive: true);
    await File(p.join(data.path, 'words.json')).writeAsString('[]');

    await catalog.remove('cpl-good');
    expect(await catalog.read('cpl-good'), isNull);
    expect(await catalog.hasKeptData('cpl-good'), isTrue);
    expect(await File(p.join(data.path, 'words.json')).exists(), isTrue);

    await catalog.remove('cpl-good', keepData: false);
    expect(await Directory(p.join(plugins.path, 'cpl-good')).exists(), isFalse);
  });

  test('readScript returns the entry verbatim', () async {
    await writePlugin(plugins, 'cpl-good');
    final source = await catalog.readScript('cpl-good');
    expect(source, contains('function panel_state'));
    // The serializer lives in the kernel, so nothing is prepended here.
    expect(source.split('\n').first, contains('function panel_state'));
  });

  test('installs the shipped sample from its asset', () async {
    final manifest = await catalog.installBuiltin('cpl-hello');
    expect(manifest.id, 'cpl-hello');
    expect(manifest.displayName('zh'), '你好');
    expect(manifest.slots.single.slot, 'sidebar.footer');

    final entry = await catalog.read('cpl-hello');
    expect(entry?.manifest, isNotNull);
    expect(
      await File(p.join(plugins.path, 'cpl-hello', 'icon.svg')).exists(),
      isTrue,
    );
    expect(
      await catalog.readScript('cpl-hello'),
      contains('async function render'),
    );
  });

  test('an unknown builtin is refused', () async {
    // A stub bundle: this case is about the lookup, not about the real assets.
    Future<ByteData> load(String key) async {
      return ByteData.sublistView(
        Uint8List.fromList(utf8.encode('{"schema":1,"plugins":[]}')),
      );
    }

    try {
      await catalog.installBuiltin('cpl-nope', load: load);
      fail('an unknown sample must not install');
    } on FormatException catch (error) {
      expect(error.message, contains('cpl-nope'));
    }
  });

  test('an unsafe id is refused', () async {
    expect(() => catalog.read('../etc'), throwsA(isA<FormatException>()));
  });

  test('reinstalling keeps the plugin data', () async {
    await writePlugin(plugins, 'cpl-good');
    final data = Directory(p.join(plugins.path, 'cpl-good', 'data'));
    await data.create(recursive: true);
    await File(p.join(data.path, 'words.json')).writeAsString('["kept"]');

    // Reinstall from a folder: the code is replaced, the data is not.
    await writePlugin(temp, 'reinstall');
    await catalog.install(
      Directory(p.join(temp.path, 'reinstall')),
      source: 'folder',
    );
    await writePlugin(plugins, 'cpl-good');
    expect(
      await File(p.join(data.path, 'words.json')).exists(),
      isTrue,
      reason: 'install() must not delete <id>/data',
    );

    // And through the builtin path too.
    await catalog.installBuiltin('cpl-hello');
    final helloData = Directory(p.join(plugins.path, 'cpl-hello', 'data'));
    await helloData.create(recursive: true);
    await File(p.join(helloData.path, 'calls.json')).writeAsString('1');
    await catalog.installBuiltin('cpl-hello');
    expect(await File(p.join(helloData.path, 'calls.json')).exists(), isTrue);
  });

  test('an interrupted install is completed by the next scan', () async {
    final root = await Directory.systemTemp.createTemp('catalog_recover');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root);

    // A kill between the two renames leaves no `<id>` and a complete `.new`.
    final staging = Directory(p.join(root.path, 'cpl-half.new'));
    await staging.create(recursive: true);
    await File(p.join(staging.path, 'plugin.json')).writeAsString(
      '{"schema":1,"id":"cpl-half","name":"Half","description":"d",'
      '"version":"1.0.0","api":1,"runtime":"js","entry":"main.js"}',
    );
    await File(p.join(staging.path, 'main.js')).writeAsString('');

    final entries = await catalog.scan();
    expect(entries.map((entry) => entry.id), contains('cpl-half'));
    expect(await Directory(p.join(root.path, 'cpl-half')).exists(), isTrue);
    expect(await staging.exists(), isFalse);
  });

  test('a stale working folder never shows up as a plugin', () async {
    final root = await Directory.systemTemp.createTemp('catalog_stale');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root);

    await writePlugin(root, 'cpl-live');
    final stale = Directory(p.join(root.path, 'cpl-live.old'));
    await stale.create(recursive: true);
    await File(p.join(stale.path, 'plugin.json')).writeAsString('{}');

    final entries = await catalog.scan();
    expect(entries.map((entry) => entry.id), ['cpl-live']);
    expect(await stale.exists(), isFalse);
  });

  test('a reinstall never disturbs the data it promised to keep', () async {
    final root = await Directory.systemTemp.createTemp('catalog_keep');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root);
    await writePlugin(root, 'cpl-keep');
    final data = File(p.join(root.path, 'cpl-keep', 'data', 'words.json'));
    await data.parent.create(recursive: true);
    await data.writeAsString('["alpha"]');

    // A staged tree beside a live target is what an interrupted reinstall
    // leaves; recovery must drop the stage and keep the data.
    final staging = Directory(p.join(root.path, 'cpl-keep.new'));
    await staging.create(recursive: true);
    await File(p.join(staging.path, 'plugin.json')).writeAsString('{}');

    final entries = await catalog.scan();
    expect(entries.map((entry) => entry.id), contains('cpl-keep'));
    expect(await staging.exists(), isFalse);
    expect(await data.readAsString(), '["alpha"]');
  });

  test('installing over an existing plugin keeps its data in place', () async {
    final root = await Directory.systemTemp.createTemp('catalog_over');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = await catalogWithBin(root);
    final source = await Directory.systemTemp.createTemp('catalog_src');
    addTearDown(() async {
      if (await source.exists()) await source.delete(recursive: true);
    });
    await writePlugin(source, 'cpl-over');
    final data = File(p.join(root.path, 'cpl-over', 'data', 'words.json'));

    final pluginDir = Directory(p.join(source.path, 'cpl-over'));
    await catalog.install(pluginDir, source: 'folder');
    await data.parent.create(recursive: true);
    await data.writeAsString('["kept"]');

    await catalog.install(pluginDir, source: 'folder');
    expect(await data.readAsString(), '["kept"]');
  });

  test('a folder install records where it came from', () async {
    final source = Directory(p.join(temp.path, 'picked'));
    await writePlugin(temp, 'picked');
    await catalog.install(source, source: 'folder');

    final record = await PluginInstallRecord.read(
      Directory(p.join(plugins.path, 'picked')),
    );
    expect(record, isNotNull);
    expect(record!.source, 'folder');
    expect(record.version, '0.1.0');
  });

  test('a replacement drops files the new version no longer ships', () async {
    final first = Directory(p.join(temp.path, 'first'));
    await writePlugin(temp, 'first');
    await File(p.join(first.path, 'old.js')).writeAsString('// gone');
    await catalog.install(first, source: 'folder');
    final data = File(p.join(plugins.path, 'first', 'data', 'ledger.json'));
    await data.parent.create(recursive: true);
    await data.writeAsString('[]');

    // A second folder that still declares the same id: this is an update.
    final next = Directory(p.join(temp.path, 'next'));
    await writePlugin(next, 'first');
    await catalog.install(
      Directory(p.join(next.path, 'first')),
      source: 'folder',
    );

    expect(
      await File(p.join(plugins.path, 'first', 'old.js')).exists(),
      isFalse,
      reason: 'a file the new version dropped must not survive as a surprise',
    );
    expect(await data.readAsString(), '[]');
  });

  test('an edited copy is replaced and kept in the bin', () async {
    // Where the copy lands, entry shape included, is
    // `plugin_folder_recycle_test.dart`'s subject; what this pins is the
    // catalog's own promise: the old tree is not half-merged into the new one,
    // and the sync stash beside it is not taken with it.
    final first = Directory(p.join(temp.path, 'edited'));
    await writePlugin(temp, 'edited');
    await catalog.install(first, source: 'folder');
    final dir = Directory(p.join(plugins.path, 'edited'));
    await File(p.join(dir.path, 'main.js')).writeAsString('-- mine');
    final stash = File(p.join(dir.path, '.superseded', '1', 'main.js'));
    await stash.parent.create(recursive: true);
    await stash.writeAsString('// the peer version');

    final next = Directory(p.join(temp.path, 'next'));
    await writePlugin(next, 'edited', extra: {'version': '0.2.0'});
    await catalog.install(
      Directory(p.join(next.path, 'edited')),
      source: 'folder',
    );

    expect(
      await File(p.join(dir.path, 'main.js')).readAsString(),
      'function panel_state() return {} end',
      reason: 'the installed code is the new version, not the edited one',
    );
    expect(
      await stash.exists(),
      isTrue,
      reason: 'the stash is the only way back to a file a peer overwrote',
    );
    expect(
      await Directory(p.join(plugins.path, '.trash')).exists(),
      isFalse,
      reason: 'the retired stash is never created again',
    );
    final entries = await recycle.list();
    expect(entries, hasLength(1));
    expect(entries.single.type, RecycleEntryType.pluginFolder);
    expect(entries.single.key, 'edited');
    final body = await recycle.bodyDirectory(entries.single);
    expect(
      await File(p.join(body!.path, 'main.js')).readAsString(),
      '-- mine',
      reason: 'the user\'s bytes are in the bin, byte for byte',
    );
  });

  group('the install record', () {
    test('a plugin reads as unmodified until a code file changes', () async {
      await writePlugin(plugins, 'cpl-x');
      await catalog.read('cpl-x');
      // The record is written by an install; stand one in for the fixture.
      await File(
        p.join(plugins.path, 'cpl-x', 'plugin.json'),
      ).writeAsString('{"changed":true}');
      expect(await catalog.isModified('cpl-x'), isFalse);

      await PluginInstallRecord.write(
        Directory(p.join(plugins.path, 'cpl-x')),
        PluginInstallRecord(
          source: 'builtin',
          version: '0.1.0',
          installedAt: DateTime.utc(2026, 11, 30),
          codeHash: (await PluginInstallRecord.codeHashOf(
            Directory(p.join(plugins.path, 'cpl-x')),
          ))!,
        ),
      );
      expect(await catalog.isModified('cpl-x'), isFalse);

      await File(
        p.join(plugins.path, 'cpl-x', 'main.js'),
      ).writeAsString('function panel_state() return {} end -- mine');
      expect(await catalog.isModified('cpl-x'), isTrue);
    });

    test('writing the plugin own data does not count as editing it', () async {
      await writePlugin(plugins, 'cpl-x');
      final dir = Directory(p.join(plugins.path, 'cpl-x'));
      await PluginInstallRecord.write(
        dir,
        PluginInstallRecord(
          source: 'builtin',
          version: '0.1.0',
          installedAt: DateTime.utc(2026, 11, 30),
          codeHash: (await PluginInstallRecord.codeHashOf(dir))!,
        ),
      );

      // The ledger changes every day and the record itself sits beside the
      // code; neither may read as "the user edited this plugin".
      await File(
        p.join(dir.path, 'data', 'ledger', '2026-11-30.json'),
      ).create(recursive: true);
      await File(
        p.join(dir.path, 'data', 'ledger', '2026-11-30.json'),
      ).writeAsString('[{"at":1}]');
      expect(await catalog.isModified('cpl-x'), isFalse);
    });

    test('a bundled sample records that it came from the app', () async {
      await catalog.installBuiltin('cpl-hello');
      final record = await PluginInstallRecord.read(
        Directory(p.join(plugins.path, 'cpl-hello')),
      );
      expect(record, isNotNull);
      expect(record!.source, 'builtin');
      expect(record.version, isNotEmpty);
    });
  });
}
