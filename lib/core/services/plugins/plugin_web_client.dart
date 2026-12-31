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
import 'plugin_page_context.dart';
import 'plugin_renderer.dart';
import 'plugin_runtime_pool.dart';
import 'plugin_tool_replies.dart';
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
///
/// ## Instance scope
///
/// A plugin can have more than one page alive (two sidebar tabs anchored to
/// two messages). Every operation says which pages it touches:
///
/// - **one instance**: `renderInstance`, `prepareInstance`,
///   `panelOpenedInstance`, `setPanelOpenInstance`, `stopInstance`.
/// - **every instance**: `updateTheme`, `deliverGenerated`, `stop(pluginId)`.
/// - **the default instance only**: the old `render`, `prepare`, `panelOpened`,
///   `setPanelOpen`, `runtimeFor`.
///
/// There is no screenshot operation in this client; if one is added it must
/// take a [PluginRuntimeKey] like the other per-instance calls.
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
    this.invalidateSlot,
    PluginInvalidateThrottle? invalidateThrottle,
  }) : invalidateThrottle = invalidateThrottle ?? PluginInvalidateThrottle() {
    _pool = PluginRuntimePool(limit: limit, create: _create);
  }

  final PluginCatalog catalog;

  /// `<plugins>/<id>/data` lives under this; the gate builds the store per plugin.
  final String Function(String pluginId) storeRoot;

  /// Mounts (or returns) the page behind one runtime key. In the app this is
  /// `PluginPageEngines.viewFor`; in a test it is a fake. The key carries both
  /// the plugin and the page instance, so two side-panel tabs of one plugin get
  /// two views.
  final Future<PluginWebView> Function(PluginRuntimeKey key) mountView;

  /// Drops a page the host mounted for a draft, including a page that only
  /// arrives after the draft's deadline. A draft never enters the pool, so the
  /// host is the one that must forget its key when the run ends. Null in a
  /// test, where the runtime (or the late-mount cleanup) disposes the fake
  /// view itself.
  final void Function(PluginRuntimeKey key)? unmountView;

  final Duration timeout;

  /// Live pages at once; null takes the pool's platform default (3/6), which is
  /// the browser's own number.
  final int? limit;
  final Future<String?> Function(String pluginId, String prompt, String? role)?
  complete;
  final bool Function(String pluginId)? openPanel;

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

  /// Marks one slot of one plugin dirty so the host redraws its slot view.
  ///
  /// The UI layer passes a callback that bumps the provider's slot revision;
  /// the client itself never reloads a document for this. Null in a harness
  /// that has no slot views.
  final void Function(String pluginId, String slot)? invalidateSlot;

  /// Shared by every gate this client creates, so the 2 s rule holds across
  /// all pages a plugin has open, not once per runtime.
  final PluginInvalidateThrottle invalidateThrottle;

  /// How long a generated event waits for company before one `evaluate`.
  static const Duration eventFlushDelay = Duration(milliseconds: 500);

  /// The cap on one `evaluate`; a burst still costs one call.
  static const int eventBatchLimit = 32;

  /// The cap on one plugin's pending queue; the oldest is dropped first.
  static const int eventQueueLimit = 256;

  static const Duration eventTimeout = Duration(seconds: 2);

  /// The cap on a one-shot `evaluate` that is not a render round trip — a
  /// panel-open notice, a theme rewrite, a result push.
  ///
  /// A stalled WKWebView answers a platform call with nothing, and the old
  /// unbounded await turned that into a `wait` tool that never finished (#1170).
  /// A page that cannot take a script within this window is treated as gone for
  /// that call; the next render still has its own timeout. Same value the engine
  /// registry uses for its own theme push — one source in
  /// [pluginEvaluateTimeout].
  static const Duration evaluateTimeout = pluginEvaluateTimeout;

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
  }) => renderInstance(
    PluginRuntimeKey.plugin(pluginId),
    op: op,
    slot: slot,
    inputs: inputs,
  );

  /// Renders one instance. The default instance keeps the old plugin-scoped
  /// behaviour; a side-panel tab passes its anchor as [instanceId].
  Future<String> renderInstance(
    PluginRuntimeKey key, {
    String op = 'render',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) async {
    final target = slot ?? op;
    await _pool.acquire(key);
    _rendering[key] = (_rendering[key] ?? 0) + 1;
    try {
      return await _pool.during(key, () async {
        final runtime = _runtimes[key];
        if (runtime == null) {
          throw StateError('${key.id} has no runtime');
        }
        return runtime.render(slot: target, inputs: inputs);
      });
    } finally {
      final remaining = (_rendering[key] ?? 1) - 1;
      if (remaining <= 0) {
        _rendering.remove(key);
      } else {
        _rendering[key] = remaining;
      }
      unawaited(_flushEvents(key));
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
    String slot = PluginSlotNames.sidebarFooter,
    Map<String, Object?> inputs = const <String, Object?>{},
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final id = 'draft:$draftId';
    final key = PluginRuntimeKey(pluginId: id, instanceId: 'draft');
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'the draft did not finish loading within ${timeout.inSeconds}s',
        );
      }
      return left;
    }

    Future<T> bounded<T>(Future<T> future, String message) {
      final left = remaining();
      return future.timeout(
        left,
        onTimeout: () =>
            throw PluginHostException(PluginHostErrorCode.failed, message),
      );
    }

    // One in-flight mount per key. A call that times out leaves the mount
    // pending: a retry joins it instead of creating a second page, and a view
    // that arrives after the deadline is dropped unless a live call now owns
    // it (that call's finally does the unmount).
    _DraftMount mount;
    final existing = _draftMounts[key];
    if (existing != null) {
      mount = existing;
    } else {
      final created = _DraftMount();
      // A synchronous throw from mountView never registers a record.
      created.future = mountView(key);
      _draftMounts[key] = created;
      mount = created;
    }
    final mountFuture = mount.future!;
    mount.live++;
    var counted = true;
    PluginWebView? view;
    PluginWebRuntime? runtime;
    try {
      final PluginWebView mounted;
      try {
        mounted = await mountFuture.timeout(
          remaining(),
          onTimeout: () => throw PluginHostException(
            PluginHostErrorCode.failed,
            'the draft did not mount its page within ${timeout.inSeconds}s',
          ),
        );
      } catch (_) {
        // This call will not use the view. Hand back its share now so a late
        // mount is dropped even if a live call is still winding down.
        mount.live--;
        counted = false;
        _watchLateDraftMount(key, mount, mountFuture);
        rethrow;
      }
      view = mounted;
      final createdRuntime = PluginWebRuntime(
        pluginId: id,
        manifest: manifest,
        gate: PluginCapabilityGate(
          pluginId: id,
          manifest: manifest,
          grantedCapabilities: grantedCapabilities,
          store: PluginDataStore(root: storeRoot.path),
          log: (message) => log?.call(id, message),
          locale: locale,
        ),
        view: mounted,
        timeout: timeout,
      );
      runtime = createdRuntime;
      final html = await bounded(
        documentFor(
          id,
          manifest: manifest,
          themeTokens: themeTokens?.call(),
          readFile: readFile,
          allowNetwork: false,
        ),
        'the draft did not load its files within ${timeout.inSeconds}s',
      );
      await bounded(
        createdRuntime.load(html: html, baseUrl: baseUrl),
        'the draft did not finish loading within ${timeout.inSeconds}s',
      );
      // A page plugin draws itself; asking it for a slot would fail over a
      // render() it never needed. Loading it is the whole check.
      if (manifest.ui.isNotEmpty) return '';
      return await createdRuntime
          .render(slot: slot, inputs: inputs)
          .timeout(
            remaining(),
            onTimeout: () => throw PluginHostException(
              PluginHostErrorCode.failed,
              'the draft did not draw "$slot" within ${timeout.inSeconds}s',
            ),
          );
    } finally {
      if (counted) mount.live--;
      if (mount.live == 0) {
        final mounted = view;
        if (mounted != null) {
          if (identical(_draftMounts[key], mount)) _draftMounts.remove(key);
          final drop = unmountView;
          if (drop != null) {
            drop(key);
          } else if (runtime != null) {
            await runtime.dispose();
          } else {
            await mounted.dispose();
          }
        } else if (mount.done && identical(_draftMounts[key], mount)) {
          // The mount failed (or its late view was already dropped): no page
          // is coming, so this key needs no mount record any more.
          _draftMounts.remove(key);
        }
      }
    }
  }

  /// Drops the page of a mount that arrives after its renderDraft deadline.
  ///
  /// Only the last interested call cleans up: if a retry joined the mount and
  /// is still waiting for (or using) the view, its finally owns the unmount.
  /// Once the mount has settled with nobody left, the key is removed so the
  /// next attempt mounts a fresh page instead of reusing a stale one.
  void _watchLateDraftMount(
    PluginRuntimeKey key,
    _DraftMount mount,
    Future<PluginWebView> mountFuture,
  ) {
    if (mount.watching) return;
    mount.watching = true;
    unawaited(
      mountFuture.then(
        (view) {
          mount.watching = false;
          mount.done = true;
          if (mount.live > 0) return;
          if (identical(_draftMounts[key], mount)) _draftMounts.remove(key);
          final drop = unmountView;
          if (drop != null) {
            drop(key);
          } else {
            unawaited(view.dispose());
          }
        },
        onError: (Object _, StackTrace __) {
          mount.watching = false;
          mount.done = true;
          if (mount.live == 0 && identical(_draftMounts[key], mount)) {
            _draftMounts.remove(key);
          }
        },
      ),
    );
  }

  void setPanelOpen(String pluginId, bool open) =>
      setPanelOpenInstance(PluginRuntimeKey.plugin(pluginId), open);

  /// Pins or unpins one instance. Two tabs of one plugin are two pins; closing
  /// one must not unpin the other.
  void setPanelOpenInstance(PluginRuntimeKey key, bool open) =>
      _pool.setPanelOpen(key, open);

  /// Tells a loaded page that its panel just became visible.
  ///
  /// A no-op when the page is not mounted: one that is about to be created
  /// draws its first numbers after loading anyway.
  Future<void> panelOpened(String pluginId) =>
      panelOpenedInstance(PluginRuntimeKey.plugin(pluginId));

  Future<void> panelOpenedInstance(PluginRuntimeKey key) async {
    final runtime = _runtimes[key];
    if (runtime == null) return;
    try {
      await runtime.view.evaluate(panelOpenedScript).timeout(evaluateTimeout);
    } catch (error) {
      // A page can go away between the check and the call; that is the host's
      // news to log, not the user's to see.
      debugPrint('${key.id}: panel-open notice failed: $error');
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
        await entry.value.view.evaluate(script).timeout(evaluateTimeout);
      } catch (error) {
        debugPrint('${entry.key.id}: theme update failed: $error');
      }
    }
  }

  /// Makes sure [pluginId] has a page: mounted, document loaded.
  ///
  /// A panel shows the plugin's own page, and a page only exists once a runtime
  /// was created — which happens on the first slot render. A plugin the user
  /// opens from the list before any slot drew would otherwise be shown over an
  /// empty document: a black rectangle with the right title.
  Future<void> prepare(String pluginId) =>
      prepareInstance(PluginRuntimeKey.plugin(pluginId));

  /// Runs one tool on an already-prepared page and returns its JSON result.
  /// The default instance is what a model tool call uses; the page's handler is
  /// the plugin's code, not a host table.
  Future<String> invokeTool(
    PluginRuntimeKey key,
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> context = const <String, Object?>{},
  }) async {
    final runtime = _runtimes[key];
    if (runtime == null) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        '${key.id} has no page to run "$name"',
      );
    }
    final result = await _pool.during(
      key,
      () => runtime.invokeTool(name, args, context: context),
    );
    return jsonEncode(result);
  }

  /// One page answers one call: while the stored context's call is still
  /// waiting on this page, a different incoming call id keeps the stored
  /// context, so a page that is mid-answer cannot be rebound to another call.
  /// A refresh for the same call keeps the params already stored, so a caller
  /// with no result payload yet cannot erase the arguments the page was opened
  /// with.
  Future<void> prepareInstance(
    PluginRuntimeKey key, {
    PluginPageContext? context,
  }) async {
    if (context != null && _acceptsContext(key, context)) {
      final previous = _contexts[key];
      // A refresh for the same call keeps the params already stored: a caller
      // that has no result payload yet must not erase the arguments the page
      // was opened with.
      final sameCall =
          previous != null &&
          context.callId != null &&
          context.callId == previous.callId;
      _contexts[key] = sameCall && context.params.isEmpty
          ? PluginPageContext(
              conversationId: context.conversationId,
              conversationTitle: context.conversationTitle,
              callId: context.callId,
              messageIndex: context.messageIndex,
              params: previous.params,
              locale: context.locale,
            )
          : context;
    }
    await _pool.acquire(key);
  }

  /// Whether [incoming] may become the page's stored context.
  ///
  /// One page answers one call: while the stored call is still waiting
  /// (`PluginToolReplies.isWaiting`), another call's context would take the
  /// answer away from it, so the stored one stays until that call is answered.
  /// A page with no waiting call — or the same call id — is replaced normally.
  bool _acceptsContext(PluginRuntimeKey key, PluginPageContext incoming) {
    final stored = _contexts[key];
    if (stored == null) return true;
    final storedCall = stored.callId;
    if (storedCall == null || storedCall.isEmpty) return true;
    final incomingCall = incoming.callId;
    if (incomingCall == null || incomingCall.isEmpty) return true;
    if (incomingCall == storedCall) return true;
    return !PluginToolReplies.instance.isWaiting(
      stored.conversationId,
      storedCall,
    );
  }

  /// The context the page currently answers with. Test hook: production reads
  /// the same entry through the gate's `pageContext`.
  @visibleForTesting
  PluginPageContext? contextFor(PluginRuntimeKey key) => _contexts[key];

  /// Hands a new tool result to the page this conversation already shows.
  ///
  /// A page is loaded once for the life of its runtime (round
  /// U-WebView-Instances), so a newer result cannot arrive as a new document: it
  /// goes to `window.cuplivoResult` when the page defines one, and a page that
  /// does not is simply left alone. The stored context moves with it, so a page
  /// asking `cuplivo.context()` next sees the newest call id and params.
  ///
  /// Returns false when no page is open for the key — a result pushed to nobody
  /// is the normal case, not an error.
  Future<bool> pushResult(
    PluginRuntimeKey key, {
    required String conversationId,
    required String callId,
    required Map<String, Object?> params,
  }) async {
    final previous = _contexts[key];
    _contexts[key] = PluginPageContext(
      conversationId: conversationId,
      conversationTitle: previous?.conversationTitle ?? '',
      callId: callId,
      messageIndex: previous?.messageIndex,
      params: params,
      locale: previous?.locale ?? '',
    );
    final runtime = _runtimes[key];
    if (runtime == null) return false;
    final payload = jsonEncode(<String, Object?>{
      'conversationId': conversationId,
      'callId': callId,
      'params': params,
    });
    try {
      await runtime.view
          .evaluate('window.cuplivoResult && window.cuplivoResult($payload);')
          .timeout(evaluateTimeout);
      return true;
    } catch (error) {
      debugPrint('${key.id}: result push failed: $error');
      return false;
    }
  }

  /// Delivers one generated event to **every live instance** of [pluginId].
  ///
  /// The future completes once every live page's batch carrying this event has
  /// finished its `evaluate` (or failed trying), and resolves false when there
  /// was no page to deliver to; the caller must not invent a runtime just for
  /// an event. Each instance has its own queue: a side-panel page and a footer
  /// page both subscribed to `generated` must both hear it.
  ///
  /// This waits for `evaluate` only, **not** for promises returned by event
  /// handlers: `__cuplivo.emitBatch` calls each handler synchronously and does
  /// not await it, so only the handler's synchronous part has run when this
  /// future completes. An async handler that changes state after an `await`
  /// must call `cuplivo.ui.invalidate(slot)` when its work is done.
  Future<bool> deliverGenerated(
    String pluginId,
    PluginUsageEvent event, {
    required bool withContent,
  }) {
    final keys = _runtimes.keys
        .where((key) => key.pluginId == pluginId)
        .toList(growable: false);
    if (keys.isEmpty) return Future<bool>.value(false);
    var delivered = false;
    final settled = <Future<void>>[];
    for (final key in keys) {
      if (!_pool.isLive(key) || !_runtimes.containsKey(key)) {
        _forgetInstance(key);
        continue;
      }
      delivered = true;
      final queue = _eventQueues.putIfAbsent(key, () => <_QueuedGenerated>[]);
      if (queue.length >= eventQueueLimit) {
        final dropped = queue.removeAt(0);
        // The dropped event is not delivered (at-most-once), but its waiter
        // must not complete before a batch carrying the surviving events has
        // actually been evaluated: otherwise the provider would bump the slot
        // revision ahead of the evaluate that carries them. The sequence lets
        // an already in-flight batch finishing later leave this waiter alone.
        final seq = (_dropSequence[key] ?? 0) + 1;
        _dropSequence[key] = seq;
        _droppedWaiters
            .putIfAbsent(key, () => <_DroppedGenerated>[])
            .add(_DroppedGenerated(seq, dropped.settled));
        _droppedEvents[key] = (_droppedEvents[key] ?? 0) + 1;
      }
      final item = _QueuedGenerated(<String, Object?>{
        'event': 'generated',
        'payload': event.toPayload(withContent: withContent),
      });
      queue.add(item);
      settled.add(item.settled.future);
      _scheduleEventFlush(key);
    }
    if (!delivered) return Future<bool>.value(false);
    return Future.wait(settled).then((_) => true);
  }

  bool isLive(String pluginId) =>
      isLiveInstance(PluginRuntimeKey.plugin(pluginId));

  bool isLiveInstance(PluginRuntimeKey key) =>
      _pool.isLive(key) && _runtimes.containsKey(key);

  /// Every page this client still holds. The owner uses it to say, out loud,
  /// that a live page with no reference is an orphan (round A11k).
  Iterable<PluginRuntimeKey> get liveKeys => _pool.liveKeys;

  void _scheduleEventFlush(PluginRuntimeKey key) {
    if (_eventTimers.containsKey(key)) return;
    _eventTimers[key] = Timer(eventFlushDelay, () {
      _eventTimers.remove(key);
      unawaited(_flushEvents(key));
    });
  }

  Future<void> _flushEvents(PluginRuntimeKey key) async {
    if ((_rendering[key] ?? 0) > 0) return;
    final runtime = _runtimes[key];
    final queue = _eventQueues[key];
    if (!_pool.isLive(key)) {
      _forgetInstance(key);
      return;
    }
    if (runtime == null || queue == null || queue.isEmpty) {
      _settleDropped(key);
      return;
    }
    // Drops that happened before this batch was taken may settle when this
    // evaluate finishes. A drop that happens while it is in flight carries a
    // higher sequence and must wait for the next batch (which carries its
    // surviving events).
    final settleDropsThrough = _dropSequence[key] ?? 0;

    final take = queue.length < eventBatchLimit
        ? queue.length
        : eventBatchLimit;
    final batch = queue.take(take).toList(growable: false);
    queue.removeRange(0, take);
    final dropped = _droppedEvents.remove(key) ?? 0;
    final payload = jsonEncode(<String, Object?>{
      'events': [for (final item in batch) item.payload],
      'dropped': dropped,
    });
    var stopped = false;
    try {
      await runtime.view
          .evaluate('__cuplivo.emitBatch(${jsonEncode(payload)});')
          .timeout(eventTimeout);
      _eventFailures.remove(key);
    } catch (error) {
      final failures = (_eventFailures[key] ?? 0) + 1;
      _eventFailures[key] = failures;
      log?.call(key.pluginId, 'event delivery failed: $error');
      if (failures >= 2) {
        await stopInstance(key);
        stopped = true;
      }
    }
    // "Settled" is the evaluate finishing, not the event arriving at the host
    // and not a promise an event handler returned: emitBatch invokes handlers
    // synchronously without awaiting them, so only their synchronous part has
    // run. An async handler must call cuplivo.ui.invalidate(slot) after its
    // await work to trigger a redraw; a slot redrawn from here must not assume
    // that later state is already in place.
    for (final item in batch) {
      item.settle();
    }
    _settleDropped(key, through: settleDropsThrough);
    if (!stopped && queue.isNotEmpty) _scheduleEventFlush(key);
  }

  /// Resolves the waiters of events dropped by the queue cap. With [through],
  /// only drops at or before that sequence settle (the batch just evaluated
  /// was taken after them); without it every waiter settles (the page is
  /// forgotten/disposed and no later batch will come).
  void _settleDropped(PluginRuntimeKey key, {int? through}) {
    final waiters = _droppedWaiters[key];
    if (waiters == null) return;
    final remaining = <_DroppedGenerated>[];
    for (final dropped in waiters) {
      if (through == null || dropped.seq <= through) {
        if (!dropped.settled.isCompleted) dropped.settled.complete();
      } else {
        remaining.add(dropped);
      }
    }
    if (remaining.isEmpty) {
      _droppedWaiters.remove(key);
    } else {
      _droppedWaiters[key] = remaining;
    }
  }

  void _forgetInstance(PluginRuntimeKey key) {
    _runtimes.remove(key);
    final queue = _eventQueues.remove(key);
    if (queue != null) {
      for (final item in queue) {
        item.settle();
      }
    }
    _settleDropped(key);
    _dropSequence.remove(key);
    _eventTimers.remove(key)?.cancel();
    _droppedEvents.remove(key);
    _eventFailures.remove(key);
    _rendering.remove(key);
    _contexts.remove(key);
  }

  /// One plugin's page is going away: dropped by the pool, disabled, or
  /// uninstalled. The catalog entry stays; only the engine goes. This stops
  /// every instance; use [stopInstance] when only one tab/page is closing.
  Future<void> stop(String pluginId) async {
    final keys = _runtimes.keys
        .where((key) => key.pluginId == pluginId)
        .toList();
    // Also catch a pool entry whose runtime failed to register in `_runtimes`.
    for (final key in _pool.liveKeys) {
      if (key.pluginId == pluginId && !keys.contains(key)) keys.add(key);
    }
    for (final key in keys) {
      await stopInstance(key);
    }
  }

  Future<void> stopInstance(PluginRuntimeKey key) async {
    _forgetInstance(key);
    await _pool.release(key);
  }

  Future<void> dispose() async {
    for (final timer in _eventTimers.values) {
      timer.cancel();
    }
    _eventTimers.clear();
    for (final queue in _eventQueues.values) {
      for (final item in queue) {
        item.settle();
      }
    }
    _eventQueues.clear();
    for (final waiters in _droppedWaiters.values) {
      for (final waiter in waiters) {
        if (!waiter.settled.isCompleted) waiter.settled.complete();
      }
    }
    _droppedWaiters.clear();
    _dropSequence.clear();
    _droppedEvents.clear();
    _eventFailures.clear();
    _rendering.clear();
    _runtimes.clear();
    await _pool.dispose();
  }

  final _runtimes = <PluginRuntimeKey, PluginWebRuntime>{};
  final _contexts = <PluginRuntimeKey, PluginPageContext>{};
  final _draftMounts = <PluginRuntimeKey, _DraftMount>{};
  final _eventQueues = <PluginRuntimeKey, List<_QueuedGenerated>>{};
  final _droppedWaiters = <PluginRuntimeKey, List<_DroppedGenerated>>{};
  final _dropSequence = <PluginRuntimeKey, int>{};
  final _eventTimers = <PluginRuntimeKey, Timer>{};
  final _droppedEvents = <PluginRuntimeKey, int>{};
  final _eventFailures = <PluginRuntimeKey, int>{};
  final _rendering = <PluginRuntimeKey, int>{};

  Future<T> _boundedCreate<T>(Future<T> future, String message) =>
      future.timeout(
        timeout,
        onTimeout: () =>
            throw PluginHostException(PluginHostErrorCode.failed, message),
      );

  Future<Object> _create(PluginRuntimeKey key) async {
    final pluginId = key.pluginId;
    final entry = await _boundedCreate(
      catalog.read(pluginId),
      'plugin $pluginId did not read its manifest within '
      '${timeout.inSeconds}s',
    );
    final manifest = entry?.manifest;
    if (manifest == null) {
      throw StateError('plugin $pluginId is not installed');
    }
    PluginWebView? mounted;
    try {
      final view = await _boundedCreate(
        mountView(key),
        'plugin $pluginId did not mount its page within ${timeout.inSeconds}s',
      );
      mounted = view;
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
          pageContext: () => _contexts[key],
          applyTheme: applyTheme == null
              ? null
              : (tokens) => applyTheme!(pluginId, tokens),
          onInvalidate: invalidateSlot == null
              ? null
              : (slot) => invalidateSlot!(pluginId, slot),
          invalidateThrottle: invalidateThrottle,
        ),
        view: view,
        timeout: timeout,
      );
      final html = await _boundedCreate(
        documentFor(
          pluginId,
          manifest: manifest,
          themeTokens: themeTokens?.call(),
          readFile: (relative) async {
            final file = File(p.join(catalog.dirOf(pluginId), relative));
            return await file.exists() ? file.readAsString() : null;
          },
        ),
        'plugin $pluginId did not build its document within '
        '${timeout.inSeconds}s',
      );
      await _boundedCreate(
        runtime.load(html: html, baseUrl: 'file://${catalog.dirOf(pluginId)}/'),
        'plugin $pluginId did not finish loading within '
        '${timeout.inSeconds}s',
      );
      _runtimes[key] = runtime;
      return runtime;
    } catch (_) {
      // A page that never became a runtime must not leave its engine in the
      // registry: nothing owns it, and the pool has no entry that could ever
      // release it.
      await mounted?.dispose();
      rethrow;
    }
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
  PluginWebRuntime? runtimeFor(String pluginId) =>
      runtimeForKey(PluginRuntimeKey.plugin(pluginId));

  @visibleForTesting
  PluginWebRuntime? runtimeForKey(PluginRuntimeKey key) => _runtimes[key];
}

/// One queued `generated` event and the waiter that resolves once the page's
/// batch has been evaluated.
final class _QueuedGenerated {
  _QueuedGenerated(this.payload);

  final Map<String, Object?> payload;
  final Completer<void> settled = Completer<void>();

  void settle() {
    if (!settled.isCompleted) settled.complete();
  }
}

/// One draft mount that may outlive the call that started it.
final class _DraftMount {
  Future<PluginWebView>? future;

  /// Calls still waiting for or using this mount. Only reaching zero lets the
  /// view be unmounted, so a retry that joined the mount stays safe.
  int live = 0;

  /// A cleanup listener for a timed-out mount is already attached.
  bool watching = false;

  /// The mount future has settled (with a view or an error).
  bool done = false;
}

/// One generated event dropped by the queue cap, tagged with the drop sequence
/// so only a batch taken after the drop can settle its waiter.
final class _DroppedGenerated {
  _DroppedGenerated(this.seq, this.settled);

  final int seq;
  final Completer<void> settled;
}
