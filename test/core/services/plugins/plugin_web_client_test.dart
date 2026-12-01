import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:flutter_test/flutter_test.dart';

PluginManifest manifest({String entry = 'main.js'}) =>
    PluginManifest.fromJson(<String, Object?>{
      'schema': 1,
      'id': 'cpl-page',
      'name': 'Page',
      'description': 'test',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': entry,
      'capabilities': <String>['storage'],
    });

void main() {
  test('a plugin with no page runs in a shell that loads its entry', () async {
    final html = await PluginWebClient.documentFor(
      'cpl-page',
      manifest: manifest(),
      readFile: (_) async => null,
    );
    expect(html, startsWith('<!doctype html>'));
    expect(html, contains('<script src="main.js"></script>'));
  });

  test(
    'a plugin with a page runs in that page, entry injected before body',
    () async {
      final html = await PluginWebClient.documentFor(
        'cpl-page',
        manifest: manifest(),
        readFile: (relative) async => relative == 'ui/index.html'
            ? '<html><body><h1>hi</h1></body></html>'
            : null,
      );
      expect(
        html,
        contains('<h1>hi</h1>'),
        reason: "the plugin's own markup wins",
      );
      final scriptAt = html.indexOf('<script src="main.js">');
      final bodyAt = html.indexOf('</body>');
      expect(scriptAt, greaterThan(html.indexOf('<h1>hi</h1>')));
      expect(scriptAt, lessThan(bodyAt));
    },
  );

  test(
    'a page that already loads its entry is not given a second copy',
    () async {
      // Two `<script src="main.js">` would evaluate the plugin twice and double
      // every top-level binding.
      final page = '<html><body><script src="main.js"></script></body></html>';
      final html = await PluginWebClient.documentFor(
        'cpl-page',
        manifest: manifest(),
        readFile: (_) async => page,
      );
      expect(html, page);
      expect('main.js'.allMatches(html).length, 1);
    },
  );

  test('a page without a body tag still gets the entry appended', () async {
    final html = await PluginWebClient.documentFor(
      'cpl-page',
      manifest: manifest(),
      readFile: (_) async => '<div id="app"></div>',
    );
    expect(html, contains('<div id="app"></div>'));
    expect(html, endsWith('<script src="main.js"></script>\n'));
  });
}
