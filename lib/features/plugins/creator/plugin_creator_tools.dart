/// The four tools the creator kit adds while its local switch is on.
///
/// One switch, four tools: the assistant's `localToolIds` carries
/// `plugin_creator`, and this set is what that id adds. Naming them here rather
/// than scattering string literals keeps the definitions, the handler and the
/// tool card reading the same words.
abstract final class PluginCreatorToolNames {
  const PluginCreatorToolNames._();

  static const String create = 'plugin_new';
  static const String write = 'plugin_write';
  static const String tryRun = 'plugin_try';
  static const String install = 'plugin_install';

  static const Set<String> all = {create, write, tryRun, install};
}
