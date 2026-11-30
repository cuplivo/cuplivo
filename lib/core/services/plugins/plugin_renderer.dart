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
