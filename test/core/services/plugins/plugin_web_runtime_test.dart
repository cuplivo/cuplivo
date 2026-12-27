import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_capability_gate.dart';
import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_bridge.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_sandbox.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A WebView that is not a browser: it records what the host ran and lets the
/// test answer as the page would.
final class FakeWebView implements PluginWebView {
  final scripts = <String>[];
  final documents = <String>[];
  bool disposed = false;

  Future<Object?> Function(Object? message)? _handler;

  /// Runs when the runtime asks the page for a render.
  void Function(String script)? onEvaluate;

  /// Stands in for the page's own code calling `cuplivo.*`.
  Future<Object?> callFromPage(Object? message) {
    return _handler!(message);
  }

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
    onEvaluate?.call(script);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

PluginManifest manifestWith(List<String> capabilities) =>
    PluginManifest.fromJson(<String, Object?>{
      'schema': 1,
      'id': 'cpl-web',
      'name': 'Web',
      'description': 'test',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      'capabilities': capabilities,
    });

void main() {
  late Directory root;
  late FakeWebView view;
  late PluginCapabilityGate gate;
  late PluginWebRuntime runtime;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('web_runtime_test');
    view = FakeWebView();
    gate = PluginCapabilityGate(
      pluginId: 'cpl-web',
      manifest: manifestWith(<String>['storage']),
      store: PluginDataStore(root: p.join(root.path, 'data')),
    );
    runtime = PluginWebRuntime(
      pluginId: 'cpl-web',
      manifest: manifestWith(<String>['storage']),
      gate: gate,
      view: view,
      timeout: const Duration(seconds: 5),
    );
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('loading hands the document over and runs nothing in it', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );
    expect(view.documents, hasLength(1));
    // The shim travels inside the document; evaluating it afterwards used to
    // land in the previous one and vanish with it.
    expect(view.scripts, isEmpty);
  });

  test(
    'a tool call returns the page JSON, and a missing handler is an error',
    () async {
      await runtime.load(
        html: '<html></html>',
        folder: Directory('/tmp/plugin'),
        page: '',
      );
      view.onEvaluate = (script) {
        if (!script.contains('cuplivo.toolReply')) return;
        final token = RegExp(
          r'var token = "([^"]+)"',
        ).firstMatch(script)!.group(1)!;
        unawaited(
          view.callFromPage(<String, Object?>{
            'kind': 'call',
            'op': 'tool.reply',
            'payload': <String, Object?>{
              'token': token,
              'payload': <String, Object?>{
                'ok': true,
                'value': {'black': 34, 'white': 30, 'turn': 'black'},
              },
            },
          }),
        );
      };
      expect(await runtime.invokeTool('board', const {}), {
        'black': 34,
        'white': 30,
        'turn': 'black',
      });

      view.onEvaluate = (script) {
        if (!script.contains('cuplivo.toolReply')) return;
        final token = RegExp(
          r'var token = "([^"]+)"',
        ).firstMatch(script)!.group(1)!;
        unawaited(
          view.callFromPage(<String, Object?>{
            'kind': 'call',
            'op': 'tool.reply',
            'payload': <String, Object?>{
              'token': token,
              'payload': <String, Object?>{
                'ok': false,
                'missing': true,
                'error': 'The plugin does not implement tool "board".',
              },
            },
          }),
        );
      };
      await expectLater(
        runtime.invokeTool('board', const {}),
        throwsA(
          isA<PluginHostException>().having(
            (error) => error.toString(),
            'message',
            contains('does not implement'),
          ),
        ),
      );
    },
  );

  test(
    'a tool call that never answers times out with a readable error',
    () async {
      final timed = PluginWebRuntime(
        pluginId: 'cpl-web',
        manifest: manifestWith(<String>['storage']),
        gate: gate,
        view: view,
        timeout: const Duration(milliseconds: 40),
      );
      await timed.load(
        html: '<html></html>',
        folder: Directory('/tmp/plugin'),
        page: '',
      );
      await expectLater(
        timed.invokeTool('board', const {}),
        throwsA(
          isA<PluginHostException>().having(
            (error) => error.toString(),
            'message',
            contains('did not answer tool'),
          ),
        ),
      );
    },
  );

  test('a theme update never reloads the page', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );
    expect(view.documents, hasLength(1));
    // The switch is one evaluate on the document that is already there. If it
    // ever went through `loadDocument`, the page would lose everything the user
    // built up in it — which is what U-Panel-Surface exists to prevent.
    await view.evaluate(
      PluginSandbox.themeScript(const <String, String>{'--cpl-bg': '#ffffff'}),
    );
    expect(view.documents, hasLength(1));
    expect(view.scripts.single, contains('cpl-theme'));
  });

  test('a dead page reads as a host error, not a platform one', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );
    // A disposed platform view answers the channel with MissingPluginException.
    // Nothing above this layer can use that, and a plugin whose page went away
    // must not put a platform name on screen.
    view.onEvaluate = (_) => throw MissingPluginException('no view');
    await expectLater(
      runtime.render(slot: 'chat.footer', inputs: const <String, Object?>{}),
      throwsA(
        isA<PluginHostException>().having(
          (error) => error.toString(),
          'message',
          contains('could not be asked to draw'),
        ),
      ),
    );
  });

  test('a render is a round trip that returns the source', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );

    // Answer the way a page would: post the tree back over the handler.
    view.onEvaluate = (script) {
      if (!script.startsWith('__cuplivo.render')) return;
      final id = int.parse(
        RegExp(r'__cuplivo\.render\((\d+)').firstMatch(script)!.group(1)!,
      );
      unawaited(
        view.callFromPage(<String, Object?>{
          'kind': 'rendered',
          'id': id,
          'message': <String, Object?>{
            'ok': true,
            'source': 'root = Text(text="today 125 tok")',
          },
        }),
      );
    };

    final source = await runtime.render(
      slot: 'chat.footer',
      inputs: const <String, Object?>{},
    );
    expect(source, contains('today 125 tok'));
    expect(source, startsWith('root = '), reason: 'GenUI source, not JSON');
  });

  test(
    'a page that never answers fails the render, it does not hang',
    () async {
      await runtime.load(
        html: '<html></html>',
        folder: Directory('/tmp/plugin'),
        page: '',
      );
      view.onEvaluate = (_) {}; // silence

      await expectLater(
        PluginWebRuntime(
          pluginId: 'cpl-web',
          manifest: manifestWith(const <String>[]),
          gate: gate,
          view: view,
          timeout: const Duration(milliseconds: 120),
        ).render(slot: 'chat.footer', inputs: const <String, Object?>{}),
        throwsA(isA<PluginHostException>()),
        reason: 'silence is a failure the owner answers by restarting the view',
      );
    },
  );

  test('a host call from the page is answered through the gate', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );

    final answer = await view.callFromPage(<String, Object?>{
      'kind': 'call',
      'op': 'store',
      'payload': <String, Object?>{'op': 'set', 'key': 'n', 'value': 41},
    });

    // The handler's return value is what the page's promise resolves with.
    expect((answer! as Map)['ok'], isTrue);
    final store = PluginDataStore(root: p.join(root.path, 'data'));
    expect(await store.read('n'), 41);
  });

  test('a page with no browser store reads and writes cuplivo.store', () async {
    // What a page does after the shim turned `window.localStorage` into
    // `undefined`: it falls back to the host call, which is per plugin folder
    // and gated by the `storage` grant.
    await runtime.load(
      html: PluginSandbox.document(
        page: '<html><body></body></html>',
        shimSource: pluginWebShim,
        entrySource: '',
        policy: "default-src 'none'",
      ),
      folder: Directory('/tmp/plugin'),
      page: '',
    );
    expect(view.documents.single, contains("hide(window, 'localStorage')"));

    final write = await view.callFromPage(<String, Object?>{
      'kind': 'call',
      'op': 'store',
      'payload': <String, Object?>{'op': 'set', 'key': 'note', 'value': 'hi'},
    });
    expect((write! as Map)['ok'], isTrue);

    final read = await view.callFromPage(<String, Object?>{
      'kind': 'call',
      'op': 'store',
      'payload': <String, Object?>{'op': 'get', 'key': 'note'},
    });
    expect((read! as Map)['ok'], isTrue);
    expect((read as Map)['result'], 'hi');
  });

  test('an op the manifest never granted is refused, not executed', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );

    final answer = await view.callFromPage(<String, Object?>{
      'kind': 'call',
      'op': 'llm.generate',
      'payload': <String, Object?>{'prompt': 'hi', 'role': 'define'},
    });

    expect(
      (answer! as Map)['ok'],
      isFalse,
      reason: '`llm` is not among this manifest capabilities',
    );
  });

  test('garbage on the channel is dropped, not thrown at the page', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );
    expect(await view.callFromPage('not a message'), isNull);
    expect(await view.callFromPage(<String, Object?>{'kind': 'call'}), isNull);
  });

  test('the tool script carries the host context, empty when there is none', () {
    // The third argument is how a plugin learns which conversation it is in: its
    // store is per plugin, so per-conversation state needs the id here (round
    // A11k's sixth device run: one finished game answered in every chat).
    final withContext = invokeToolScript(
      token: 't',
      name: 'wait',
      args: const <String, Object?>{'line': 'hi'},
      context: const <String, Object?>{
        'conversationId': 'conv-7',
        'callId': 'call-1',
        'locale': 'zh-CN',
      },
    );
    expect(withContext, contains('"conversationId":"conv-7"'));
    expect(withContext, contains('"callId":"call-1"'));
    expect(withContext, contains('handler(name, args, ctx)'));

    final without = invokeToolScript(
      token: 't',
      name: 'wait',
      args: const <String, Object?>{},
    );
    expect(without, contains('ctx = {}'));
  });

  test('invokeTool passes the conversation through to the page', () async {
    await runtime.load(
      html: '<html></html>',
      folder: Directory('/tmp/plugin'),
      page: '',
    );
    String? script;
    view.onEvaluate = (ran) {
      if (!ran.contains('cuplivoTool')) return;
      script = ran;
      final token = RegExp(r'var token = "([^"]+)"').firstMatch(ran)!.group(1)!;
      unawaited(
        view.callFromPage(<String, Object?>{
          'kind': 'call',
          'op': 'tool.reply',
          'payload': <String, Object?>{
            'token': token,
            // What `invokeToolScript` posts back: the handler's answer wrapped
            // in the runtime's own envelope.
            'payload': <String, Object?>{
              'ok': true,
              'value': <String, Object?>{'ok': true, 'board': <String>[]},
            },
          },
        }),
      );
    };

    final result = await runtime.invokeTool(
      'wait',
      const <String, Object?>{'line': 'hi'},
      context: const <String, Object?>{
        'conversationId': 'conv-9',
        'callId': 'call-3',
        'locale': 'en',
      },
    );

    expect(result['ok'], isTrue);
    expect(script, isNotNull);
    expect(script, contains('"conversationId":"conv-9"'));
    expect(script, contains('"callId":"call-3"'));
  });
}
