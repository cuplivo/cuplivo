import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'plugin_manifest.dart';

/// What a plugin page is allowed to reach, expressed as the one thing a browser
/// actually enforces: a Content-Security-Policy.
///
/// The Lua kernel was deny-by-default because it had no I/O at all. A page is the
/// opposite — it can `fetch` anything — so the policy has to be written down and
/// handed to the engine with the document. The capability decides whether the
/// network is open; the manifest's `http.allow` decides how wide.
///
/// The document is served from the plugin's own loopback origin
/// (`PluginPageOrigin`), so `'self'` names only this plugin's files: a neighbour
/// is a different origin, has no CORS header and cannot be read. The policy is
/// still what decides the network (`connect-src`) and what may run
/// (`script-src`, hashes only).
abstract final class PluginSandbox {
  PluginSandbox._();

  /// The nine colours a plugin's own page may read, plus the host text scale.
  ///
  /// One table, because a tenth value added by guesswork is how a page ends up
  /// with a colour the app never had:
  ///
  /// | variable | source |
  /// | --- | --- |
  /// | `--cpl-bg` | `ColorScheme.surface` |
  /// | `--cpl-card` | `AppSemanticColors.surfaceCard`, else `ColorScheme.surfaceContainerLow` |
  /// | `--cpl-fg` | `ColorScheme.onSurface` |
  /// | `--cpl-sec` | `ColorScheme.onSurfaceVariant` |
  /// | `--cpl-line` | `AppSemanticColors.hairline`, else `ColorScheme.outlineVariant` |
  /// | `--cpl-ok` | `AppSemanticColors.success`, else `ColorScheme.tertiary` |
  /// | `--cpl-warn` | `AppSemanticColors.warning`, else `ColorScheme.error` |
  /// | `--cpl-error` | `ColorScheme.error` |
  /// | `--cpl-primary` | `ColorScheme.primary` |
  /// | `--cpl-text-scale` | `MediaQuery.textScaler.scale(1)`; a number, not a colour |
  ///
  /// The producer is `pluginThemeTokens` in
  /// `features/plugins/widgets/plugin_theme_scope.dart`, which is the only place
  /// that can see the app's theme.
  static const List<String> themeVariables = <String>[
    '--cpl-bg',
    '--cpl-card',
    '--cpl-fg',
    '--cpl-sec',
    '--cpl-line',
    '--cpl-ok',
    '--cpl-warn',
    '--cpl-error',
    '--cpl-primary',
    '--cpl-text-scale',
  ];

  /// The id of the one style block the host owns. Rewritten by
  /// [themeScript]; never duplicated.
  static const String themeStyleId = 'cpl-theme';

  /// The block itself, for a document that is being composed.
  static String themeStyle(Map<String, String> tokens) =>
      '<style id="$themeStyleId">:root{${_themeBody(tokens)}}</style>';

  /// The same block, rewritten in a page that is already loaded.
  ///
  /// Finds the block by id and replaces its text: a second `<style>` per theme
  /// switch is how a page collects one per switch, and creating the element
  /// when it is missing keeps a page composed without tokens repairable.
  static String themeScript(Map<String, String> tokens) {
    final body = _themeBody(tokens).replaceAll("'", r"\'");
    return "(function(){var e=document.getElementById('$themeStyleId');"
        'if(!e||e.tagName!=="STYLE"){if(e)e.remove();'
        'e=document.createElement("style");e.id="$themeStyleId";'
        '(document.head||document.documentElement).appendChild(e);}'
        "e.textContent=':root{$body}';})();";
  }

  static String _themeBody(Map<String, String> tokens) => [
    for (final name in themeVariables)
      if (tokens[name] != null) '$name:${tokens[name]}',
  ].join(';');

  /// The `connect-src` value for [manifest].
  ///
  /// - no `http` capability → `'none'`: the capability is what makes the consent
  ///   card true, so a plugin without it cannot talk to anything.
  /// - capability but no `http.allow` → `*`: asking for the capability is asking
  ///   for the network, and a blank list is not a narrower request.
  /// - otherwise exactly what the manifest lists, with two repairs that are the
  ///   host's job rather than the author's:
  ///   a bare host gets `https://` (a scheme-less host-source inherits the
  ///   document's scheme, and this document is served over `http`, so
  ///   `api.example.com` would only reach `http://api.example.com`), and
  ///   `*.example.com` also allows `example.com` (CSP matches subdomains only,
  ///   which silently breaks the common case of "my provider and its API
  ///   subdomain").
  static String connectSource(
    PluginManifest manifest, {
    bool allowNetwork = true,
  }) {
    // A creator-mode dry run passes false: the document may be evaluated, but
    // nothing in it may reach the network, whatever its manifest declares.
    if (!allowNetwork) return "'none'";
    if (!manifest.capabilities.contains(PluginCapabilities.http)) {
      return "'none'";
    }
    final declared = manifest.httpAllow;
    if (declared.isEmpty) return '*';

    final sources = <String>{};
    for (final raw in declared) {
      final entry = raw.trim().toLowerCase();
      if (entry.isEmpty) continue;
      if (entry == '*') return '*';
      if (entry.endsWith(':') && !entry.contains('/')) {
        // A scheme wildcard such as `https:` — the author asked for the whole
        // web over one scheme.
        sources.add(entry);
        continue;
      }
      final withScheme = entry.contains('://') ? entry : 'https://$entry';
      sources.add(withScheme);
      final host = Uri.tryParse(withScheme)?.host ?? '';
      if (host.startsWith('*.')) {
        sources.add(withScheme.replaceFirst('*.', ''));
      }
    }
    if (sources.isEmpty) return "'none'";
    return sources.join(' ');
  }

