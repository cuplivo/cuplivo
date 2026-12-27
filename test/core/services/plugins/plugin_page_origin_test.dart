import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_origin.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// One answer from the real server, so a test reads what a browser would.
final class Answer {
  Answer({
    required this.status,
    required this.mimeType,
    required this.cacheControl,
    required this.body,
    this.headers = const <String, String>{},
  });

  final int status;
  final String? mimeType;
  final String? cacheControl;
  final String body;

  /// Every response header, lower-cased by name.
  final Map<String, String> headers;
}

String authorityOf(PluginPageOrigin origin) =>
    '${origin.address.address}:${origin.port}';

/// A loopback host as the 24-bit number the allocator hands out.
int _hostNumber(String host) {
  final octets = host.split('.').map(int.parse).toList(growable: false);
  return (octets[1] << 16) | (octets[2] << 8) | octets[3];
}

Future<Answer> send(Uri url, {String method = 'GET'}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, url);
    final response = await request.close();
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
    }
    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    return Answer(
      status: response.statusCode,
      mimeType: response.headers.contentType?.mimeType,
      cacheControl: response.headers.value(HttpHeaders.cacheControlHeader),
      body: utf8.decode(bytes, allowMalformed: true),
      headers: headers,
    );
  } finally {
    client.close(force: true);
  }
}

/// One request written by hand.
///
/// `Uri` — and every browser, and `HttpClient` — removes dot segments and
/// canonicalizes a path before it puts it on the wire, and `HttpClient` always
/// sends the URL's own authority as `Host`, so the guards that matter most can
/// only be shown with a socket. This is what a hostile page would send.
Future<Answer> sendRaw(
  PluginPageOrigin origin,
  String target, {
  String? host,
  String method = 'GET',
}) async {
  final socket = await Socket.connect(origin.address, origin.port);
  try {
    socket.write(
      '$method $target HTTP/1.1\r\n'
      'Host: ${host ?? authorityOf(origin)}\r\n'
      'Connection: close\r\n\r\n',
    );
    final bytes = <int>[];
    await for (final chunk in socket) {
      bytes.addAll(chunk);
    }
    final text = latin1.decode(bytes);
    final split = text.indexOf('\r\n\r\n');
    final head = split == -1 ? text : text.substring(0, split);
    final headers = <String, String>{};
    final lines = head.split('\r\n');
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      headers[line.substring(0, colon).trim().toLowerCase()] = line
          .substring(colon + 1)
          .trim();
    }
    return Answer(
      status: int.parse(lines.first.split(' ')[1]),
      mimeType: headers['content-type']?.split(';').first,
      cacheControl: headers['cache-control'],
      body: split == -1 ? '' : text.substring(split + 4),
      headers: headers,
    );
  } finally {
    socket.destroy();
  }
}

PluginManifest manifest({List<String> capabilities = const <String>[]}) =>
    PluginManifest.fromJson(<String, Object?>{
      'schema': 1,
      'id': 'cpl-origin',
      'name': 'Origin',
      'description': 'test',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      // A page plugin: the UI file below is what a panel declares.
      'capabilities': <String>['workspace', ...capabilities],
      'ui': 'ui/index.html',
    });

