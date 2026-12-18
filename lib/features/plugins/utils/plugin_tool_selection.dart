import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/assistant.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';

/// The plugins a local-tools surface lists: installed, holding the `tools`
/// grant, and declaring at least one tool.
///
/// Whether the plugin itself is switched on does **not** decide whether it is
/// listed. A stopped plugin still has tools the user can see and choose; hiding
/// it made "switched off" and "never installed" the same absence on screen,
/// which is one of the ways the composer's tools panel lost its plugin section
/// (round A11f). The row says the plugin is stopped. What the *model* sees is a
/// different question, and `tool_handler_service` still declares only an
/// enabled plugin's tools.
///
/// The assistant settings tab and both composer panels (the mobile sheet and
/// the desktop popover) use this predicate, so the surfaces cannot disagree
/// about what exists.
List<PluginSummary> pluginsWithTools(PluginProvider? provider) {
  if (provider == null) return const <PluginSummary>[];
  return [
    for (final summary in provider.installed)
      if (summary.installed &&
          summary.capabilities.contains(PluginCapabilities.tools) &&
          summary.tools.isNotEmpty)
        summary,
  ];
}

/// Every tool id the plugin currently declares.
List<String> pluginToolIds(PluginSummary summary) => [
  for (final tool in summary.tools) pluginFunctionName(summary.id, tool.name),
];

/// How many of one assistant's plugin tools are on, out of what its listed
/// plugins could give it.
///
/// One function for the composer's button badge and the panel's group header, so
/// the two numbers cannot drift. A stopped plugin contributes to neither side:
/// its tools cannot run, so counting them as offered-but-off would say `0/5`
/// where the truth is that one of the five belongs to a plugin that is stopped.
({int enabled, int total}) pluginToolCounts(
  PluginProvider? provider,
  Assistant? assistant,
) {
  if (assistant == null) return (enabled: 0, total: 0);
  final selected = assistant.localToolIds.toSet();
  var enabled = 0;
  var total = 0;
  for (final plugin in pluginsWithTools(provider)) {
    if (!plugin.enabled) continue;
    final ids = pluginToolIds(plugin);
    total += ids.length;
    enabled += ids.where(selected.contains).length;
  }
  return (enabled: enabled, total: total);
}

/// The line under a plugin's name in a tools panel: how many tools it declares,
/// and — when it is stopped — that it is stopped, because the switch beside it
/// reads off and would otherwise look like the assistant's own choice.
String pluginToolSubtitle(AppLocalizations l10n, PluginSummary summary) {
  final count = l10n.assistantLocalPluginToolsCount(summary.tools.length);
  return summary.enabled ? count : '${l10n.pluginStateDisabled} · $count';
}

/// Whether this plugin's tools can be switched on for [assistantId] at all.
///
/// A stopped plugin cannot, so its row is a statement rather than a control.
bool pluginRowTappable(PluginSummary summary) => summary.enabled;

/// Whole-suite switch: adding writes every current tool id in one assistant
/// update; removing drops the plugin's whole id family, including ids a
/// previous manifest version declared.
Future<void> setPluginToolsEnabled(
  BuildContext context, {
  required String assistantId,
  required PluginSummary summary,
  required bool value,
}) async {
  final provider = context.read<AssistantProvider>();
  final current = provider.getById(assistantId);
  if (current == null) return;
  final ids = current.localToolIds.toSet();
  if (value) {
    ids.addAll(pluginToolIds(summary));
  } else {
    final family = pluginToolFamily(summary.id);
    ids.removeWhere((id) => id.startsWith(family));
  }
  await provider.updateAssistant(
    current.copyWith(localToolIds: ids.toList(growable: false)),
  );
}

/// One tool in the gear list. The id is the model-facing function name.
Future<void> setPluginToolEnabled(
  BuildContext context, {
  required String assistantId,
  required String toolId,
  required bool value,
}) async {
  final provider = context.read<AssistantProvider>();
  final current = provider.getById(assistantId);
  if (current == null) return;
  final ids = current.localToolIds.toSet();
  if (value) {
    ids.add(toolId);
  } else {
    ids.remove(toolId);
  }
  await provider.updateAssistant(
    current.copyWith(localToolIds: ids.toList(growable: false)),
  );
}
