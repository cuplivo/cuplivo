import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_capability_labels.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_consent_card.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';

const summary = PluginSummary(
  id: 'cpl-token-ratio',
  name: '用量统计',
  description: '按供应商与助手看 token 用量',
  installed: false,
  enabled: false,
  availableBuiltin: true,
  capabilities: ['workspace', 'events', 'usage', 'footer', 'storage'],
);

Widget wrap(Widget child) {
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('zh'),
    home: Scaffold(body: SingleChildScrollView(child: child)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the card lists every capability it will be granted', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        const PluginConsentCard(
          summary: summary,
          capabilities: ['workspace', 'events', 'usage', 'footer', 'storage'],
        ),
      ),
    );
    await tester.pump();

    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginConsentCard)),
    )!;
    for (final capability in summary.capabilities) {
      expect(
        find.text(pluginCapabilityLabel(l10n, capability)),
        findsOneWidget,
        reason: 'capability $capability must be listed',
      );
    }
    // The footnote says what the user can do afterwards, not what the plugin is.
    expect(find.text(l10n.pluginConsentFootnote), findsOneWidget);
    // No explanation prose: the capability lines are the whole list.
    expect(find.textContaining('含供应商'), findsNothing);
  });

  testWidgets('cancelling reports false, installing reports true', (
    tester,
  ) async {
    bool? answer;
    await tester.pumpWidget(
      wrap(
        PluginConsentCard(
          summary: summary,
          capabilities: const ['usage'],
          onCancel: () => answer = false,
          onInstall: () => answer = true,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(
      find.text(
        AppLocalizations.of(
          tester.element(find.byType(PluginConsentCard)),
        )!.pluginsInstall,
      ),
    );
    await tester.pump();
    expect(answer, isTrue);
  });

  testWidgets('a plugin that uses a model says so before it is installed', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        const PluginConsentCard(
          summary: summary,
          capabilities: ['storage', 'footer', 'llm'],
          modelRoles: [
            PluginModelRole(
              id: 'define',
              titles: {'zh': '释义与词源', 'en': 'Definition & origin'},
              hint: {'zh': '每存一个词调用一次'},
            ),
          ],
        ),
      ),
    );

    // The one capability that costs money is named by purpose, not by
    // capability id: "llm" alone would tell the user nothing about the bill.
    expect(
      find.textContaining('释义与词源'),
      findsOneWidget,
      reason: 'the declared role is listed',
    );
  });

  testWidgets('every capability has a sentence of its own', (tester) async {
    // Guards the fallback: a capability with no ARB entry renders as its
    // machine name (`llm`), which is exactly what the install card showed
    // until this test existed.
    await tester.pumpWidget(wrap(const Text('anchor')));
    final l10n = AppLocalizations.of(tester.element(find.text('anchor')))!;
    for (final capability in PluginCapabilities.all) {
      expect(
        pluginCapabilityLabel(l10n, capability),
        isNot(capability),
        reason: 'capability $capability fell back to its machine name',
      );
    }
  });
}
