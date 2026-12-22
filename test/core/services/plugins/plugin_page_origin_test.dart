import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_origin.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:path/path.dart' as p;

import 'package:flutter_test/flutter_test.dart';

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
/// canonicalizes a path before it puts it on the wire, so the guards that matter
/// most can only be shown with a socket. This is what a hostile page would send.
Future<Answer> sendRaw(int port, String target, {String method = 'GET'}) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    socket.write(
      '$method $target HTTP/1.1\r\n'
      'Host: 127.0.0.1\r\n'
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
  late PluginPageOrigin origin;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo-plugin-origin-');
    plugins = await Directory(
      p.join(root.path, 'plugins'),
    ).create(recursive: true);
    drafts = Directory(p.join(plugins.path, '.drafts'));
    origin = PluginPageOrigin.start(pluginsRoot: plugins, draftsRoot: drafts);
  });

  tearDown(() async {
    await PluginPageOrigin.close();
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // The listener is closed; a held file handle on Windows is not this
      // test's subject.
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

  group('what a request may read', () {
    test('a file inside the plugin folder is served', () async {
      final folder = await plugin('cpl-one', <String, String>{
        'main.js': 'render();',
      });
      final url = await origin.publish(
        folder: folder,
        document: '<html>page</html>',
      );

      final answer = await send(url.replace(path: '/plugins/cpl-one/main.js'));
      expect(answer.status, HttpStatus.ok);
      expect(answer.body, 'render();');
      expect(answer.mimeType, 'text/javascript');
      expect(answer.cacheControl, 'no-store');
    });

    test('the composed document is served at the plugin path', () async {
      final folder = await plugin('cpl-one');
      final url = await origin.publish(
        folder: folder,
        document: '<html><body>composed</body></html>',
      );

      expect(url.path, '/plugins/cpl-one/__page__.html');
      final answer = await send(url);
      expect(answer.status, HttpStatus.ok);
      expect(answer.body, contains('composed'));
      expect(answer.mimeType, 'text/html');
      // A reload must never hand the engine a stale composition.
      expect(answer.cacheControl, 'no-store');
    });

    test('an unknown plugin is a 404, never a guess', () async {
      final folder = await plugin('cpl-one');
      final url = await origin.publish(folder: folder, document: 'page');

      final answer = await send(url.replace(path: '/plugins/ghost/main.js'));
      expect(answer.status, HttpStatus.notFound);
      expect(
        (await send(url.replace(path: '/plugins/ghost/__page__.html'))).status,
        HttpStatus.notFound,
      );
    });

    test('nothing is served before a plugin published a document', () async {
      await plugin('cpl-one', <String, String>{'main.js': 'render();'});
      // The id exists on disk, but this origin has no page for it: a folder is
      // not a public directory, a published document is.
      final folder = await plugin('cpl-two');
      final url = await origin.publish(folder: folder, document: 'page');

      final answer = await send(url.replace(path: '/plugins/cpl-one/main.js'));
      expect(answer.status, HttpStatus.notFound);
    });

    test('traversal cannot leave the plugin folder', () async {
      await File(p.join(root.path, 'secret.txt')).writeAsString('secret');
      final folder = await plugin('cpl-one', <String, String>{
        'main.js': 'render();',
      });
      final url = await origin.publish(folder: folder, document: 'page');

      for (final target in <String>[
        // A client removes these two before sending them; the server still
        // answers 404 because `../secret.txt` is not a plugin path segment.
        '/plugins/cpl-one/../secret.txt',
        '/plugins/cpl-one/%2e%2e/secret.txt',
        // These survive to the server, where one segment decodes to `..`.
        '/plugins/cpl-one/..%2Fsecret.txt',
        '/plugins/cpl-one/..%2F..%2Fsecret.txt',
        '/plugins/cpl-one/ui/..%2F..%2F..%2Fsecret.txt',
      ]) {
        final answer = await sendRaw(url.port, target);
        expect(answer.status, HttpStatus.notFound, reason: target);
        expect(answer.body, isNot(contains('secret')), reason: target);
      }
    });

    test('an absolute path is a 404, not a file system path', () async {
      final folder = await plugin('cpl-one');
      final url = await origin.publish(folder: folder, document: 'page');

      for (final target in <String>[
        '/plugins/cpl-one/%2Fetc%2Fpasswd',
        '/plugins/cpl-one/C%3A%2FWindows%2Fwin.ini',
        '/plugins/cpl-one//etc/passwd',
        '/plugins/cpl-one/plugin.json%3Astream',
      ]) {
        final answer = await sendRaw(url.port, target);
        expect(answer.status, HttpStatus.notFound, reason: target);
      }
    });

    test('an empty path and a directory are 404, never a listing', () async {
      final folder = await plugin('cpl-one', <String, String>{
        'ui/index.html': '<html></html>',
      });
      final url = await origin.publish(folder: folder, document: 'page');

      for (final path in <String>[
        '/plugins/cpl-one/',
        '/plugins/cpl-one',
        '/plugins/cpl-one/ui',
        '/plugins/cpl-one/ui/',
      ]) {
        final answer = await send(url.replace(path: path));
        expect(answer.status, HttpStatus.notFound, reason: path);
        expect(answer.body, isEmpty, reason: path);
      }
    });

    test('a method other than GET is refused', () async {
      final folder = await plugin('cpl-one', <String, String>{
        'main.js': 'render();',
      });
      final url = await origin.publish(folder: folder, document: 'page');

      for (final method in <String>['POST', 'PUT', 'DELETE', 'HEAD']) {
        final answer = await send(
          url.replace(path: '/plugins/cpl-one/main.js'),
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
      final url = await origin.publish(folder: folder, document: 'page');

      final answer = await send(
        url.replace(path: '/plugins/cpl-one/linked.txt'),
      );
      expect(answer.status, HttpStatus.notFound);
      expect(answer.body, isNot(contains('outside')));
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
      final folder = await plugin('cpl-one', files);
      final url = await origin.publish(folder: folder, document: 'page');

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
        final answer = await send(
          url.replace(path: '/plugins/cpl-one/${entry.key}'),
        );
        expect(answer.status, HttpStatus.ok, reason: entry.key);
        expect(answer.mimeType, entry.value, reason: entry.key);
      }
    });

    test('an unknown extension is bytes, not a guess', () async {
      final folder = await plugin('cpl-one', <String, String>{
        'thing.wasm': 'wasm',
        'no-extension': 'nothing',
      });
      final url = await origin.publish(folder: folder, document: 'page');

      for (final name in <String>['thing.wasm', 'no-extension']) {
        final answer = await send(url.replace(path: '/plugins/cpl-one/$name'));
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
      final url = await origin.publish(folder: folder, document: document);

      final answer = await send(url);
      expect(answer.status, HttpStatus.ok);
      // The three things the host composes: the policy, the shim and the page's
      // own markup (with the entry inlined at the end).
      expect(answer.body, contains('Content-Security-Policy'));
      expect(answer.body, contains("connect-src 'none'"));
      expect(answer.body, contains('<h1>panel</h1>'));
      expect(answer.body, contains('render()'));
      expect(answer.body, isNot(contains('src="main.js"')));
    });

    test('the newer composition is what a reload gets', () async {
      final folder = await plugin('cpl-one');
      final first = await origin.publish(folder: folder, document: 'first');
      final second = await origin.publish(folder: folder, document: 'second');

      expect(second, first, reason: 'one origin per plugin');
      final answer = await send(second);
      expect(answer.body, 'second');
    });
  });

  group('no channel between two plugin pages', () {
    test('the origin is not cross-origin isolated and sets no cookie', () async {
      final folder = await plugin('cpl-one');
      final url = await origin.publish(folder: folder, document: 'page');

      final answer = await send(url);
      // `crossOriginIsolated` needs both COOP and COEP. With neither,
      // `SharedArrayBuffer` does not exist and `Atomics.waitAsync` has nothing
      // to wait on, so two pages cannot share memory through this origin.
      expect(answer.headers['cross-origin-opener-policy'], isNull);
      expect(answer.headers['cross-origin-embedder-policy'], isNull);
      // And the server never plants the value a cookie would carry.
      expect(answer.headers['set-cookie'], isNull);
    });
  });

  group('which folders may be published', () {
    test('a folder outside every plugin root is refused', () async {
      final outside = await Directory(
        p.join(root.path, 'elsewhere'),
      ).create(recursive: true);
      await expectLater(
        origin.publish(folder: outside, document: 'page'),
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
        origin.publish(folder: nested, document: 'page'),
        throwsA(isA<PluginHostException>()),
      );
    });

    test('a creator draft is served under its own folder name', () async {
      final draft = await Directory(
        p.join(drafts.path, 'd-1234abcd'),
      ).create(recursive: true);
      await File(p.join(draft.path, 'main.js')).writeAsString('render();');

      final url = await origin.publish(
        folder: draft,
        document: '<html>draft</html>',
      );
      expect(url.path, '/plugins/d-1234abcd/__page__.html');

      expect((await send(url)).body, contains('draft'));
      final script = await send(
        url.replace(path: '/plugins/d-1234abcd/main.js'),
      );
      expect(script.status, HttpStatus.ok);
      expect(script.body, 'render();');
    });
  });

  test('one origin per process, however many pages ask', () async {
    final folder = await plugin('cpl-one');
    final first = await origin.publish(folder: folder, document: 'a');
    final second = await origin.publish(folder: folder, document: 'b');
    expect(identical(PluginPageOrigin.current, origin), isTrue);
    expect(second.origin, first.origin);
    // A second start reuses the running origin instead of binding another port.
    expect(
      PluginPageOrigin.start(pluginsRoot: plugins, draftsRoot: drafts),
      same(origin),
    );
  });

  test('no plugin page is injected with loadData any more', () {
    // `loadData` is what gave a page an opaque origin, which is the whole reason
    // the origin exists. The in-app browser's own `loadHtml` is a different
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
