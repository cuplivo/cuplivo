import 'package:flutter/material.dart';

import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_model_bindings.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/custom_bottom_sheet.dart';
import '../../../shared/widgets/model_card.dart';
import '../../../theme/app_font_weights.dart';
import '../../../utils/platform_utils.dart';
import '../../model/widgets/model_select_sheet.dart';
import '../../settings/widgets/custom_theme_widgets.dart';

/// The tasks a role may follow, in the order the list shows them.
const _followableTasks = <String>[
  'translate',
  'title',
  'summary',
  'compress',
  'ocr',
];

String _taskLabel(AppLocalizations l10n, String task) => switch (task) {
  'translate' => l10n.defaultModelPageTranslateModelTitle,
  'title' => l10n.defaultModelPageTitleModelTitle,
  'summary' => l10n.defaultModelPageSummaryModelTitle,
  'compress' => l10n.defaultModelPageCompressModelTitle,
  'ocr' => l10n.defaultModelPageOcrModelTitle,
  _ => task,
};

/// How one role's binding reads, for the card's description line.
String describeBinding(AppLocalizations l10n, PluginModelBinding? binding) {
  if (binding == null) return l10n.pluginModelFollowChat;
  return switch (binding.source) {
    PluginModelSource.chat => l10n.pluginModelFollowChat,
    PluginModelSource.off => l10n.pluginModelDisabled,
    PluginModelSource.task =>
      '${l10n.pluginModelFollowTask} · ${_taskLabel(l10n, binding.task ?? 'translate')}',
    PluginModelSource.specific => binding.modelId ?? '',
  };
}

/// One model role on a plugin's page: the same card the default-model page uses.
class PluginModelRoleCard extends StatelessWidget {
  const PluginModelRoleCard({
    super.key,
    required this.role,
    required this.binding,
    required this.locale,
    required this.onPick,
  });

  final PluginModelRole role;
  final PluginModelBinding? binding;
  final String locale;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final hint = role.hintFor(locale);
    final described = describeBinding(l10n, binding);
    final subtitle = hint.isEmpty ? described : '$hint · $described';
    final specific = binding?.source == PluginModelSource.specific;
    final off = binding?.source == PluginModelSource.off;
    return ModelCard(
      icon: Lucide.Brain,
      title: role.title(locale),
      subtitle: subtitle,
      modelProvider: specific ? binding?.provider : null,
      modelId: specific ? binding?.modelId : null,
      // `off` is a decision, not an empty slot: the card says so rather than
      // offering "use current model" as if nothing had been chosen.
      disabledWhenUnset: off,
      onPick: onPick,
    );
  }
}

/// Resolves where a role's model comes from: the four sources, with the task
/// list or the model picker behind the two that need one.
Future<PluginModelBinding?> pickPluginModelBinding(
  BuildContext context, {
  required PluginModelBinding? current,
}) async {
  final choice = await _showSourcePicker(context, current: current);
  if (choice == null || !context.mounted) return null;

  switch (choice) {
    case PluginModelSource.chat:
      return const PluginModelBinding.chat();
    case PluginModelSource.off:
      return const PluginModelBinding.off();
    case PluginModelSource.task:
      final task = await _showTaskPicker(context, current: current);
      if (task == null) return null;
      return PluginModelBinding.task(task);
    case PluginModelSource.specific:
      final selection = await showModelSelector(
        context,
        initialProviderKey: current?.source == PluginModelSource.specific
            ? current?.provider
            : null,
        initialModelId: current?.source == PluginModelSource.specific
            ? current?.modelId
            : null,
      );
      if (selection == null) return null;
      return PluginModelBinding.specific(
        selection.providerKey,
        selection.modelId,
      );
  }
}

/// The four sources. A dialog on desktop (no sheets there), a sheet on mobile.
Future<PluginModelSource?> _showSourcePicker(
  BuildContext context, {
  required PluginModelBinding? current,
}) {
  final l10n = AppLocalizations.of(context)!;
  final rows = <({PluginModelSource source, String label, String? detail})>[
    (
      source: PluginModelSource.chat,
      label: l10n.pluginModelFollowChat,
      detail: l10n.pluginModelFollowChatHint,
    ),
    (
      source: PluginModelSource.task,
      label: l10n.pluginModelFollowTask,
      detail: l10n.pluginModelFollowTaskHint,
    ),
    (
      source: PluginModelSource.specific,
      label: l10n.pluginModelPickSpecific,
      detail: null,
    ),
    (
      source: PluginModelSource.off,
      label: l10n.pluginModelDisabled,
      detail: l10n.pluginModelDisabledHint,
    ),
  ];

  Widget body(BuildContext pageContext) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final row in rows)
        _SourceRow(
          label: row.label,
          detail: row.detail,
          selected: current?.source == row.source,
          onTap: () => Navigator.of(pageContext).pop(row.source),
        ),
    ],
  );

  if (PlatformUtils.isDesktopTarget) {
    return showAppDialog<PluginModelSource>(
      context,
      child: Builder(
        builder: (dialogContext) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: body(dialogContext),
        ),
      ),
    );
  }
  return showCustomBottomSheet<PluginModelSource>(
    context: context,
    title: l10n.pluginModelTitle,
    builder: (sheetContext, scrollController) => SingleChildScrollView(
      controller: scrollController,
      child: body(sheetContext),
    ),
  );
}

Future<String?> _showTaskPicker(
  BuildContext context, {
  required PluginModelBinding? current,
}) {
  final l10n = AppLocalizations.of(context)!;
  Widget body(BuildContext pageContext) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final task in _followableTasks)
        _SourceRow(
          label: _taskLabel(l10n, task),
          detail: null,
          selected:
              current?.source == PluginModelSource.task &&
              current?.task == task,
          onTap: () => Navigator.of(pageContext).pop(task),
        ),
    ],
  );
  if (PlatformUtils.isDesktopTarget) {
    return showAppDialog<String>(
      context,
      child: Builder(
        builder: (dialogContext) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: body(dialogContext),
        ),
      ),
    );
  }
  return showCustomBottomSheet<String>(
    context: context,
    title: l10n.pluginModelFollowTask,
    builder: (sheetContext, scrollController) => SingleChildScrollView(
      controller: scrollController,
      child: body(sheetContext),
    ),
  );
}

class _SourceRow extends StatelessWidget {
  const _SourceRow({
    required this.label,
    required this.detail,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String? detail;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: AppFontWeights.medium,
                    ),
                  ),
                  if (detail != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        detail!,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface.withValues(alpha: 0.65),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (selected) Icon(Lucide.Check, size: 18, color: cs.primary),
          ],
        ),
      ),
    );
  }
}
