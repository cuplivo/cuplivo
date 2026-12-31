import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_events.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

PluginManifest manifest({
  String entry = 'main.js',
  String? ui,
  List<String> capabilities = const <String>[],
  List<String>? httpAllow,
}) => PluginManifest.fromJson(<String, Object?>{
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
  'capabilities': <String>[
    'storage',
    ...capabilities,
    if (ui != null) 'workspace',
  ],
  if (httpAllow != null) 'http': <String, Object?>{'allow': httpAllow},
});

/// A WebView that is not a browser: it records the document and lets the test
/// answer as the page would.
final class FakeWebView implements PluginWebView {
  final documents = <String>[];
  final scripts = <String>[];
  bool disposed = false;
  bool failBatches = false;

  /// A batch `evaluate` waits on this gate when set, so a test can overflow
  /// the queue while an earlier batch is still in flight.
  Completer<void>? holdBatch;

  Future<Object?> Function(Object? message)? _handler;
  void Function(String script)? onEvaluate;

  Future<Object?> callFromPage(Object? message) => _handler!(message);

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
  }

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    documents.add(html);
  }

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {
    if (failBatches && script.contains('__cuplivo.emitBatch')) {
      throw StateError('the page is stuck');
    }
    scripts.add(script);
    onEvaluate?.call(script);
    final hold = holdBatch;
    if (hold != null && script.contains('__cuplivo.emitBatch')) {
      await hold.future;
    }
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

/// A page whose render-evaluate call can be made to never return, like a
/// stalled WKWebView platform call. Event batches still evaluate.
final class _StallingView implements PluginWebView {
  Future<Object?> Function(Object? message)? _handler;
  bool stallRender = false;
  final scripts = <String>[];

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
  }

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {}

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {
    scripts.add(script);
    final match = RegExp(r'__cuplivo\.render\((\d+)').firstMatch(script);
    if (match == null) return;
    if (stallRender) {
      await Completer<void>().future;
    }
    unawaited(
      _handler!(<String, Object?>{
        'kind': 'rendered',
        'id': int.parse(match.group(1)!),
        'message': <String, Object?>{
          'ok': true,
          'source': 'root = Text(text="ok")',
        },
      }),
    );
  }

  @override
  Future<void> dispose() async {}
}

/// A page whose document never becomes ready.
final class _NotReadyView implements PluginWebView {
  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {}

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {}

  @override
  Future<void> get ready => Completer<void>().future;

  @override
  Future<void> evaluate(String script) async {}

  @override
  Future<void> dispose() async {}
}

/// A page whose document load never finishes.
final class _NeverLoadingView implements PluginWebView {
  bool disposed = false;

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {}

  @override
  Future<void> loadDocument({required String html, required String baseUrl}) =>
      Completer<void>().future;

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {}

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

/// The standard fake page answer: post the GenUI source back over the handler.
void answerWith(FakeWebView view, String source) {
  view.onEvaluate = (script) {
    final match = RegExp(r'__cuplivo\.render\((\d+)').firstMatch(script);
    if (match == null) return;
    unawaited(
      view.callFromPage(<String, Object?>{
        'kind': 'rendered',
        'id': int.parse(match.group(1)!),
        'message': <String, Object?>{'ok': true, 'source': source},
      }),
    );
  };
}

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

  test('one page per conversation, whatever call opened it', () {
    final first = PluginRuntimeKey.conversation('cpl-page', 'conv-1');
    expect(first, PluginRuntimeKey.conversation('cpl-page', 'conv-1'));
    expect(first.instanceId, 'conv:conv-1');
    expect(
      PluginRuntimeKey.conversation('cpl-page', 'conv-2'),
      isNot(first),
      reason: 'another conversation is another board',
    );
    expect(
      PluginRuntimeKey.plugin('cpl-page'),
      isNot(first),
      reason: 'the slot/panel instance is not the conversation page',
    );
  });

  test(
    'a new result pushes into the open page, once, without a reload',
    () async {
      final root = await Directory.systemTemp.createTemp('push_result_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-page'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-page',
          'name': 'Page',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['storage'],
        }),
      );
      await File(
        p.join(pluginDir.path, 'main.js'),
      ).writeAsString('var ready = true;');

      final view = FakeWebView();
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
      final key = PluginRuntimeKey.conversation('cpl-page', 'conv-1');

      // Nobody is looking: nothing is started, and there is no page to tell.
      expect(
        await client.pushResult(
          key,
          conversationId: 'conv-1',
          callId: 'call-1',
          params: const <String, Object?>{'black': 2},
        ),
        isFalse,
      );
      expect(view.scripts, isEmpty);

      await client.prepareInstance(key);
      expect(view.documents, hasLength(1));

      expect(
        await client.pushResult(
          key,
          conversationId: 'conv-1',
          callId: 'call-1',
          params: const <String, Object?>{'black': 2},
        ),
        isTrue,
      );
      final pushed = view.scripts
          .where((script) => script.contains('cuplivoResult'))
          .toList();
      expect(pushed, hasLength(1));
      expect(pushed.single, contains('"callId":"call-1"'));
      expect(pushed.single, contains('"black":2'));

