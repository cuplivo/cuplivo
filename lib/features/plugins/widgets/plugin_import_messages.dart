import '../../../core/services/github/github_source.dart';
import '../../../core/services/plugins/plugin_import.dart';
import '../../../l10n/app_localizations.dart';

/// A picked folder or archive failure as the one sentence the user reads.
///
/// [PluginImportException.detail] is the manifest validator's own message and
/// stays inside the sentence: a user who reports a bug needs what the validator
/// said, and a translated summary alone would lose it.
String importFailureMessage(
  AppLocalizations l10n,
  PluginImportException failure,
) {
  return switch (failure.reason) {
    PluginImportFailure.noManifest => l10n.pluginImportNoManifest,
    PluginImportFailure.noEntry => l10n.pluginImportNoEntry(
      failure.entry ?? '',
    ),
    PluginImportFailure.invalidManifest => l10n.pluginImportInvalidManifest(
      failure.detail ?? '',
    ),
    PluginImportFailure.archiveNoManifest => l10n.pluginImportZipNoManifest,
    PluginImportFailure.archiveNested => l10n.pluginImportZipNested,
    PluginImportFailure.archiveTooLarge => l10n.pluginImportZipTooLarge,
    PluginImportFailure.archiveUnsafePath => l10n.pluginImportZipUnsafePath,
    PluginImportFailure.archiveUnreadable => l10n.pluginImportZipUnreadable,
  };
}

/// A GitHub fetch failure as the sentence for it: "not there" and "too slow"
/// are different mistakes and the user's next move differs (fix the link vs
/// retry).
String gitHubFailureMessage(
  AppLocalizations l10n,
  GitHubSourceException failure,
) {
  return switch (failure.reason) {
    GitHubSourceFailure.notFound => l10n.pluginImportGitHubNotFound,
    GitHubSourceFailure.timeout => l10n.pluginImportGitHubTimeout,
  };
}
