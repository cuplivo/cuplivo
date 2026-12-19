import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';

/// A plugin's display name is a string baked into its summary when the folder
/// was read, so a language switch has to relabel the list. The folder is not
/// read again — the scan is kept — and the pass is synchronous, which is what
/// lets a panel draw the new language in the frame the language changed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<Directory> pluginFolder(String root) async {
    final dir = Directory(p.join(root, 'cpl-othello'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-othello',
        'name': <String, String>{'en': 'Othello', 'zh': '黑白棋'},
        'description': <String, String>{'en': 'Play a game', 'zh': '下一手'},
        'version': '0.3.1',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>['tools'],
        'tools': <Object?>[
          <String, Object?>{
            'name': 'board',
            'description': '看盘并落子',
            'parameters': <String, Object?>{
              'type': 'object',
              'properties': <String, Object?>{},
            },
          },
        ],
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString('var ready = true;');
    return dir;
  }

  test(
    'a language switch relabels the list without reading the folder',
    () async {
      final root = await Directory.systemTemp.createTemp('plugin_locale_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      await pluginFolder(root.path);

      final provider = PluginProvider(
        directoryLoader: () async => root,
        locale: 'en',
        // No bundled samples in this fixture: the asset read fails and the list
        // simply has none.
        assets: (_) async => ByteData(0),
      );
      addTearDown(provider.dispose);
      await provider.refresh();

      expect(provider.installed, hasLength(1));
      expect(provider.installed.single.name, 'Othello');
      expect(provider.installed.single.description, 'Play a game');

      provider.applyLocale('zh');

      expect(provider.installed.single.name, '黑白棋');
      expect(provider.installed.single.description, '下一手');
      // An id is an address, not copy: the tool keeps its name in every language.
      expect(provider.installed.single.tools.single.name, 'board');
      expect(provider.locale, 'zh');

      // The same tag again is a no-op, not another relabel.
      final before = provider.installed;
      provider.applyLocale('zh');
      expect(identical(provider.installed, before), isTrue);
    },
  );

  test('a region tag falls back to the bare language', () async {
    final root = await Directory.systemTemp.createTemp('plugin_locale_region_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    await pluginFolder(root.path);

    final provider = PluginProvider(
      directoryLoader: () async => root,
      assets: (_) async => ByteData(0),
    );
    addTearDown(provider.dispose);
    await provider.refresh();

    provider.applyLocale('zh-Hans-CN');

    expect(provider.installed.single.name, '黑白棋');
  });
}
