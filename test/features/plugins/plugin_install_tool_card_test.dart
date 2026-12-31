import 'package:Cuplivo/features/plugins/widgets/plugin_install_tool_card.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/l10n/app_localizations_en.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrap(Widget child) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('en'),
    home: Scaffold(body: SingleChildScrollView(child: child)),
  );

  testWidgets('the card names the plugin and everything the user grants', (
    tester,
  ) async {
    final l10n = AppLocalizationsEn();
    await tester.pumpWidget(
      wrap(
        PluginInstallToolBody(
          arguments: <String, dynamic>{
            'id': 'daily-tokens',
            'name': 'Daily tokens',
            'version': '0.2.0',
            'capabilities': <String>['footer', 'storage', 'llm'],
            'modelRoles': <String>['Write the line'],
            'httpAllow': <String>['api.deepseek.com'],
            'replaces': '0.1.0',
          },
        ),
      ),
    );

    expect(find.text('Daily tokens (daily-tokens) 0.2.0'), findsOneWidget);
    expect(find.text(l10n.pluginCapFooter), findsOneWidget);
    expect(find.text(l10n.pluginCapStorage), findsOneWidget);
    expect(find.text(l10n.pluginCapLlm), findsOneWidget);
    expect(find.text(l10n.pluginConsentFooter), findsOneWidget);
    expect(
      find.text(l10n.pluginConsentModels('Write the line')),
      findsOneWidget,
    );
    expect(
      find.text(l10n.pluginCreatorHttpHosts('api.deepseek.com')),
      findsOneWidget,
    );
    expect(find.text(l10n.pluginCreatorReplaces('0.1.0')), findsOneWidget);
  });

  testWidgets(
    'the install card discloses footer data only when footer is granted',
    (tester) async {
      final l10n = AppLocalizationsEn();
      await tester.pumpWidget(
        wrap(
          PluginInstallToolBody(
            arguments: <String, dynamic>{
              'id': 'notes',
              'name': 'Notes',
              'version': '0.1.0',
              'capabilities': <String>['storage'],
            },
          ),
        ),
      );
      expect(find.text(l10n.pluginConsentFooter), findsNothing);
    },
  );
}
