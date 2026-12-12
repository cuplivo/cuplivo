import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'plugin_catalog.dart';
import 'plugin_capability_gate.dart';
import 'plugin_data_store.dart';
import 'plugin_events.dart';
import 'plugin_manifest.dart';
import 'plugin_renderer.dart';
import 'plugin_runtime_pool.dart';
import 'plugin_web_bridge.dart';
import 'plugin_web_runtime.dart';
import 'plugin_web_sandbox.dart';

/// The plugin runtime, end to end: a pool of browsers, one page each, and the
/// capability gate in front of every call the page makes.
///
/// This replaces the Lua host. Everything a plugin *is* — its manifest, its
/// capabilities, the GenUI it returns — is unchanged; only the engine behind it
/// moved, so the host's job is smaller: hand out HTML, ask for a render, and
/// keep the sandbox rules the gate already enforces.
class PluginWebClient implements PluginRenderer {
  PluginWebClient({
    required this.catalog,
    required this.storeRoot,
    required this.mountView,
    this.timeout = const Duration(seconds: 20),
    this.limit,
    this.complete,
    this.openPanel,
    this.locale,
    this.themeTokens,
    this.applyTheme,
    this.log,
    this.unmountView,
  }) {
    _pool = PluginRuntimePool(limit: limit, create: _create);
  }

  final PluginCatalog catalog;

  /// `<plugins>/<id>/data` lives under this; the gate builds the store per plugin.
  final String Function(String pluginId) storeRoot;

  /// Mounts (or returns) the page behind one plugin. In the app this is
  /// `PluginWebHostState.viewFor`; in a test it is a fake.
  final Future<PluginWebView> Function(String pluginId) mountView;

  /// Drops a page the host mounted for a draft. A draft never enters the pool,
  /// so the host is the one that must forget its id when the run ends. Null in
  /// a test, where the runtime disposes the fake view itself.
  final void Function(String pluginId)? unmountView;

  final Duration timeout;

  /// Live pages at once; null takes the pool's platform default (3/6), which is
  /// the browser's own number.
  final int? limit;
  final Future<String?> Function(String pluginId, String prompt, String? role)?
  complete;
  final void Function(String pluginId)? openPanel;

  /// The app's UI language, handed to every page (see `clock`). A function so a
  /// language switch reaches a page without restarting its document.
  final String Function()? locale;

  /// The nine colours a page can read, read per call so a runtime created later
  /// gets the theme in force when it starts. See `PluginSandbox.themeVariables`
  /// for where each value comes from.
  final Map<String, String> Function()? themeTokens;

  /// One plugin's theme submission; returns a refusal, or null.
  final String? Function(String pluginId, Map<String, Object?> tokens)?
  applyTheme;

  final void Function(String pluginId, String message)? log;

  /// How long a generated event waits for company before one `evaluate`.
  static const Duration eventFlushDelay = Duration(milliseconds: 500);

  /// The cap on one `evaluate`; a burst still costs one call.
  static const int eventBatchLimit = 32;

  /// The cap on one plugin's pending queue; the oldest is dropped first.
  static const int eventQueueLimit = 256;

  static const Duration eventTimeout = Duration(seconds: 2);

  late final PluginRuntimePool _pool;

  PluginRuntimePool get pool => _pool;

