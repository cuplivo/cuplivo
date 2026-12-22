import 'dart:convert';

/// The JavaScript every plugin page gets before its own code runs.
///
/// One constant for every plugin, versioned by [shimVersion]: the page must not
/// be able to choose its own protocol, and a change here is the only way the
/// wire shape moves.
///
/// The shim does six things and nothing else:
///
/// - takes the browser's own shared state away from the page: the stores, the
///   cookie jar, and the page-to-page channels (see [pluginWebShim]),
/// - exposes `cuplivo.*` as promises over one string channel (`CuplivoBridge`),
/// - exposes `cuplivo.reply(payload)` for the one answer a page may give to a
///   tool call that is blocking on it (round A11g),
/// - answers `__cuplivo.render(id, slot, inputsJson)` by calling the page's own
///   `render(slot, inputs)` and posting the tree back,
/// - exposes `cuplivo.on(name, fn)` and `__cuplivo.emitBatch(json)` for the
///   host's one-way event channel; registration is one `events.subscribe` call,
/// - keeps a call id so a reply can be matched to the call that asked.
///
/// It deliberately has no network, no storage and no DOM helpers: those are host
/// calls (`cuplivo.store`, `cuplivo.http`), and every one of them passes the
/// capability gate on the Dart side. Storage is `cuplivo.store` only, which is
/// per plugin folder. A page that overwrites `window.cuplivo` only breaks
/// itself — the host never trusts what the page sends back.
const int shimVersion = 5;

/// The event a page hears when its panel becomes visible.
///
/// The host knows a page is on screen; the page does not — a document is loaded
/// once and then only its rectangle changes. Rather than have every plugin
/// poll, the host evaluates [panelOpenedScript], and a page that shows live
/// numbers listens for it.
const String panelOpenedEvent = 'cuplivo:panel-open';

/// The one-line script that fires [panelOpenedEvent] in a loaded page.
const String panelOpenedScript =
    "window.dispatchEvent(new Event('$panelOpenedEvent'));";

