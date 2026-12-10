import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'plugin_catalog.dart';
import 'plugin_capability_gate.dart';
import 'plugin_data_store.dart';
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
