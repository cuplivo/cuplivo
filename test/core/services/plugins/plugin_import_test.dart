import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:Cuplivo/core/services/plugins/plugin_import.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('plugin_import_test');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<Directory> folderWith(
    Map<String, Object?> manifest, {
    bool writeEntry = true,
  }) async {
    final folder = Directory(p.join(temp.path, 'picked'));
    await folder.create(recursive: true);
    await File(
      p.join(folder.path, 'plugin.json'),
    ).writeAsString(jsonEncode(manifest));
    if (writeEntry) {
      await File(p.join(folder.path, 'main.js')).writeAsString('// entry');
    }
    return folder;
  }

  Map<String, Object?> manifest({
    String runtime = 'js',
    String entry = 'main.js',
  }) {
    return {
      'schema': 1,
      'id': 'flashcards',
      'name': 'Flashcards',
      'description': 'Review words by day',
      'version': '0.1.0',
      'api': 1,
      'runtime': runtime,
      'entry': entry,
      'capabilities': <String>['storage'],
    };
  }

  test('a folder without a manifest is refused', () async {
    final folder = Directory(p.join(temp.path, 'empty'));
    await folder.create(recursive: true);
    try {
      await readPluginImport(folder);
      fail('a folder without plugin.json must not read as a plugin');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.noManifest);
    }
  });

  test('an invalid manifest carries the validator message', () async {
    final folder = await folderWith(manifest(runtime: 'wasm'));
    try {
      await readPluginImport(folder);
      fail('an invalid manifest must not read as a plugin');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.invalidManifest);
      expect(failure.detail, contains('runtime must be "js"'));
    }
  });

  test('a missing entry file is named', () async {
    final folder = await folderWith(manifest(), writeEntry: false);
    try {
      await readPluginImport(folder);
      fail('a folder without its entry file must not read as a plugin');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.noEntry);
      expect(failure.entry, 'main.js');
    }
  });

  test('a valid folder yields the parsed manifest', () async {
    final folder = await folderWith(manifest());
    final parsed = await readPluginImport(folder);
    expect(parsed.id, 'flashcards');
    expect(parsed.version, '0.1.0');
  });

  Future<List<int>> zipBytesWith(Map<String, String> files) async {
    final archive = Archive();
    for (final entry in files.entries) {
      archive.addFile(ArchiveFile.bytes(entry.key, utf8.encode(entry.value)));
    }
    return ZipEncoder().encodeBytes(archive);
  }

  Future<File> zipWith(Map<String, String> files) async {
    final file = File(p.join(temp.path, 'plugin.zip'));
    await file.writeAsBytes(await zipBytesWith(files));
    return file;
  }

  Future<Directory> staging() async {
    final dir = Directory(p.join(temp.path, 'plugins', '.import-test'));
    await dir.create(recursive: true);
    return dir;
  }

  test('a zip with the plugin at its root is read', () async {
    final zip = await zipWith({
      'plugin.json': jsonEncode(manifest()),
      'main.js': '// entry',
    });
    final parsed = await readPluginImportZip(zip, await staging());
    expect(parsed.id, 'flashcards');
  });

  test('one enclosing folder is stripped', () async {
    final zip = await zipWith({
      'flashcards/plugin.json': jsonEncode(manifest()),
      'flashcards/main.js': '// entry',
      'flashcards/ui/index.html': '<html></html>',
    });
    final folder = await staging();
    final parsed = await readPluginImportZip(zip, folder);

    expect(parsed.id, 'flashcards');
    expect(await File(p.join(folder.path, 'main.js')).exists(), isTrue);
    expect(
      await File(p.join(folder.path, 'ui', 'index.html')).exists(),
      isTrue,
    );
  });

  test('a zip without a manifest says exactly that', () async {
    final zip = await zipWith({'README.md': 'no plugin here'});
    try {
      await readPluginImportZip(zip, await staging());
      fail('a zip without plugin.json must not read as a plugin');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.archiveNoManifest);
    }
  });

  test('a nested plugin names the placement problem', () async {
    // One root is stripped; the manifest is still a folder deeper, which is the
    // case "put the plugin's files at the root" answers.
    final zip = await zipWith({
      'outer/inner/plugin.json': jsonEncode(manifest()),
      'outer/inner/main.js': '// entry',
    });
    try {
      await readPluginImportZip(zip, await staging());
      fail('a nested plugin must not read as a plugin');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.archiveNested);
    }
  });

  test('a zip-slip entry is refused before anything is written', () async {
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('../escape.txt', const [1, 2, 3]))
      ..addFile(
        ArchiveFile.bytes('plugin.json', utf8.encode(jsonEncode(manifest()))),
      );
    final zip = File(p.join(temp.path, 'slip.zip'));
    await zip.writeAsBytes(ZipEncoder().encodeBytes(archive));

    await expectLater(
      readPluginImportZip(zip, await staging()),
      throwsA(
        isA<PluginImportException>().having(
          (failure) => failure.reason,
          'reason',
          PluginImportFailure.archiveUnsafePath,
        ),
      ),
    );
    expect(await File(p.join(temp.path, 'escape.txt')).exists(), isFalse);
  });

  test('a file that is not a zip cannot be read', () async {
    final file = File(p.join(temp.path, 'not-a-zip.zip'));
    await file.writeAsString('this is not an archive');
    try {
      await readPluginImportZip(file, await staging());
      fail('a text file must not read as a plugin archive');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.archiveUnreadable);
    }
  });

  test('a repository subfolder is taken after the enclosing folder', () async {
    // The shape a GitHub archive has when the plugin lives below the repo root:
    // one root folder from the archive, then the tree link's subdir.
    final bytes = await zipBytesWith({
      'demo-main/plugins/flashcards/plugin.json': jsonEncode(manifest()),
      'demo-main/plugins/flashcards/main.js': '// entry',
      'demo-main/README.md': 'not the plugin',
    });
    final folder = await staging();
    final parsed = await readPluginImportZipBytes(
      bytes,
      folder,
      subdir: 'plugins/flashcards',
    );

    expect(parsed.id, 'flashcards');
    expect(await File(p.join(folder.path, 'main.js')).exists(), isTrue);
    expect(await File(p.join(folder.path, 'README.md')).exists(), isFalse);
  });

  test('a subfolder that holds no plugin says there is no manifest', () async {
    final bytes = await zipBytesWith({'demo-main/README.md': 'not the plugin'});
    try {
      await readPluginImportZipBytes(
        bytes,
        await staging(),
        subdir: 'plugins/flashcards',
      );
      fail('an empty subfolder must not read as a plugin');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.archiveNoManifest);
    }
  });

  test('a subfolder that climbs out is refused', () async {
    final bytes = await zipBytesWith({
      'demo-main/plugin/plugin.json': jsonEncode(manifest()),
    });
    try {
      await readPluginImportZipBytes(
        bytes,
        await staging(),
        subdir: '../plugin',
      );
      fail('a subfolder outside the archive must not be followed');
    } on PluginImportException catch (failure) {
      expect(failure.reason, PluginImportFailure.archiveUnsafePath);
    }
  });
}
