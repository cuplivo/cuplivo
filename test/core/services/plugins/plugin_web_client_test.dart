import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:flutter_test/flutter_test.dart';

PluginManifest manifest({String entry = 'main.js', String? ui}) =>
    PluginManifest.fromJson(<String, Object?>{
      'schema': 1,
      'id': 'cpl-page',
      'name': 'Page',
      'description': 'test',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': entry,
      // A page belongs to a workspace plugin: the manifest refuses `ui`
      // without that capability, so a test that ships one must say both.
      if (ui != null) 'ui': ui,
      'capabilities': <String>['storage', if (ui != null) 'workspace'],
    });

/// A plugin folder, as the client would read it.
Future<String?> Function(String path) files(Map<String, String> contents) =>
    (relative) async => contents[relative];

void main() {
  test(
    'a plugin with no page runs in a shell with its entry inlined',
    () async {
      final html = await PluginWebClient.documentFor(
        'cpl-page',
        manifest: manifest(),
        readFile: files(<String, String>{'main.js': 'var ready = true;'}),
      );
      expect(html, startsWith('<!doctype html>'));
      expect(html, contains('<script>var ready = true;</script>'));
      // Nothing is fetched: the engine runs with no file access.
      expect(html, isNot(contains('src="main.js"')));
    },
  );

  test(
    "a plugin's own page keeps its markup and gets the entry before body",
    () async {
      final html = await PluginWebClient.documentFor(
        'cpl-page',
        manifest: manifest(ui: 'ui/index.html'),
        readFile: files(<String, String>{
          'main.js': 'render();',
          'ui/index.html': '<html><body><h1>hi</h1></body></html>',
        }),
      );
      expect(
        html,
        contains('<h1>hi</h1>'),
        reason: "the plugin's own markup wins",
      );
      final scriptAt = html.indexOf('<script>render();</script>');
      expect(scriptAt, greaterThan(html.indexOf('<h1>hi</h1>')));
      expect(scriptAt, lessThan(html.indexOf('</body>')));
    },
  );

  test(
    'an external script tag is dropped, and the entry runs exactly once',
    () async {
      // A page from the Lua era loads `main.js` itself. Under the sandbox an
      // external script cannot load at all, so the tag is removed rather than
      // left to fail silently — and the entry still runs, inlined.
      final html = await PluginWebClient.documentFor(
        'cpl-page',
        manifest: manifest(ui: 'ui/index.html'),
        readFile: files(<String, String>{
          'main.js': 'render();',
          'ui/index.html':
              '<html><body><script src="main.js"></script></body></html>',
        }),
      );
      expect(html, isNot(contains('src="main.js"')));
      expect('render();'.allMatches(html).length, 1);
    },
  );

  test('a page without a body tag still gets the entry appended', () async {
    final html = await PluginWebClient.documentFor(
      'cpl-page',
      manifest: manifest(ui: 'ui/index.html'),
      readFile: files(<String, String>{
        'main.js': 'render();',
        'ui/index.html': '<div id="app"></div>',
      }),
    );
    expect(html, contains('<div id="app"></div>'));
    expect(html, endsWith('<script>render();</script>'));
  });

  test('a missing entry still produces a document that loads', () async {
    // A broken plugin must fail with a clear render error, not a page that
    // throws on parse. An empty script is admitted by its own hash.
    final html = await PluginWebClient.documentFor(
      'cpl-page',
      manifest: manifest(),
      readFile: files(const <String, String>{}),
    );
    expect(html, contains('<script></script>'));
    expect(html, contains('Content-Security-Policy'));
  });
}
