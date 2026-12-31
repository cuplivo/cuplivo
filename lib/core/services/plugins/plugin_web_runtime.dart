import 'dart:async';
import 'dart:convert';

import 'plugin_capability_gate.dart';
import 'plugin_manifest.dart';
import 'plugin_renderer.dart';
import 'plugin_web_bridge.dart';

/// The cap on one one-shot `evaluate` — a result push, a panel notice, a theme
/// rewrite. A stalled page answers a platform call with nothing; without this,
/// a wait tool or a theme push would wait forever (#1170).
const Duration pluginEvaluateTimeout = Duration(seconds: 5);

/// The one engine surface the runtime needs, so the protocol can be tested
/// without a browser.
///
/// A real implementation is an `InAppWebView` plus its controller; a test
/// implementation records scripts and answers them.
abstract interface class PluginWebView {
  /// The page's questions and answers: one handler, one return value.
  ///
  /// Registered before the document loads — a page may call `cuplivo` from its
  /// top-level code, and a handler installed afterwards would miss it.
  void handleCalls(Future<Object?> Function(Object? message) handler);

  /// Loads the page. Called once per runtime: the document never changes, only
  /// its visibility does (round U-WebView-Instances).
  Future<void> loadDocument({required String html, required String baseUrl});

  /// Runs [script] in the page. Used to ask for a render; the source comes back
  /// over the handler, because a platform call cannot await a JS promise.
  Future<void> evaluate(String script);

  /// Completes when the document is in place and its scripts have run.
  /// Evaluating before this lands in the *previous* document.
  Future<void> get ready;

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
  var _nextTool = 1;
  final _tools = <String, Completer<Map<String, Object?>>>{};
  bool _loaded = false;

  /// Loads the plugin's page once. The shim goes in first so the page's own code
  /// already sees `cuplivo` when it starts.
  Future<void> load({required String html, required String baseUrl}) async {
    if (_loaded) return;
    view.handleCalls(_onMessage);
    await view.loadDocument(html: html, baseUrl: baseUrl);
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
      try {
        await view.ready.timeout(timeout);
      } on TimeoutException {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId was not ready within ${timeout.inSeconds}s',
        );
      }
      try {
        await view
            .evaluate(renderScript(id: id, slot: slot, inputs: inputs))
            .timeout(timeout);
      } on TimeoutException {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId did not take the render request within '
          '${timeout.inSeconds}s',
        );
      } catch (error) {
        // A view that was disposed under us answers the channel with
        // `MissingPluginException` (or a platform exception on the other
        // engines). Nothing above this layer can do anything with that, and a
        // disabled plugin must not surface a platform name in the interface.
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId could not be asked to draw "$slot": $error',
        );
      }
      final message = await completer.future.timeout(
        timeout,
        onTimeout: () => throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId did not draw "$slot" within ${timeout.inSeconds}s',
        ),
      );
      if (!message.ok) {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          message.error ?? 'render failed',
        );
      }
      // The page returns GenUI *source* — the same line-oriented text the model
      // emits — not a JSON tree. That keeps one language for both, and lets a
      // plugin use `$state`, `let` and the rest of it.
      return message.source ?? '';
    } finally {
      _renders.remove(id);
    }
  }

  /// Runs one of the page's tools and returns its structured JSON result.
  ///
  /// The page answers over a host call (`tool.reply`) instead of an evaluate
  /// result, so an async handler works on every engine. A missing handler or a
  /// non-object return is an error the model can read, never an empty object.
  Future<Map<String, Object?>> invokeTool(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> context = const <String, Object?>{},
  }) async {
    final token = 'tool-${_nextTool++}';
    final completer = Completer<Map<String, Object?>>();
    _tools[token] = completer;
    try {
      try {
        await view.ready.timeout(timeout);
      } on TimeoutException {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId was not ready within ${timeout.inSeconds}s',
        );
      }
      try {
        await view
            .evaluate(
              invokeToolScript(
                token: token,
                name: name,
                args: args,
                context: context,
              ),
            )
            .timeout(timeout);
      } on TimeoutException {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId did not take tool "$name" within '
          '${timeout.inSeconds}s',
        );
      } catch (error) {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId could not run tool "$name": $error',
        );
      }
      final response = await completer.future.timeout(
        timeout,
        onTimeout: () => throw PluginHostException(
          PluginHostErrorCode.failed,
          'plugin $pluginId did not answer tool "$name" within '
          '${timeout.inSeconds}s',
        ),
      );
      if (response['ok'] != true) {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          response['error']?.toString() ?? 'tool "$name" failed',
        );
      }
      final value = response['value'];
      Object? decoded = value;
      if (value is String) {
        try {
          decoded = jsonDecode(value);
        } on FormatException {
          decoded = null;
        }
      }
      if (decoded is! Map) {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'tool "$name" returned a non-object result',
        );
      }
      return Map<String, Object?>.from(decoded);
    } finally {
      _tools.remove(token);
    }
  }

  /// One message from the page. Every host call goes through the gate first; the
  /// page cannot reach an op the manifest did not grant, whatever its code says.
  ///
  /// The return value is what the platform hands back to JavaScript as the
  /// resolved value of its promise.
  Future<Object?> _onMessage(Object? raw) async {
    final message = PluginWebMessage.decode(raw);
    if (message == null) return null;
    if (message is PluginHostCallMessage &&
        message.op == 'tool.reply' &&
        (message.payload['token']?.toString() ?? '').isNotEmpty) {
      // A page answering one of *its own* tool invocations: the runtime holds
      // the completer, so this never reaches the gate. A reply with no token is
      // the other direction — a page finishing a call that is blocking on it —
      // and that one belongs to the gate (round A11g).
      final token = message.payload['token']!.toString();
      final response = message.payload['payload'];
      final completer = _tools[token];
      if (completer != null && !completer.isCompleted) {
        completer.complete(
          response is Map
              ? Map<String, Object?>.from(response)
              : <String, Object?>{'ok': false, 'error': 'malformed tool reply'},
        );
      }
      return <String, Object?>{'ok': true};
    }
    switch (message) {
      case PluginHostCallMessage():
        return gate.call(message.op, message.payload);
      case PluginRenderMessage():
        final completer = _renders[message.id];
        if (completer != null && !completer.isCompleted) {
          completer.complete(message);
        }
        return null;
    }
  }

  @override
  Future<void> dispose() => view.dispose();
}
