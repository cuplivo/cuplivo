import 'dart:convert';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_bridge.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_sandbox.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

PluginManifest manifest({
  List<String> capabilities = const <String>[],
  List<String>? httpAllow,
  String? page,
}) => PluginManifest.fromJson(<String, Object?>{
  'schema': 1,
  'id': 'cpl-sandbox',
  'name': 'Sandbox',
  'description': 'test',
  'version': '1.0.0',
  'api': 1,
  'runtime': 'js',
  'entry': 'main.js',
  'capabilities': <String>[if (page != null) 'workspace', ...capabilities],
  if (page != null) 'ui': page,
  if (httpAllow != null) 'http': <String, Object?>{'allow': httpAllow},
});

String hashOf(String script) =>
    base64.encode(sha256.convert(utf8.encode(script)).bytes);

void main() {
  group('connect-src', () {
    test('no http capability means no way out', () {
      final csp = PluginSandbox.policy(
        manifest: manifest(),
        inlineScripts: const <String>['render()'],
      );
      expect(csp, contains("connect-src 'none'"));
    });

    test('the capability without a list means the network, not silence', () {
      final csp = PluginSandbox.policy(
        manifest: manifest(
          capabilities: const <String>['http'],
          page: 'ui/index.html',
        ),
        inlineScripts: const <String>['render()'],
      );
      expect(csp, contains('connect-src *'));
    });

    test(
      'a bare host gets a scheme, because a scheme-less host never matches',
      () {
        final source = PluginSandbox.connectSource(
          manifest(
            capabilities: const <String>['http'],
            httpAllow: const <String>['api.deepseek.com'],
          ),
        );
        expect(source, 'https://api.deepseek.com');
      },
    );

    test('a subdomain wildcard also allows the bare domain', () {
      // CSP matches `*.bigmodel.cn` against subdomains only; a plugin author who
      // writes it means "my provider", which includes bigmodel.cn itself.
      final source = PluginSandbox.connectSource(
        manifest(
          capabilities: const <String>['http'],
          httpAllow: const <String>['*.bigmodel.cn'],
        ),
      );
      expect(source, contains('https://*.bigmodel.cn'));
      expect(source, contains('https://bigmodel.cn'));
    });

    test('a scheme wildcard is passed through', () {
      final source = PluginSandbox.connectSource(
        manifest(
          capabilities: const <String>['http'],
          httpAllow: const <String>['https:'],
        ),
      );
      expect(source, 'https:');
    });

    test('a dry run admits no network, whatever the manifest declares', () {
      // Creator mode's try composes the same document but passes allowNetwork
      // false: the draft may declare http, and the page still cannot connect.
      final csp = PluginSandbox.policy(
        manifest: manifest(
          capabilities: const <String>['http'],
          httpAllow: const <String>['*'],
          page: 'ui/index.html',
        ),
        inlineScripts: const <String>['render()'],
        allowNetwork: false,
      );
      expect(csp, contains("connect-src 'none'"));
    });

    test('a star means everything, and short-circuits the rest', () {
      final source = PluginSandbox.connectSource(
        manifest(
          capabilities: const <String>['http'],
          httpAllow: const <String>['api.deepseek.com', '*'],
        ),
      );
      expect(source, '*');
    });
  });

  group('script-src', () {
    test(
      'an inline script is admitted by its hash, never by unsafe-inline',
      () {
        const script = 'async function render(slot) { return {}; }';
        final csp = PluginSandbox.policy(
          manifest: manifest(),
          inlineScripts: const <String>[script],
        );
        expect(csp, contains("'sha256-${hashOf(script)}'"));
        final scriptSrc = csp
            .split('; ')
            .firstWhere((directive) => directive.startsWith('script-src'));
        // Styles are allowed inline (they cannot exfiltrate); scripts are not.
        expect(scriptSrc, isNot(contains("'unsafe-inline'")));
      },
    );

    test('a script with no hash does not run', () {
      final csp = PluginSandbox.policy(
        manifest: manifest(),
        inlineScripts: const <String>['render()'],
      );
      // Anything injected at render time carries a different digest, so the
      // policy that admits the entry cannot admit it.
      expect(csp, isNot(contains("'sha256-${hashOf('fetch("/steal")')}'")));
    });

    test('no scripts at all refuses them outright', () {
      final csp = PluginSandbox.policy(
        manifest: manifest(),
        inlineScripts: const <String>[],
      );
      expect(csp, contains("script-src 'none'"));
    });
  });

  group('document', () {
    test('the policy travels in the document', () {
      final html = PluginSandbox.document(
        page: null,
        shimSource: 'shim();',
        entrySource: 'render();',
        policy: "default-src 'none'",
      );
      expect(html, contains('http-equiv="Content-Security-Policy"'));
      expect(html, contains('content="default-src \'none\'"'));
    });

    test('the entry is inlined, not fetched', () {
      final html = PluginSandbox.document(
        page: null,
        shimSource: 'shim();',
        entrySource: 'render();',
        policy: 'p',
      );
      expect(html, contains('<script>render();</script>'));
      expect(html, isNot(contains('src=')));
    });

    test("a page keeps its own markup and gets the policy in its head", () {
      final html = PluginSandbox.document(
        page:
            '<html><head><title>x</title></head><body><h1>hi</h1></body></html>',
        shimSource: 'shim();',
        entrySource: 'render();',
        policy: 'p',
      );
      expect(html, contains('<h1>hi</h1>'));
      final meta = html.indexOf('http-equiv');
      expect(meta, greaterThan(html.indexOf('<head>')));
      expect(meta, lessThan(html.indexOf('<title>')));
      expect(
        html.indexOf('<script>render()'),
        lessThan(html.indexOf('</body>')),
      );
    });

    test('a page with no head still gets a policy', () {
      final html = PluginSandbox.document(
        page: '<div id="app"></div>',
        shimSource: 'shim();',
        entrySource: 'render();',
        policy: 'p',
      );
      expect(html, contains('http-equiv="Content-Security-Policy"'));
    });

    test('the shim runs before the page script, the entry after it', () {
      // A page's own script runs at parse time. With the shim injected at the
      // end of the body, `cuplivo` did not exist yet and the first call threw
      // into a catch that left the page on its loading line.
      const page =
          '<html><head></head><body><div id="app"></div>'
          '<script>start();</script></body></html>';
      final html = PluginSandbox.document(
        page: page,
        shimSource: 'window.cuplivo = {};',
        entrySource: 'render();',
        policy: 'p',
      );
      expect(
        html.indexOf('window.cuplivo'),
        lessThan(html.indexOf('start();')),
      );
      // The entry still comes last: a plugin's top-level code reads the DOM.
      expect(html.indexOf('start();'), lessThan(html.indexOf('render();')));
      expect(html.indexOf('render();'), lessThan(html.indexOf('</body>')));
    });

    test('the shim bounds a call the host never answers', () {
      // The bridge queues a call until the platform announces itself; a bridge
      // that never appears used to leave the page waiting with no way to say
      // so. Every call now fails with a message after eight seconds.
      expect(pluginWebShim, contains('did not answer'));
      expect(pluginWebShim, contains('ready: readyPromise'));
    });

    test('the shim exposes the ui channel it promises', () {
      expect(shimVersion, 5);
      expect(pluginWebShim, contains('ui: {'));
      expect(pluginWebShim, contains('open_panel: function'));
      expect(pluginWebShim, contains('invalidate: function'));
      expect(pluginWebShim, contains("action: 'invalidate'"));
      expect(pluginWebShim, contains("action: 'open_panel'"));
    });

    test('the theme block is one element the host can rewrite', () {
      final tokens = <String, String>{
        for (final name in PluginSandbox.themeVariables) name: '#123456',
      };
      final html = PluginSandbox.document(
        page: '<html><head></head><body></body></html>',
        shimSource: 'shim();',
        entrySource: 'render();',
        policy: 'p',
        themeTokens: tokens,
      );
      expect(html, contains('id="cpl-theme"'));
      for (final name in PluginSandbox.themeVariables) {
        expect(html, contains('$name:#123456'));
      }
      // Rewriting finds the block by id and replaces its text; it must not add
      // a second one, or a user who switches themes a few times collects a
      // style element per switch.
      final script = PluginSandbox.themeScript(tokens);
      expect(script, contains("getElementById('cpl-theme')"));
      expect(script, contains('textContent'));
      expect(script, contains('tagName!=="STYLE"'));
    });

    test('a document without tokens carries no theme block', () {
      final html = PluginSandbox.document(
        page: null,
        shimSource: 'shim();',
        entrySource: 'render();',
        policy: 'p',
      );
      expect(html, isNot(contains('cpl-theme')));
    });
  });

  group('the composed plugin document', () {
    test('admits the page scripts it ships and inlines the entry', () async {
      const page =
          '<html><head></head><body><script>var a = 1;</script>'
          '</body></html>';
      final html = await PluginWebClient.documentFor(
        'cpl-sandbox',
        manifest: manifest(
          capabilities: const <String>['http'],
          page: 'ui/index.html',
        ),
        readFile: (relative) async => switch (relative) {
          'main.js' => 'function render() { return {}; }',
          'ui/index.html' => page,
          _ => null,
        },
      );
      expect(
        html,
        contains("'sha256-${hashOf('function render() { return {}; }')}'"),
      );
      expect(html, contains("'sha256-${hashOf('var a = 1;')}'"));
      expect(html, contains('connect-src *'));
      expect(html, isNot(contains('src="main.js"')));
    });

    test(
      'only the entry is admitted when the page has no inline script',
      () async {
        final html = await PluginWebClient.documentFor(
          'cpl-sandbox',
          manifest: manifest(),
          readFile: (relative) async => switch (relative) {
            'main.js' => 'render();',
            _ => null,
          },
        );
        expect(html, contains("'sha256-${hashOf('render();')}'"));
        expect(html, contains("connect-src 'none'"));
      },
    );
  });
}
