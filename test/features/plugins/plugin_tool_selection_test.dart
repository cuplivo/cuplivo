import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/utils/plugin_tool_selection.dart';

/// The list and the count are the two halves the composer's tools button and its
/// panels read: one predicate decides what is listed, one function decides what
/// the numbers are.
void main() {
  PluginSummary plugin({
    required String id,
    required bool enabled,
    List<String> tools = const <String>['board'],
    List<String> capabilities = const <String>[PluginCapabilities.tools],
  }) => PluginSummary(
    id: id,
    name: id,
    description: 'test',
    installed: true,
    enabled: enabled,
    availableBuiltin: false,
    capabilities: capabilities,
    tools: [
      for (final tool in tools)
        PluginToolSpec(
          name: tool,
          description: tool,
          parameters: const <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{},
          },
        ),
    ],
  );

  PluginProvider providerWith(List<PluginSummary> summaries) =>
      PluginProvider(directoryLoader: () async => Directory.systemTemp)
        ..installed = summaries;

  test('a stopped plugin is listed, because "off" is not "absent"', () {
    final provider = providerWith([
      plugin(id: 'cpl-on', enabled: true),
      plugin(id: 'cpl-off', enabled: false),
      plugin(id: 'cpl-notools', enabled: true, tools: const <String>[]),
      plugin(
        id: 'cpl-storage',
        enabled: true,
        capabilities: const <String>[PluginCapabilities.storage],
      ),
    ]);
    addTearDown(provider.dispose);

    expect(pluginsWithTools(provider).map((summary) => summary.id), [
      'cpl-on',
      'cpl-off',
    ]);
    expect(pluginsWithTools(null), isEmpty);
  });

  test('a stopped plugin counts on neither side of the number', () {
    final provider = providerWith([
      plugin(id: 'cpl-on', enabled: true, tools: const ['board', 'status']),
      plugin(id: 'cpl-off', enabled: false),
    ]);
    addTearDown(provider.dispose);

    final assistant = Assistant(
      id: 'a1',
      name: 'Tester',
      localToolIds: [
        pluginFunctionName('cpl-on', 'board'),
        // Never counted: its plugin is stopped, so the tool cannot run even
        // though the assistant still lists its id.
        pluginFunctionName('cpl-off', 'board'),
      ],
    );

    expect(pluginToolCounts(provider, assistant), (enabled: 1, total: 2));
    expect(pluginToolCounts(provider, null), (enabled: 0, total: 0));
  });

  test('a stopped plugin is not a control', () {
    expect(pluginRowTappable(plugin(id: 'cpl-on', enabled: true)), isTrue);
    expect(pluginRowTappable(plugin(id: 'cpl-off', enabled: false)), isFalse);
  });
}
