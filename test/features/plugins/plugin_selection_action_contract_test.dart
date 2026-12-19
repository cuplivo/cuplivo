import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_selection_action.dart';
import 'package:flutter_test/flutter_test.dart';

PluginManifest twoActionManifest() => PluginManifest.fromJson(<String, dynamic>{
  'schema': 1,
  'id': 'dev.test.selection',
  'name': 'Selection',
  'description': 'test',
  'version': '0.1.0',
  'api': 1,
  'runtime': 'js',
  'entry': 'main.js',
  'capabilities': <String>['storage'],
  'contributes': {
    'slots': [
      {
        'slot': 'selection.actions',
        'actions': [
          {
            'id': 'remember',
            'title': {'en': 'Remember', 'zh': '记住'},
          },
          {
            'id': 'origin',
            'title': {'en': 'Origin', 'zh': '查词源'},
          },
        ],
      },
    ],
  },
});

void main() {
  test('one plugin keeps its actions in manifest order', () {
    final summary = PluginSummary.fromManifest(
      twoActionManifest(),
      folder: Directory.systemTemp,
    );

    expect(summary.actions.map((action) => action.id), ['remember', 'origin']);
    expect(summary.actions.first.title('zh'), '记住');
    expect(summary.actions.last.title('en'), 'Origin');
  });

  test('two actions are distinguishable by inputs.action', () {
    final remember = pluginSelectionActionInputs(
      text: 'ephemeral',
      actionId: 'remember',
    );
    final origin = pluginSelectionActionInputs(
      text: 'ephemeral',
      actionId: 'origin',
    );

    expect(remember['text'], 'ephemeral');
    expect(remember['slot'], PluginSlotNames.selectionActions);
    expect(remember['action'], 'remember');
    expect(origin['action'], 'origin');
    expect(remember['text'], origin['text']);
    expect(remember['slot'], origin['slot']);
  });
}