      // A second result is a second push to the same page.
      expect(
        await client.pushResult(
          key,
          conversationId: 'conv-1',
          callId: 'call-2',
          params: const <String, Object?>{'black': 4},
        ),
        isTrue,
      );
      expect(
        view.scripts.where((script) => script.contains('cuplivoResult')),
        hasLength(2),
      );
      expect(
        view.documents,
        hasLength(1),
        reason: 'a push repaints the page in place; it never reloads it',
      );
    },
  );

  test(
    'a context refresh for the same call keeps the params already stored',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'refresh_context_test',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-page'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-page',
          'name': 'Page',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['storage'],
        }),
      );
      await File(
        p.join(pluginDir.path, 'main.js'),
      ).writeAsString('var ready = true;');

      final view = FakeWebView();
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
      addTearDown(client.dispose);
      final key = PluginRuntimeKey.conversation('cpl-page', 'conv-1');

      PluginPageContext context(String callId, Map<String, Object?> params) =>
          PluginPageContext(
            conversationId: 'conv-1',
            conversationTitle: 'Board',
            callId: callId,
            messageIndex: 1,
            params: params,
            locale: 'en',
          );
      Future<Map<String, Object?>> pageContext() async {
        final answer = await view.callFromPage(<String, Object?>{
          'kind': 'call',
          'op': 'context',
          'payload': <String, Object?>{},
        });
        return ((answer! as Map)['result'] as Map).cast<String, Object?>();
      }

      // The wait handler opens the page with the call's own snapshot.
      await client.prepareInstance(
        key,
        context: context('call-1', const <String, Object?>{
          'step': 1,
          'turn': 'white',
        }),
      );

      // The card has no result payload while the call is open, so opening the
      // page again prepares the same call with empty params (issue #1165).
      await client.prepareInstance(
        key,
        context: context('call-1', const <String, Object?>{}),
      );
      final kept = await pageContext();
      expect(kept['callId'], 'call-1');
      expect(kept['params'], <String, Object?>{'step': 1, 'turn': 'white'});

      // A different call with no result is a real context, not a refresh: there
      // is nothing of its own to keep.
      await client.prepareInstance(
        key,
        context: context('call-2', const <String, Object?>{}),
      );
      final next = await pageContext();
      expect(next['callId'], 'call-2');
      expect(next['params'], isEmpty);
    },
  );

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

  test(
    'a generated event is batched into one emitBatch for a live page',
    () async {
      final root = await Directory.systemTemp.createTemp('event_client_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-page'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-page',
          'name': 'Page',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['events', 'usage'],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"ok\\")"; }',
      );

      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
      await client.render('cpl-page');
      final event = PluginUsageEvent(
        at: DateTime(2026, 12, 13),
        providerId: 'deepseek',
        providerName: 'DeepSeek',
        modelId: 'deepseek-v3',
        modelName: 'DeepSeek V3',
        assistantId: 'a1',
        assistantName: '默认助手',
        conversationId: 'c1',
        conversationTitle: '周报草稿',
        inputTokens: 40,
        outputTokens: 20,
        cacheReadTokens: 60,
        cacheWriteTokens: 5,
        totalTokens: 125,
        userText: '写周报',
        assistantText: '好的',
      );

      expect(
        await client.deliverGenerated('cpl-page', event, withContent: false),
        isTrue,
      );
      await Future<void>.delayed(
        PluginWebClient.eventFlushDelay + const Duration(milliseconds: 150),
      );

      final batches = view.scripts
          .where((script) => script.contains('__cuplivo.emitBatch'))
          .toList();
      expect(batches, hasLength(1));
      expect(batches.single, contains('generated'));
      expect(batches.single, isNot(contains('content')));

      expect(
        await client.deliverGenerated('cpl-page', event, withContent: true),
        isTrue,
      );
      await Future<void>.delayed(
        PluginWebClient.eventFlushDelay + const Duration(milliseconds: 150),
      );
      final contentBatch = view.scripts
          .where((script) => script.contains('__cuplivo.emitBatch'))
          .last;
      expect(contentBatch, contains('content'));

      expect(
        await client.deliverGenerated('missing', event, withContent: false),
        isFalse,
      );
    },
  );

  test('two failed event batches stop the plugin runtime', () async {
    final root = await Directory.systemTemp.createTemp('event_failure_test');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalogRoot = Directory(p.join(root.path, 'plugins'));
    final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-page'));
    await pluginDir.create(recursive: true);
    await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-page',
        'name': 'Page',
        'description': 'test',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': ['events', 'usage'],
      }),
    );
    await File(p.join(pluginDir.path, 'main.js')).writeAsString(
      'function render() { return "root = Text(text=\\"ok\\")"; }',
    );

    final view = FakeWebView();
    answerWith(view, 'root = Text(text="ok")');
    final client = PluginWebClient(
      catalog: PluginCatalog(directory: catalogRoot),
      storeRoot: (_) => p.join(root.path, 'store'),
      mountView: (_) async => view,
    );
    await client.render('cpl-page');
    view.failBatches = true;
    final event = PluginUsageEvent(
      at: DateTime(2026, 12, 13),
      providerId: 'deepseek',
      providerName: 'DeepSeek',
      modelId: 'deepseek-v3',
      modelName: 'DeepSeek V3',
      assistantId: 'a1',
      assistantName: '默认助手',
      conversationId: 'c1',
      conversationTitle: '周报草稿',
      inputTokens: 1,
      outputTokens: 1,
      cacheReadTokens: 0,
      cacheWriteTokens: 0,
      totalTokens: 2,
    );

    expect(
      await client.deliverGenerated('cpl-page', event, withContent: false),
      isTrue,
    );
    await Future<void>.delayed(
      PluginWebClient.eventFlushDelay + const Duration(milliseconds: 150),
    );
    expect(client.isLive('cpl-page'), isTrue);

    expect(
      await client.deliverGenerated('cpl-page', event, withContent: false),
      isTrue,
    );
    await Future<void>.delayed(
      PluginWebClient.eventFlushDelay + const Duration(milliseconds: 150),
    );
    expect(client.isLive('cpl-page'), isFalse);
    expect(view.disposed, isTrue);
  });

  test(
    'a generated event settles only after its batch ran, for every live page',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'event_order_client_test',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-page'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-page',
          'name': 'Page',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['events', 'usage'],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"x\\")"; }',
      );

      final views = <PluginRuntimeKey, FakeWebView>{};
      final sawEvent = <PluginRuntimeKey, bool>{};
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (key) async {
          final view = FakeWebView();
          sawEvent[key] = false;
          view.onEvaluate = (script) {
            if (script.contains('__cuplivo.emitBatch')) {
              sawEvent[key] = true;
              return;
            }
            final match = RegExp(
              r'__cuplivo\.render\((\d+)',
            ).firstMatch(script);
            if (match == null) return;
            final source = sawEvent[key]!
                ? 'root = Text(text="after")'
                : 'root = Text(text="before")';
            unawaited(
              view.callFromPage(<String, Object?>{
                'kind': 'rendered',
                'id': int.parse(match.group(1)!),
                'message': <String, Object?>{'ok': true, 'source': source},
              }),
            );
          };
          views[key] = view;
          return view;
        },
      );
      addTearDown(client.dispose);
      final second = PluginRuntimeKey.conversation('cpl-page', 'conv-1');
      expect(await client.render('cpl-page'), contains('before'));
      await client.renderInstance(second);
      final event = PluginUsageEvent(
        at: DateTime(2026, 12, 13),
        providerId: 'deepseek',
        providerName: 'DeepSeek',
        modelId: 'deepseek-v3',
        modelName: 'DeepSeek V3',
        assistantId: 'a1',
        assistantName: '默认助手',
        conversationId: 'c1',
        conversationTitle: '周报草稿',
        inputTokens: 1,
        outputTokens: 1,
        cacheReadTokens: 0,
        cacheWriteTokens: 0,
        totalTokens: 2,
      );

      var settled = false;
      final delivery = client
          .deliverGenerated('cpl-page', event, withContent: false)
          .then((delivered) {
            settled = true;
            return delivered;
          });
      // The 500 ms batch window has not elapsed, so nothing has been evaluated
      // and no caller may be told the event is in.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(settled, isFalse);
      expect(sawEvent.values, everyElement(isFalse));

      expect(await delivery, isTrue);
      expect(sawEvent.values, everyElement(isTrue));
      expect(views, hasLength(2));
      for (final view in views.values) {
        expect(
          view.documents,
          hasLength(1),
          reason: 'no loadDocument for an event',
        );
      }

      // A render issued after the delivery sees what the handler changed.
      expect(await client.render('cpl-page'), contains('after'));
      final scripts = views[PluginRuntimeKey.plugin('cpl-page')]!.scripts;
      final emitted = scripts.lastIndexWhere(
        (script) => script.contains('__cuplivo.emitBatch'),
      );
      final rendered = scripts.lastIndexWhere(
        (script) => script.contains('__cuplivo.render'),
      );
      expect(emitted, lessThan(rendered));
    },
  );

  test(
    'a stalled render evaluate times out and releases the event queue',
    () async {
      final root = await Directory.systemTemp.createTemp('stalled_render_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-stall'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-stall',
          'name': 'Stall',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['events', 'usage'],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"ok\\")"; }',
      );

      final view = _StallingView();
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
        timeout: const Duration(milliseconds: 100),
      );
      addTearDown(client.dispose);
      await client.render('cpl-stall');
      view.stallRender = true;
      final stalled = client.render('cpl-stall');
      final stalledError = expectLater(
        stalled,
        throwsA(isA<PluginHostException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final event = PluginUsageEvent(
        at: DateTime(2026, 12, 13),
        providerId: 'deepseek',
        providerName: 'DeepSeek',
        modelId: 'deepseek-v3',
        modelName: 'DeepSeek V3',
        assistantId: null,
        assistantName: null,
        conversationId: 'c1',
        conversationTitle: 't',
        inputTokens: 1,
        outputTokens: 1,
        cacheReadTokens: 0,
        cacheWriteTokens: 0,
        totalTokens: 2,
      );
      // The render evaluate is stuck; without a bound on it the render never
      // ends, `_rendering` stays above zero and this future never settles.
      expect(
        await client
            .deliverGenerated('cpl-stall', event, withContent: false)
            .timeout(const Duration(seconds: 3)),
        isTrue,
      );
      expect(
        view.scripts.where((script) => script.contains('__cuplivo.emitBatch')),
        isNotEmpty,
      );
      await stalledError;
    },
  );

  test('a page that never becomes ready times out the render', () async {
    final root = await Directory.systemTemp.createTemp('not_ready_test');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalogRoot = Directory(p.join(root.path, 'plugins'));
    final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-notready'));
    await pluginDir.create(recursive: true);
    await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-notready',
        'name': 'Not ready',
        'description': 'test',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>[],
      }),
    );
    await File(p.join(pluginDir.path, 'main.js')).writeAsString(
      'function render() { return "root = Text(text=\\"ok\\")"; }',
    );
    final client = PluginWebClient(
      catalog: PluginCatalog(directory: catalogRoot),
      storeRoot: (_) => p.join(root.path, 'store'),
      mountView: (_) async => _NotReadyView(),
      timeout: const Duration(milliseconds: 100),
    );
    addTearDown(client.dispose);
    await expectLater(
      client.render('cpl-notready').timeout(const Duration(seconds: 2)),
      throwsA(isA<PluginHostException>()),
    );
  });

  test(
    'a page that never finishes loading fails within the timeout and does not block another plugin',
    () async {
      final root = await Directory.systemTemp.createTemp('never_loading_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      Future<void> writePlugin(String id) async {
        final dir = Directory(p.join(catalogRoot.path, id));
        await dir.create(recursive: true);
        await File(p.join(dir.path, 'plugin.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'schema': 1,
            'id': id,
            'name': id,
            'description': 'test',
            'version': '1.0.0',
            'api': 1,
            'runtime': 'js',
            'entry': 'main.js',
            'capabilities': <String>[],
          }),
        );
        await File(p.join(dir.path, 'main.js')).writeAsString(
          'function render() { return "root = Text(text=\\"ok\\")"; }',
        );
      }

      await writePlugin('cpl-hang');
      await writePlugin('cpl-ok');
      final hangView = _NeverLoadingView();
      final okView = FakeWebView();
      answerWith(okView, 'root = Text(text="ok")');
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (key) async =>
            key.pluginId == 'cpl-hang' ? hangView : okView,
        timeout: const Duration(milliseconds: 100),
      );
      addTearDown(client.dispose);

      // A loadDocument that never completes must fail this slot within the
      // timeout (not leave _pool.acquire pending forever) and clean its view.
      await expectLater(
        client.render('cpl-hang').timeout(const Duration(seconds: 2)),
        throwsA(isA<PluginHostException>()),
      );
      expect(hangView.disposed, isTrue);
      expect(client.runtimeFor('cpl-hang'), isNull);

      // A healthy plugin is unaffected by the failed creation.
      expect(await client.render('cpl-ok'), contains('ok'));
      expect(client.runtimeFor('cpl-ok'), isNotNull);
    },
  );

  test('an async event handler must invalidate after its await work', () async {
    final root = await Directory.systemTemp.createTemp('async_handler_test');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalogRoot = Directory(p.join(root.path, 'plugins'));
    final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-async'));
    await pluginDir.create(recursive: true);
    await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-async',
        'name': 'Async',
        'description': 'test',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': ['events', 'usage', 'footer', 'storage'],
        'contributes': {
          'slots': [
            {'slot': 'sidebar.footer'},
          ],
        },
      }),
    );
    await File(p.join(pluginDir.path, 'main.js')).writeAsString(
      'function render() { return "root = Text(text=\\"x\\")"; }',
    );

    final view = FakeWebView();
    var state = 'old';
    var asyncHandlerDone = false;
    var stateWhenInvalidated = '';
    final invalidated = <(String, String)>[];
    view.onEvaluate = (script) {
      if (script.contains('__cuplivo.emitBatch')) {
        // Mirrors an `async function (event) { await cuplivo.store(...);
        // await cuplivo.ui.invalidate(slot); }` handler: the shim calls it
        // without awaiting its promise, so evaluate returns before this runs.
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 30)).then((
            _,
          ) async {
            state = 'new';
            asyncHandlerDone = true;
            stateWhenInvalidated = state;
            await view.callFromPage(<String, Object?>{
              'kind': 'call',
              'op': 'ui',
              'payload': <String, Object?>{
                'action': 'invalidate',
                'slot': 'sidebar.footer',
              },
            });
          }),
        );
        return;
      }
      final match = RegExp(r'__cuplivo\.render\((\d+)').firstMatch(script);
      if (match == null) return;
      unawaited(
        view.callFromPage(<String, Object?>{
          'kind': 'rendered',
          'id': int.parse(match.group(1)!),
          'message': <String, Object?>{
            'ok': true,
            'source': 'root = Text(text="$state")',
          },
        }),
      );
    };
    final client = PluginWebClient(
      catalog: PluginCatalog(directory: catalogRoot),
      storeRoot: (_) => p.join(root.path, 'store'),
      mountView: (_) async => view,
      invalidateSlot: (pluginId, slot) => invalidated.add((pluginId, slot)),
    );
    addTearDown(client.dispose);
    expect(await client.render('cpl-async'), contains('old'));

    final event = PluginUsageEvent(
      at: DateTime(2026, 12, 13),
      providerId: 'deepseek',
      providerName: 'DeepSeek',
      modelId: 'deepseek-v3',
      modelName: 'DeepSeek V3',
      assistantId: null,
      assistantName: null,
      conversationId: 'c1',
      conversationTitle: 't',
      inputTokens: 1,
      outputTokens: 1,
      cacheReadTokens: 0,
      cacheWriteTokens: 0,
      totalTokens: 2,
    );
    expect(
      await client.deliverGenerated('cpl-async', event, withContent: false),
      isTrue,
    );
    // The host waited for evaluate, not for the async handler's promise.
    expect(asyncHandlerDone, isFalse);
    expect(state, 'old');
    expect(invalidated, isEmpty);

    final stopwatch = Stopwatch()..start();
    while (!asyncHandlerDone &&
        stopwatch.elapsed < const Duration(seconds: 2)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(asyncHandlerDone, isTrue);
    expect(stateWhenInvalidated, 'new');
    expect(invalidated, [('cpl-async', 'sidebar.footer')]);

    // The redraw triggered by the handler's invalidate now reads the state
    // it wrote after the await.
    expect(await client.render('cpl-async'), contains('new'));
  });

  test(
    'a draft whose page never finishes loading fails within its budget and is disposed',
    () async {
      final root = await Directory.systemTemp.createTemp('draft_load_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final manifest = PluginManifest.fromJson(<String, dynamic>{
        'schema': 1,
        'id': 'cpl-draft-load',
        'name': 'Draft load',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>[],
      });
      final hanging = _NeverLoadingView();
      final healthy = FakeWebView();
      answerWith(healthy, 'root = Text(text="ok")');
      var mountCalls = 0;
      final client = PluginWebClient(
        catalog: PluginCatalog(
          directory: Directory(p.join(root.path, 'plugins')),
        ),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async {
          mountCalls++;
          return mountCalls == 1 ? hanging : healthy;
        },
      );
      addTearDown(client.dispose);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .renderDraft(
              draftId: 'd-1234abcd',
              manifest: manifest,
              readFile: (relative) async => relative == 'main.js'
                  ? 'function render() { return "root = Text(text=\\"ok\\")"; }'
                  : null,
              baseUrl: 'file://${root.path}/',
              storeRoot: root,
              grantedCapabilities: const <String>{},
              timeout: const Duration(milliseconds: 50),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<PluginHostException>()),
      );
      expect(hanging.disposed, isTrue);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));

      // The failed try released its view and does not block the next draft.
      expect(
        await client
            .renderDraft(
              draftId: 'd-1234abcd',
              manifest: manifest,
              readFile: (relative) async => relative == 'main.js'
                  ? 'function render() { return "root = Text(text=\\"ok\\")"; }'
                  : null,
              baseUrl: 'file://${root.path}/',
              storeRoot: root,
              grantedCapabilities: const <String>{},
              timeout: const Duration(seconds: 2),
            )
            .timeout(const Duration(seconds: 3)),
        contains('ok'),
      );
    },
  );

  test(
    'a draft mount that lands after the deadline is dropped, and a later draft still mounts',
    () async {
      final root = await Directory.systemTemp.createTemp('draft_mount_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final late = FakeWebView();
      final healthy = FakeWebView();
      answerWith(healthy, 'root = Text(text="ok")');
      final lateMount = Completer<PluginWebView>();
      final dropped = <String>[];
      var mounts = 0;
      final client = PluginWebClient(
        catalog: PluginCatalog(
          directory: Directory(p.join(root.path, 'plugins')),
        ),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (key) {
          mounts++;
          return key.pluginId == 'draft:d-late'
              ? lateMount.future
              : Future<PluginWebView>.value(healthy);
        },
        unmountView: (key) {
          dropped.add(key.pluginId);
          if (key.pluginId == 'draft:d-late') late.disposed = true;
          if (key.pluginId == 'draft:d-ok') healthy.disposed = true;
        },
      );
      addTearDown(client.dispose);

      await expectLater(
        client
            .renderDraft(
              draftId: 'd-late',
              manifest: manifest(),
              readFile: files(<String, String>{'main.js': 'render()'}),
              baseUrl: 'file://${root.path}/',
              storeRoot: root,
              grantedCapabilities: const <String>{},
              timeout: const Duration(milliseconds: 30),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<PluginHostException>()),
      );
      // Timed out before the page arrived: nothing to drop yet.
      expect(dropped, isEmpty);
      lateMount.complete(late);
      final stopwatch = Stopwatch()..start();
      while (dropped.isEmpty &&
          stopwatch.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(dropped, ['draft:d-late']);
      expect(late.disposed, isTrue);
      expect(mounts, 1);

      // A normal draft afterwards mounts, draws and is dropped exactly once.
      final source = await client.renderDraft(
        draftId: 'd-ok',
        manifest: manifest(),
        readFile: files(<String, String>{
          'main.js':
              'function render() { return "root = Text(text=\\"ok\\")"; }',
        }),
        baseUrl: 'file://${root.path}/',
        storeRoot: root,
        grantedCapabilities: const <String>{},
        timeout: const Duration(seconds: 2),
      );
      expect(source, contains('ok'));
      expect(dropped, ['draft:d-late', 'draft:d-ok']);
      expect(healthy.disposed, isTrue);
    },
  );

  test(
    'a retry that joins a timed-out mount is not dropped under it',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'draft_mount_join_test',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final mount = Completer<PluginWebView>();
      final dropped = <String>[];
      var mounts = 0;
      final client = PluginWebClient(
        catalog: PluginCatalog(
          directory: Directory(p.join(root.path, 'plugins')),
        ),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) {
          mounts++;
          return mount.future;
        },
        unmountView: (key) {
          dropped.add(key.pluginId);
          view.disposed = true;
        },
      );
      addTearDown(client.dispose);

      Future<String> render(Duration timeout) => client.renderDraft(
        draftId: 'd-join',
        manifest: manifest(),
        readFile: files(<String, String>{
          'main.js':
              'function render() { return "root = Text(text=\\"ok\\")"; }',
        }),
        baseUrl: 'file://${root.path}/',
        storeRoot: root,
        grantedCapabilities: const <String>{},
        timeout: timeout,
      );

      await expectLater(
        render(
          const Duration(milliseconds: 30),
        ).timeout(const Duration(seconds: 2)),
        throwsA(isA<PluginHostException>()),
      );
      // The retry joins the still-pending mount instead of mounting a second
      // page, then gets the view when it arrives.
      final joined = render(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(mounts, 1);
      mount.complete(view);
      expect(await joined.timeout(const Duration(seconds: 2)), contains('ok'));
      expect(dropped, ['draft:d-join']);
      expect(view.disposed, isTrue);
    },
  );

  test(
    'an overflowed event waits for the next evaluate before settling',
    () async {
      final root = await Directory.systemTemp.createTemp('overflow_test');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-overflow'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-overflow',
          'name': 'Overflow',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['events', 'usage'],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"ok\\")"; }',
      );
      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
      addTearDown(client.dispose);
      await client.render('cpl-overflow');

      final event = PluginUsageEvent(
        at: DateTime(2026, 12, 13, 12),
        providerId: 'p',
        providerName: 'P',
        modelId: 'm',
        modelName: 'M',
        assistantId: null,
        assistantName: null,
        conversationId: 'c',
        conversationTitle: 'C',
        inputTokens: 1,
        outputTokens: 1,
        cacheReadTokens: 0,
        cacheWriteTokens: 0,
        totalTokens: 2,
      );
      final completed = <int>[];
      final deliveries = <Future<bool>>[];
      for (var i = 0; i < PluginWebClient.eventQueueLimit + 1; i++) {
        final index = i;
        deliveries.add(
          client
              .deliverGenerated('cpl-overflow', event, withContent: false)
              .then((delivered) {
                completed.add(index);
                return delivered;
              }),
        );
      }
      // The oldest event was dropped by the cap, but no evaluate has run yet.
      await Future<void>.delayed(Duration.zero);
      expect(completed, isEmpty);
      expect(
        view.scripts.where((script) => script.contains('__cuplivo.emitBatch')),
        isEmpty,
      );

      final stopwatch = Stopwatch()..start();
      while (!view.scripts.any(
            (script) => script.contains('__cuplivo.emitBatch'),
          ) &&
          stopwatch.elapsed < const Duration(seconds: 3)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        view.scripts.any((script) => script.contains('__cuplivo.emitBatch')),
        isTrue,
      );
      expect(
        await deliveries.first.timeout(const Duration(seconds: 2)),
        isTrue,
      );
      expect(completed, contains(0));

      await client.dispose();
      await Future.wait(deliveries).timeout(const Duration(seconds: 3));
    },
  );

  test(
    'an overflow while an earlier batch is in flight waits for a later evaluate',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'overflow_inflight_test',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-overflow'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-overflow',
          'name': 'Overflow',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['events', 'usage'],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"ok\\")"; }',
      );
      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
      addTearDown(client.dispose);
      await client.render('cpl-overflow');

      PluginUsageEvent eventFor(int index) => PluginUsageEvent(
        at: DateTime(2026, 12, 13, 12),
        providerId: 'p',
        providerName: 'P',
        modelId: 'm',
        modelName: 'M',
        assistantId: null,
        assistantName: null,
        conversationId: 'c',
        conversationTitle: 'event-$index',
        inputTokens: 1,
        outputTokens: 1,
        cacheReadTokens: 0,
        cacheWriteTokens: 0,
        totalTokens: 2,
      );
      final completed = <int>{};
      final deliveries = <Future<bool>>[];
      void deliver(int index) {
        deliveries.add(
          client
              .deliverGenerated(
                'cpl-overflow',
                eventFor(index),
                withContent: false,
              )
              .then((delivered) {
                completed.add(index);
                return delivered;
              }),
        );
      }

      // Make the first batch hang inside `evaluate`.
      view.holdBatch = Completer<void>();
      deliver(0);
      final stopwatch = Stopwatch()..start();
      while (!view.scripts.any((s) => s.contains('__cuplivo.emitBatch')) &&
          stopwatch.elapsed < const Duration(seconds: 3)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        view.scripts.any((s) => s.contains('__cuplivo.emitBatch')),
        isTrue,
      );
      expect(completed, isEmpty);

      // Queue enough new events to drop the oldest (event 1) while batch 0 is
      // still waiting for its evaluate to return.
      for (var i = 1; i <= PluginWebClient.eventQueueLimit + 1; i++) {
        deliver(i);
      }
      await Future<void>.delayed(Duration.zero);
      expect(completed, isEmpty);

      // Let the earlier in-flight batch finish. It does not carry event 1's
      // survivors, so the dropped waiter must stay pending.
      view.holdBatch!.complete();
      expect(await deliveries[0].timeout(const Duration(seconds: 2)), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(
        completed.contains(1),
        isFalse,
        reason:
            'a batch that was already in flight when the drop happened must '
            'not settle the dropped event',
      );
      expect(
        view.scripts.where((s) => s.contains('__cuplivo.emitBatch')).length,
        1,
      );

      // The following batch carries the surviving events; only after its
      // evaluate does the dropped waiter resolve.
      expect(await deliveries[1].timeout(const Duration(seconds: 3)), isTrue);
      expect(completed, contains(1));
      final batches = view.scripts
          .where((s) => s.contains('__cuplivo.emitBatch'))
          .toList();
      expect(batches.length, greaterThanOrEqualTo(2));
      expect(batches[0], isNot(contains('event-1')));
      expect(batches.skip(1).join(), contains('event-2'));

      await client.dispose();
      await Future.wait(deliveries).timeout(const Duration(seconds: 3));
    },
  );

  group('a creator draft', () {
    late Directory root;
    late Directory catalogRoot;
    late Directory storeRoot;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('draft_client_test');
      catalogRoot = Directory(p.join(root.path, 'plugins'));
      await catalogRoot.create(recursive: true);
      storeRoot = Directory(p.join(root.path, 'store'));
      await storeRoot.create(recursive: true);
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    PluginWebClient clientFor(
      FakeWebView view, {
      List<String>? mounted,
      List<String>? dropped,
    }) => PluginWebClient(
      catalog: PluginCatalog(directory: catalogRoot),
      storeRoot: (_) => storeRoot.path,
      mountView: (key) async {
        mounted?.add(key.id);
        return view;
      },
      unmountView: dropped == null
          ? null
          : (key) {
              dropped.add(key.id);
              view.disposed = true;
            },
    );

    test('runs without a network and the host drops the page', () async {
      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final mounted = <String>[];
      final dropped = <String>[];
      final client = clientFor(view, mounted: mounted, dropped: dropped);

      final source = await client.renderDraft(
        draftId: 'd-1234abcd',
        // The draft declares the network; the dry run still takes it away.
        manifest: manifest(
          capabilities: const ['http'],
          httpAllow: const ['*'],
        ),
        readFile: files(<String, String>{'main.js': 'render()'}),
        baseUrl: 'file:///drafts/d-1234abcd/',
        storeRoot: storeRoot,
        grantedCapabilities: const {'storage'},
      );

      expect(source, 'root = Text(text="ok")');
      expect(view.documents.single, contains("connect-src 'none'"));
      expect(mounted, ['plugin:draft:d-1234abcd:draft']);
      expect(dropped, ['plugin:draft:d-1234abcd:draft']);
      expect(view.disposed, isTrue);
    });

    test('a draft that never draws is killed at the deadline', () async {
      final view = FakeWebView();
      view.onEvaluate = (_) {}; // silence
      final dropped = <String>[];
      final client = clientFor(view, dropped: dropped);

      await expectLater(
        client.renderDraft(
          draftId: 'd-1234abcd',
          manifest: manifest(),
          readFile: files(<String, String>{'main.js': 'render()'}),
          baseUrl: 'file:///drafts/d-1234abcd/',
          storeRoot: storeRoot,
          grantedCapabilities: const {'storage'},
          timeout: const Duration(milliseconds: 80),
        ),
        throwsA(isA<PluginHostException>()),
      );

      // The kill, not just the wait: the page went away with the future.
      expect(dropped, ['plugin:draft:d-1234abcd:draft']);
      expect(view.disposed, isTrue);
    });

    test('a page draft is loaded, not asked for a slot', () async {
      final view = FakeWebView();
      final dropped = <String>[];
      final client = clientFor(view, dropped: dropped);

      final source = await client.renderDraft(
        draftId: 'd-1234abcd',
        manifest: manifest(ui: 'ui/index.html'),
        readFile: files(<String, String>{
          'main.js': 'var ready = true;',
          'ui/index.html': '<html><body><p>hi</p></body></html>',
        }),
        baseUrl: 'file:///drafts/d-1234abcd/',
        storeRoot: storeRoot,
        grantedCapabilities: const {'storage'},
      );

      expect(source, isEmpty);
      expect(view.scripts, isEmpty, reason: 'a page draws itself');
      expect(view.documents.single, contains('<p>hi</p>'));
      expect(dropped, ['plugin:draft:d-1234abcd:draft']);
    });

    test('a text-scale/theme update is one evaluate, not a reload', () async {
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-page'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-page',
          'name': 'Page',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': <String>['theme'],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"ok\\")"; }',
      );

      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final client = clientFor(view);
      await client.render('cpl-page');
      final scriptsBefore = view.scripts.length;
      expect(view.documents, hasLength(1));

      await client.updateTheme(<String, String>{
        '--cpl-bg': '#ffffff',
        '--cpl-text-scale': '1.250',
      });

      expect(view.documents, hasLength(1), reason: 'no loadDocument');
      expect(view.scripts, hasLength(scriptsBefore + 1));
      expect(view.scripts.last, contains('--cpl-text-scale:1.250'));
    });

    test('two instances of one plugin are independent', () async {
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-pair'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-pair',
          'name': 'Pair',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': <String>[],
        }),
      );
      await File(p.join(pluginDir.path, 'main.js')).writeAsString(
        'function render() { return "root = Text(text=\\"ok\\")"; }',
      );

      final views = <PluginRuntimeKey, FakeWebView>{};
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => storeRoot.path,
        mountView: (key) async {
          final view = FakeWebView();
          answerWith(view, 'root = Text(text="ok")');
          views[key] = view;
          return view;
        },
      );
      final first = PluginRuntimeKey(
        pluginId: 'cpl-pair',
        instanceId: 'message:m1',
      );
      final second = PluginRuntimeKey(
        pluginId: 'cpl-pair',
        instanceId: 'message:m2',
      );

      await client.renderInstance(first);
      await client.renderInstance(second);
      expect(views, hasLength(2));
      expect(views[first]!.documents, hasLength(1));
      expect(views[second]!.documents, hasLength(1));

      // Theme is a broadcast: both pages get one evaluate, neither reloads.
      final firstScripts = views[first]!.scripts.length;
      final secondScripts = views[second]!.scripts.length;
      await client.updateTheme(<String, String>{'--cpl-bg': '#ffffff'});
      expect(views[first]!.scripts, hasLength(firstScripts + 1));
      expect(views[second]!.scripts, hasLength(secondScripts + 1));
      expect(views[first]!.documents, hasLength(1));
      expect(views[second]!.documents, hasLength(1));

      // Panel visibility is instance-scoped: opening A must not evaluate B.
      final firstBefore = views[first]!.scripts.length;
      final secondBefore = views[second]!.scripts.length;
      await client.panelOpenedInstance(first);
      expect(views[first]!.scripts, hasLength(firstBefore + 1));
      expect(views[second]!.scripts, hasLength(secondBefore));

      // Closing A releases A only; B still renders without a reload.
      await client.stopInstance(first);
      expect(client.runtimeForKey(first), isNull);
      expect(client.runtimeForKey(second), isNotNull);
      expect(views[first]!.disposed, isTrue);
      expect(views[second]!.disposed, isFalse);
      final secondAfter = views[second]!.scripts.length;
      await client.renderInstance(second);
      expect(views[second]!.scripts.length, greaterThan(secondAfter));
      expect(views[second]!.documents, hasLength(1));
    });

    test(
      'a page released by leaving the panel mounts again on return',
      () async {
        final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-collapse'));
        await pluginDir.create(recursive: true);
        await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'schema': 1,
            'id': 'cpl-collapse',
            'name': 'Collapse',
            'description': 'test',
            'version': '1.0.0',
            'api': 1,
            'runtime': 'js',
            'entry': 'main.js',
            'capabilities': <String>[],
          }),
        );
        await File(p.join(pluginDir.path, 'main.js')).writeAsString(
          'function render() { return "root = Text(text=\\"ok\\")"; }',
        );

        final views = <FakeWebView>[];
        final client = PluginWebClient(
          catalog: PluginCatalog(directory: catalogRoot),
          storeRoot: (_) => storeRoot.path,
          mountView: (_) async {
            final view = FakeWebView();
            answerWith(view, 'root = Text(text="ok")');
            views.add(view);
            return view;
          },
        );
        final key = PluginRuntimeKey.conversation('cpl-collapse', 'conv-1');

        await client.prepareInstance(key);
        expect(client.runtimeForKey(key), isNotNull);
        expect(views, hasLength(1));
        expect(views.single.documents, hasLength(1));

        // What collapsing the side panel does: the page is not kept alive behind
        // a hidden panel. The engine goes, and so does the page view.
        await client.stopInstance(key);
        expect(
          client.runtimeForKey(key),
          isNull,
          reason: 'released, not parked',
        );
        expect(views.single.disposed, isTrue);

        // Coming back mounts exactly one new page; nothing is duplicated.
        await client.prepareInstance(key);
        expect(client.runtimeForKey(key), isNotNull);
        expect(views, hasLength(2));
        expect(views.last.documents, hasLength(1));
      },
    );

    test('a capability the dry run did not grant is refused', () async {
      final view = FakeWebView();
      answerWith(view, 'root = Text(text="ok")');
      final client = clientFor(view, dropped: <String>[]);

      await client.renderDraft(
        draftId: 'd-1234abcd',
        manifest: manifest(capabilities: const ['theme']),
        readFile: files(<String, String>{'main.js': 'render()'}),
        baseUrl: 'file:///drafts/d-1234abcd/',
        storeRoot: storeRoot,
        grantedCapabilities: const {'storage'},
      );

      final answer = await view.callFromPage(<String, Object?>{
        'kind': 'call',
        'op': 'theme.apply',
        'payload': <String, Object?>{'tokens': <String, Object?>{}},
      });
      final map = answer! as Map;
      expect(map['ok'], isFalse);
      expect(
        (map['error'] ?? '').toString(),
        contains('not granted in a dry run'),
      );
    });
  });
}
