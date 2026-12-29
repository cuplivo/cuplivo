/// What a slot needs from the plugin layer: one GenUI source per render.
///
/// Kept narrow so a widget test can answer without an isolate, while
/// `PluginHost` — the real implementation — owns the runtimes.
abstract interface class PluginRenderer {
  Future<String> render(
    String pluginId, {
    String op,
    String? slot,
    Map<String, Object?> inputs,
  });
}

/// What a pooled runtime must be able to do when it is dropped.
/// The pool does not care what else a runtime is.
abstract interface class DisposableRuntime {
  Future<void> dispose();
}

/// Why a plugin could not be run. The UI maps the code to one localized line;
/// [detail] is machine or plugin text and is never translated.
enum PluginHostErrorCode {
  /// Nothing is installed under that id.
  notInstalled,

  /// `plugin.json` on disk is unusable; [PluginHostException.detail] says why.
  brokenManifest,

  /// The user switched it off.
  disabled,

  /// The plugin itself failed (script error, denied call, timeout, crash).
  failed,
}

class PluginHostException implements Exception {
  const PluginHostException(this.code, [this.detail]);

  final PluginHostErrorCode code;
  final String? detail;

  @override
  String toString() => detail ?? code.name;
}
