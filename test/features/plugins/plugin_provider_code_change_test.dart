import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Future<void> writeSource(Directory root) async {
  final dir = Directory(p.join(root.path, 'source'));
  await dir.create(recursive: true);
  await File(p.join(dir.path, 'plugin.json')).writeAsString(
    jsonEncode(<String, Object?>{
      'schema': 1,
      'id': 'cpl-code',
      'name': 'Code',
      'description': 'test',
      'version': '0.1.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      'capabilities': <String>[],
    }),
  );
  await File(
    p.join(dir.path, 'main.js'),
  ).writeAsString('function panel_state() return {} end');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory plugins;
  late PluginProvider provider;
  late List<String> stopped;
  late List<String> lifecycle;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_provider_code_');
    plugins = Directory(p.join(root.path, 'plugins'));
    await plugins.create(recursive: true);
    stopped = <String>[];
    lifecycle = <String>[];
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
      onRuntimeStopped: (id) {
        stopped.add(id);
        lifecycle.add('stop:$id');
      },
    );
    provider.closePanel = (id) => lifecycle.add('close:$id');
  });

  tearDown(() async {
    provider.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('install stops the runtime once; reload stops it again', () async {
    await writeSource(root);
    await provider.installFromDirectory(
      Directory(p.join(root.path, 'source')),
      source: 'folder',
    );

    expect(provider.installed.single.id, 'cpl-code');
    expect(stopped, ['cpl-code']);
    stopped.clear();

    final file = File(p.join(plugins.path, 'cpl-code', 'main.js'));
    await file.writeAsString('function panel_state() return {} end // changed');
    final catalog = PluginCatalog(directory: plugins);
    expect(await catalog.isModified('cpl-code'), isTrue);

    // The file callback marks the row without a hashing pass, and does not
    // touch the runtime.
    provider.markCodeChanged('cpl-code');
    expect(provider.installed.single.modified, isTrue);
    expect(stopped, isEmpty);

    lifecycle.clear();
    await provider.reloadCode('cpl-code');
    // Close the visible panel before the page goes away: stop must not happen
    // underneath a document the user is still looking at.
    expect(lifecycle, ['close:cpl-code', 'stop:cpl-code']);
    expect(await catalog.readScript('cpl-code'), contains('changed'));
    // The row is clean again after the reload; a later edit marks it dirty.
    expect(provider.installed.single.modified, isFalse);
    provider.markCodeChanged('cpl-code');
    expect(provider.installed.single.modified, isTrue);
  });
}
