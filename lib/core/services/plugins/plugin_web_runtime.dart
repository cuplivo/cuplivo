import 'dart:async';
import 'dart:convert';

import 'plugin_capability_gate.dart';
import 'plugin_manifest.dart';
import 'plugin_runtime.dart';
import 'plugin_web_bridge.dart';

/// The one engine surface the runtime needs, so the protocol can be tested
/// without a browser.
///
/// A real implementation is a `WebViewController` (or `webview_windows`) plus a
/// JavaScript channel that forwards to [PluginWebRuntime.onMessage]; a test
/// implementation records scripts and answers them.
abstract interface class PluginWebView {
  /// Loads the page. Called once per runtime: the document never changes, only
  /// its visibility does (round U-WebView-Instances).
  Future<void> loadDocument({required String html, required String baseUrl});

  /// Runs [script] in the page. The result is ignored for bridge traffic — the
  /// page answers over the channel — but it is the return value for a page that
  /// chooses to use one.
  Future<void> evaluate(String script);

  Future<void> dispose();
}

/// One plugin's JavaScript, and the bridge that keeps it inside the host's rules.
///
/// A render is a round trip with a deadline: ask the page to draw a slot, wait
/// for the tree, and treat silence as a failure that the owner answers by
/// throwing the whole view away. There is no way to interrupt JavaScript — the
/// view is the only unit that can be killed — so a timeout here is a restart,
/// not a pause.
class PluginWebRuntime implements DisposableRuntime {
  PluginWebRuntime({
    required this.pluginId,
    required this.manifest,
    required this.gate,
    required this.view,
    this.timeout = const Duration(seconds: 20),
  });

  final String pluginId;
  final PluginManifest manifest;
  final PluginCapabilityGate gate;
  final PluginWebView view;
  final Duration timeout;

  var _nextRender = 1;
  final _renders = <int, Completer<PluginRenderMessage>>{};
  bool _loaded = false;

  /// Loads the plugin's page once. The shim goes first so the page's own code
  /// already sees `cuplivo` when it starts.
  Future<void> load({required String html, required String baseUrl}) async {
    if (_loaded) return;
    await view.loadDocument(html: html, baseUrl: baseUrl);
    await view.evaluate(pluginWebShim);
    _loaded = true;
  }

  /// Asks the page to draw [slot] and returns the GenUI source it produced.
  Future<String> render({
    required String slot,
    required Map<String, Object?> inputs,
  }) async {
    final id = _nextRender++;
    final completer = Completer<PluginRenderMessage>();
    _renders[id] = completer;
    try {
      await view.evaluate(renderScript(id: id, slot: slot, inputs: inputs));
      final message = await completer.future.timeout(
        timeout,
        onTimeout: () => throw PluginRuntimeException(
          'plugin $pluginId did not draw "$slot" within ${timeout.inSeconds}s',
        ),
      );
      if (!message.ok) {
        throw PluginRuntimeException(message.error ?? 'render failed');
      }
      // The tree goes back through the same JSON the Lua kernel produced, so the
      // renderer keeps one input shape across both runtimes.
      return jsonEncode(message.tree);
    } finally {
      _renders.remove(id);
    }
  }

  /// One message from the page. Every host call goes through the gate first; the
  /// page cannot reach an op the manifest did not grant, whatever its code says.
  Future<void> onMessage(String raw) async {
    final message = PluginWebMessage.decode(raw);
    if (message == null) return;
    switch (message) {
      case PluginHostCallMessage():
        final answer = await gate.call(message.op, message.payload);
        await view.evaluate(answerScript(id: message.id, answer: answer));
      case PluginRenderMessage():
        final completer = _renders[message.id];
        if (completer != null && !completer.isCompleted) {
          completer.complete(message);
        }
    }
  }

  @override
  Future<void> dispose() => view.dispose();
}
