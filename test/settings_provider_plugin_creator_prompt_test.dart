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
