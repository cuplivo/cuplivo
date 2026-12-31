import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late Directory plugins;
  late PluginCatalog catalog;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('summary_test');
    plugins = Directory(p.join(temp.path, 'plugins'));
    await plugins.create(recursive: true);
    catalog = PluginCatalog(directory: plugins);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('a good plugin resolves its name, line, icon and slot count', () async {
    final dir = Directory(p.join(plugins.path, 'cpl-hello'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode({
        'schema': 1,
        'id': 'cpl-hello',
        'name': {'zh': '你好'},
        'description': {'zh': '最小的插件'},
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'icon': 'icon.svg',
        'capabilities': ['footer', 'storage'],
        'contributes': {
          'slots': [
            {'slot': 'sidebar.footer', 'scope': 'global'},
          ],
        },
      }),
    );
    final entry = (await catalog.scan()).single;
    final summary = PluginSummary.fromEntry(
      entry,
      root: plugins,
      enabled: true,
      availableBuiltin: false,
      locale: 'zh',
    );

    expect(summary.name, '你好');
    expect(summary.description, '最小的插件');
    expect(summary.slotCount, 1);
    expect(summary.slotScope('sidebar.footer'), PluginSlotScope.global);
    expect(summary.slotScope('composer.footer'), PluginSlotScope.conversation);
    expect(summary.iconPath, p.join(plugins.path, 'cpl-hello', 'icon.svg'));
    expect(summary.broken, isFalse);
  });

  test('a broken manifest keeps its row and carries the message', () async {
    final dir = Directory(p.join(plugins.path, 'cpl-bad'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode({
        'schema': 1,
        'id': 'cpl-bad',
        'name': 'Bad',
        'description': '坏的',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'wasm',
        'entry': 'main.js',
        'capabilities': <String>[],
      }),
    );
    final entry = (await catalog.scan()).single;
    final summary = PluginSummary.fromEntry(
      entry,
      root: plugins,
      enabled: false,
      availableBuiltin: false,
    );

    expect(summary.broken, isTrue);
    expect(summary.error, contains('runtime must be "js"'));
    expect(summary.name, 'cpl-bad');
    expect(summary.iconPath, isNull);
  });

  test('a picked folder describes itself before it is installed', () async {
    final folder = Directory(p.join(temp.path, 'picked', 'flashcards'));
    await folder.create(recursive: true);
    await File(p.join(folder.path, 'plugin.json')).writeAsString(
      jsonEncode({
        'schema': 1,
        'id': 'flashcards',
        'name': {'zh': '闪卡'},
        'description': {'zh': '收生词、按天复习'},
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'icon': 'icon.svg',
        'capabilities': ['storage', 'footer'],
        'contributes': {
          'slots': [
            {'slot': 'sidebar.footer'},
          ],
        },
      }),
    );
    final decoded = jsonDecode(
      await File(p.join(folder.path, 'plugin.json')).readAsString(),
    );
    final manifest = PluginManifest.fromJson(decoded as Map<String, dynamic>);

    final summary = PluginSummary.fromManifest(
      manifest,
      folder: folder,
      locale: 'zh',
    );

    expect(summary.installed, isFalse);
    expect(summary.availableBuiltin, isFalse);
    expect(summary.name, '闪卡');
    expect(summary.iconPath, p.join(folder.path, 'icon.svg'));
    expect(summary.capabilities, containsAll(['storage', 'footer']));
    expect(summary.slotCount, 1);
  });
}
