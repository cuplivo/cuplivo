import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'plugin_catalog.dart';
import 'plugin_capability_gate.dart';
import 'plugin_data_store.dart';
import 'plugin_manifest.dart';
import 'plugin_renderer.dart';
import 'plugin_runtime_pool.dart';
import 'plugin_web_runtime.dart';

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
    this.log,
  }) {
    _pool = PluginRuntimePool(limit: limit, create: _create);
  }

  final PluginCatalog catalog;

  /// `<plugins>/<id>/data` lives under this; the gate builds the store per plugin.
  final String Function(String pluginId) storeRoot;

  /// Mounts (or returns) the page behind one plugin. In the app this is
  /// `PluginWebHostState.viewFor`; in a test it is a fake.
  final Future<PluginWebView> Function(String pluginId) mountView;

  final Duration timeout;

  /// Live pages at once; null takes the pool's platform default (3/6), which is
  /// the browser's own number.
  final int? limit;
  final Future<String?> Function(String pluginId, String prompt, String? role)?
  complete;
  final void Function(String pluginId)? openPanel;
  final void Function(String pluginId, String message)? log;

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
    return _pool.during(pluginId, () async {
      final runtime = _runtimes[pluginId];
      if (runtime == null) {
        throw StateError('plugin $pluginId has no runtime');
      }
      return runtime.render(slot: target, inputs: inputs);
    });
  }

  /// One plugin's page is going away: dropped by the pool, disabled, or
  /// uninstalled. The catalog entry stays; only the engine goes.
  Future<void> stop(String pluginId) async {
    _runtimes.remove(pluginId);
    await _pool.release(pluginId);
  }

  Future<void> dispose() async {
    _runtimes.clear();
    await _pool.dispose();
  }

  final _runtimes = <String, PluginWebRuntime>{};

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
      ),
      view: view,
      timeout: timeout,
    );
    final html = await documentFor(
      pluginId,
      manifest: manifest,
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
  /// A plugin with a page (`ui/index.html`) runs *in that page* — it is both the
  /// panel and the slot runtime — and the host injects the entry script so the
  /// plugin does not have to know the host's file layout. A plugin without one
  /// gets a minimal shell. Either way the document is loaded once
  /// (round U-WebView-Instances), and visibility is what changes later.
  static Future<String> documentFor(
    String pluginId, {
    required PluginManifest manifest,
    Future<String?> Function(String relativePath)? readFile,
  }) async {
    final read = readFile;
    final entry = manifest.entry;
    final importTag = '<script src="$entry"></script>';
    if (read != null) {
      final page = await read('ui/index.html');
      if (page != null && page.trim().isNotEmpty) {
        final lower = page.toLowerCase();
        // The plugin's own page may already load its entry; injecting twice
        // would evaluate the script twice and double every top-level binding.
        if (lower.contains(entry.toLowerCase())) return page;
        final close = lower.lastIndexOf('</body>');
        if (close == -1) return '$page\n$importTag\n';
        return '${page.substring(0, close)}$importTag\n${page.substring(close)}';
      }
    }
    return '<!doctype html><html><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width, initial-scale=1">'
        '</head><body><script src="$entry"></script></body></html>';
  }

  @visibleForTesting
  PluginWebRuntime? runtimeFor(String pluginId) => _runtimes[pluginId];
}
