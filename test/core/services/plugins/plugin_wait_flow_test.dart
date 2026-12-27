import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The host half of "a page answers the call it is showing" (round A11g).
///
/// The device failure this covers was *not* here — the page read the bridge's
/// reply as an envelope it had already been unwrapped from
/// (`tool/plugins/othello_page_test.mjs` pins that). What this file pins is the
/// other half the lead asked about: two waits in one conversation must each be
/// answered by the call the page is currently showing, and a page's answer must
/// never land on the previous call.
final class FakeWebView implements PluginWebView {
  final documents = <String>[];
  final scripts = <String>[];

  Future<Object?> Function(Object? message)? _handler;

  Future<Object?> reply(Map<String, Object?> payload) =>
      _handler!(<String, Object?>{
        'kind': 'call',
        'op': 'tool.reply',
        'payload': <String, Object?>{'payload': payload},
      });

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
  }

  @override
  Future<void> loadDocument({
    required String html,
    required Directory folder,
    required String page,
  }) async {
    documents.add(html);
  }

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {
    scripts.add(script);
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  final replies = PluginToolReplies.instance;

  setUp(() => replies.cancelAll(reason: 'test reset'));
  tearDown(() => replies.cancelAll(reason: 'test reset'));

  test('two waits in one conversation answer their own calls, in order', () async {
    final root = await Directory.systemTemp.createTemp('wait_flow_test');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final catalogRoot = Directory(p.join(root.path, 'plugins'));
    final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-wait'));
    await pluginDir.create(recursive: true);
    await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-wait',
        'name': 'Wait',
        'description': 'test',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'ui': 'ui/index.html',
        'capabilities': <String>['storage', 'workspace'],
      }),
    );
    await File(p.join(pluginDir.path, 'main.js')).writeAsString('var ok = 1;');
    await Directory(p.join(pluginDir.path, 'ui')).create();
    await File(p.join(pluginDir.path, 'ui', 'index.html')).writeAsString(
      '<!doctype html><html><body><p id="root"></p></body></html>',
    );

    final view = FakeWebView();
    final client = PluginWebClient(
      catalog: PluginCatalog(directory: catalogRoot),
      storeRoot: (_) => p.join(root.path, 'store'),
      mountView: (_) async => view,
    );
    final key = PluginRuntimeKey.conversation('cpl-wait', 'conv-1');

    PluginPageContext context(String callId, int step) => PluginPageContext(
      conversationId: 'conv-1',
      conversationTitle: '周末下棋',
      callId: callId,
      messageIndex: 1,
      params: <String, Object?>{'step': step},
      locale: 'zh-CN',
    );

    // The first wait: the page is opened for call-1, and the handler pushes the
    // snapshot right after opening it.
    await client.prepareInstance(key, context: context('call-1', 1));
    expect(view.documents, hasLength(1));
    await client.pushResult(
      key,
      conversationId: 'conv-1',
      callId: 'call-1',
      params: <String, Object?>{'step': 1, 'turn': 'white'},
    );
    final first = replies.wait(
      conversationId: 'conv-1',
      callId: 'call-1',
      pluginId: 'cpl-wait',
    );
    final firstAnswer = await view.reply(<String, Object?>{
      'move': 'd3',
      'step': 1,
    });
    expect((firstAnswer! as Map)['ok'], isTrue);
    expect(await first, {'move': 'd3', 'step': 1});

    // The model plays: a result pushed to the same page, no call blocking.
    await client.pushResult(
      key,
      conversationId: 'conv-1',
      callId: 'call-2',
      params: <String, Object?>{'step': 2, 'turn': 'white'},
    );

    // The second wait on the same conversation. The tab is already there, so the
    // desktop path focuses it and the push (not a new document) is what tells the
    // page which call it is answering now.
    await client.pushResult(
      key,
      conversationId: 'conv-1',
      callId: 'call-3',
      params: <String, Object?>{'step': 3, 'turn': 'white'},
    );
    expect(
      view.documents,
      hasLength(1),
      reason: 'a second wait must not reload the page it already shows',
    );
    final second = replies.wait(
      conversationId: 'conv-1',
      callId: 'call-3',
      pluginId: 'cpl-wait',
    );
    final secondAnswer = await view.reply(<String, Object?>{
      'move': 'e6',
      'step': 3,
    });
    expect(
      (secondAnswer! as Map)['ok'],
      isTrue,
      reason: 'the page answers the call it is showing, not the previous one',
    );
    expect(await second, {'move': 'e6', 'step': 3});
    expect(replies.pendingCount, 0);

    // A third answer to the call that already ended says so, so the page can
    // tell "already answered" from "nobody is waiting".
    final late = await view.reply(<String, Object?>{'move': 'a1'});
    expect((late! as Map)['ok'], isFalse);
    expect((late as Map)['error'], 'already answered');
  });

  test(
    'a reply from a page whose call is gone says nobody is waiting',
    () async {
      final root = await Directory.systemTemp.createTemp('wait_flow_gone');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-wait'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-wait',
          'name': 'Wait',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': <String>['storage'],
        }),
      );
      await File(
        p.join(pluginDir.path, 'main.js'),
      ).writeAsString('var ok = 1;');

      final view = FakeWebView();
      final client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
      final key = PluginRuntimeKey.conversation('cpl-wait', 'conv-1');
      await client.prepareInstance(
        key,
        context: const PluginPageContext(
          conversationId: 'conv-1',
          conversationTitle: '',
          callId: 'call-9',
          messageIndex: 1,
          params: <String, Object?>{},
          locale: 'zh-CN',
        ),
      );

      final answer = await view.reply(<String, Object?>{'move': 'd3'});
      expect((answer! as Map)['ok'], isFalse);
      expect((answer as Map)['error'], 'no call is waiting here');
    },
  );
}