const String pluginWebShim = r'''
(function () {
  if (window.__cuplivo) return;

  // Every plugin page is served from one shared loopback origin, so a real
  // `localStorage` here would be one store every installed plugin can read.
  // Persistence is `cuplivo.store`, which is per plugin folder, so the browser's
  // own stores go before the page's code runs. Reads are `undefined` rather than
  // a throw: a feature check (`if (window.localStorage)`) falls through to
  // `cuplivo.store`, and only a direct call throws the TypeError that "it does
  // not have this" means. Non-configurable, so the page cannot put them back.
  //
  // The same argument covers the rest of what one origin shares: the cookie jar
  // (whose engine-level jar is NOT partitioned per page on Android —
  // `CookieManager` is process-global, so a page's `127.0.0.1` cookie shares a
  // host with the Harness WebUI's own loopback cookie), `cookieStore`, and the
  // two page-to-page channels CSP does not govern. `document.cookie` reads as
  // `''` rather than `undefined` because a cookie is a string.
  (function hideBrowserState() {
    function hide(target, name, empty) {
      try {
        Object.defineProperty(target, name, {
          configurable: false,
          enumerable: false,
          get: function () { return empty; },
          set: function () {}
        });
      } catch (error) {
        // An engine that already owns the property non-configurably cannot be
        // shadowed from here; nothing else in this shim can undo that.
      }
    }
    hide(window, 'localStorage');
    hide(window, 'sessionStorage');
    hide(window, 'indexedDB');
    hide(window, 'caches');
    if (window.navigator) hide(window.navigator, 'storage');
    hide(document, 'cookie', '');
    if (window.cookieStore) hide(window, 'cookieStore');
    if (window.navigator && window.navigator.cookieStore) {
      hide(window.navigator, 'cookieStore');
    }
    hide(window, 'BroadcastChannel');
    if (window.navigator) hide(window.navigator, 'locks');
  })();

  // `callHandler` answers with a Promise of what the Dart handler returned, so a
  // host call is one round trip. It only exists after the platform announces
  // itself, so anything the page calls before that waits here rather than
  // failing — a plugin's top-level code often runs before the bridge is ready.
  var ready = false;
  var waiting = [];

  function send(message) {
    if (ready && window.flutter_inappwebview) {
      return window.flutter_inappwebview.callHandler('cuplivo', message);
    }
    return new Promise(function (resolve, reject) {
      waiting.push({ message: message, resolve: resolve, reject: reject });
    });
  }

  function flush() {
    if (ready) return;
    ready = true;
    var queued = waiting;
    waiting = [];
    for (var i = 0; i < queued.length; i++) {
      window.flutter_inappwebview
        .callHandler('cuplivo', queued[i].message)
        .then(queued[i].resolve, queued[i].reject);
    }
    for (var j = 0; j < gate.length; j++) gate[j]();
    gate = [];
  }

  // A page may start its first host call before the platform bridge exists; it
  // can wait for this instead of guessing with a timer.
  var gate = [];
  var readyPromise = new Promise(function (resolve) { gate.push(resolve); });

  // No host call may hang forever. `send` queues until the bridge appears, and
  // a bridge that never appears used to leave the page on its loading line
  // with nothing to read and no way to say why. Eight seconds is longer than
  // any call this bridge serves, and a timeout is a message the page can show.
  function withTimeout(promise, what) {
    return new Promise(function (resolve, reject) {
      var settled = false;
      var timer = setTimeout(function () {
        if (settled) return;
        settled = true;
        reject(new Error('the host did not answer ' + what + ' within 8s'));
      }, 8000);
      promise.then(function (value) {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve(value);
      }, function (error) {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(error);
      });
    });
  }

  window.addEventListener('flutterInAppWebViewPlatformReady', flush);

  // Not every implementation dispatches that event, so poll for the object
  // itself. Waiting only for the event meant a bridge that was already there
  // but silent never got used, and the render simply timed out.
  var tries = 0;
  var poll = setInterval(function () {
    if (window.flutter_inappwebview) {
      clearInterval(poll);
      flush();
      return;
    }
    if (++tries === 100) {
      clearInterval(poll);
      console.error('cuplivo: the host bridge never appeared');
    }
  }, 50);

  // One host call resolves with its value and rejects with its error, so plugin
  // code reads like ordinary async JavaScript and a refusal is a thrown Error
  // rather than a silently undefined value.
  function call(op, payload) {
    var request = send({ kind: 'call', op: op, payload: payload === undefined ? null : payload })
      .then(function (answer) {
        if (answer && answer.ok === true) return answer.result;
        var message = answer && answer.error ? answer.error : 'host call failed';
        throw new Error(String(message));
      });
    return withTimeout(request, op);
  }

  // Host -> page events. Registration is one host call (`events.subscribe`),
  // so a denial is a rejected promise the plugin can show; delivery is local,
  // which keeps one event from costing a host round trip.
  var listeners = {};

  window.cuplivo = {
    // Resolves once the platform bridge is usable; every call below waits for
    // it on its own, so a page only needs this to order its own startup.
    ready: readyPromise,
    log: function (message) { return call('log', { message: String(message) }); },
    on: function (name, fn) {
      if (typeof fn !== 'function') {
        return Promise.reject(new Error('cuplivo.on needs a function'));
      }
      var event = String(name);
      return call('events.subscribe', { event: event })
        .then(function (grant) {
          if (!listeners[event]) listeners[event] = [];
          listeners[event].push(fn);
          return function () {
            var index = listeners[event].indexOf(fn);
            if (index >= 0) listeners[event].splice(index, 1);
          };
        });
    },
    store: function (op, key, value) {
      return call('store', { op: op, key: key, value: value });
    },
    http: function (url, options) { return call('http', { url: url, options: options || {} }); },
    clock: function () { return call('clock', {}); },
    context: function () { return call('context', {}); },
    toolReply: function (token, payload) {
      return call('tool.reply', { token: token, payload: payload });
    },
    // Answers the tool call that is waiting on this page. The page sends the
    // answer only: the host resolves which call from the page's own context,
    // so a page cannot name a call it was not opened for.
    reply: function (payload) {
      return call('tool.reply', { payload: payload || {} });
    },
    llm: function (prompt, role) { return call('llm.generate', { prompt: prompt, role: role }); },
    providers: function (op) { return call('providers.list', { op: op }); },
    usage: function () { return call('usage.summary', {}); },
    // Applying a theme is a write, and the op says so: `theme` is the
    // capability, `applyTheme` the act. The host pushes its own colours into a
    // page (`--cpl-*`); a page pushing colours into the app is the other
    // direction and must not share a name with it (round U-Bubble).
    applyTheme: function (tokens) { return call('theme.apply', { tokens: tokens }); }
  };

  window.__cuplivo = {
    version: 1,
    // Dart -> JS: run the page's own render and post the tree back. The answer
    // travels as a message, not as the return value, because `render` may be
    // async and a platform call cannot await a JavaScript promise.
    render: function (id, slot, inputsJson) {
      var inputs = {};
      try { inputs = JSON.parse(inputsJson || '{}'); } catch (e) { inputs = {}; }
      function report(message) {
        send({ kind: 'rendered', id: id, message: message }).catch(function () {});
      }
      try {
        if (typeof window.render !== 'function') {
          report({ ok: false, error: 'this plugin has no render() function' });
          return;
        }
        var tree = window.render(slot, inputs);
        if (tree && typeof tree.then === 'function') {
          tree.then(function (value) {
            report(value ? { ok: true, source: String(value) } : { ok: false, error: 'render() returned nothing' });
          }, function (error) {
            report({ ok: false, error: String(error && error.message ? error.message : error) });
          });
          return;
        }
        report(tree ? { ok: true, source: String(tree) } : { ok: false, error: 'render() returned nothing' });
      } catch (error) {
        report({ ok: false, error: String(error && error.message ? error.message : error) });
      }
    },
    // Dart -> JS: one batch of host events. The payload is a JSON string so
    // plugin data never becomes a JS expression. A batch has its own envelope
    // (`events`, `dropped`) because a dropped oldest event is a fact the page
    // can show without inventing one.
    emitBatch: function (json) {
      var batch;
      try {
        batch = JSON.parse(json || '{}');
      } catch (error) {
        console.error('cuplivo: malformed event batch', error);
        return;
      }
      var items = batch.events || [];
      var dropped = Number(batch.dropped) || 0;
      for (var i = 0; i < items.length; i++) {
        var item = items[i] || {};
        var handlers = listeners[item.event] || [];
        var payload = item.payload;
        if (dropped > 0 && payload && typeof payload === 'object') payload.dropped = dropped;
        for (var j = 0; j < handlers.length; j++) {
          try {
            handlers[j](payload);
          } catch (error) {
            console.error('cuplivo: event handler failed', error);
          }
        }
      }
    }
  };
})();
''';

