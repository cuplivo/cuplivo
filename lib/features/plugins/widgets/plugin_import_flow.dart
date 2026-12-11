import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_import.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/snackbar.dart';
import '../providers/plugin_provider.dart';
import 'plugin_consent_card.dart';

/// Installs a plugin from a folder the user picks.
///
/// The order is the one the consent card promises: read and validate without
/// writing, ask for the capabilities (again when an update adds one, or when the
/// installed copy was edited), and only then let the catalog replace the folder.
/// Every failure before that point leaves the plugin directory untouched.
Future<void> importPluginFromFolder(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  final provider = context.read<PluginProvider>();

  final String? path;
  try {
    path = await FilePicker.platform.getDirectoryPath(
      dialogTitle: l10n.pluginImportPickFolder,
    );
  } catch (error) {
    // No desktop folder picker on this platform: the button is hidden there,
    // but a picker that fails must not take the page down with it.
    debugPrint('plugin import: folder picker unavailable: $error');
    return;
  }
  if (path == null || !context.mounted) return;

  final folder = Directory(path);
  final PluginManifest manifest;
  try {
    manifest = await readPluginImport(folder);
  } on PluginImportException catch (failure) {
    if (!context.mounted) return;
    showAppSnackBar(
      context,
      message: importFailureMessage(l10n, failure),
      type: NotificationType.error,
    );
    return;
  }
  if (!context.mounted) return;

  final summary = PluginSummary.fromManifest(
    manifest,
    folder: folder,
    locale: Localizations.localeOf(context).toLanguageTag(),
  );
  final installed = await provider.installedCopy(manifest.id);
  if (!context.mounted) return;

  if (installed != null) {
    if (installed.modified && !await confirmPluginOverwrite(context)) return;
    if (!context.mounted) return;
    // An update only asks again when it widens what the plugin reaches.
    final agreed = await confirmPluginUpdate(
      context,
      summary: summary,
      bundled: manifest,
      granted: installed.manifest.capabilities,
    );
    if (!agreed || !context.mounted) return;
  } else {
    final agreed = await showPluginConsent(
      context,
      summary: summary,
      capabilities: manifest.capabilities.toList(),
      modelRoles: manifest.modelRoles,
    );
    if (!agreed || !context.mounted) return;
  }

  try {
    await provider.installFolder(folder);
  } catch (error) {
    if (!context.mounted) return;
    showAppSnackBar(
      context,
      message: l10n.pluginImportFailed('$error'),
      type: NotificationType.error,
    );
  }
}

/// A picked-folder failure as the one sentence the user reads.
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
  };
}
