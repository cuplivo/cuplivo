import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/services/plugins/plugin_summary.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../settings/widgets/custom_theme_widgets.dart';
import 'plugin_capability_labels.dart';
import 'plugin_list.dart';
import '../../../core/services/plugins/plugin_manifest.dart';

/// What the user agrees to before a plugin is installed (U2).
///
/// The capability names are the same strings the detail page shows afterwards,
/// so "granted" on that page means exactly what was listed here. No author
/// text: a plugin's own description is already localized in its manifest, and
/// everything else on this card is app-owned.
class PluginConsentCard extends StatelessWidget {
  const PluginConsentCard({
    super.key,
    required this.summary,
    required this.capabilities,
    this.modelRoles = const <PluginModelRole>[],
    this.onCancel,
    this.onInstall,
  });

  final PluginSummary summary;
  final List<String> capabilities;

  /// The model purposes the plugin declares. Shown as one line, because "it
  /// uses your tokens" is the one thing here that costs money.
  final List<PluginModelRole> modelRoles;
  final VoidCallback? onCancel;
  final VoidCallback? onInstall;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              PluginIcon(summary: summary, size: 44),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(summary.name, style: theme.textTheme.titleMedium),
                    const SizedBox(height: 2),
                    Text(
                      summary.id,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.hintColor,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          for (final capability in capabilities.toList()..sort())
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 6, right: 9),
                    child: SizedBox(
                      width: 5,
                      height: 5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      pluginCapabilityLabel(l10n, capability),
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
            ),
          if (capabilities.contains(PluginCapabilities.footer)) ...[
            const SizedBox(height: 10),
            Text(l10n.pluginConsentFooter, style: theme.textTheme.bodySmall),
          ],
          if (capabilities.contains(PluginCapabilities.events) &&
              capabilities.contains(PluginCapabilities.usage)) ...[
            const SizedBox(height: 10),
            Text(
              l10n.pluginConsentGeneratedBasic,
              style: theme.textTheme.bodySmall,
            ),
            if (capabilities.contains(PluginCapabilities.chatRead)) ...[
              const SizedBox(height: 4),
              Text(
                l10n.pluginConsentGeneratedContent,
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
          if (modelRoles.isNotEmpty) ...[
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Lucide.Sparkles,
                  size: 15,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.pluginConsentModels(
                      modelRoles
                          .map(
                            (role) => role.title(
                              Localizations.localeOf(context).toLanguageTag(),
                            ),
                          )
                          .join('、'),
                    ),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            decoration: BoxDecoration(
              color: theme.colorScheme.tertiaryContainer.withValues(
                alpha: 0.35,
              ),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(
              children: [
                Icon(
                  Lucide.info,
                  size: 14,
                  color: theme.colorScheme.onTertiaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.pluginConsentFootnote,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onTertiaryContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: onCancel ?? () => Navigator.of(context).pop(false),
                  child: Text(l10n.pluginCancel),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  onPressed: onInstall ?? () => Navigator.of(context).pop(true),
                  child: Text(l10n.pluginsInstall),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The gate every update goes through.
///
/// An update that grants capabilities the installed copy did not have asks
/// again: the acceptance matrix says new capabilities are re-asked, and a
/// version bump is exactly when a plugin could widen what it reaches without
/// anyone reading a manifest. Nothing added means nothing to ask, so a normal
/// update stays one tap.
Future<bool> confirmPluginUpdate(
  BuildContext context, {
  required PluginSummary summary,
  required PluginManifest bundled,
  required Iterable<String> granted,
}) {
  final added = bundled.capabilities.toSet().difference(granted.toSet());
  if (added.isEmpty) return Future<bool>.value(true);
  return showPluginConsent(
    context,
    summary: summary,
    capabilities: bundled.capabilities.toList(),
    modelRoles: bundled.modelRoles,
  );
}

/// "You changed this plugin" — asked before an update replaces code files the
/// user edited. The old copy is kept in the recycle bin, so the question is
/// which version should be live, not whether anything is lost.
///
/// The list, the detail page and an import of an existing plugin all reach this
/// same question, so they ask it from the same place.
Future<bool> confirmPluginOverwrite(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  final go = await showAppDialog<bool>(
    context,
    child: Builder(
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return Padding(
          padding: const EdgeInsets.fromLTRB(22, 22, 22, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.pluginUpdateModifiedTitle,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 10),
              Text(
                l10n.pluginUpdateModifiedBody,
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(
                        dialogContext,
                        rootNavigator: true,
                      ).pop(false),
                      child: Text(l10n.pluginUpdateKeepMine),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: () => Navigator.of(
                        dialogContext,
                        rootNavigator: true,
                      ).pop(true),
                      child: Text(l10n.pluginUpdateOverwrite),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    ),
  );
  return go ?? false;
}

/// Shows the card as a sheet on mobile and a dialog on desktop — never a bottom
/// sheet on desktop (repo rule).
Future<bool> showPluginConsent(
  BuildContext context, {
  required PluginSummary summary,
  required List<String> capabilities,
  List<PluginModelRole> modelRoles = const <PluginModelRole>[],
}) async {
  // Same predicate the app's own action menus use: platform, not width.
  const desktopPlatforms = {
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  };
  if (desktopPlatforms.contains(defaultTargetPlatform)) {
    final agreed = await showAppDialog<bool>(
      context,
      maxWidth: 380,
      child: Builder(
        builder: (dialogContext) => PluginConsentCard(
          summary: summary,
          capabilities: capabilities,
          modelRoles: modelRoles,
          onCancel: () =>
              Navigator.of(dialogContext, rootNavigator: true).pop(false),
          onInstall: () =>
              Navigator.of(dialogContext, rootNavigator: true).pop(true),
        ),
      ),
    );
    return agreed ?? false;
  }
  final agreed = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
      ),
      child: PluginConsentCard(
        summary: summary,
        capabilities: capabilities,
        modelRoles: modelRoles,
        onCancel: () => Navigator.of(sheetContext).pop(false),
        onInstall: () => Navigator.of(sheetContext).pop(true),
      ),
    ),
  );
  return agreed ?? false;
}
