import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PluginProvider provider;

  Future<void> writePlugin(
    Directory plugins,
    String id,
    Map<String, Object?> contributes,
    List<String> capabilities,
  ) async {
    final dir = Directory(p.join(plugins.path, id));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': id,
        'name': id,
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': capabilities,
        'contributes': contributes,
      }),
    );
    await File(
      p.join(dir.path, 'main.js'),
    ).writeAsString('function render() {}');
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_slots_filter_test');
    final plugins = Directory(p.join(root.path, 'plugins'));
    await writePlugin(
      plugins,
      'cpl-sidebar',
      {
        'slots': [
          {'slot': 'sidebar.footer', 'scope': 'global'},
        ],
      },
      ['footer', 'storage'],
    );
    await writePlugin(
      plugins,
      'cpl-select',
      {
        'slots': [
          {
            'slot': 'selection.actions',
            'actions': [
              {
                'id': 'lookup',
                'title': {'en': 'Look up'},
              },
            ],
          },
        ],
      },
      ['storage'],
    );
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
    );
  });

  tearDown(() async {
    provider.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('pluginsForSlot answers only the contributors of that slot', () async {
    expect(await provider.pluginsForSlot('sidebar.footer'), ['cpl-sidebar']);
    expect(await provider.pluginsForSlot('selection.actions'), ['cpl-select']);
    expect(await provider.pluginsForSlot('composer.footer'), isEmpty);
    expect(await provider.pluginsForSlot('settings.section'), isEmpty);
    expect(
      provider.slotScopeFor('cpl-sidebar', 'sidebar.footer'),
      PluginSlotScope.global,
    );
    expect(
      provider.slotScopeFor('cpl-sidebar', 'composer.footer'),
      PluginSlotScope.conversation,
    );
    expect(
      provider.slotScopeFor('missing', 'sidebar.footer'),
      PluginSlotScope.conversation,
    );
  });
}
