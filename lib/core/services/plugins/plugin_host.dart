import 'dart:async';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'plugin_capability_gate.dart';
import 'plugin_catalog.dart';
import 'plugin_data_store.dart';
import 'plugin_log_ring.dart';
import 'plugin_manifest.dart';
import 'plugin_renderer.dart';
import 'plugin_runtime.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// Owns every installed plugin's runtime and answers slot renders.
///
/// One [PluginRuntime] per plugin, created lazily and reused: the Lua state is
/// long-lived (round 2d, variant 乙), so a plugin's `main.lua` is parsed once.
/// Calls from different plugins never share an isolate; calls for the same
/// plugin are serialized by that isolate's mailbox.
class PluginHost implements PluginRenderer {
  PluginHost({
    required this.catalog,
    required this.kernel,
    this.log,
    this.timeout = const Duration(seconds: 60),
    this.complete,
    this.openPanel,
  });

  /// Per-dispatch budget, forwarded to every runtime it starts.
  final Duration timeout;

  /// Asks the model the user configured — the `llm` capability's only door.
  /// The app injects this; the host never resolves a provider itself.
  final Future<String?> Function(String pluginId, String prompt, String? role)?
  complete;

  /// Opens one plugin's page. The app decides what "open" means on its
  /// surface (a dialog on desktop, a page on mobile).
  final void Function(String pluginId)? openPanel;

  final PluginCatalog catalog;

  /// `assets/plugins/lua.wasm`.
  final Uint8List kernel;

  final void Function(String pluginId, String message)? log;

  final _runtimes = <String, PluginRuntime>{};
  final _logs = <String, PluginLogRing>{};
  final _gates = <String, PluginCapabilityGate>{};
  final _loaded = <String>{};

  /// One in-flight chain per plugin: renders for the same plugin run one at
  /// a time, because the Lua state is shared and a second dispatch would
  /// tear down the suspended one.
  final _tail = <String, Future<void>>{};
  final _starting = <String, Future<PluginRuntime>>{};

  /// One counter per plugin, bumped by `stop`. A start captures the value it
  /// began at and throws its own isolate away if the value moved — which is
  /// exactly "a stop happened while I was starting", without having to guess
  /// from timing or from which future is in the map.
  final _generation = <String, int>{};