/// One message the page sent over the bridge, already decoded.
sealed class PluginWebMessage {
  const PluginWebMessage();

  /// Decodes one message. Accepts the map the platform already parsed, or a
  /// JSON string — a test and a real handler should not disagree about what the
  /// channel carries.
  static PluginWebMessage? decode(Object? raw) {
    var decoded = raw;
    if (raw is String) {
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return null;
      }
    }
    if (decoded is! Map) return null;
    final map = decoded.cast<String, Object?>();
    switch (map['kind']) {
      case 'call':
        // No id: the platform hands the handler's return value straight back
        // as the promise's result, so there is nothing to correlate.
        final op = map['op'];
        if (op is! String || op.isEmpty) return null;
        final payload = map['payload'];
        return PluginHostCallMessage(
          op: op,
          payload: payload is Map
              ? payload.cast<String, dynamic>()
              : <String, dynamic>{},
        );
      case 'rendered':
        // A render *is* correlated: Dart asked for id 7, and the page may
        // answer several renders in whatever order they finish.
        final id = map['id'];
        if (id is! int) return null;
        // `ok` lives inside the page's own report, which is the object the
        // shim builds: {kind, id, message: {ok, source | error}}.
        final report = map['message'];
        final ok = report is Map && report['ok'] == true;
        final error = report is Map ? report['error'] : null;
        final source = report is Map ? report['source'] : null;
        return PluginRenderMessage(
          id: id,
          ok: ok,
          source: ok ? source as String? : null,
          error: ok ? null : '$error',
        );
      default:
        return null;
    }
  }
}

/// The page asking the host for something (`cuplivo.store`, `cuplivo.llm`, …).
final class PluginHostCallMessage extends PluginWebMessage {
  const PluginHostCallMessage({required this.op, required this.payload});

  final String op;
  final Map<String, dynamic> payload;
}

/// The page answering a render request with a GenUI tree, or with why it could not.
final class PluginRenderMessage extends PluginWebMessage {
  const PluginRenderMessage({
    required this.id,
    required this.ok,
    required this.source,
    required this.error,
  });

  final int id;
  final bool ok;
  final String? source;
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

/// The script that runs the page's `window.cuplivoTool(name, args, ctx)` handler.
///
/// The result travels back over the host-call channel (`tool.reply`) rather
/// than as an evaluate return value, so an async handler works on every engine.
///
/// [context] is the third argument: the facts only the host knows about the call
/// — `conversationId`, `callId`, `locale`. A plugin that keeps per-conversation
/// state (a chess game, a checklist) needs the conversation id here, because its
/// data store is per *plugin* and nothing else would tell the two conversations
/// apart. It carries no message content and no user identity.
String invokeToolScript({
  required String token,
  required String name,
  required Map<String, Object?> args,
  Map<String, Object?> context = const <String, Object?>{},
}) {
  final tokenLiteral = jsonEncode(token);
  final nameLiteral = jsonEncode(name);
  final argsLiteral = jsonEncode(args);
  final contextLiteral = jsonEncode(context);
  return '''(function(){
    var token = $tokenLiteral, name = $nameLiteral, args = $argsLiteral,
        ctx = $contextLiteral;
    function reply(payload) {
      try { cuplivo.toolReply(token, payload); } catch (e) {}
    }
    var handler = window.cuplivoTool;
    if (typeof handler !== 'function') {
      reply({ ok: false, missing: true, error: 'The plugin does not implement tool "' + name + '".' });
      return;
    }
    try {
      Promise.resolve(handler(name, args, ctx)).then(
        function (value) { reply({ ok: true, value: value }); },
        function (error) { reply({ ok: false, error: String(error) }); }
      );
    } catch (error) {
      reply({ ok: false, error: String(error) });
    }
  })();''';
}
