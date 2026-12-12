import 'dart:async';

import 'package:flutter/foundation.dart';

import 'plugin_renderer.dart';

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

  final Future<Object> Function(String pluginId) create;
  final int limit;

  /// How long an empty pool waits before releasing everything, as the browser
  /// does (its own timer is 30 minutes).
  final Duration idleRelease;

  final _entries = <String, _Entry>{};
  final _panels = <String>{};
  Timer? _idle;

  int get liveCount => _entries.length;

  @visibleForTesting
  Set<String> get liveIds => _entries.keys.toSet();

  bool isLive(String pluginId) => _entries.containsKey(pluginId);

  /// The runtime for [pluginId], created if there is room.
  ///
  /// If every live runtime is pinned, this throws rather than exceeding the
  /// limit: a bound that silently does not hold is not a bound.
  Future<Object> acquire(String pluginId) async {
    final existing = _entries[pluginId];
    if (existing != null) {
      existing.touch();
      _scheduleIdle();
      return existing.runtime;
    }
    if (_entries.length >= limit) {
      await _evictOne(pluginId);
    }
    final runtime = await create(pluginId);
    _entries[pluginId] = _Entry(runtime);
    // Every acquire restarts the idle window, so a pool that is used stays
    // alive and one that is only ever created still gets reclaimed.
    _scheduleIdle();
    return runtime;
  }

  /// A panel is the only surface that is ever *shown*, so it is what pins a
  /// runtime in practice.
  void setPanelOpen(String pluginId, bool open) {
    if (open) {
      _panels.add(pluginId);
      _entries[pluginId]?.touch();
    } else {
      _panels.remove(pluginId);
      _scheduleIdle();
    }
  }

  /// Wraps one render: a runtime must not be evicted mid round trip.
  Future<T> during<T>(String pluginId, Future<T> Function() body) async {
    final entry = _entries[pluginId];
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

  /// Drops one runtime now — used when a plugin is disabled, uninstalled, or
  /// reported dead by the platform.
  Future<void> release(String pluginId) async {
    final entry = _entries.remove(pluginId);
    _panels.remove(pluginId);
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

  bool _pinned(String id) {
    final entry = _entries[id];
    if (entry == null) return false;
    return entry.rendering > 0 || _panels.contains(id);
  }

  Future<void> _evictOne(String incoming) async {
    String? victim;
    for (final id in _entries.keys) {
      if (id == incoming || _pinned(id)) continue;
      final current = victim;
      if (current == null ||
          _entries[id]!.usedAt.isBefore(_entries[current]!.usedAt)) {
        victim = id;
      }
    }
    if (victim == null) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'plugin_runtime_limit: $limit plugins are each showing something',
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
      for (final id in _entries.keys.toList()) {
        if (_pinned(id)) continue;
        unawaited(release(id));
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