  /// Renders one op for an installed plugin and returns the GenUI source.
  ///
  /// Throws [PluginHostException] with a message the UI can show verbatim: a
  /// broken manifest, a disabled plugin, a plugin-side error, or a denied call.
  @override
  /// Renders one slot.
  ///
  /// [slot] and [inputs] reach the plugin as `config` — the kernel calls
  /// `panel_state(config)`, and replaces `env.config` on every call, so this is
  /// the one honest channel for "which slot, with what". A plugin that ignores
  /// it keeps working, which is why every existing slot could land first.
  Future<String> render(
    String pluginId, {
    String op = 'panel_state',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) {
    return _serialize(
      pluginId,
      () => _renderOnce(pluginId, op, <String, Object?>{
        'slot': ?slot,
        'inputs': inputs,
      }),
    );
  }

  /// Runs [body] after every earlier render for the same plugin finished.
  Future<T> _serialize<T>(String pluginId, Future<T> Function() body) {
    final previous = _tail[pluginId] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = previous.then((_) async {
      try {
        completer.complete(await body());
      } catch (error, stack) {
        // A dispatch that timed out or trapped may have left the isolate in an
        // unknown state (a loop that never yields, a corrupted Lua stack). Drop
        // it so the next render starts a fresh runtime instead of paying the
        // timeout again for the rest of the session.
        await _discardRuntime(pluginId);
        completer.completeError(
          // A timeout or a bare runtime error reaches the slot as the same
          // localized sentence as any other failure; a host exception the
          // path already built (disabled, broken manifest) keeps its code.
          error is PluginHostException
              ? error
              : PluginHostException(PluginHostErrorCode.failed, '$error'),
          stack,
        );
      }
    });
    _tail[pluginId] = next;
    return completer.future;
  }

  /// Forgets the runtime and its loaded flag so the next render rebuilds.
  Future<void> _discardRuntime(String pluginId) async {
    final runtime = _runtimes.remove(pluginId);
    _loaded.remove(pluginId);
    _gates.remove(pluginId);
    if (runtime == null) return;
    try {
      await runtime.dispose();
    } catch (_) {
      // The isolate may already be gone; that is the outcome we wanted.
    }
  }

  Future<String> _renderOnce(
    String pluginId,
    String op,
    Map<String, Object?> context,
  ) async {
    final entry = await catalog.read(pluginId);
    if (entry == null) {
      throw const PluginHostException(PluginHostErrorCode.notInstalled);
    }
    final manifest = entry.manifest;
    if (manifest == null) {
      throw PluginHostException(
        PluginHostErrorCode.brokenManifest,
        entry.error,
      );
    }
    if (!await catalog.isEnabled(pluginId)) {
      throw const PluginHostException(PluginHostErrorCode.disabled);
    }

    final runtime = await _runtimeFor(pluginId, manifest);
    if (!_loaded.contains(pluginId)) {
      await runtime.load(
        await catalog.readScript(pluginId),
        config: const <String, Object?>{},
      );
      _loaded.add(pluginId);
    }

    final result = await runtime.call(op, config: context);
    if (result['ok'] != true) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        '${result['error'] ?? ''}',
      );
    }
    final source = result['result'];
    if (source is! String) {
      throw const PluginHostException(PluginHostErrorCode.notGenUi);
    }
    return source;
  }

  /// Whether an isolate for [pluginId] is being built right now. Exposed so a
  /// test can stop a plugin *during* its start instead of guessing at timing.
  @visibleForTesting
  bool isStarting(String pluginId) => _starting.containsKey(pluginId);

  /// The last lines a plugin logged (newest last), for `plugin_logs` and the
  /// plugin's detail page. Absent plugin means no lines, never null-stream.
  List<String> logsFor(String pluginId) =>
      _logs[pluginId]?.recent ?? const <String>[];

  PluginLogRing _logRing(String pluginId) =>
      _logs.putIfAbsent(pluginId, PluginLogRing.new);

  /// Stops a plugin's isolate (disable, uninstall, timeout recovery).
  Future<void> stop(String pluginId) async {
    // The gate froze the manifest this runtime loaded. Once the runtime is
    // gone, a re-enabled plugin must be judged by its current manifest, not by
    // the grants of the code it used to run.
    _gates.remove(pluginId);
    // A start already in flight would otherwise land *after* this and leave an
    // isolate running with the gate that was just dropped. Bumping the
    // generation is what tells it; the await below is only for tidiness.
    _generation[pluginId] = (_generation[pluginId] ?? 0) + 1;
    final starting = _starting[pluginId];
    if (starting != null) {
      try {
        await starting;
      } catch (_) {
        // The start failed for its own reason; nothing was left behind.
      }
    }
    final runtime = _runtimes.remove(pluginId);
    _loaded.remove(pluginId);
    await runtime?.dispose();
  }

  Future<void> dispose() async {
    final runtimes = _runtimes.values.toList();
    _runtimes.clear();
    _loaded.clear();
    for (final runtime in runtimes) {
      await runtime.dispose();
    }
  }

  Future<PluginRuntime> _runtimeFor(String pluginId, PluginManifest manifest) {
    final existing = _runtimes[pluginId];
    if (existing != null) return Future<PluginRuntime>.value(existing);
    final generation = _generation[pluginId] ?? 0;
    // Two callers can arrive before the isolate is up; both must share it.
    return _starting.putIfAbsent(
      pluginId,
      () => _startRuntime(pluginId, manifest, generation),
    );
  }

  Future<PluginRuntime> _startRuntime(
    String pluginId,
    PluginManifest manifest,
    int generation,
  ) async {
    final gate = _gates.putIfAbsent(
      pluginId,
      () => PluginCapabilityGate(
        pluginId: pluginId,
        manifest: manifest,
        store: PluginDataStore(
          root: p.join(
            catalog.directory.path,
            pluginId,
            PluginCatalog.dataDirName,
          ),
        ),
        complete: complete,
        openPanel: openPanel == null ? null : () => openPanel!(pluginId),
        log: (message) {
          _logRing(pluginId).add(message);
          log?.call(pluginId, message);
        },
      ),
    );

    try {
      final runtime = await PluginRuntime.start(
        kernel: kernel,
        pluginId: pluginId,
        hostCall: gate.call,
        timeout: timeout,
      );
      if ((_generation[pluginId] ?? 0) != generation) {
        // `stop` ran while this was starting: it is not wanted, and nobody
        // will ever render it. Dispose and report the stop, so the caller
        // sees a refusal instead of a runtime that is already gone.
        await runtime.dispose();
        throw const PluginHostException(PluginHostErrorCode.disabled);
      }
      _runtimes[pluginId] = runtime;
      return runtime;
    } finally {
      _starting.remove(pluginId);
    }
  }
}

/// Why a render failed, so the UI can say it in the user's language.
enum PluginHostErrorCode {
  /// Nothing is installed under that id.
  notInstalled,

  /// `plugin.json` on disk is unusable; [PluginHostException.detail] says why.
  brokenManifest,

  /// The user switched it off.
  disabled,

  /// The plugin itself failed (Lua error, denied call, timeout).
  failed,

  /// It answered, but not with a GenUI source.
  notGenUi,
}

class PluginHostException implements Exception {
  const PluginHostException(this.code, [this.detail]);

  final PluginHostErrorCode code;

  /// Machine or plugin text (validator output, Lua error). Never translated.
  final String? detail;

  @override
  String toString() => detail ?? code.name;
}
