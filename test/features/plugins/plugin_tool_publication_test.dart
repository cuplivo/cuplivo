import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';

PluginToolSpec tool() => const PluginToolSpec(
  name: 'board',
  description: 'Open the board',
  parameters: {'type': 'object', 'properties': {}},
);

PluginSummary summary({
  required String id,
  required bool enabled,
  required List<String> capabilities,
  List<PluginToolSpec> tools = const <PluginToolSpec>[],
}) => PluginSummary(
  id: id,
  name: '黑白棋',
  description: 'test',
  installed: true,
  enabled: enabled,
  availableBuiltin: false,
  capabilities: capabilities,
  tools: tools,
);

void main() {
  test('only enabled, tools-authorized plugins reach the model request', () {
    final provider = PluginProvider(
      directoryLoader: () async => Directory.systemTemp,
    );
    addTearDown(provider.dispose);
    provider.installed = [
      summary(
        id: 'cpl-othello',
        enabled: true,
        capabilities: ['tools'],
        tools: [tool()],
      ),
      summary(
        id: 'cpl-off',
        enabled: false,
        capabilities: ['tools'],
        tools: [tool()],
      ),
      summary(
        id: 'cpl-no-grant',
        enabled: true,
        capabilities: [],
        tools: [tool()],
      ),
    ];

    final definitions = provider.pluginToolDefinitions();

    expect(definitions, hasLength(1));
    final function = definitions.single['function'] as Map;
    expect(function['name'], 'plg__cpl_othello__board');
    expect(function['description'], contains('[plugin: 黑白棋]'));
  });
}
