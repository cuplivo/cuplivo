import 'dart:convert';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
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

  // The creator kit is three tools that *run a page*, so a build without an
  // embedded engine offers none of them. That is a platform gate, not the
  // switch: ubuntu (where the PR check runs this file) has no plugin engine,
  // and a `skip` there would hide the half of the contract that still holds.
  // Both shapes are asserted, each on the platform that can produce it.
  final canRunPages = PlatformUtils.hasEmbeddedWebView;

  test(
    'one switch adds exactly the three creator tools where a page can run',
    () {
      final definitions = LocalToolsService.buildToolDefinitions(
        assistant: on,
        supportsTools: true,
      );
      final names = definitions
          .map((definition) => (definition['function']! as Map)['name'])
          .whereType<String>()
          .toSet();

      if (canRunPages) {
        expect(names, PluginCreatorToolNames.all);
        expect(definitions, hasLength(3));
      } else {
        // The switch is on in `on`, so an empty list here is the platform's
        // answer — the kit cannot run. Saying that out loud is the point: the
        // assertion above is the one that would catch a lost tool, and this one
        // must not read as if it had checked it.
        expect(names, isEmpty);
        expect(definitions, isEmpty);
        expect(LocalToolsService.pluginCreatorEnabled(on), isFalse);
      }
    },
  );

  test('the switch off leaves no creator schema in the request', () {
    expect(
      LocalToolsService.buildToolDefinitions(
        assistant: off,
        supportsTools: true,
      ),
      isEmpty,
    );
    // With no page engine the list is empty whether the switch is on or off, so
    // what this test can assert on such a build is the switch's own answer.
    expect(LocalToolsService.pluginCreatorEnabled(off), isFalse);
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

  test('plugin_new takes an installed id or the three template arguments', () {
    final definition = pluginCreatorToolDefinitions().firstWhere(
      (definition) =>
          (definition['function']! as Map)['name'] ==
          PluginCreatorToolNames.create,
    );
    final function = definition['function']! as Map;
    final parameters = function['parameters']! as Map;
    final properties = parameters['properties']! as Map;

    expect(
      properties.keys,
      containsAll(<String>['from', 'template', 'id', 'name']),
    );
    expect(
      parameters['required'],
      isEmpty,
      reason:
          'either shape is legal, and the service rejects a call with '
          'neither',
    );
    final description = function['description'] as String;
    expect(description, contains('plugin_new(from:'));
    expect(description, contains('plugin_try'));
    expect(description, contains('plugin_install'));
  });

  test('the prompt names only the three tools and the switch boundary', () {
    expect(defaultPluginCreatorPrompt, contains('<plugin_creator>'));
    expect(defaultPluginCreatorPrompt, contains('</plugin_creator>'));
    for (final name in PluginCreatorToolNames.all) {
      expect(defaultPluginCreatorPrompt, contains(name));
    }
    expect(defaultPluginCreatorPrompt, contains('/plugins/.drafts/<draftId>'));
    expect(defaultPluginCreatorPrompt, contains('/plugins/<id>'));
    expect(defaultPluginCreatorPrompt, contains('plugin_new(from:'));
    expect(defaultPluginCreatorPrompt, contains('Edit the draft, not'));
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
    for (final slot in PluginSlotNames.sessionSlots) {
      expect(
        defaultPluginCreatorPrompt,
        contains(slot),
        reason: 'the prompt teaches the $slot surface',
      );
    }
    expect(defaultPluginCreatorPrompt, contains('conversationId'));
    expect(defaultPluginCreatorPrompt, contains('scope'));
    expect(defaultPluginCreatorPrompt, contains('global'));
    expect(defaultPluginCreatorPrompt, contains('without awaiting'));
    expect(defaultPluginCreatorPrompt, contains('cuplivo.ui.invalidate'));
    expect(defaultPluginCreatorPrompt, contains('cuplivo.ui.open_panel'));
    expect(defaultPluginCreatorPrompt, isNot(contains('chat.footer')));
  });

  test('the prompt stays within a footer-sized budget', () {
    // 5 253 chars today: the lifecycle bullet (how a plugin ages, and what to
    // repair after an update) is part of the prompt, not a second block. The
    // ceiling is a guard against quietly growing this into the GenUI skill
    // (~31 000 chars, six times this), not a target to approach.
    expect(defaultPluginCreatorPrompt.length, lessThan(5300));
  });

  test('plugin_try offers exactly the three session slots', () {
    final definition = pluginCreatorToolDefinitions().firstWhere(
      (definition) =>
          (definition['function']! as Map)['name'] ==
          PluginCreatorToolNames.tryRun,
    );
    final parameters = (definition['function']! as Map)['parameters']! as Map;
    final slot = (parameters['properties']! as Map)['slot']! as Map;
    expect(slot['enum'], <String>[
      'sidebar.footer',
      'composer.header',
      'composer.footer',
    ]);
    expect((slot['description'] as String), contains('composer.header'));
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
