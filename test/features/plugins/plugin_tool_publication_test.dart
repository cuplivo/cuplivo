import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';

PluginToolSpec tool({String name = 'board'}) => PluginToolSpec(
  name: name,
  description: 'Open the board',
  parameters: const {'type': 'object', 'properties': {}},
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
  late PluginProvider provider;

  setUp(() {
    provider = PluginProvider(
      directoryLoader: () async => Directory.systemTemp,
    );
  });

  tearDown(() => provider.dispose());

  test('an assistant switch, not the install list, decides publication', () {
    provider.installed = [
      summary(
        id: 'cpl-othello',
        enabled: true,
        capabilities: ['tools'],
        tools: [tool()],
      ),
    ];

    // Missing means off: a new assistant does not inherit the suite silently.
    expect(provider.pluginToolDefinitions(), isEmpty);

    final definitions = provider.pluginToolDefinitions(
      enabledToolIds: {pluginFunctionName('cpl-othello', 'board')},
    );
    expect(definitions, hasLength(1));
    final function = definitions.single['function'] as Map;
    expect(function['name'], 'plg__cpl_othello__board');
    expect(function['description'], contains('[plugin: 黑白棋]'));
  });

  test(
    'without the tools grant or enabled flag, the tool is not published',
    () {
      provider.installed = [
        summary(
          id: 'cpl-off',
          enabled: false,
          capabilities: ['tools'],
          tools: [tool()],
        ),
        summary(
          id: 'cpl-no-grant',
          enabled: true,
          capabilities: const [],
          tools: [tool()],
        ),
      ];
      final ids = {
        pluginFunctionName('cpl-off', 'board'),
        pluginFunctionName('cpl-no-grant', 'board'),
      };
      expect(provider.pluginToolDefinitions(enabledToolIds: ids), isEmpty);
    },
  );

  test('an unknown id is ignored and the known tools still publish', () {
    provider.installed = [
      summary(
        id: 'cpl-othello',
        enabled: true,
        capabilities: ['tools'],
        tools: [tool()],
      ),
    ];

    final definitions = provider.pluginToolDefinitions(
      enabledToolIds: {
        'plg__ghost__x',
        pluginFunctionName('cpl-othello', 'board'),
      },
    );

    expect(definitions, hasLength(1));
    expect(
      (definitions.single['function'] as Map)['name'],
      'plg__cpl_othello__board',
    );
  });

  test(
    'after uninstall, a leftover id publishes nothing and does not throw',
    () {
      provider.installed = const [];
      expect(
        provider.pluginToolDefinitions(
          enabledToolIds: {pluginFunctionName('cpl-othello', 'board')},
        ),
        isEmpty,
      );
    },
  );
}
