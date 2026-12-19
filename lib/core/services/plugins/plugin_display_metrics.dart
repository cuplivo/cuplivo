/// Display values the host pushes into plugin pages but cannot name as colours.
abstract final class PluginDisplayMetrics {
  PluginDisplayMetrics._();

  /// `MediaQuery.textScaler.scale(1)` from the mounted plugin host.
  ///
  /// The host updates this before pushing `--cpl-text-scale`; a page may read
  /// either the clock result or the CSS variable, but should not compute it.
  static double textScale = 1.0;
}
