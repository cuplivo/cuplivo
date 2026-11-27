import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Cuplivo/core/models/avatar_config.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/search/search_service.dart';
import 'package:Cuplivo/core/services/api/builtin_tools.dart';
import 'package:Cuplivo/desktop/search_provider_popover.dart';
import 'package:Cuplivo/features/search/widgets/search_service_avatar.dart';
import 'package:Cuplivo/features/group_chat/widgets/group_member_strip.dart';
import 'package:Cuplivo/features/search/widgets/search_settings_sheet.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';

import '../../../support/business_test_harness.dart';

const _providerKey = 'Gemini';
const _modelId = 'gemini-test';
const _searchIcon = AvatarConfig(
  type: AvatarType.icon,
  value: 'assets/icons/brave-color.svg',
);

class _Fixture {
  const _Fixture({required this.settings, required this.assistants});

  final SettingsProvider settings;
  final AssistantProvider assistants;
}

Future<_Fixture> _createFixture() async {
  final harness = await createBusinessTestHarness();
  final settings = SettingsProvider(harness.preferences);
  final assistants = AssistantProvider(preferences: harness.preferences);
  await Future.wait([settings.loaded, assistants.loaded]);
  await settings.updateSearchService(
    SearchServiceOptions.defaultOption,
    avatar: _searchIcon,
  );

  await settings.setProviderConfig(
    _providerKey,
    ProviderConfig(
      id: _providerKey,
      enabled: true,
      name: _providerKey,
      apiKey: '',
      baseUrl: '',
      providerType: ProviderKind.google,
      models: const [_modelId],
      modelOverrides: const {
        _modelId: {
          'builtInTools': [BuiltInToolNames.search],
        },
      },
    ),
  );
  await settings.setCurrentModel(_providerKey, _modelId);
  final assistantId = await assistants.addAssistant(name: 'Test');
  await assistants.setCurrentAssistant(assistantId);

  return _Fixture(settings: settings, assistants: assistants);
}

Widget _app({required _Fixture fixture, required Widget home}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsProvider>.value(value: fixture.settings),
      ChangeNotifierProvider<AssistantProvider>.value(
        value: fixture.assistants,
      ),
    ],
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: home),
    ),
  );
}

void _expectExaSearchEnabled(_Fixture fixture) {
  expect(fixture.assistants.currentSearchEnabled, isTrue);
  final settings = fixture.settings;
  expect(
    settings.searchServices[settings.searchServiceSelected],
    isA<ExaMcpOptions>(),
  );
  expect(
    BuiltInToolsHelper.isBuiltInSearchEnabled(
      cfg: fixture.settings.getProviderConfig(_providerKey),
      modelId: _modelId,
    ),
    isFalse,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'mobile sheet keeps external providers visible and switches modes',
    (tester) async {
      final fixture = await _createFixture();

      await tester.pumpWidget(
        _app(
          fixture: fixture,
          home: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => showSearchSettingsSheet(
                  context,
                  chatModelProviderKey: _providerKey,
                  chatModelId: _modelId,
                ),
                child: const Text('Open mobile search'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open mobile search'));
      await tester.pumpAndSettle();

      expect(find.text('Built-in Search'), findsOneWidget);
      expect(find.text('Web Search'), findsOneWidget);
      expect(find.text('Bing (Local)'), findsOneWidget);
      expect(
        tester
            .widget<SearchServiceAvatar>(find.byType(SearchServiceAvatar).first)
            .avatar,
        _searchIcon,
      );

      await tester.tap(find.text('Exa MCP'));
      await tester.pumpAndSettle();

      _expectExaSearchEnabled(fixture);
    },
  );

  // The expanded composer leaves just the toolbar and a 12px gap above it.
  final composerHeight = ValueVariant<double>({48, 600 - kToolbarHeight - 12});
  testWidgets(
    'desktop popover keeps external providers visible and switches modes',
    (tester) async {
      final fixture = await _createFixture();
      final anchorKey = GlobalKey();

      await tester.pumpWidget(
        _app(
          fixture: fixture,
          home: Align(
            alignment: Alignment.bottomCenter,
            child: Builder(
              builder: (context) => SizedBox(
                key: anchorKey,
                width: 500,
                height: composerHeight.currentValue,
                child: FilledButton(
                  onPressed: () => showDesktopSearchProviderPopover(
                    context,
                    anchorKey: anchorKey,
                    chatModelProviderKey: _providerKey,
                    chatModelId: _modelId,
                  ),
                  child: const Text('Open desktop search'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open desktop search'));
      await tester.pumpAndSettle();

      expect(find.text('Built-in Search'), findsOneWidget);
      expect(find.text('Bing (Local)'), findsOneWidget);
      expect(
        tester
            .widget<SearchServiceAvatar>(find.byType(SearchServiceAvatar))
            .avatar,
        _searchIcon,
      );

      final exa = find.text('Exa MCP');
      await tester.ensureVisible(exa);
      await tester.pumpAndSettle();
      expect(exa.hitTestable(), findsOneWidget);
      await tester.tap(exa);
      await tester.pumpAndSettle();

      _expectExaSearchEnabled(fixture);
    },
    variant: composerHeight,
  );

  testWidgets('the desktop group strip starts on the composer assistant', (
    tester,
  ) async {
    final fixture = await _createFixture();
    final anchorKey = GlobalKey();
    final otherId = await fixture.assistants.addAssistant(name: 'Other');
    final other = fixture.assistants.getById(otherId)!;
    final composer = fixture.assistants.currentAssistant!;

    await tester.pumpWidget(
      _app(
        fixture: fixture,
        home: Align(
          alignment: Alignment.bottomCenter,
          child: Builder(
            builder: (context) => SizedBox(
              key: anchorKey,
              width: 500,
              height: 48,
              child: FilledButton(
                onPressed: () => showDesktopSearchProviderPopover(
                  context,
                  anchorKey: anchorKey,
                  // The composer is on the second member of the roster.
                  members: [other, composer],
                  initialAssistantId: composer.id,
                ),
                child: const Text('Open group search'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open group search'));
    await tester.pumpAndSettle();

    final strip = tester.widget<GroupMemberStrip>(
      find.byType(GroupMemberStrip),
    );
    expect(strip.selectedId, composer.id);
  });
}
