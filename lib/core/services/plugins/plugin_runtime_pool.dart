import 'dart:async';

import 'package:flutter/foundation.dart';

import 'plugin_renderer.dart';

/// Identity of one page, not one plugin.
///
/// A plugin can have several pages alive at once — two conversations, each
/// showing the same plugin. [pluginId] says which plugin owns the page;
/// [instanceId] says which page. The default instance keeps the existing
/// slot/panel behaviour, while a side-panel tab supplies its anchor.
@immutable
final class PluginRuntimeKey {
  const PluginRuntimeKey({required this.pluginId, this.instanceId = 'default'})
    : assert(pluginId != '', 'a runtime key needs a plugin id'),
      assert(instanceId != '', 'a runtime key needs an instance id');

  const PluginRuntimeKey.plugin(this.pluginId) : instanceId = 'default';

  /// The page one conversation shows for this plugin.
  ///
  /// A11d: a game is one conversation, not one tool call, so every call in the
  /// conversation opens (or pushes to) this same page. A second call focuses the
  /// tab instead of loading another copy of the board.
  static PluginRuntimeKey conversation(
    String pluginId,
    String conversationId,
  ) => PluginRuntimeKey(pluginId: pluginId, instanceId: 'conv:$conversationId');

  /// The instance id a toolbar or a settings page uses, so it is one page of its
  /// own rather than the shared footer/slot engine (round A11k).
  static String surfaceInstanceId(String surface) => 'surface:$surface';

  /// The engine a footer or a slot draws with. Not a page: nothing visible owns
  /// it, so its lifetime is the pool's idle window.
  static const String defaultInstanceId = 'default';

  final String pluginId;
  final String instanceId;

  /// The conversation this page belongs to, or null when it is not a
  /// conversation page (the default engine, a settings or workspace surface).
  String? get conversationId => instanceId.startsWith('conv:')
      ? instanceId.substring('conv:'.length)
      : null;

  String get id => 'plugin:$pluginId:$instanceId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PluginRuntimeKey &&
          pluginId == other.pluginId &&
          instanceId == other.instanceId;

  @override
  int get hashCode => Object.hash(pluginId, instanceId);

  @override
  String toString() => id;
}

/// Keeps at most [limit] plugin runtimes alive, the way the app's own browser
/// keeps at most `liveViewLimit` WebViews (round U-Runtime-Pool: same rules, the
/// numbers are copied rather than invented).
///
/// One mapping differs from a browser tab, and it has to be said out loud: a
/// plugin's slot runtime is **never visible**. Slots return a GenUI tree and
/// Flutter draws it, so the WebView behind a footer is invisible by construction.
/// "Visible is pinned" would therefore pin everything; the pin here is
/// "a panel is open" or "a render is in flight" — the two states in which
/// killing the runtime would break something the user is looking at.
class PluginRuntimePool {
  PluginRuntimePool({
    required this.create,
    int? limit,
    this.idleRelease = const Duration(minutes: 30),
  }) : limit = limit ?? defaultLimit;

  /// Same numbers as `BrowserService.liveViewLimit`: 6 on a desktop, 3 on a
  /// phone. Two WebView pools in one app should not disagree about what a phone
  /// can hold.
  static const int desktopLimit = 6;
  static const int mobileLimit = 3;

  static int get defaultLimit =>
      const {
        TargetPlatform.macOS,
        TargetPlatform.windows,
        TargetPlatform.linux,
      }.contains(defaultTargetPlatform)
      ? desktopLimit
      : mobileLimit;

  final Future<Object> Function(PluginRuntimeKey key) create;
  final int limit;

  /// How long an empty pool waits before releasing everything, as the browser
  /// does (its own timer is 30 minutes).
  final Duration idleRelease;

  final _entries = <PluginRuntimeKey, _Entry>{};

  /// One in-flight [create] per key. Two surfaces preparing the same page share
  /// one runtime: without this, `acquire` called twice creates two runtimes for
  /// one engine, and stopping the orphaned one would kill the live page.
  final _creating = <PluginRuntimeKey, Future<Object>>{};
  final _panels = <PluginRuntimeKey>{};
  Timer? _idle;

  int get liveCount => _entries.length;

  /// Live runtime identities. Two instances of one plugin are two entries here,
  /// not one; the client uses this to stop every instance of an uninstalled
  /// plugin.
  Set<PluginRuntimeKey> get liveKeys => _entries.keys.toSet();

  /// Stable ids, useful in tests and logs. Two instances of one plugin are two
  /// entries here, not one.
  @visibleForTesting
  Set<String> get liveIds => _entries.keys.map((key) => key.id).toSet();

