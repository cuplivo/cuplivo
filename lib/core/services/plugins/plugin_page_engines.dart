import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../utils/platform_utils.dart';
import 'plugin_renderer.dart';
import 'plugin_runtime_pool.dart';
import 'plugin_page_engine.dart';
import 'plugin_web_sandbox.dart';
import 'plugin_web_runtime.dart';

/// Every plugin page engine in the app, one per runtime key.
///
/// The page widget owns *placement*; this owns the engine's lifetime. A surface
/// asks for its key and gets the same engine the runtime pool created for it, so
/// the document behind a footer and the document in a panel are one document
/// (round U-Panel-Surface), and the view that shows it can be mounted anywhere in
/// the tree without a second WebView.
///
/// A singleton on purpose: the callers that acquire a page are widgets, while the
/// client that creates its runtime sits behind the plugin provider, and neither
/// has the other's context (same reason the old app-level host kept a static
/// handle).
class PluginPageEngines {
  PluginPageEngines({this.mountTimeout = const Duration(seconds: 15)});

  static final PluginPageEngines instance = PluginPageEngines();

  /// How long an engine may take to create its controller.
  ///
  /// A platform view that never calls back would otherwise leave every slot
  /// waiting forever — a spinner with no end is worse than an error the user can
  /// read and the next render can retry.
  Duration mountTimeout;

  /// The cap on one theme `evaluate`. Same value the client uses for its own
  /// one-shot evaluates, so a stalled page cannot keep stale colours in place.
  Duration evaluateTimeout = pluginEvaluateTimeout;

  /// Test seam: a widget test has no `InAppWebViewPlatform`, so it must be able
  /// to say "a page can mount" or "there is no engine here" without asking the
  /// host platform.
  @visibleForTesting
  bool? mountable;

  /// Test seam: build an engine without a platform view, so the page host's
  /// attach, drop and recovery rules are testable. The callback receives the key
  /// and the engine's own termination handler.
  @visibleForTesting
  Future<PluginPageEngine> Function(
    PluginRuntimeKey key,
    void Function() onTerminated,
  )?
  debugCreateEngine;

  /// Told when a page was dropped because the platform took it away. The
  /// provider cancels the calls waiting on it and stops the runtime.
  void Function(PluginRuntimeKey key)? onPageDropped;

  /// Told when the app's theme changed, with the new tokens. The provider stores
  /// them for documents composed later and pushes them to the live pages.
  void Function(Map<String, String> tokens)? onThemeChanged;

  /// Told when a surface starts or stops showing one page. The provider turns
  /// this into the pool pin and the page's `panelOpened` notice.
  void Function(PluginRuntimeKey key, bool visible)? onVisibilityChanged;

  final _engines = <PluginRuntimeKey, PluginPageEngine>{};
  final _starting = <PluginRuntimeKey, Future<PluginPageEngine>>{};
  final _claims = <PluginRuntimeKey, Object>{};
  final _visibleOwners = <PluginRuntimeKey, Object>{};
  final _waiting = <PluginRuntimeKey, Set<Object>>{};
  final _dropped = StreamController<PluginRuntimeKey>.broadcast();
  final _contested = StreamController<PluginRuntimeKey>.broadcast();
  final _claimChanges = StreamController<void>.broadcast();

  Map<String, String> _themeTokens = const <String, String>{};

  /// One page was dropped by the platform; whoever shows it can rebuild.
  Stream<PluginRuntimeKey> get dropped => _dropped.stream;

  /// A claim appeared or went, so a view that lost the race can try again.
  Stream<void> get claimChanges => _claimChanges.stream;

  /// A host asked for a page whose claim is held by a host that is not on
  /// screen. The claim holder hears this, lets go of the native view and the
  /// waiting host takes over (round U-WebView-Host A).
  Stream<PluginRuntimeKey> get contested => _contested.stream;

  bool get canMount => mountable ?? PlatformUtils.hasEmbeddedWebView;

  /// The latest tokens pushed by the theme scope. A provider that binds after
  /// the first push seeds its own copy from here, so the first document it
  /// composes already has the app's colours.
  Map<String, String> get themeTokens => _themeTokens;

  bool isMounted(PluginRuntimeKey key) => _engines.containsKey(key);

  @visibleForTesting
  Set<PluginRuntimeKey> get mountedKeys => _engines.keys.toSet();

  /// Whether some host currently owns [key]'s visible view.
  bool isClaimed(PluginRuntimeKey key) => _claims.containsKey(key);

  /// Whether some host is actually showing [key] right now.
  bool isVisible(PluginRuntimeKey key) => _visibleOwners.containsKey(key);