  /// The full policy. Scripts are admitted by hash, never by `'unsafe-inline'`:
  /// the document is composed here, so every script it needs has a digest, and
  /// anything injected at runtime — a model reply rendered as HTML, say — has
  /// none and does not run.
  ///
  /// `'self'` is this plugin's own origin and nobody else's — each plugin gets a
  /// loopback origin of its own (`PluginPageOrigin`) — so the resources a page
  /// ships beside itself can load: styles, fonts and images. It is deliberately
  /// **not** in `script-src`: scripts are admitted by hash only, which is also
  /// what keeps `navigator.serviceWorker.register` from fetching a worker script,
  /// and `worker-src 'none'` says so out loud. A worker is never a page.
  static String policy({
    required PluginManifest manifest,
    required Iterable<String> inlineScripts,
    bool allowNetwork = true,
  }) {
    final hashes = <String>{
      for (final script in inlineScripts) "sha256-${_digest(script)}",
    };
    final buffers = <String>[
      "default-src 'none'",
      "script-src ${hashes.isEmpty ? "'none'" : hashes.map((h) => "'$h'").join(' ')}",
      "worker-src 'none'",
      // Inline styles stay allowed: they cannot exfiltrate, and every sample
      // panel is a <style> block. `'self'` lets a page link its own stylesheet.
      "style-src 'self' 'unsafe-inline'",
      "img-src 'self' data:",
      "font-src 'self' data:",
      "connect-src ${connectSource(manifest, allowNetwork: allowNetwork)}",
      "form-action 'none'",
      "frame-src 'none'",
      "object-src 'none'",
      "base-uri 'none'",
    ];
    return buffers.join('; ');
  }

  /// The document a plugin runs in.
  ///
  /// The entry is inlined rather than fetched: the page is served from the
  /// plugin's own loopback origin with no file access, and its `script-src`
  /// admits only the composition's own hashes, never `'self'` — so a page cannot
  /// load an extra script at all. A plugin that ships extra scripts is therefore
  /// not supported yet; the three bundled samples are single-file.
  static String document({
    required String? page,
    required String shimSource,
    required String entrySource,
    required String policy,
    Map<String, String>? themeTokens,
  }) {
    final meta =
        '<meta http-equiv="Content-Security-Policy" content="$policy">';
    // The theme block goes in before the page's own markup: a page that wants
    // to override one value can still do it with a later rule of the same
    // specificity, while the default is always the app's own colours.
    final theme = themeTokens == null || themeTokens.isEmpty
        ? ''
        : themeStyle(themeTokens);
    // The shim goes into `<head>`, before whatever scripts the page ships: a
    // page that calls `cuplivo` at the top of its own script otherwise runs
    // before the shim exists and throws `cuplivo is not defined` — which is
    // how the usage panel came up stuck on its loading line.
    final shim = '<script>$shimSource</script>';
    // The entry stays at the end: a plugin's top-level code reads the DOM.
    final entry = '<script>$entrySource</script>';
    if (page == null || page.trim().isEmpty) {
      return '<!doctype html><html><head><meta charset="utf-8">$meta$theme$shim'
          '<meta name="viewport" content="width=device-width, initial-scale=1">'
          '</head><body>$entry</body></html>';
    }
    // An external script cannot load (its URL is not a source `script-src`
    // admits, and its body has no hash), so leaving the tag would be a promise
    // the sandbox will not keep. Dropped, not rewritten: the entry is inlined
    // below.
    var html = page.replaceAll(
      RegExp(r'<script\b[^>]*\bsrc=[^>]*>\s*</script>', caseSensitive: false),
      '',
    );
    final head = html.toLowerCase().indexOf('<head');
    if (head == -1) {
      // No head to put the policy in: prepend one. A policy that is not in the
      // document is not a policy.
      html = '<head>$meta$theme$shim</head>$html';
    } else {
      final close = html.toLowerCase().indexOf('>', head);
      html =
          '${html.substring(0, close + 1)}$meta$theme$shim${html.substring(close + 1)}';
    }
    final bodyClose = html.toLowerCase().lastIndexOf('</body>');
    if (bodyClose == -1) return '$html$entry';
    return '${html.substring(0, bodyClose)}$entry${html.substring(bodyClose)}';
  }

  static String _digest(String text) =>
      base64.encode(sha256.convert(utf8.encode(text)).bytes);
}
