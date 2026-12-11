import 'dart:convert';
import 'dart:io';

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
}
