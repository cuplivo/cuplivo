import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/assistant_provider.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../providers/plugin_provider.dart';

/// The plugins a local-tools surface may show: installed, enabled, holding the
/// `tools` grant, and declaring at least one tool. The assistant settings row
/// and the composer's tools sheet both use this predicate, so the two surfaces
/// cannot disagree about what exists.
List<PluginSummary> pluginsWithTools(PluginProvider? provider) {
  if (provider == null) return const <PluginSummary>[];
  return [
    for (final summary in provider.installed)
      if (summary.installed &&
          summary.enabled &&
          summary.capabilities.contains(PluginCapabilities.tools) &&
          summary.tools.isNotEmpty)
        summary,
  ];
}

/// Every tool id the plugin currently declares.
List<String> pluginToolIds(PluginSummary summary) => [
  for (final tool in summary.tools) pluginFunctionName(summary.id, tool.name),
];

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
