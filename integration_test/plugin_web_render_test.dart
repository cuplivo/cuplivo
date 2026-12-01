// The one thing unit tests cannot prove: that a real engine loads the document
// this repository composes and draws the tree the plugin returns.
//
// It is an integration test because a WebView does not exist under
// `flutter test` — no platform, no engine, no page. Run it on a device or a
// desktop:
//
//   flutter test integration_test/plugin_web_render_test.dart -d windows
//   flutter test integration_test/plugin_web_render_test.dart -d macos
//
// It also produces the numbers in docs/design/plugin-system/rounds/
// u-runtime-webview.md: the same three measurements the Lua runtime was timed
// with, so the table can be filled in instead of guessed at.

import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_web_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

const String _pluginId = 'cpl-bench';
const String _footerText = 'today 125 tok';

const String _entry = r'''
// Rendered once per call; the shape mirrors what the bundled samples return.
async function render(slot, inputs) {
  var clock = await cuplivo.clock();
  return {
    type: 'Text',
    text: 'today ' + (clock ? '125' : '0') + ' tok',
    variant: 'caption',
    tone: 'success'
  };
}
''';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a real engine runs the composed document and returns its tree', (
    tester,
  ) async {
    final root = await Directory.systemTemp.createTemp('plugin_web_render');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    final plugins = Directory(p.join(root.path, 'plugins'));
    final dir = Directory(p.join(plugins.path, _pluginId));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': _pluginId,
        'name': 'Bench',
        'description': 'render benchmark',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>['storage', 'footer'],
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString(_entry);

    final catalog = PluginCatalog(directory: plugins);

    // The host is the app's own: one page per plugin, mounted above the tree.
    PluginWebHostState? host;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          buildHost: (state) => host = state,
          child: const Scaffold(body: SizedBox.shrink()),
        ),
      ),
    );
    expect(host, isNotNull, reason: 'the host mounts with the app');

    final client = PluginWebClient(
      catalog: catalog,
      storeRoot: (id) => p.join(dir.path, PluginCatalog.dataDirName),
      mountView: (id) => host!.viewFor(id),
    );
    addTearDown(client.dispose);

    // First render: the document is composed, hashed, loaded and evaluated.
    final first = Stopwatch()..start();
    final source = await client.render(_pluginId, slot: 'chat.footer');
    first.stop();

    expect(
      source,
      contains(_footerText),
      reason: 'the engine drew what the plugin returned',
    );

    // Steady state: the runtime is warm and only the round trip happens.
    const runs = 10;
    final times = <int>[];
    for (var i = 0; i < runs; i++) {
      final watch = Stopwatch()..start();
      await client.render(_pluginId, slot: 'chat.footer');
      watch.stop();
      times.add(watch.elapsedMilliseconds);
    }
    times.sort();

    // ignore: avoid_print
    print(
      'plugin-web | first ${first.elapsedMilliseconds} ms | '
      'steady median ${times[runs ~/ 2]} ms '
      '(${times.first}–${times.last}, n=$runs)',
    );
  });
}
