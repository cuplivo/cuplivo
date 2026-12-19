import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_install_record.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';

/// A bundled sample whose author edited it without bumping the version.
///
/// The version strings on both sides read the same, so the old comparison said
/// "already latest" and the device kept running whatever it had installed —
/// exactly how a machine stayed on the pre-`pendingUser` `main.js` while the app
/// shipped a newer one under the same `0.3.0`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const id = 'cpl-page';
  const entryPoint = 'var version = 2;';
  final manifestJson = jsonEncode(<String, Object?>{
    'schema': 1,
    'id': id,
    'name': 'Page',
    'description': 'test',
    'version': '0.3.1',
    'api': 1,
    'runtime': 'js',
    'entry': 'main.js',
    'capabilities': <String>['storage'],
  });

  ByteData bytes(String text) {
    final data = Uint8List.fromList(utf8.encode(text));
    return ByteData.view(data.buffer, data.offsetInBytes, data.length);
  }

  Future<ByteData> packaged(String key) async {
    if (key == PluginCatalog.builtinIndexAsset) {
      return bytes(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'plugins': <Object?>[
            <String, Object?>{
              'id': id,
              'files': <String>['plugin.json', 'main.js'],
            },
          ],
        }),
      );
    }
    if (key == '${PluginCatalog.builtinRoot}$id/plugin.json') {
      return bytes(manifestJson);
    }
    if (key == '${PluginCatalog.builtinRoot}$id/main.js') {
      return bytes(entryPoint);
    }
    throw StateError('no bundled asset $key');
  }

  test('an edit under the same version still reads as an update', () async {
    final root = await Directory.systemTemp.createTemp(
      'plugin_builtin_update_',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root);
    final provider = PluginProvider(
      directoryLoader: () async => root,
      assets: packaged,
    );
    addTearDown(provider.dispose);

    await catalog.installBuiltin(id, load: packaged);
    final installedMain = File(p.join(root.path, id, 'main.js'));

    // The record knows what the package looked like when it landed.
    final record = await PluginInstallRecord.read(
      Directory(p.join(root.path, id)),
    );
    expect(record?.bundledCodeHash, isNotNull);
    expect(
      record?.bundledCodeHash,
      await catalog.builtinCodeHash(id, load: packaged),
    );

    await provider.refresh();
    expect(
      provider.installed.single.canUpdate,
      isFalse,
      reason: 'an untouched install matches the package',
    );

    // What the user's machine had: the old copy of the same version.
    await installedMain.writeAsString('var version = 1;');
    await provider.refresh();
    expect(
      provider.installed.single.canUpdate,
      isTrue,
      reason: 'the package moved and the version did not say so',
    );
    expect(provider.installed.single.updateVersion, '0.3.1');

    // Taking the update writes the packaged bytes …
    await catalog.installBuiltin(id, load: packaged);
    expect(await installedMain.readAsString(), entryPoint);

    // … and stops offering it: an untouched install never asks again.
    await provider.refresh();
    expect(provider.installed.single.canUpdate, isFalse);
    await provider.refresh();
    expect(provider.installed.single.canUpdate, isFalse);
  });

  /// Writes a plugin folder the user imported, the way `import` stages one.
  Future<Directory> importFolder(
    Directory root, {
    required String version,
    required String code,
  }) async {
    final source = Directory(p.join(root.path, 'import-$version'));
    await source.create(recursive: true);
    await File(p.join(source.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': id,
        'name': 'Page',
        'description': 'the user\'s own copy',
        'version': version,
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>['storage'],
      }),
    );
    await File(p.join(source.path, 'main.js')).writeAsString(code);
    return source;
  }

  test(
    'a folder import under a bundled id is not the package\'s copy',
    () async {
      // Same id, same version, the user's own bytes. The package must not claim
      // it: their folder is not a stale sample, and replacing it would delete
      // code the app never wrote.
      final root = await Directory.systemTemp.createTemp(
        'plugin_builtin_folder_',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalog = PluginCatalog(directory: root);
      final source = await importFolder(
        root,
        version: '0.3.1',
        code: 'var version = "mine";',
      );
      await catalog.install(source, source: 'folder');
      await source.delete(recursive: true);

      final provider = PluginProvider(
        directoryLoader: () async => root,
        assets: packaged,
      );
      addTearDown(provider.dispose);
      await provider.refresh();

      expect(
        provider.installed.single.updateVersion,
        isNull,
        reason: 'the record says a folder wrote this copy, not the package',
      );
      expect(provider.installed.single.canUpdate, isFalse);
    },
  );

  test('an imported newer version is never offered an older package', () async {
    final root = await Directory.systemTemp.createTemp(
      'plugin_builtin_downgrade_',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root);
    final source = await importFolder(
      root,
      version: '0.9.0',
      code: 'var version = "newer";',
    );
    await catalog.install(source, source: 'folder');
    await source.delete(recursive: true);

    final provider = PluginProvider(
      directoryLoader: () async => root,
      assets: packaged,
    );
    addTearDown(provider.dispose);
    await provider.refresh();

    expect(
      provider.installed.single.updateVersion,
      isNull,
      reason: '0.3.1 is not newer than 0.9.0, and the hash cannot make it so',
    );
  });

  test(
    'an update over a folder-imported copy keeps the bytes in .trash',
    () async {
      // The decision that actually saves the user's files. A copy the folder wrote
      // is "unmodified" against its own record, so hashing alone said "ours to
      // delete"; the previous record's source says otherwise.
      final root = await Directory.systemTemp.createTemp(
        'plugin_builtin_trash_',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalog = PluginCatalog(directory: root);
      final mine = 'var version = "mine";';
      final source = await importFolder(root, version: '0.3.1', code: mine);
      await catalog.install(source, source: 'folder');
      await source.delete(recursive: true);

      final trash = await PluginCatalog(
        directory: root,
        assets: packaged,
      ).updateBuiltin(id);
      expect(
        trash,
        isNotNull,
        reason: 'the imported copy is kept, not deleted',
      );
      expect(
        await File(p.join(trash!.path, 'main.js')).readAsString(),
        mine,
        reason: 'the user\'s bytes are in .trash, byte for byte',
      );
      expect(
        await File(p.join(root.path, id, 'main.js')).readAsString(),
        entryPoint,
      );
    },
  );

  test('a record written before the field existed claims no update', () async {
    // Older installs have no `bundledCodeHash`. They still compare by version,
    // which is what they always did — the fingerprint only adds a case, it does
    // not turn every old record into an update. The disk copy differs from the
    // package here on purpose: without the field, the hash comparison cannot
    // speak, so the version gate is the one being exercised.
    final root = await Directory.systemTemp.createTemp(
      'plugin_builtin_legacy_',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root);
    await catalog.installBuiltin(id, load: packaged);

    final dir = Directory(p.join(root.path, id));
    final record = (await PluginInstallRecord.read(dir))!;
    await PluginInstallRecord.write(
      dir,
      PluginInstallRecord(
        source: record.source,
        version: record.version,
        installedAt: record.installedAt,
        codeHash: record.codeHash,
      ),
    );
    // The copy on disk no longer matches the package — but the record cannot
    // say the package wrote it.
    await File(p.join(dir.path, 'main.js')).writeAsString('var version = 1;');

    final provider = PluginProvider(
      directoryLoader: () async => root,
      assets: packaged,
    );
    addTearDown(provider.dispose);
    await provider.refresh();

    expect(provider.installed.single.canUpdate, isFalse);
  });

  test('the .trash keeps the newest runs and prunes the rest', () async {
    // Every install over a copy the package did not write stages the previous
    // tree. Without a bound, a folder imported twice a day keeps every version
    // of the whole tree forever.
    final root = await Directory.systemTemp.createTemp('plugin_trash_bound_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalog = PluginCatalog(directory: root, assets: packaged);

    // What an update must never touch, in place from the first install.
    final data = File(p.join(root.path, id, 'data', 'keep.txt'));
    final superseded = File(
      p.join(root.path, id, PluginCatalog.supersededDirName, 'run', 'old.js'),
    );

    for (var i = 0; i <= PluginCatalog.maxTrashRuns; i++) {
      final source = await importFolder(
        root,
        version: '0.3.1',
        code: 'var run = "$i";',
      );
      await catalog.install(source, source: 'folder');
      await source.delete(recursive: true);
      await data.parent.create(recursive: true);
      await data.writeAsString('the user\'s data');
      await superseded.parent.create(recursive: true);
      await superseded.writeAsString('a peer overwrote this');
      // Over the folder copy: stages it, every time.
      await catalog.installBuiltin(id, load: packaged);
    }

    final runs = (await Directory(
      p.join(root.path, '.trash'),
    ).list().toList()).whereType<Directory>().toList();
    expect(
      runs,
      hasLength(PluginCatalog.maxTrashRuns),
      reason: 'the bound is what stops the stash from growing per install',
    );

    final codes = <String>{};
    for (final run in runs) {
      codes.add(await File(p.join(run.path, 'main.js')).readAsString());
    }
    expect(codes, isNot(contains('var run = "0";')), reason: 'the oldest went');
    expect(
      codes,
      contains('var run = "${PluginCatalog.maxTrashRuns}";'),
      reason: 'the newest stayed, with its bytes',
    );

    // The two things the update path promises never to move are still in place.
    expect(await data.readAsString(), 'the user\'s data');
    expect(await superseded.readAsString(), 'a peer overwrote this');
    for (final run in runs) {
      expect(
        Directory(p.join(run.path, 'data')).existsSync(),
        isFalse,
        reason: 'data/ is never part of a staged code tree',
      );
      expect(
        Directory(
          p.join(run.path, PluginCatalog.supersededDirName),
        ).existsSync(),
        isFalse,
      );
    }
  });
}
