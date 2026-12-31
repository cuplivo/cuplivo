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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engine.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

const String _pluginId = 'cpl-bench';
const String _footerText = 'today 125 tok';

const String _entry = r'''
// The smallest plugin that still exercises the whole path: a host call (the
// clock) and GenUI source as the return value.
async function render(slot, inputs) {
  var clock = await cuplivo.clock();
  return 'root = Text(text="today 125 tok", variant="caption", tone="success")';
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

    // A real app tree, because a platform view needs one; the page itself is
    // headless until something shows it.
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: const Scaffold(body: SizedBox.shrink()),
      ),
    );

    final client = PluginWebClient(
      catalog: catalog,
      storeRoot: (id) => p.join(dir.path, PluginCatalog.dataDirName),
      mountView: PluginPageEngines.instance.viewFor,
    );
    addTearDown(() async {
      await client.dispose();
      await PluginPageEngines.instance.debugReset();
    });

    // Before asking for a render, ask the page what it actually is. A shim that
    // silently failed to run looks exactly like a fast render from the outside.
    await tester.runAsync(() async {
      final runtime = client.runtimeFor(_pluginId);
      final view = runtime?.view;
      if (view is PluginPageEngine) {
        final probe = await view.controller?.evaluateJavascript(
          source:
              'JSON.stringify({'
              'scripts: document.scripts.length,'
              'cuplivo: typeof window.cuplivo,'
              'cuplivoPrivate: typeof window.__cuplivo,'
              'htmlBytes: document.documentElement.outerHTML.length,'
              'url: location.href'
              '})',
        );
        // ignore: avoid_print
        print('plugin-probe | $probe');
      }
    });

    // First render: the document is composed, hashed, loaded and evaluated.
    //
    // The render is real I/O — a platform view, a page load, a round trip — so
    // it needs `runAsync`, and the frames that mount the view have to be pumped
    // while it waits. A plain `await` here pumps nothing and the mount deadline
    // expires while the engine is still starting.
    final first = Stopwatch()..start();
    late String source;
    await tester.runAsync(() async {
      final pending = client.render(_pluginId, slot: 'sidebar.footer');
      var done = false;
      Object? failure;
      unawaited(
        pending.then<void>(
          (value) {
            source = value;
            done = true;
          },
          onError: (Object error) {
            failure = error;
            done = true;
          },
        ),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (!done && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!done) throw StateError('render never finished');
      if (failure != null) throw failure!;
    });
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
      await tester.runAsync(
        () => client.render(_pluginId, slot: 'sidebar.footer'),
      );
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