void main() {
  late Directory root;
  late Directory plugins;
  late Directory drafts;
  late PluginPageOrigins origins;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo-plugin-origin-');
    plugins = await Directory(
      p.join(root.path, 'plugins'),
    ).create(recursive: true);
    drafts = Directory(p.join(plugins.path, '.drafts'));
    origins = PluginPageOrigins(
      pluginsRoot: plugins,
      draftsRoot: drafts,
      policy: LoopbackHostPolicy.dedicated,
    );
  });

  tearDown(() async {
    await origins.dispose();
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // A held file handle on Windows is not this test's subject.
    }
  });

  /// A plugin folder with [files] written into it, as an install would leave it.
  Future<Directory> plugin(
    String id, [
    Map<String, String> files = const <String, String>{},
  ]) async {
    final folder = await Directory(
      p.join(plugins.path, id),
    ).create(recursive: true);
    for (final entry in files.entries) {
      final file = File(p.join(folder.path, entry.key));
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value);
    }
    return folder;
  }

  /// Publishes with the page a scaffolded plugin declares, unless a test is
  /// about the document's own path.
  Future<PluginPageOrigin> publish({
    required Directory folder,
    required String document,
    String page = 'ui/index.html',
  }) => origins.publish(folder: folder, document: document, page: page);

  group('one origin per plugin', () {
    test('two plugins are two authorities', () async {
      final first = await publish(
        folder: await plugin('cpl-one'),
        document: 'first',
      );
      addTearDown(first.release);
      final second = await publish(
        folder: await plugin('cpl-two'),
        document: 'second',
      );
      addTearDown(second.release);

      expect(first.url.scheme, 'http');
      expect(first.url.path, '/ui/index.html');
      // The allocator is process-wide and only rises, so the exact octet is not
      // this test's business — that it is a loopback host of its own is.
      expect(
        RegExp(r'^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$').hasMatch(first.url.host),
        isTrue,
      );
      expect(_hostNumber(first.url.host), greaterThanOrEqualTo(2));
      expect(first.url.origin, isNot(second.url.origin));
      expect(first.port, isNot(0));
    });

    test('a plugin is served at its own origin and not via another', () async {
      final one = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'main.js': 'one',
          'only-one.txt': 'only one',
        }),
        document: '<html>one</html>',
      );
      addTearDown(one.release);
      final two = await publish(
        folder: await plugin('cpl-two', <String, String>{'main.js': 'two'}),
        document: '<html>two</html>',
      );
      addTearDown(two.release);

      // Each document is only at its own origin, and a neighbour's file is not.
      expect((await send(one.url)).body, '<html>one</html>');
      expect((await send(two.url)).body, '<html>two</html>');
      expect((await send(one.url.replace(path: '/main.js'))).body, 'one');
      expect((await send(two.url.replace(path: '/main.js'))).body, 'two');
      expect(
        (await send(two.url.replace(path: '/only-one.txt'))).status,
        HttpStatus.notFound,
      );
    });

    test('two pages of one plugin share one origin', () async {
      final folder = await plugin('cpl-one');
      final first = await publish(folder: folder, document: 'first');
      final second = await publish(folder: folder, document: 'second');

      expect(
        identical(second, first),
        isTrue,
        reason: 'one listener, one page',
      );
      expect(second.url, first.url);
      // A page opened after a theme switch gets the newer composition.
      expect((await send(first.url)).body, 'second');

      // The listener lives while any page holds it, and dies with the last one.
      await first.release();
      expect((await send(first.url)).status, HttpStatus.ok);
      await second.release();
      // A finished origin cannot be held again, and the publication is gone: the
      // next page of this plugin gets an origin of its own instead of the one
      // the disposed page left behind.
      expect(first.hold, throwsA(isA<PluginHostException>()));
      final again = await publish(folder: folder, document: 'third');
      addTearDown(again.release);
      expect(identical(again, first), isFalse, reason: 'forgotten, not reused');
      expect((await send(again.url)).body, 'third');
    });

    test('a host one plugin gave back is never another plugin\'s', () async {
      // Windows and Android key the cookie jar by host, and the shim is not a
      // boundary: beta on alpha's host would read alpha's cookie. So a closed
      // host is retired, never reused.
      final alpha = await publish(
        folder: await plugin('cpl-alpha'),
        document: 'alpha',
      );
      final alphaHost = alpha.url.host;
      await alpha.release();

      final beta = await publish(
        folder: await plugin('cpl-beta'),
        document: 'beta',
      );
      addTearDown(beta.release);
      expect(beta.url.host, isNot(alphaHost), reason: 'one host, one jar');
    });

    test('previews that come and go never exhaust 127.0.0.0/8', () async {
      // A creator draft is a fresh random id per preview. The allocator walks
      // the whole /8 and only rises, so 300 previews — past the old .254 cap —
      // still leave addresses, and every preview had a host of its own.
      final hosts = <String>[];
      for (var i = 0; i < 300; i++) {
        final origin = await publish(
          folder: await plugin('cpl-pool-$i'),
          document: 'preview $i',
        );
        hosts.add(origin.url.host);
        await origin.release();
      }
      expect(hosts.toSet(), hasLength(hosts.length), reason: 'all fresh');
      for (var i = 1; i < hosts.length; i++) {
        expect(
          _hostNumber(hosts[i]),
          _hostNumber(hosts[i - 1]) + 1,
          reason: 'the allocator only rises',
        );
      }

      final last = await publish(
        folder: await plugin('cpl-pool-last'),
        document: 'still serving',
      );
      addTearDown(last.release);
      expect((await send(last.url)).body, 'still serving');
    });

    test('a relaunch continues the sequence, never back to .2', () async {
      // A cookie jar outlives the process: on Windows and Android the next run's
      // first plugin must not land on the host the last run's plugin wrote to.
      final first = PluginPageOrigins(
        pluginsRoot: plugins,
        draftsRoot: drafts,
        policy: LoopbackHostPolicy.dedicated,
      );
      final alpha = await first.publish(
        folder: await plugin('cpl-alpha'),
        document: 'alpha',
        page: 'ui/index.html',
      );
      final alphaHost = _hostNumber(alpha.url.host);
      await alpha.release();
      await first.dispose();

      // Quit and start again: a new registry over the same app data, with a
      // different plugin opening first.
      final second = PluginPageOrigins(
        pluginsRoot: plugins,
        draftsRoot: drafts,
        policy: LoopbackHostPolicy.dedicated,
      );
      addTearDown(second.dispose);
      final beta = await second.publish(
        folder: await plugin('cpl-beta'),
        document: 'beta',
        page: 'ui/index.html',
      );
      addTearDown(beta.release);

      expect(_hostNumber(beta.url.host), greaterThan(alphaHost));
      expect(beta.url.host, isNot(alpha.url.host));
    });

    test('the mark the last launch left is where the next one starts', () async {
      final file = File(p.join(root.path, 'plugin-page-origin.json'));
      await file.writeAsString('{"version": 1, "next": 5000}');

      final resumed = PluginPageOrigins(
        pluginsRoot: plugins,
        draftsRoot: drafts,
        policy: LoopbackHostPolicy.dedicated,
      );
      addTearDown(resumed.dispose);
      final origin = await resumed.publish(
        folder: await plugin('cpl-resume'),
        document: 'resumed',
        page: 'ui/index.html',
      );
      addTearDown(origin.release);

      // 5000 is 0x1388, so the address is 127.0.19.136 — the mark is a number in
      // the whole /8, not an octet.
      expect(origin.url.host, '127.0.19.136');
      expect((await send(origin.url)).body, 'resumed');
      // And it reserved the next one before the page existed.
      expect(
        jsonDecode(await file.readAsString()) as Map<String, Object?>,
        containsPair('next', 5001),
      );
    });

    test(
      'an unreadable allocation file is a page error, not a reset',
      () async {
        await File(
          p.join(root.path, 'plugin-page-origin.json'),
        ).writeAsString('{"version": 1, "next": "three"}');

        expect(
          () => PluginPageOrigins(
            pluginsRoot: plugins,
            draftsRoot: drafts,
            policy: LoopbackHostPolicy.dedicated,
          ),
          throwsA(
            isA<PluginHostException>().having(
              (error) => error.detail ?? '',
              'detail',
              contains('unreadable'),
            ),
          ),
        );
      },
    );

    test('Apple gets one host and a port per plugin', () async {
      final shared = PluginPageOrigins(
        pluginsRoot: plugins,
        draftsRoot: drafts,
        policy: LoopbackHostPolicy.shared,
      );
      addTearDown(shared.dispose);

      final first = await shared.publish(
        folder: await plugin('cpl-one'),
        document: 'one',
        page: 'ui/index.html',
      );
      addTearDown(first.release);
      final second = await shared.publish(
        folder: await plugin('cpl-two'),
        document: 'two',
        page: 'ui/index.html',
      );
      addTearDown(second.release);

      expect(first.url.host, '127.0.0.1');
      expect(second.url.host, '127.0.0.1');
      expect(first.port, isNot(second.port), reason: 'the port separates them');
      expect((await send(first.url)).body, 'one');
      expect((await send(second.url)).body, 'two');
    });
  });

  group('what a request may read', () {
    test('a file inside the plugin folder is served', () async {
      final origin = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'main.js': 'render();',
        }),
        document: '<html>page</html>',
      );
      addTearDown(origin.release);

      final answer = await send(origin.url.replace(path: '/main.js'));
      expect(answer.status, HttpStatus.ok);
      expect(answer.body, 'render();');
      expect(answer.mimeType, 'text/javascript');
      expect(answer.cacheControl, 'no-store');
    });

    test('the composed document is served at the page\'s own path', () async {
      final origin = await publish(
        folder: await plugin('cpl-one'),
        document: '<html><body>composed</body></html>',
      );
      addTearDown(origin.release);

      expect(origin.url.path, '/ui/index.html');
      final answer = await send(origin.url);
      expect(answer.status, HttpStatus.ok);
      expect(answer.body, contains('composed'));
      expect(answer.mimeType, 'text/html');
      // A reload must never hand the engine a stale composition.
      expect(answer.cacheControl, 'no-store');
      // And no CORS header: a neighbour cannot read this answer.
      expect(answer.headers['access-control-allow-origin'], isNull);
    });

    test(
      'a relative URL resolves beside the page, as the folder says',
      () async {
        final folder = await plugin('cpl-one', <String, String>{
          'ui/index.html': '<html><body><img src="logo.png"></body></html>',
          'ui/logo.png': 'PNGDATA',
        });
        final origin = await publish(
          folder: folder,
          document: '<html><body>composed</body></html>',
        );
        addTearDown(origin.release);

        // The page lives at `/ui/index.html`, so `logo.png` written beside it
        // resolves to `/ui/logo.png` — the file layout the author wrote.
        expect(origin.url.path, '/ui/index.html');
        final beside = origin.url.resolve('logo.png');
        expect(beside.path, '/ui/logo.png');
        final answer = await send(beside);
        expect(answer.status, HttpStatus.ok);
        expect(answer.body, 'PNGDATA');
      },
    );

    test('the page path shadows the raw file, never serves it', () async {
      final folder = await plugin('cpl-one', <String, String>{
        'main.js': 'render();',
        'ui/index.html':
            '<html><body><p>raw page</p><script src="main.js"></script></body></html>',
      });
      final origin = await publish(
        folder: folder,
        document:
            '<html><body><p>raw page</p><script>render();</script></body></html>',
      );
      addTearDown(origin.release);

      // Same URL, and what comes back is the composition (no external script
      // tag: the host inlines the entry), not the author's raw file.
      final answer = await send(origin.url.replace(path: '/ui/index.html'));
      expect(answer.status, HttpStatus.ok);
      expect(answer.body, contains('render();'));
      expect(answer.body, isNot(contains('src="main.js"')));
    });

    test('a plugin with no page is served at the origin root', () async {
      final origin = await publish(
        folder: await plugin('cpl-one'),
        document: '<html><body>shell</body></html>',
        page: '',
      );
      addTearDown(origin.release);

      expect(origin.url.path, '/');
      expect((await send(origin.url)).body, contains('shell'));
    });

    test('traversal cannot leave the plugin folder', () async {
      await File(p.join(root.path, 'secret.txt')).writeAsString('secret');
      final origin = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'main.js': 'render();',
        }),
        document: 'page',
      );
      addTearDown(origin.release);

      for (final target in <String>[
        // A client removes these two before sending them; the server still
        // answers 404 because they are not the plugin's own path.
        '/../secret.txt',
        '/%2e%2e/secret.txt',
        // These survive to the server, where one segment decodes to `..`.
        '/..%2Fsecret.txt',
        '/..%2F..%2Fsecret.txt',
        '/ui/..%2F..%2F..%2Fsecret.txt',
      ]) {
        final answer = await sendRaw(origin, target);
        expect(answer.status, HttpStatus.notFound, reason: target);
        expect(answer.body, isNot(contains('secret')), reason: target);
      }
    });

    test('an absolute path is a 404, not a file system path', () async {
      final origin = await publish(
        folder: await plugin('cpl-one'),
        document: 'page',
      );
      addTearDown(origin.release);

      for (final target in <String>[
        '/%2Fetc%2Fpasswd',
        '/C%3A%2FWindows%2Fwin.ini',
        '//etc/passwd',
        '/plugin.json%3Astream',
      ]) {
        final answer = await sendRaw(origin, target);
        expect(answer.status, HttpStatus.notFound, reason: target);
      }
    });

    test('a directory is 404, never a listing', () async {
      final origin = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'ui/index.html': '<html></html>',
        }),
        document: 'page',
      );
      addTearDown(origin.release);

      for (final target in <String>['/ui', '/ui/']) {
        final answer = await sendRaw(origin, target);
        expect(answer.status, HttpStatus.notFound, reason: target);
        expect(answer.body, isEmpty, reason: target);
      }
    });

    test('a method other than GET is refused', () async {
      final origin = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'main.js': 'render();',
        }),
        document: 'page',
      );
      addTearDown(origin.release);

      for (final method in <String>['POST', 'PUT', 'DELETE', 'HEAD']) {
        final answer = await send(
          origin.url.replace(path: '/main.js'),
          method: method,
        );
        expect(answer.status, HttpStatus.methodNotAllowed, reason: method);
      }
    });

    test('a symlink is not followed out of the folder', () async {
      final outside = await File(
        p.join(root.path, 'outside.txt'),
      ).writeAsString('outside');
      final folder = await plugin('cpl-one');
      final link = Link(p.join(folder.path, 'linked.txt'));
      try {
        await link.create(outside.path);
      } on FileSystemException {
        markTestSkipped('this machine does not let the test make a symlink');
        return;
      }
      final origin = await publish(folder: folder, document: 'page');
      addTearDown(origin.release);

      final answer = await sendRaw(origin, '/linked.txt');
      expect(answer.status, HttpStatus.notFound);
      expect(answer.body, isNot(contains('outside')));
    });
  });

  group('the Host header', () {
    test('a request for another host is refused, not answered', () async {
      final origin = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'main.js': 'render();',
        }),
        document: 'page',
      );
      addTearDown(origin.release);

      for (final host in <String>[
        'evil.example',
        '127.0.0.1:1',
        '${origin.address.address}:1',
        origin.address.address,
      ]) {
        final answer = await sendRaw(origin, '/main.js', host: host);
        expect(answer.status, HttpStatus.forbidden, reason: host);
        expect(answer.body, isEmpty, reason: host);
      }
      // The right host still answers.
      expect((await sendRaw(origin, '/main.js')).status, HttpStatus.ok);
    });

    test('a request without a Host is refused', () async {
      final origin = await publish(
        folder: await plugin('cpl-one'),
        document: 'page',
      );
      addTearDown(origin.release);

      final socket = await Socket.connect(origin.address, origin.port);
      try {
        socket.write('GET / HTTP/1.0\r\nConnection: close\r\n\r\n');
        final bytes = <int>[];
        await for (final chunk in socket) {
          bytes.addAll(chunk);
        }
        expect(latin1.decode(bytes), contains('403'));
      } finally {
        socket.destroy();
      }
    });
  });

  group('content types', () {
    test('a known extension answers with its own type', () async {
      final files = <String, String>{
        'index.html': '<html></html>',
        'main.js': 'render();',
        'style.css': 'body{}',
        'data.json': '{}',
        'icon.svg': '<svg></svg>',
        'a.png': 'png',
        'a.jpg': 'jpg',
        'a.webp': 'webp',
        'font.woff2': 'woff2',
        'notes.txt': 'txt',
        'table.csv': 'a,b',
      };
      final origin = await publish(
        folder: await plugin('cpl-one', files),
        document: 'page',
      );
      addTearDown(origin.release);

      final expected = <String, String>{
        'index.html': 'text/html',
        'main.js': 'text/javascript',
        'style.css': 'text/css',
        'data.json': 'application/json',
        'icon.svg': 'image/svg+xml',
        'a.png': 'image/png',
        'a.jpg': 'image/jpeg',
        'a.webp': 'image/webp',
        'font.woff2': 'font/woff2',
        'notes.txt': 'text/plain',
        'table.csv': 'text/csv',
      };
      for (final entry in expected.entries) {
        final answer = await send(origin.url.replace(path: '/${entry.key}'));
        expect(answer.status, HttpStatus.ok, reason: entry.key);
        expect(answer.mimeType, entry.value, reason: entry.key);
      }
    });

    test('an unknown extension is bytes, not a guess', () async {
      final origin = await publish(
        folder: await plugin('cpl-one', <String, String>{
          'thing.wasm': 'wasm',
          'no-extension': 'nothing',
        }),
        document: 'page',
      );
      addTearDown(origin.release);

      for (final name in <String>['thing.wasm', 'no-extension']) {
        final answer = await send(origin.url.replace(path: '/$name'));
        expect(answer.status, HttpStatus.ok, reason: name);
        expect(answer.mimeType, 'application/octet-stream', reason: name);
      }
    });
  });

  group('the document', () {
    test('a composed page keeps its shim, markup and policy', () async {
      final folder = await plugin('cpl-one', <String, String>{
        'main.js': 'function render() { return {}; }',
        'ui/index.html': '<html><body><h1>panel</h1></body></html>',
      });
      final document = await PluginWebClient.documentFor(
        'cpl-one',
        manifest: manifest(),
        readFile: (relative) async {
          final file = File(p.join(folder.path, relative));
          return await file.exists() ? file.readAsString() : null;
        },
      );
      final origin = await publish(folder: folder, document: document);
      addTearDown(origin.release);

      final answer = await send(origin.url);
      expect(answer.status, HttpStatus.ok);
      // The three things the host composes: the policy, the shim and the page's
      // own markup (with the entry inlined at the end).
      expect(answer.body, contains('Content-Security-Policy'));
      expect(answer.body, contains("connect-src 'none'"));
      expect(answer.body, contains('<h1>panel</h1>'));
      expect(answer.body, contains('render()'));
      expect(answer.body, isNot(contains('src="main.js"')));
    });
  });

  group('which folders may be published', () {
    test('a folder outside every plugin root is refused', () async {
      final outside = await Directory(
        p.join(root.path, 'elsewhere'),
      ).create(recursive: true);
      await expectLater(
        origins.publish(
          folder: outside,
          document: 'page',
          page: 'ui/index.html',
        ),
        throwsA(
          isA<PluginHostException>().having(
            (error) => error.detail,
            'detail',
            contains('not a plugin folder'),
          ),
        ),
      );
    });

    test('a nested folder is refused: an id names a direct child', () async {
      final nested = await Directory(
        p.join(plugins.path, 'cpl-one', 'ui'),
      ).create(recursive: true);
      await expectLater(
        origins.publish(
          folder: nested,
          document: 'page',
          page: 'ui/index.html',
        ),
        throwsA(isA<PluginHostException>()),
      );
    });

    test('a creator draft is served under its own name', () async {
      final draft = await Directory(
        p.join(drafts.path, 'd-1234abcd'),
      ).create(recursive: true);
      await File(p.join(draft.path, 'main.js')).writeAsString('render();');

      final origin = await publish(
        folder: draft,
        document: '<html>draft</html>',
      );
      addTearDown(origin.release);

      expect(origin.id, 'd-1234abcd');
      expect((await send(origin.url)).body, contains('draft'));
      final script = await send(origin.url.replace(path: '/main.js'));
      expect(script.status, HttpStatus.ok);
      expect(script.body, 'render();');
    });
  });

  group('the page path', () {
    test('a `./` spelling the manifest accepts is normalized', () async {
      // `PluginManifest._isSafeRelativeFile` accepts `./ui/index.html` — it is a
      // relative file — so a page that installs fine must also serve.
      final manifest = PluginManifest.fromJson(<String, Object?>{
        'schema': 1,
        'id': 'cpl-dot',
        'name': 'Dot',
        'description': 'test',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'ui': './ui/index.html',
        'capabilities': <String>['panel'],
      });
      expect(manifest.ui, './ui/index.html');

      final origin = await publish(
        folder: await plugin('cpl-dot', <String, String>{
          'ui/index.html': '<html></html>',
        }),
        document: 'composed',
        page: manifest.ui,
      );
      addTearDown(origin.release);

      expect(origin.url.path, '/ui/index.html');
      expect((await send(origin.url)).body, 'composed');
    });

    test('an empty segment is dropped, like a client would drop it', () async {
      final origin = await publish(
        folder: await plugin('cpl-one'),
        document: 'composed',
        page: 'ui//index.html',
      );
      addTearDown(origin.release);
      expect(origin.url.path, '/ui/index.html');
    });

    test('a page path that could leave the folder is a page error', () async {
      final folder = await plugin('cpl-one');
      for (final page in <String>[
        '/ui/index.html',
        '../ui/index.html',
        'ui/../../index.html',
        r'ui\index.html',
        'C:ui.html',
      ]) {
        await expectLater(
          origins.publish(folder: folder, document: 'x', page: page),
          throwsA(
            isA<PluginHostException>().having(
              (error) => error.detail ?? '',
              'detail',
              contains('not a safe path'),
            ),
          ),
          reason: page,
        );
      }
    });
  });

  group('no channel between two plugin pages', () {
    test('the origin is not cross-origin isolated and sets no cookie', () async {
      final origin = await publish(
        folder: await plugin('cpl-one'),
        document: 'page',
      );
      addTearDown(origin.release);

      final answer = await send(origin.url);
      // `crossOriginIsolated` needs both COOP and COEP. With neither,
      // `SharedArrayBuffer` does not exist and `Atomics.waitAsync` has nothing
      // to wait on, so two pages cannot share memory through this origin.
      expect(answer.headers['cross-origin-opener-policy'], isNull);
      expect(answer.headers['cross-origin-embedder-policy'], isNull);
      // And the server never plants the value a cookie would carry.
      expect(answer.headers['set-cookie'], isNull);
      // No CORS header: one plugin's files are unreadable from another origin.
      expect(answer.headers['access-control-allow-origin'], isNull);
    });
  });

  test('no plugin page is injected with loadData any more', () {
    // `loadData` is what gave a page an opaque origin, which is the whole reason
    // the origins exist. The in-app browser's own `loadHtml` is a different
    // surface — a rendered preview, not a plugin page — and keeps its path.
    const folders = <String>[
      'lib/core/services/plugins',
      'lib/features/plugins',
    ];
    final offenders = <String>[];
    for (final folder in folders) {
      for (final entity in Directory(folder).listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        if (entity.readAsStringSync().contains('loadData(')) {
          offenders.add(entity.path);
        }
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'a plugin page is navigated to, never injected',
    );
  });
}
