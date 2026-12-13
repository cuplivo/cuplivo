import 'dart:convert';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/services/logging/context_log_models.dart';
import 'package:Cuplivo/features/home/services/local_tools_service.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_prompt.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_tools.dart';
import 'package:Cuplivo/utils/platform_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const on = Assistant(
    id: 'a1',
    name: 'Assistant',
    localToolIds: [LocalToolNames.pluginCreator],
  );
  const off = Assistant(id: 'a1', name: 'Assistant');

  test('one switch adds exactly the three creator tools', () {
    final definitions = LocalToolsService.buildToolDefinitions(
      assistant: on,
      supportsTools: true,
    );

    expect(
      definitions
          .map((definition) => (definition['function']! as Map)['name'])
          .whereType<String>()
          .toSet(),
      PluginCreatorToolNames.all,
    );
    expect(definitions, hasLength(3));
  });

  test('the switch off leaves no creator schema in the request', () {
    expect(
      LocalToolsService.buildToolDefinitions(
        assistant: off,
        supportsTools: true,
      ),
      isEmpty,
    );
  });

  test(
    'each schema is a function definition with the documented arguments',
    () {
      for (final definition in pluginCreatorToolDefinitions()) {
        expect(definition['type'], 'function');
        final function = definition['function']! as Map;
        expect(PluginCreatorToolNames.all, contains(function['name']));
        expect((function['description'] as String).trim(), isNotEmpty);
        final parameters = function['parameters']! as Map;
        expect(parameters['type'], 'object');
        expect(parameters['properties'], isA<Map>());
        expect(parameters['required'], isA<List>());
        expect(jsonEncode(definition), isA<String>());
      }
    },
  );

  test('the prompt names only the three tools and the switch boundary', () {
    expect(defaultPluginCreatorPrompt, contains('<plugin_creator>'));
    expect(defaultPluginCreatorPrompt, contains('</plugin_creator>'));
    for (final name in PluginCreatorToolNames.all) {
      expect(defaultPluginCreatorPrompt, contains(name));
    }
    expect(defaultPluginCreatorPrompt, contains('/plugins/.drafts/<draftId>'));
    expect(defaultPluginCreatorPrompt, contains('/plugins/<id>'));
    expect(
      defaultPluginCreatorPrompt,
      contains('installed code needs no approval; writing it asks'),
    );
    expect(
      defaultPluginCreatorPrompt,
      contains('Editing installed code does not take effect'),
    );
    expect(defaultPluginCreatorPrompt, contains('tap Reload on that plugin'));
    expect(
      defaultPluginCreatorPrompt,
      contains('Never say a change is already live'),
    );
    expect(defaultPluginCreatorPrompt, isNot(contains('plugin_write')));
    // The list of things this build does not serve is the reason the block
    // exists: a model that is told they work writes them.
    expect(defaultPluginCreatorPrompt, contains('Never use'));
    expect(defaultPluginCreatorPrompt, contains('http'));
    expect(
      defaultPluginCreatorPrompt,
      isNot(contains('This build does not offer chat.read or events.')),
    );
    expect(defaultPluginCreatorPrompt, contains('events.subscribe'));
    expect(defaultPluginCreatorPrompt, contains('chat.read'));
    expect(defaultPluginCreatorPrompt, isNot(contains('selection.actions')));
  });

  test('the prompt stays within a footer-sized budget', () {
    // ~3 100 chars today; the ceiling is a guard against quietly growing it into
    // the GenUI skill (which is ten times this).
    expect(defaultPluginCreatorPrompt.length, lessThan(4000));
  });

  test('the prompt occupies its own context source', () {
    expect(ContextSource.pluginCreator.wireName, 'pluginCreator');
    expect(
      ContextSourceWire.fromWire('pluginCreator'),
      ContextSource.pluginCreator,
    );
  });

  test('the gate is the same question for tools, prompt and handler', () {
    expect(LocalToolsService.pluginCreatorEnabled(null), isFalse);
    expect(LocalToolsService.pluginCreatorEnabled(off), isFalse);
    expect(
      LocalToolsService.pluginCreatorEnabled(on),
      PlatformUtils.hasEmbeddedWebView,
    );
  });
}