  bool isLive(PluginRuntimeKey key) => _entries.containsKey(key);

  /// The runtime for [key], created if there is room.
  ///
  /// If every live runtime is pinned, this throws rather than exceeding the
  /// limit: a bound that silently does not hold is not a bound.
  Future<Object> acquire(PluginRuntimeKey key) async {
    final existing = _entries[key];
    if (existing != null) {
      existing.touch();
      _scheduleIdle();
      return existing.runtime;
    }
    final pending = _creating[key];
    if (pending != null) {
      // Join the creation already in flight; the first acquire owns the limit
      // check and the entry. This one only counts as another use.
      final runtime = await pending;
      _entries.putIfAbsent(key, () => _Entry(runtime)).touch();
      _scheduleIdle();
      return runtime;
    }
    // Register the in-flight creation *before* the eviction await: a concurrent
    // acquire for this key must join it even while a victim is still disposing,
    // or a full pool would create two runtimes for one page.
    final completer = Completer<Object>();
    completer.future.ignore();
    _creating[key] = completer.future;
    try {
      if (_entries.length >= limit) {
        await _evictOne(key);
      }
      final runtime = await create(key);
      _entries.putIfAbsent(key, () => _Entry(runtime)).touch();
      // Every acquire restarts the idle window, so a pool that is used stays
      // alive and one that is only ever created still gets reclaimed.
      _scheduleIdle();
      if (!completer.isCompleted) completer.complete(runtime);
      return runtime;
    } catch (error, stack) {
      if (!completer.isCompleted) completer.completeError(error, stack);
      rethrow;
    } finally {
      _creating.remove(key);
    }
  }

  /// A panel is the only surface that is ever *shown*, so it is what pins a
  /// runtime in practice. A side-panel tab pins its own instance; closing that
  /// tab unpins only that instance.
  void setPanelOpen(PluginRuntimeKey key, bool open) {
    if (open) {
      _panels.add(key);
      _entries[key]?.touch();
    } else {
      _panels.remove(key);
      _scheduleIdle();
    }
  }

  /// Wraps one render: a runtime must not be evicted mid round trip.
  Future<T> during<T>(PluginRuntimeKey key, Future<T> Function() body) async {
    final entry = _entries[key];
    if (entry != null) {
      entry.rendering++;
      entry.touch();
    }
    try {
      return await body();
    } finally {
      if (entry != null && entry.rendering > 0) entry.rendering--;
      _scheduleIdle();
    }
  }

  /// Drops one instance now — used when a tab closes or the platform reports
  /// that one page died. Other instances of the same plugin stay alive.
  Future<void> release(PluginRuntimeKey key) async {
    final entry = _entries.remove(key);
    _panels.remove(key);
    if (entry != null) await _dispose(entry);
    _scheduleIdle();
  }

  Future<void> dispose() async {
    _cancelIdle();
    final entries = _entries.values.toList();
    _entries.clear();
    _panels.clear();
    for (final entry in entries) {
      await _dispose(entry);
    }
  }

  bool _pinned(PluginRuntimeKey key) {
    final entry = _entries[key];
    if (entry == null) return false;
    return entry.rendering > 0 || _panels.contains(key);
  }

  Future<void> _evictOne(PluginRuntimeKey incoming) async {
    PluginRuntimeKey? victim;
    for (final key in _entries.keys) {
      if (key == incoming || _pinned(key)) continue;
      final current = victim;
      if (current == null ||
          _entries[key]!.usedAt.isBefore(_entries[current]!.usedAt)) {
        victim = key;
      }
    }
    if (victim == null) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'plugin_runtime_limit: $limit pages are each showing something',
      );
    }
    await release(victim);
  }

  void _cancelIdle() {
    _idle?.cancel();
    _idle = null;
  }

  void _scheduleIdle() {
    _cancelIdle();
    if (_entries.isEmpty) return;
    _idle = Timer(idleRelease, () {
      // Nothing is holding a runtime any more: releasing all of them is what the
      // browser does after its own idle window.
      for (final key in _entries.keys.toList()) {
        if (_pinned(key)) continue;
        unawaited(release(key));
      }
    });
  }

  Future<void> _dispose(_Entry entry) async {
    final runtime = entry.runtime;
    if (runtime is DisposableRuntime) await runtime.dispose();
  }
}

class _Entry {
  _Entry(this.runtime) : usedAt = DateTime.now();

  final Object runtime;
  DateTime usedAt;
  int rendering = 0;

  void touch() => usedAt = DateTime.now();
}
