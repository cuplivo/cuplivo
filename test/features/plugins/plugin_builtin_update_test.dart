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

  test('a record written before the field existed claims no update', () async {
    // Older installs have no `bundledCodeHash`. They still compare by version,
    // which is what they always did — the fingerprint only adds a case, it does
    // not turn every old record into an update.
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

    final provider = PluginProvider(
      directoryLoader: () async => root,
      assets: packaged,
    );
    addTearDown(provider.dispose);
    await provider.refresh();

    expect(provider.installed.single.canUpdate, isFalse);
  });
}
