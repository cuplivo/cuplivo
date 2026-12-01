import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_capability_gate.dart';
import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A WebView that is not a browser: it records what the host ran and lets the
/// test answer as the page would.
final class FakeWebView implements PluginWebView {
  final scripts = <String>[];
  final documents = <String>[];
  bool disposed = false;

  /// Scripts the runtime asked for are answered here, in order.
  void Function(String script)? onEvaluate;

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    documents.add(html);
  }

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

  test('the shim is installed before the page runs', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
    expect(view.documents, hasLength(1));
    expect(view.scripts.single, contains('window.cuplivo'));
    expect(view.scripts.single, contains('__cuplivo ='));
    expect(view.scripts.single, contains('render: function'));
  });

  test('a render is a round trip that returns the tree', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');

    // Answer the way a page would: post the tree back over the channel.
    view.onEvaluate = (script) {
      if (!script.startsWith('__cuplivo.render')) return;
      final id = int.parse(
        RegExp(r'__cuplivo\.render\((\d+)').firstMatch(script)!.group(1)!,
      );
      unawaited(
        runtime.onMessage(
          jsonEncode(<String, Object?>{
            'kind': 'rendered',
            'id': id,
            'ok': true,
            'message': <String, Object?>{
              'tree': <String, Object?>{
                'type': 'Text',
                'text': 'today 125 tok',
              },
            },
          }),
        ),
      );
    };

    final source = await runtime.render(
      slot: 'chat.footer',
      inputs: const <String, Object?>{},
    );
    expect(source, contains('"today 125 tok"'));
  });

  test(
    'a page that never answers fails the render, it does not hang',
    () async {
      await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
      view.onEvaluate = (_) {}; // silence

      await expectLater(
        PluginWebRuntime(
          pluginId: 'cpl-web',
          manifest: manifestWith(const <String>[]),
          gate: gate,
          view: view,
          timeout: const Duration(milliseconds: 120),
        ).render(slot: 'chat.footer', inputs: const <String, Object?>{}),
        throwsA(isA<PluginRuntimeException>()),
        reason: 'silence is a failure the owner answers by restarting the view',
      );
    },
  );

  test('a host call from the page goes through the gate', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
    view.onEvaluate = (_) {};

    await runtime.onMessage(
      jsonEncode(<String, Object?>{
        'kind': 'call',
        'id': 7,
        'op': 'store',
        'payload': <String, Object?>{'op': 'set', 'key': 'n', 'value': 41},
      }),
    );

    // The answer went back to the page as one script, carrying the success.
    expect(
      view.scripts.last,
      allOf(contains('__cuplivo.answer(7'), contains('true')),
    );
    final store = PluginDataStore(root: p.join(root.path, 'data'));
    expect(await store.read('n'), 41);
  });

  test('an op the manifest never granted is refused, not executed', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
    view.onEvaluate = (_) {};

    await runtime.onMessage(
      jsonEncode(<String, Object?>{
        'kind': 'call',
        'id': 9,
        'op': 'llm.generate',
        'payload': <String, Object?>{'prompt': 'hi', 'role': 'define'},
      }),
    );

    expect(
      view.scripts.last,
      allOf(contains('__cuplivo.answer(9'), contains('false')),
      reason: '`llm` is not among this manifest capabilities',
    );
  });

  test('garbage on the channel is dropped, not thrown at the page', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
    final before = view.scripts.length;
    await runtime.onMessage('not json');
    await runtime.onMessage(jsonEncode(<String, Object?>{'kind': 'call'}));
    expect(view.scripts.length, before);
  });
}