  /// Records one host's visibility. The provider turns the transitions into the
  /// pool pin and the page's `panelOpened` notice.
  void reportVisibility(PluginRuntimeKey key, Object owner, bool visible) {
    final current = _visibleOwners[key];
    if (visible) {
      if (identical(current, owner)) return;
      _visibleOwners[key] = owner;
      onVisibilityChanged?.call(key, true);
      return;
    }
    if (!identical(current, owner)) return;
    _visibleOwners.remove(key);
    onVisibilityChanged?.call(key, false);
    // A host was refused while this one was on screen and has been waiting for
    // it to leave. Now it has: let the claim holder stand down.
    if (_waiting[key]?.isNotEmpty ?? false) {
      if (!_contested.isClosed) _contested.add(key);
    }
  }

  /// Claims one engine for one host. A second host is refused: mounting the same
  /// native view twice is the bug the app-level host existed to prevent.
  bool claim(PluginRuntimeKey key, Object owner) {
    final current = _claims[key];
    if (current == null || identical(current, owner)) {
      _claims[key] = owner;
      if (current == null) _waiting.remove(key);
      if (current == null) _claimChanged();
      return true;
    }
    _waiting.putIfAbsent(key, () => <Object>{}).add(owner);
    // The holder is not on screen: ask it to stand down so this host can take
    // the view over. A visible holder is never taken from — the second host
    // shows a readable placeholder instead (which the callers prevent); if it
    // leaves the screen later, `reportVisibility` asks again.
    if (!_visibleOwners.containsKey(key) && !_contested.isClosed) {
      _contested.add(key);
    }
    return false;
  }

  void _claimChanged() {
    if (!_claimChanges.isClosed) _claimChanges.add(null);
  }

  void releaseClaim(PluginRuntimeKey key, Object owner) {
    final waiters = _waiting[key];
    if (waiters != null) {
      waiters.remove(owner);
      if (waiters.isEmpty) _waiting.remove(key);
    }
    if (!identical(_claims[key], owner)) return;
    _claims.remove(key);
    if (identical(_visibleOwners[key], owner)) {
      _visibleOwners.remove(key);
      onVisibilityChanged?.call(key, false);
    }
    _claimChanged();
  }

  /// The engine behind [key], created on first use.
  ///
  /// A runtime and the page that shows it ask for the same key; the second call
  /// joins the first one's mount instead of creating a second engine.
  Future<PluginPageEngine> viewFor(PluginRuntimeKey key) {
    final pending = _starting[key];
    if (pending != null) return pending;
    final existing = _engines[key];
    if (existing != null) {
      if (!existing.isDisposed) {
        return Future<PluginPageEngine>.value(existing);
      }
      _engines.remove(key);
    }
    final hook = debugCreateEngine;
    if (hook != null) {
      PluginPageEngine? created;
      final future =
          hook(key, () {
            final engine = created;
            if (engine != null) _terminate(key, engine);
          }).timeout(
            mountTimeout,
            onTimeout: () => throw PluginHostException(
              PluginHostErrorCode.failed,
              'the plugin engine did not start within ${mountTimeout.inSeconds}s',
            ),
          );
      _starting[key] = future;
      return future.then(
        (engine) {
          created = engine;
          if (identical(_starting[key], future)) {
            _starting.remove(key);
            if (!engine.isDisposed) _engines[key] = engine;
          }
          return engine;
        },
        onError: (Object error) {
          if (identical(_starting[key], future)) {
            _starting.remove(key);
            onPageDropped?.call(key);
          }
          throw error;
        },
      );
    }
    if (!canMount) {
      return Future<PluginPageEngine>.error(
        PluginHostException(
          PluginHostErrorCode.failed,
          'this build has no plugin engine',
        ),
      );
    }
    late final PluginPageEngine engine;
    engine = PluginPageEngine(
      key: key,
      onTerminated: () => _terminate(key, engine),
      onDisposed: () => _forget(key, engine),
    );
    _engines[key] = engine;
    final completer = Completer<PluginPageEngine>();
    completer.future.ignore();
    _starting[key] = completer.future;
    unawaited(_begin(key, engine, completer));
    return completer.future;
  }

