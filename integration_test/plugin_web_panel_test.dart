// The panel's one promise: it shows the *same* document, so opening it never
// reloads anything and closing it loses nothing.
//
// A reload is easy to hide in a screenshot — the page looks the same either way.
// So the plugin counts its own loads at top level and prints that counter, and
// the test asserts it stays 1 across a render, a panel open and a close.
//
//   flutter test integration_test/plugin_web_panel_test.dart -d windows

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/features/plugins/pages/plugin_panel_page.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

const String _pluginId = 'cpl-panel';

/// `window.__loads` counts top-level executions. A reload resets it to 1; a page
/// that was never reloaded keeps counting up, so the count *and* the text both
/// say whether the document survived.
const String _entry = r'''
window.__loads = (window.__loads || 0) + 1;

async function render(slot, inputs) {
  return 'root = Text(text="loads=' + window.__loads + '", variant="caption")';
}
''';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('opening and closing the panel never reloads the page', (
    tester,
  ) async {
    final root = await Directory.systemTemp.createTemp('plugin_panel');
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
        'name': 'Panel',
        'description': 'counts its own loads',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>['storage', 'footer'],
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString(_entry);
    // A page, so the panel has markup of its own to show.
    final ui = Directory(p.join(dir.path, 'ui'));
    await ui.create(recursive: true);
    // The whole page is one big button. A panel the user cannot tap is the
    // bug this test exists for, so the markup has to be able to notice a tap.
    await File(p.join(ui.path, 'index.html')).writeAsString(
      '<!doctype html><html><head><meta charset="utf-8">'
      '<style>#hit{position:fixed;inset:0;font-size:20px}</style></head>'
      '<body><button id="hit">panel</button>'
      '<script>window.__hits=0;'
      'document.getElementById("hit").addEventListener("click",function(){'
      'window.__hits++;});</script></body></html>',
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: const Scaffold(body: Text('under the panel')),
      ),
    );

    final client = PluginWebClient(
      catalog: PluginCatalog(directory: plugins),
      storeRoot: (id) => p.join(plugins.path, id, PluginCatalog.dataDirName),
      mountView: PluginPageEngines.instance.viewFor,
    );
    addTearDown(() async {
      await client.dispose();
      await PluginPageEngines.instance.debugReset();
    });

    Future<String> renderNow() async {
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
      return source;
    }

    final before = await renderNow();
    expect(before, contains('loads=1'), reason: 'the document loaded once');

    // Open the panel: the same page, a bigger box, on a normal route whose body
    // hosts the runtime's engine (round U-WebView-Host A).
    final key = PluginRuntimeKey.plugin(_pluginId);
    final context = tester.element(find.text('under the panel'));
    unawaited(
      Navigator.of(context).push<void>(
        pluginWorkspaceRoute(
          pluginId: _pluginId,
          title: 'Panel',
          instanceKey: key,
          prepare: () async {
            await client.prepareInstance(key);
            return true;
          },
        ),
      ),
    );
    for (
      var i = 0;
      i < 60 && find.byType(InAppWebView).evaluate().isEmpty;
      i++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(InAppWebView), findsOneWidget);
    // The page is a route now (round U-WebView-Host A), so the app's tree stays
    // mounted but offstage beneath it.
    expect(find.byType(PluginPanelPage), findsOneWidget);
    expect(find.text('under the panel', skipOffstage: false), findsOneWidget);

    // Wait for the headless → visible conversion and the document before
    // hit-testing: until then the page view is covered by its theme surface.
    await tester.runAsync(() async {
      final engine = await PluginPageEngines.instance.viewFor(key);
      await engine.viewReady;
      await engine.ready;
    });
    await tester.pump();

    // The panel is interactive: a slot page is one invisible pixel and ignores
    // pointers, the panel is the same page at full size and must not.
    //
    // Asserted at the framework level rather than with a tap: a synthesised
    // pointer in this harness never reaches a platform view, so a tap would
    // report zero either way. `IgnorePointer` works by removing its subtree
    // from the hit path, so the panel's own render object being *in* the path
    // at the centre of the screen is exactly the property under test.
    final panelPage = tester.renderObject(find.byType(InAppWebView));
    final hit = tester.hitTestOnBinding(
      tester.getCenter(find.byType(InAppWebView)),
    );
    expect(
      hit.path.map((entry) => entry.target),
      contains(panelPage),
      reason: 'the panel page must be hit-testable once it is open',
    );

    Navigator.of(context).pop();
    for (
      var i = 0;
      i < 40 && find.byType(InAppWebView).evaluate().isNotEmpty;
      i++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(InAppWebView), findsNothing);

    final after = await renderNow();
    expect(
      after,
      contains('loads=1'),
      reason: 'opening and closing a panel must not reload the page',
    );

    // ignore: avoid_print
    print('plugin-panel | before="$before" after="$after"');
  });
}
