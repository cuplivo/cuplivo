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

  group("the browser's stores are not one of them", () {
    // #1168 E-A: the page is served from one shared loopback origin, so a real
    // `localStorage` would be one library every installed plugin can read. The
    // shim removes them; persistence stays `cuplivo.store`, per plugin folder.
    test('the shim takes every browser store away from the page', () {
      for (final call in <String>[
        "hide(window, 'localStorage');",
        "hide(window, 'sessionStorage');",
        "hide(window, 'indexedDB');",
        "hide(window, 'caches');",
        "hide(window.navigator, 'storage');",
      ]) {
        expect(pluginWebShim, contains(call));
      }
    });

    test('a hidden value reads as absent, and the page cannot put it back', () {
      final start = pluginWebShim.indexOf('function hide(target, name, empty)');
      final end = pluginWebShim.indexOf("hide(window, 'localStorage')");
      expect(start, greaterThan(0));
      expect(end, greaterThan(start));
      final block = pluginWebShim.substring(start, end);
      // The empty value the caller passes (`undefined` for a store, `''` for a
      // cookie) rather than a throw: a feature check falls through to
      // `cuplivo.store`, and only a direct call throws. A configurable property
      // would let the page restore the shared store.
      expect(block, contains('get: function () { return empty; }'));
      expect(block, contains('configurable: false'));
      expect(block, isNot(contains('getItem')));
    });

    test('a page that feature-detects still runs on cuplivo.store', () async {
      const script =
          'if (window.localStorage) { window.saved = window.localStorage.getItem("n"); }'
          ' else { cuplivo.store("get", "n").then(function (v) { window.saved = v; }); }';
      final html = await PluginWebClient.documentFor(
        'cpl-sandbox',
        manifest: manifest(
          capabilities: const <String>['storage'],
          page: 'ui/index.html',
        ),
        readFile: (relative) async => switch (relative) {
          'main.js' => 'render();',
          'ui/index.html' =>
            '<html><body><script>$script</script></body></html>',
          _ => null,
        },
      );
      // The shim is in the document before the page's own script, and the
      // fallback script is admitted by hash, so its else branch really runs.
      expect(html, contains("hide(window, 'localStorage')"));
      expect(html, contains('cuplivo.store("get", "n")'));
      expect(html, contains("'sha256-${hashOf(script)}'"));
      expect(
        html.indexOf("hide(window, 'localStorage')"),
        lessThan(html.indexOf('window.saved')),
      );
    });
  });

  group('no channel between two plugin pages', () {
    // Each plugin has an origin of its own, so the origin boundary already
    // separates two plugins. Inside one plugin, two pages are two WebViews on
    // one origin and one storage partition: everything that could carry a value
    // between them is either hidden by the shim or refused by the policy, and
    // these are the executable form of that argument.
    test('the shim hides the cookie jar and both cookie APIs', () {
      expect(pluginWebShim, contains("hide(document, 'cookie', '')"));
      expect(pluginWebShim, contains("hide(window, 'cookieStore');"));
      expect(pluginWebShim, contains("hide(window.navigator, 'cookieStore');"));
      // `''` is what a page reads from a cookie, so code that splits it sees
      // "no cookies" instead of a value it cannot use.
      expect(pluginWebShim, contains('get: function () { return empty; }'));
    });

    test('the shim hides the two channel APIs CSP does not govern', () {
      expect(pluginWebShim, contains("hide(window, 'BroadcastChannel');"));
      expect(pluginWebShim, contains("hide(window.navigator, 'locks');"));
    });

    test('a page cannot be embedded in, or embed, another page', () {
      final csp = PluginSandbox.policy(
        manifest: manifest(page: 'ui/index.html'),
        inlineScripts: const <String>['shim();'],
      );
      final directives = csp.split('; ');
      expect(directives, contains("frame-src 'none'"));
      expect(directives, contains("default-src 'none'"));
      expect(directives, contains("form-action 'none'"));
      // A worker is refused twice over: `worker-src 'none'`, and a
      // `script-src` that admits only this composition's hashes — so even the
      // fallback chain has no URL source. Adding `'self'` there is what would
      // open the door.
      expect(directives, contains("worker-src 'none'"));
      final scriptSrc = directives.firstWhere(
        (d) => d.startsWith('script-src'),
      );
      expect(scriptSrc, matches(RegExp(r"^script-src( 'sha256-[^']+')+$")));
    });

    test('the shim opens no messaging channel of its own', () {
      // The only way out of a page is the one host-call channel; a shim that
      // grew a `postMessage`, a `window.open` or a page-visible `name` would be
      // the channel this group exists to deny.
      for (final api in <String>[
        'postMessage',
        'window.open',
        'MessageChannel',
        'window.name =',
      ]) {
        expect(pluginWebShim, isNot(contains(api)), reason: api);
      }
    });
  });

  group('the policy a served document carries', () {
    // The document is served from the plugin's own loopback origin, so `'self'`
    // is that plugin and nothing else: it may load its own styles, fonts and
    // images. It must never reach `script-src` (hashes only, which is what keeps
    // a worker from being fetched) and a grant must not widen a second
    // directive. These pin the whole string per capability set.
    String policyFor({
      List<String> capabilities = const <String>[],
      List<String>? httpAllow,
      bool allowNetwork = true,
    }) => PluginSandbox.policy(
      manifest: manifest(
        capabilities: capabilities,
        httpAllow: httpAllow,
        page: 'ui/index.html',
      ),
      inlineScripts: const <String>['shim();', 'render();'],
      allowNetwork: allowNetwork,
    );

    String withoutHashes(String csp) =>
        csp.replaceAll(RegExp(r"'sha256-[^']+'"), "'sha256-HASH'");

    test('no network capability leaves `none` as the only outward source', () {
      final csp = policyFor();
      expect(
        withoutHashes(csp),
        "default-src 'none'; "
        "script-src 'sha256-HASH' 'sha256-HASH'; "
        "worker-src 'none'; "
        "style-src 'self' 'unsafe-inline'; "
        "img-src 'self' data:; "
        "font-src 'self' data:; "
        "connect-src 'none'; "
        "form-action 'none'; "
        "frame-src 'none'; "
        "object-src 'none'; "
        "base-uri 'none'",
      );
      // `'self'` is this plugin's own origin and no other: a neighbour is a
      // different origin, has no CORS header, and is unreadable.
      expect(csp, isNot(contains('*')));
      expect(csp, isNot(contains('127.0.0.1')));
    });

    test('a granted network stays inside connect-src', () {
      final directives = policyFor(
        capabilities: const <String>['http'],
        httpAllow: const <String>['api.example.com'],
      ).split('; ');
      expect(directives, contains('connect-src https://api.example.com'));
      // The grant widens one directive, never a second one.
      expect(
        directives.where((directive) => directive.contains('api.example.com')),
        hasLength(1),
      );
      // The grant is a network grant: it never touches what the page may run.
      expect(
        directives.firstWhere((d) => d.startsWith('script-src')),
        isNot(contains("'self'")),
      );
      expect(directives, isNot(contains("worker-src 'self'")));
    });

    test('the widest a grant gets is a wildcard in connect-src alone', () {
      final directives = policyFor(
        capabilities: const <String>['http'],
      ).split('; ');
      expect(directives, contains('connect-src *'));
      expect(
        directives.where((directive) => directive.contains('*')),
        hasLength(1),
      );
    });

    test('a creator dry run keeps the network shut', () {
      final csp = policyFor(
        capabilities: const <String>['http'],
        httpAllow: const <String>['*'],
        allowNetwork: false,
      );
      expect(csp, contains("connect-src 'none'"));
      expect(csp, isNot(contains("connect-src *")));
    });

    test('`self` means own resources, never a script or a connection', () {
      for (final csp in <String>[
        policyFor(),
        policyFor(capabilities: const <String>['http']),
        policyFor(
          capabilities: const <String>['http'],
          httpAllow: const <String>['*.bigmodel.cn', 'https:'],
        ),
      ]) {
        final directives = csp.split('; ');
        // Exactly the three own-resource directives may name it: a stylesheet, a
        // font and an image beside the page. Not a script (hashes only, which is
        // what keeps a worker from being fetched) and not a connection.
        expect(
          directives
              .where((directive) => directive.contains("'self'"))
              .map((directive) => directive.split(' ').first),
          <String>['style-src', 'img-src', 'font-src'],
          reason: csp,
        );
        // The origin itself is never written into the policy: `'self'` is the
        // only spelling, so the origin can move without the policy moving.
        expect(csp, isNot(contains('127.0.0.1')), reason: csp);
        expect(csp, isNot(contains('localhost')), reason: csp);
      }
    });
  });
}
