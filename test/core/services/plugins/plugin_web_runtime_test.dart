import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_capability_gate.dart';
import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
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
    required String baseUrl,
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
    await runtime.load(html: '<html></html>', baseUrl: 'about:blank');
    expect(view.documents, hasLength(1));
    // The shim travels inside the document; evaluating it afterwards used to
    // land in the previous one and vanish with it.
    expect(view.scripts, isEmpty);
  });

  test('a theme update never reloads the page', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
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
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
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
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');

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
        throwsA(isA<PluginHostException>()),
        reason: 'silence is a failure the owner answers by restarting the view',
      );
    },
  );

  test('a host call from the page is answered through the gate', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');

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

  test('an op the manifest never granted is refused, not executed', () async {
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');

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
    await runtime.load(html: '<html></html>', baseUrl: 'file:///tmp/');
    expect(await view.callFromPage('not a message'), isNull);
    expect(await view.callFromPage(<String, Object?>{'kind': 'call'}), isNull);
  });
}
