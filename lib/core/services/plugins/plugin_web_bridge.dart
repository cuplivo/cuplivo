import 'dart:convert';

/// The JavaScript every plugin page gets before its own code runs.
///
/// One constant for every plugin, versioned by [shimVersion]: the page must not
/// be able to choose its own protocol, and a change here is the only way the
/// wire shape moves.
///
/// The shim does three things and nothing else:
///
/// - exposes `cuplivo.*` as promises over one string channel (`CuplivoBridge`),
/// - answers `__cuplivo.render(id, slot, inputsJson)` by calling the page's own
///   `render(slot, inputs)` and posting the tree back,
/// - keeps a call id so a reply can be matched to the call that asked.
///
/// It deliberately has no network, no storage and no DOM helpers: those are host
/// calls (`cuplivo.store`, `cuplivo.http`), and every one of them passes the
/// capability gate on the Dart side. A page that overwrites `window.cuplivo`
/// only breaks itself — the host never trusts what the page sends back.
const int shimVersion = 1;

const String pluginWebShim = r'''
(function () {
  if (window.__cuplivo) return;
  var pending = new Map();
  var nextId = 1;

  function post(message) {
    if (window.CuplivoBridge && window.CuplivoBridge.postMessage) {
      window.CuplivoBridge.postMessage(JSON.stringify(message));
    }
  }

  function call(op, payload) {
    var id = nextId++;
    return new Promise(function (resolve, reject) {
      pending.set(id, { resolve: resolve, reject: reject });
      post({ kind: 'call', id: id, op: op, payload: payload === undefined ? null : payload });
    });
  }

  var api = {
    log: function (message) { return call('log', { message: String(message) }); },
    store: function (op, key, value) {
      return call('store', { op: op, key: key, value: value });
    },
    http: function (url, options) { return call('http', { url: url, options: options || {} }); },
    clock: function () { return call('clock', {}); },
    llm: function (prompt, role) { return call('llm.generate', { prompt: prompt, role: role }); },
    providers: function (op) { return call('providers.list', { op: op }); },
    usage: function () { return call('usage.summary', {}); }
  };

  window.cuplivo = api;
  window.__cuplivo = {
    version: 1,
    // Dart → JS: run the page's own render and post the tree back.
    render: function (id, slot, inputsJson) {
      var inputs = {};
      try { inputs = JSON.parse(inputsJson || '{}'); } catch (e) { inputs = {}; }
      var send = function (message) { post({ kind: 'rendered', id: id, message: message }); };
      try {
        if (typeof window.render !== 'function') {
          send({ ok: false, error: 'this plugin has no render() function' });
          return;
        }
        var tree = window.render(slot, inputs);
        if (!tree) {
          send({ ok: false, error: 'render() returned nothing' });
          return;
        }
        send({ ok: true, tree: tree });
      } catch (error) {
        send({ ok: false, error: String(error && error.message ? error.message : error) });
      }
    },
    // Dart → JS: the answer to one host call.
    answer: function (id, ok, payload) {
      var entry = pending.get(id);
      if (!entry) return;
      pending.delete(id);
      var value = payload;
      try { value = JSON.parse(payload || 'null'); } catch (e) { value = null; }
      if (ok) entry.resolve(value);
      else entry.reject(new Error(String(value)));
    }
  };
})();
''';

/// One message the page sent over the bridge, already decoded.
sealed class PluginWebMessage {
  const PluginWebMessage();

  static PluginWebMessage? decode(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final map = decoded.cast<String, Object?>();
    final id = map['id'];
    if (id is! int) return null;
    switch (map['kind']) {
      case 'call':
        final op = map['op'];
        if (op is! String || op.isEmpty) return null;
        final payload = map['payload'];
        return PluginHostCallMessage(
          id: id,
          op: op,
          payload: payload is Map
              ? payload.cast<String, dynamic>()
              : <String, dynamic>{},
        );
      case 'rendered':
        final ok = map['ok'] == true;
        final message = map['message'];
        final error = message is Map ? message['error'] : null;
        final tree = message is Map ? message['tree'] : null;
        return PluginRenderMessage(
          id: id,
          ok: ok,
          tree: ok ? tree : null,
          error: ok ? null : '$error',
        );
      default:
        return null;
    }
  }
}

/// The page asking the host for something (`cuplivo.store`, `cuplivo.llm`, …).
final class PluginHostCallMessage extends PluginWebMessage {
  const PluginHostCallMessage({
    required this.id,
    required this.op,
    required this.payload,
  });

  final int id;
  final String op;
  final Map<String, dynamic> payload;
}

/// The page answering a render request with a GenUI tree, or with why it could not.
final class PluginRenderMessage extends PluginWebMessage {
  const PluginRenderMessage({
    required this.id,
    required this.ok,
    required this.tree,
    required this.error,
  });

  final int id;
  final bool ok;
  final Object? tree;
  final String? error;
}

/// The script that asks the page to render one slot.
String renderScript({
  required int id,
  required String slot,
  required Map<String, Object?> inputs,
}) {
  final slotLiteral = jsonEncode(slot);
  final inputsLiteral = jsonEncode(jsonEncode(inputs));
  return '__cuplivo.render($id, $slotLiteral, $inputsLiteral)';
}

/// The script that hands one host answer back to the page.
String answerScript({required int id, required Map<String, Object?> answer}) {
  final ok = answer['ok'] == true;
  final value = ok ? answer['result'] : answer['error'];
  return '__cuplivo.answer($id, $ok, ${jsonEncode(jsonEncode(value))})';
}
