import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../l10n/app_localizations.dart';

/// One human sentence per capability, shared by the consent card and the
/// detail page so the two can never disagree about what a plugin was granted.
///
/// All eighteen live in ARB; a capability without a translation falls back to
/// its machine name rather than disappearing from the list.
String pluginCapabilityLabel(AppLocalizations l10n, String capability) {
  return switch (capability) {
    PluginCapabilities.chatRead => l10n.pluginCapChatRead,
    PluginCapabilities.chatWrite => l10n.pluginCapChatWrite,
    PluginCapabilities.events => l10n.pluginCapEvents,
    PluginCapabilities.usage => l10n.pluginCapUsage,
    PluginCapabilities.storage => l10n.pluginCapStorage,
    PluginCapabilities.tools => l10n.pluginCapTools,
    PluginCapabilities.footer => l10n.pluginCapFooter,
    PluginCapabilities.panel => l10n.pluginCapPanel,
    PluginCapabilities.settings => l10n.pluginCapSettings,
    PluginCapabilities.workspace => l10n.pluginCapWorkspace,
    PluginCapabilities.http => l10n.pluginCapHttp,
    PluginCapabilities.providers => l10n.pluginCapProviders,
    PluginCapabilities.background => l10n.pluginCapBackground,
    PluginCapabilities.notify => l10n.pluginCapNotify,
    PluginCapabilities.secrets => l10n.pluginCapSecrets,
    PluginCapabilities.theme => l10n.pluginCapTheme,
    // The one capability that spends the user's tokens. It was the one without
    // a label, so the install card listed it as the bare word "llm".
    PluginCapabilities.llm => l10n.pluginCapLlm,
    // The narrow write: one step back to the call that opened the page.
    PluginCapabilities.chatSubmit => l10n.pluginCapChatSubmit,
    _ => capability,
  };
}
