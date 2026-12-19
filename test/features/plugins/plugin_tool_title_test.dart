import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_tool_context.dart';

/// The tool step's label is the plugin's, not an address: `plg__…__board` is
/// what the model calls, never what the user reads.
void main() {
  PluginToolSpec tool({
    String name = 'board',
    String? cardTitle,
    Map<String, dynamic>? parameters,
  }) => PluginToolSpec(
    name: name,
    description: '看盘',
    parameters:
        parameters ??
        const <String, dynamic>{'type': 'object', 'properties': {}},
    card: cardTitle == null
        ? null
        : PluginToolCardSpec(
            title: cardTitle,
            subtitle: '副标题',
            open: 'side-panel',
          ),
    page: cardTitle == null ? null : 'ui/index.html',
  );

  PluginProvider providerWith(List<PluginToolSpec> tools) =>
      PluginProvider(
          directoryLoader: () async => Directory.systemTemp,
          providerNameOf: null,
        )
        ..installed = <PluginSummary>[
          PluginSummary(
            id: 'cpl-othello',
            name: '黑白棋',
            description: '下一手并看棋盘',
            installed: true,
            enabled: true,
            availableBuiltin: true,
            capabilities: const <String>[PluginCapabilities.tools],
            tools: tools,
          ),
        ];

  test('a plugin step shows the declared card title, else the tool name', () {
    final provider = providerWith(<PluginToolSpec>[
      tool(cardTitle: '下一手并看棋盘'),
      tool(name: 'status'),
    ]);
    addTearDown(provider.dispose);
    final board = pluginFunctionName('cpl-othello', 'board');

    expect(pluginToolTitle(provider, board), '下一手并看棋盘');
    expect(
      pluginToolTitle(provider, pluginFunctionName('cpl-othello', 'status')),
      'status',
    );
    // An unknown function id is still an address; with no plugin to ask, the
    // caller gets that id back rather than an invented label.
    expect(pluginToolTitle(provider, 'plg__gone__board'), 'plg__gone__board');
    expect(pluginToolTitle(null, board), board);
  });

  test('an argument label prefers the schema title over the key', () {
    final provider = providerWith(<PluginToolSpec>[
      tool(
        cardTitle: '下一手并看棋盘',
        parameters: const <String, dynamic>{
          'type': 'object',
          'properties': {
            'move': {'type': 'string', 'title': '落子坐标'},
            'line': {'type': 'string'},
          },
          'required': ['line'],
        },
      ),
    ]);
    addTearDown(provider.dispose);
    final board = pluginFunctionName('cpl-othello', 'board');

    expect(pluginParameterLabel(provider, board, 'move'), '落子坐标');
    expect(pluginParameterLabel(provider, board, 'line'), 'line');
    expect(pluginParameterLabel(provider, board, 'unknown'), 'unknown');
    expect(pluginParameterLabel(null, board, 'move'), 'move');
  });
}
