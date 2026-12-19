import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_prompt.dart';

import 'support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('unset means the current build default', () async {
    final harness = await createBusinessTestHarness(initial: {});
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;

    expect(settings.pluginCreatorPromptOverride, isNull);
    expect(resolvedPluginCreatorPrompt(settings), defaultPluginCreatorPrompt);
  });

  // The lifecycle fact belongs inside the editable prompt, not in a second
  // injection site: the user may replace the whole text, and that replacement
  // must be the whole story as well.
  test('the default prompt teaches the plugin lifecycle to the model', () {
    // Prose is wrapped for the model's line width, so phrase assertions read the
    // flattened text; a break in the middle of a sentence is not a defect.
    final flat = defaultPluginCreatorPrompt.replaceAll(RegExp(r'\s+'), ' ');
    expect(
      flat,
      contains('Plugins are experimental'),
      reason: 'the model is told plugins can break after a Cuplivo update',
    );
    expect(
      flat,
      contains('Say so when you install one.'),
      reason: 'and that it has to say so at install time',
    );
    expect(
      flat,
      contains(
        'assume the interface moved before you assume the plugin is wrong',
      ),
      reason: 'a broken plugin after an update is an interface move first',
    );
    expect(
      flat,
      contains('repair it with the rules above for this version'),
      reason: 'and the repair instruction says which rules to use',
    );
    // The bullet is the last of the Rules list: nothing after it but the
    // closing tag, so a later rule cannot quietly bury the lifecycle line.
    final rules = defaultPluginCreatorPrompt.indexOf('Rules:\n');
    expect(rules, greaterThan(0));
    final tail = defaultPluginCreatorPrompt.substring(rules);
    expect(
      tail.indexOf('- Plugins are experimental'),
      greaterThan(tail.indexOf('- After install, say where it appears')),
    );
    expect(
      tail.substring(tail.indexOf('- Plugins are experimental')),
      endsWith('</plugin_creator>\n'),
    );
  });

  test('an edit is what the next request injects', () async {
    final harness = await createBusinessTestHarness(initial: {});
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;

    await settings.setPluginCreatorPrompt('CUSTOM PLUGIN RULES');

    expect(resolvedPluginCreatorPrompt(settings), 'CUSTOM PLUGIN RULES');
    expect(
      harness.preferences.getString('plugin_creator_prompt_v1'),
      'CUSTOM PLUGIN RULES',
    );
  });

  test('clearing removes the override and injects the default', () async {
    final harness = await createBusinessTestHarness(
      initial: {'plugin_creator_prompt_v1': 'SOMETHING OLD'},
    );
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;

    await settings.setPluginCreatorPrompt('   ');

    expect(settings.pluginCreatorPromptOverride, isNull);
    expect(harness.preferences.getString('plugin_creator_prompt_v1'), isNull);
    expect(resolvedPluginCreatorPrompt(settings), defaultPluginCreatorPrompt);
  });

  test('reset takes the stored value out', () async {
    final harness = await createBusinessTestHarness(
      initial: {'plugin_creator_prompt_v1': 'SOMETHING OLD'},
    );
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;

    await settings.resetPluginCreatorPrompt();

    expect(settings.pluginCreatorPromptOverride, isNull);
    expect(resolvedPluginCreatorPrompt(settings), defaultPluginCreatorPrompt);
  });
}