  Future<void> _begin(
    PluginRuntimeKey key,
    PluginPageEngine engine,
    Completer<PluginPageEngine> completer,
  ) async {
    try {
      await engine.start().timeout(
        mountTimeout,
        onTimeout: () => throw PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin engine did not start within ${mountTimeout.inSeconds}s',
        ),
      );
      if (!completer.isCompleted) completer.complete(engine);
    } catch (error, stack) {
      final current = identical(_engines[key], engine);
      if (current) {
        _engines.remove(key);
        if (_claims.remove(key) != null) _claimChanged();
        // A mount timeout is the page going away before it ever started:
        // anyone waiting on it must hear about it, or the wait tool hangs.
        // Announce it before the dispose await, so an engine created while
        // this one is being disposed is never mistaken for the failed one.
        onPageDropped?.call(key);
      }
      try {
        await engine.dispose();
      } catch (disposeError) {
        debugPrint('${key.id}: engine dispose failed: $disposeError');
      }
      if (!completer.isCompleted) completer.completeError(error, stack);
    } finally {
      if (identical(_starting[key], completer.future)) {
        _starting.remove(key);
      }
    }
  }

  /// Drops one page's engine — a draft that will never enter the pool, an
  /// evicted runtime, a prepare that failed after the engine was created.
  void unmount(PluginRuntimeKey key) {
    final engine = _engines.remove(key);
    _starting.remove(key);
    _takeClaimAndNotify(key);
    if (engine != null) unawaited(engine.dispose());
  }

  /// Forgets an engine the registry no longer owns. Called from the engine's own
  /// dispose, so a runtime that stops the page keeps the map honest.
  void _forget(PluginRuntimeKey key, PluginPageEngine engine) {
    if (!identical(_engines[key], engine)) return;
    _engines.remove(key);
    _takeClaimAndNotify(key);
  }

  /// The platform killed the page. Talk about it, then let the surface rebuild.
  void _terminate(PluginRuntimeKey key, PluginPageEngine engine) {
    if (!identical(_engines[key], engine)) {
      unawaited(engine.dispose());
      return;
    }
    _engines.remove(key);
    _starting.remove(key);
    final notified = _takeClaimAndNotify(key);
    unawaited(engine.dispose());
    onPageDropped?.call(key);
    if (!notified && !_dropped.isClosed) _dropped.add(key);
  }

  /// Gives up the claim and visibility for [key] and tells a host that held the
  /// claim that its engine is gone, so it runs its own recovery. An engine with
  /// no host is not announced: there is nothing to rebuild, and telling every
  /// listener would turn an intentional stop into a recovery loop.
  bool _takeClaimAndNotify(PluginRuntimeKey key) {
    _waiting.remove(key);
    final owner = _claims.remove(key);
    final visibleOwner = _visibleOwners.remove(key);
    if (visibleOwner != null) onVisibilityChanged?.call(key, false);
    if (owner == null) return false;
    _claimChanged();
    if (!_dropped.isClosed) _dropped.add(key);
    return true;
  }

  /// Rewrites the theme block in every live page.
  ///
  /// New documents get the tokens when they are composed (the provider keeps the
  /// latest map); a page that is already loaded hears about a switch through one
  /// `evaluate`, and never through a reload.
  Future<void> updateTheme(Map<String, String> tokens) async {
    _themeTokens = Map<String, String>.unmodifiable(tokens);
    final handler = onThemeChanged;
    handler?.call(tokens);
    // The provider pushes the same tokens to the runtime views it owns; this
    // loop is what reaches an engine it does not (a page whose runtime failed to
    // prepare, a draft, a test). The script replaces one style block, so
    // applying it twice changes nothing.
    final script = PluginSandbox.themeScript(tokens);
    // One evaluate per page, each independently bounded: a stalled page must
    // not keep the others on stale colours.
    await Future.wait([
      for (final engine in _engines.values.toList(growable: false))
        _pushTheme(engine, script),
    ]);
  }

  Future<void> _pushTheme(PluginPageEngine engine, String script) async {
    try {
      await engine.evaluate(script).timeout(evaluateTimeout);
    } catch (error) {
      debugPrint('${engine.key.id}: theme update failed: $error');
    }
  }

  /// Simulates the platform taking a page away. The platform callbacks need an
  /// engine, and a widget test has none; what a surface does afterwards is the
  /// part worth pinning.
  @visibleForTesting
  void debugDrop(PluginRuntimeKey key) {
    final engine = _engines[key];
    if (engine != null) _terminate(key, engine);
  }

  @visibleForTesting
  Future<void> debugReset() async {
    final engines = _engines.values.toList(growable: false);
    _engines.clear();
    _starting.clear();
    _claims.clear();
    _visibleOwners.clear();
    _waiting.clear();
    _claimChanged();
    for (final engine in engines) {
      await engine.dispose();
    }
    onPageDropped = null;
    onThemeChanged = null;
    onVisibilityChanged = null;
    mountable = null;
    debugCreateEngine = null;
    mountTimeout = const Duration(seconds: 15);
    evaluateTimeout = pluginEvaluateTimeout;
  }
}