  /// Renders [slot] for [pluginId] and returns the GenUI source.
  ///
  /// The pool owns eviction, so a render is wrapped in `during`: a runtime must
  /// not be dropped mid round trip.
  @override
  Future<String> render(
    String pluginId, {
    String op = 'render',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) async {
    final target = slot ?? op;
    await _pool.acquire(pluginId);
    _rendering[pluginId] = (_rendering[pluginId] ?? 0) + 1;
    try {
      return await _pool.during(pluginId, () async {
        final runtime = _runtimes[pluginId];
        if (runtime == null) {
          throw StateError('plugin $pluginId has no runtime');
        }
        return runtime.render(slot: target, inputs: inputs);
      });
    } finally {
      final remaining = (_rendering[pluginId] ?? 1) - 1;
      if (remaining <= 0) {
        _rendering.remove(pluginId);
      } else {
        _rendering[pluginId] = remaining;
      }
      unawaited(_flushEvents(pluginId));
    }
  }

  /// Runs one plugin draft once and returns what it drew.
  ///
  /// The draft is not installed, so nothing here goes through the catalog or the
  /// runtime pool: a document is composed from [readFile], loaded into a
  /// throwaway page, asked once, and then killed. [grantedCapabilities] narrows
  /// the manifest for the gate (creator mode passes `{storage}`) and the policy
  /// never admits a network connection, so a dry run cannot reach the outside
  /// world even when the draft's manifest declares `http`.
  ///
  /// A page that never answers is cut off after [timeout] and **disposed**:
  /// JavaScript cannot be interrupted, so throwing the view away is the kill.
  Future<String> renderDraft({
    required String draftId,
    required PluginManifest manifest,
    required Future<String?> Function(String relativePath) readFile,
    required String baseUrl,
    required Directory storeRoot,
    required Set<String> grantedCapabilities,
    String slot = 'chat.footer',
    Map<String, Object?> inputs = const <String, Object?>{},
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final id = 'draft:$draftId';
    final view = await mountView(id);
    final gate = PluginCapabilityGate(
      pluginId: id,
      manifest: manifest,
      grantedCapabilities: grantedCapabilities,
      store: PluginDataStore(root: storeRoot.path),
      log: (message) => log?.call(id, message),
      locale: locale,
    );
    final runtime = PluginWebRuntime(
      pluginId: id,
      manifest: manifest,
      gate: gate,
      view: view,
      timeout: timeout,
    );
    try {
      final html = await documentFor(
        id,
        manifest: manifest,
        themeTokens: themeTokens?.call(),
        readFile: readFile,
        allowNetwork: false,
      );
      await runtime.load(html: html, baseUrl: baseUrl);
      // A page plugin draws itself; asking it for a slot would fail over a
      // render() it never needed. Loading it is the whole check.
      if (manifest.ui.isNotEmpty) return '';
      return await runtime
          .render(slot: slot, inputs: inputs)
          .timeout(
            timeout,
            onTimeout: () => throw PluginHostException(
              PluginHostErrorCode.failed,
              'the draft did not draw "$slot" within ${timeout.inSeconds}s',
            ),
          );
    } finally {
      final drop = unmountView;
      if (drop != null) {
        drop(id);
      } else {
        await runtime.dispose();
      }
    }
  }

  /// A panel is the only surface that is ever *shown*, so it pins the runtime
  /// (`PluginRuntimePool.setPanelOpen`): a plugin the user is looking at is not
  /// the one to evict.
  void setPanelOpen(String pluginId, bool open) =>
      _pool.setPanelOpen(pluginId, open);

  /// Tells a loaded page that its panel just became visible.
  ///
  /// A no-op when the page is not mounted: one that is about to be created
  /// draws its first numbers after loading anyway.
  Future<void> panelOpened(String pluginId) async {
    final runtime = _runtimes[pluginId];
    if (runtime == null) return;
    try {
      await runtime.view.evaluate(panelOpenedScript);
    } catch (error) {
      // A page can go away between the check and the call; that is the host's
      // news to log, not the user's to see.
      debugPrint('plugin $pluginId: panel-open notice failed: $error');
    }
  }

  /// The app's theme changed: rewrite the block in every live page.
  ///
  /// One `evaluate` per page and no `loadDocument` anywhere — the document is
  /// loaded once for the life of a runtime (U-Panel-Surface), and a theme
  /// switch is not a reason to lose the page's state.
  Future<void> updateTheme(Map<String, String> tokens) async {
    final script = PluginSandbox.themeScript(tokens);
    for (final entry in _runtimes.entries) {
      try {
        await entry.value.view.evaluate(script);
      } catch (error) {
        debugPrint('plugin ${entry.key}: theme update failed: $error');
      }
    }
  }

  /// Makes sure [pluginId] has a page: mounted, document loaded.
  ///
  /// A panel shows the plugin's own page, and a page only exists once a runtime
  /// was created — which happens on the first slot render. A plugin the user
  /// opens from the list before any slot drew would otherwise be shown over an
  /// empty document: a black rectangle with the right title.
  Future<void> prepare(String pluginId) async {
    await _pool.acquire(pluginId);
  }

  /// Delivers one generated event to a live page.
  ///
  /// False means there is no page to deliver to; the caller must not invent a
  /// runtime just for an event. The event is queued rather than evaluated now:
  /// one batch per 500 ms keeps a burst from becoming a call per generation,
  /// and a render already in flight gets to finish first.
  bool deliverGenerated(
    String pluginId,
    PluginUsageEvent event, {
    required bool withContent,
  }) {
    if (!_pool.isLive(pluginId) || !_runtimes.containsKey(pluginId)) {
      _runtimes.remove(pluginId);
      _eventQueues.remove(pluginId);
      _eventTimers.remove(pluginId)?.cancel();
      return false;
    }
    final queue = _eventQueues.putIfAbsent(
      pluginId,
      () => <Map<String, Object?>>[],
    );
    if (queue.length >= eventQueueLimit) {
      queue.removeAt(0);
      _droppedEvents[pluginId] = (_droppedEvents[pluginId] ?? 0) + 1;
    }
    queue.add(<String, Object?>{
      'event': 'generated',
      'payload': event.toPayload(withContent: withContent),
    });
    _scheduleEventFlush(pluginId);
    return true;
  }

  bool isLive(String pluginId) =>
      _pool.isLive(pluginId) && _runtimes.containsKey(pluginId);

  void _scheduleEventFlush(String pluginId) {
    if (_eventTimers.containsKey(pluginId)) return;
    _eventTimers[pluginId] = Timer(eventFlushDelay, () {
      _eventTimers.remove(pluginId);
      unawaited(_flushEvents(pluginId));
    });
  }

  Future<void> _flushEvents(String pluginId) async {
    if ((_rendering[pluginId] ?? 0) > 0) return;
    final runtime = _runtimes[pluginId];
    final queue = _eventQueues[pluginId];
    if (!_pool.isLive(pluginId)) {
      _runtimes.remove(pluginId);
      _eventQueues.remove(pluginId);
      _droppedEvents.remove(pluginId);
      return;
    }
    if (runtime == null || queue == null || queue.isEmpty) return;

    final take = queue.length < eventBatchLimit
        ? queue.length
        : eventBatchLimit;
    final batch = queue.take(take).toList(growable: false);
    queue.removeRange(0, take);
    final dropped = _droppedEvents.remove(pluginId) ?? 0;
    final payload = jsonEncode(<String, Object?>{
      'events': batch,
      'dropped': dropped,
    });
    try {
      await runtime.view
          .evaluate('__cuplivo.emitBatch(${jsonEncode(payload)});')
          .timeout(eventTimeout);
      _eventFailures.remove(pluginId);
    } catch (error) {
      final failures = (_eventFailures[pluginId] ?? 0) + 1;
      _eventFailures[pluginId] = failures;
      log?.call(pluginId, 'event delivery failed: $error');
      if (failures >= 2) {
        _eventQueues.remove(pluginId);
        _droppedEvents.remove(pluginId);
        _eventTimers.remove(pluginId);
        await stop(pluginId);
        return;
      }
    }
    if (queue.isNotEmpty) _scheduleEventFlush(pluginId);
  }

  /// One plugin's page is going away: dropped by the pool, disabled, or
  /// uninstalled. The catalog entry stays; only the engine goes.
  Future<void> stop(String pluginId) async {
    _eventTimers.remove(pluginId)?.cancel();
    _eventQueues.remove(pluginId);
    _droppedEvents.remove(pluginId);
    _eventFailures.remove(pluginId);
    _rendering.remove(pluginId);
    _runtimes.remove(pluginId);
    await _pool.release(pluginId);
  }

  Future<void> dispose() async {
    for (final timer in _eventTimers.values) {
      timer.cancel();
    }
    _eventTimers.clear();
    _eventQueues.clear();
    _droppedEvents.clear();
    _eventFailures.clear();
    _rendering.clear();
    _runtimes.clear();
    await _pool.dispose();
  }

  final _runtimes = <String, PluginWebRuntime>{};
  final _eventQueues = <String, List<Map<String, Object?>>>{};
  final _eventTimers = <String, Timer>{};
  final _droppedEvents = <String, int>{};
  final _eventFailures = <String, int>{};
  final _rendering = <String, int>{};

  Future<Object> _create(String pluginId) async {
    final entry = await catalog.read(pluginId);
    final manifest = entry?.manifest;
    if (manifest == null) {
      throw StateError('plugin $pluginId is not installed');
    }
    final view = await mountView(pluginId);
    final runtime = PluginWebRuntime(
      pluginId: pluginId,
      manifest: manifest,
      gate: PluginCapabilityGate(
        pluginId: pluginId,
        manifest: manifest,
        store: PluginDataStore(root: storeRoot(pluginId)),
        log: (message) => log?.call(pluginId, message),
        complete: complete,
        openPanel: openPanel == null ? null : () => openPanel!(pluginId),
        locale: locale,
        applyTheme: applyTheme == null
            ? null
            : (tokens) => applyTheme!(pluginId, tokens),
      ),
      view: view,
      timeout: timeout,
    );
    final html = await documentFor(
      pluginId,
      manifest: manifest,
      themeTokens: themeTokens?.call(),
      readFile: (relative) async {
        final file = File(p.join(catalog.dirOf(pluginId), relative));
        return await file.exists() ? file.readAsString() : null;
      },
    );
    await runtime.load(
      html: html,
      baseUrl: 'file://${catalog.dirOf(pluginId)}/',
    );
    _runtimes[pluginId] = runtime;
    return runtime;
  }

  /// The one document a plugin runs in.
  ///
  /// A plugin that declares a page runs *in that page* — it is both the panel and
  /// the slot runtime — and a plugin without one gets a minimal shell. The path
  /// comes from the manifest, because the manifest is what the list reads to
  /// decide whether to offer a panel at all.
  /// Either way the entry is inlined (so the engine needs no file access), the
  /// policy travels with the document, and the document is loaded once
  /// (round U-WebView-Instances).
  static Future<String> documentFor(
    String pluginId, {
    required PluginManifest manifest,
    Map<String, String>? themeTokens,
    Future<String?> Function(String relativePath)? readFile,
    bool allowNetwork = true,
  }) async {
    final read = readFile;
    final entrySource = (await read?.call(manifest.entry)) ?? '';
    final page = manifest.ui.isEmpty ? null : await read?.call(manifest.ui);
    final inlineScripts = <String>[
      pluginWebShim,
      entrySource,
      ..._inlineScriptBodies(page ?? ''),
    ];
    final policy = PluginSandbox.policy(
      manifest: manifest,
      inlineScripts: inlineScripts,
      allowNetwork: allowNetwork,
    );
    return PluginSandbox.document(
      page: page,
      shimSource: pluginWebShim,
      entrySource: entrySource,
      policy: policy,
      themeTokens: themeTokens,
    );
  }

  /// The bodies of a page's own inline scripts, so their hashes can be
  /// admitted. `<script src=…>` blocks are not admitted at all: the sandbox
  /// loads no external scripts.
  static Iterable<String> _inlineScriptBodies(String html) sync* {
    final pattern = RegExp(
      r'<script(?![^>]*\bsrc=)[^>]*>([\s\S]*?)</script>',
      caseSensitive: false,
    );
    for (final match in pattern.allMatches(html)) {
      final body = match.group(1);
      if (body != null && body.trim().isNotEmpty) yield body;
    }
  }

  @visibleForTesting
  PluginWebRuntime? runtimeFor(String pluginId) => _runtimes[pluginId];
}
