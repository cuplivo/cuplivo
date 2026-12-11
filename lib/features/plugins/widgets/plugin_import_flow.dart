import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_import.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/action_sheet.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../utils/platform_utils.dart';
import '../providers/plugin_provider.dart';
import 'plugin_consent_card.dart';

/// The import door: the header "+", opening the sources a plugin can come from.
///
/// Round U-Install-Entry A2: desktop offers folder / .zip / GitHub, mobile
/// offers .zip / GitHub (a phone has no folder picker). GitHub is a placeholder
/// until its step lands, and says so instead of doing nothing.
Future<void> showPluginImportMenu(
  BuildContext context, {
  GlobalKey? anchorKey,
}) {
  final l10n = AppLocalizations.of(context)!;
  final desktop = PlatformUtils.isDesktopTarget;
  return showAdaptiveActionMenu(
    context,
    anchorKey: anchorKey,
    items: [
      if (desktop)
        ActionSheetItem(
          icon: Lucide.FolderInput,
          label: l10n.pluginImportFolder,
          onTap: () => unawaited(importPluginFromFolder(context)),
        ),
      ActionSheetItem(
        icon: Lucide.FileArchive,
        label: l10n.pluginImportZip,
        onTap: () => unawaited(importPluginFromZip(context)),
      ),
      ActionSheetItem(
        icon: Lucide.GitFork,
        label: l10n.pluginImportGitHub,
        onTap: () => showAppSnackBar(
          context,
          message: l10n.pluginImportGitHubSoon,
          type: NotificationType.info,
        ),
      ),
    ],
  );
}

/// The "+" both hosts put beside the plugin list title.
///
/// Hidden where plugins cannot run at all: importing one into a build with no
/// WebView would install a plugin that can never open.
class PluginImportButton extends StatefulWidget {
  const PluginImportButton({super.key, this.size = 20, this.minSize = 32});

  final double size;
  final double minSize;

  @override
  State<PluginImportButton> createState() => _PluginImportButtonState();
}

class _PluginImportButtonState extends State<PluginImportButton> {
  final GlobalKey _anchorKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final supported = context.select<PluginProvider, bool>(
      (provider) => provider.supported,
    );
    if (!supported) return const SizedBox.shrink();
    return IosIconButton(
      key: _anchorKey,
      icon: Lucide.Plus,
      size: widget.size,
      minSize: widget.minSize,
      semanticLabel: l10n.pluginImport,
      tooltip: l10n.pluginImport,
      onTap: () =>
          unawaited(showPluginImportMenu(context, anchorKey: _anchorKey)),
    );
  }
}

/// Installs a plugin from a folder the user picks.
///
/// The order is the one the consent card promises: read and validate without
/// writing, ask for the capabilities (again when an update adds one, or when the
/// installed copy was edited), and only then let the catalog replace the folder.
/// Every failure before that point leaves the plugin directory untouched.
Future<void> importPluginFromFolder(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;

  final String? path;
  try {
    path = await FilePicker.platform.getDirectoryPath(
      dialogTitle: l10n.pluginImportPickFolder,
    );
  } catch (error) {
    // No desktop folder picker on this platform: the entry is hidden there,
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
  await _confirmAndInstall(
    context,
    folder: folder,
    manifest: manifest,
    source: 'folder',
  );
}

/// Installs a plugin from a `.zip` the user picks.
///
/// The archive is unpacked into a dot-prefixed staging folder beside the
/// plugins (the scan skips it), validated there, and removed once the import
/// ends — whether it installed, was refused, or failed.
Future<void> importPluginFromZip(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  final provider = context.read<PluginProvider>();

  final FilePickerResult? picked;
  try {
    picked = await FilePicker.platform.pickFiles(
      dialogTitle: l10n.pluginImportPickZip,
      type: FileType.custom,
      allowedExtensions: const ['zip'],
    );
  } catch (error) {
    debugPrint('plugin import: file picker unavailable: $error');
    return;
  }
  final path = picked?.files.single.path;
  if (path == null || !context.mounted) return;

  Directory? staging;
  try {
    staging = await provider.createImportStaging();
    final manifest = await readPluginImportZip(File(path), staging);
    if (!context.mounted) return;
    await _confirmAndInstall(
      context,
      folder: staging,
      manifest: manifest,
      source: 'zip',
    );
  } on PluginImportException catch (failure) {
    if (!context.mounted) return;
    showAppSnackBar(
      context,
      message: importFailureMessage(l10n, failure),
      type: NotificationType.error,
    );
  } catch (error) {
    if (!context.mounted) return;
    showAppSnackBar(
      context,
      message: l10n.pluginImportFailed('$error'),
      type: NotificationType.error,
    );
  } finally {
    if (staging != null) {
      try {
        await staging.delete(recursive: true);
      } catch (error) {
        debugPrint('plugin import: staging kept: $error');
      }
    }
  }
}

/// The gates every source shares once its folder is readable: consent for a new
/// plugin, the update question for an existing one, then the install.
Future<void> _confirmAndInstall(
  BuildContext context, {
  required Directory folder,
  required PluginManifest manifest,
  required String source,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final provider = context.read<PluginProvider>();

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
    await provider.installFromDirectory(folder, source: source);
  } catch (error) {
    if (!context.mounted) return;
    showAppSnackBar(
      context,
      message: l10n.pluginImportFailed('$error'),
      type: NotificationType.error,
    );
  }
}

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
