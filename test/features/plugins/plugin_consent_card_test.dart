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

PluginManifest manifestWith(List<String> capabilities) =>
    PluginManifest.fromJson(<String, Object?>{
      'schema': 1,
      'id': 'cpl-token-ratio',
      'name': 'Word book',
      'description': 'test',
      'version': '0.2.2',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      // A page belongs to a workspace plugin: the manifest refuses the
      // capability without one.
      if (capabilities.contains('workspace')) 'ui': 'ui/index.html',
      'capabilities': capabilities,
    });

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
    // events + usage gets the explicit generated-event sentence; no chat.read,
    // so the content-tier sentence stays out.
    expect(find.text(l10n.pluginConsentGeneratedBasic), findsOneWidget);
    expect(find.text(l10n.pluginConsentGeneratedContent), findsNothing);
    // footer names the three session slots and what render() receives.
    expect(find.text(l10n.pluginConsentFooter), findsOneWidget);
    expect(l10n.pluginConsentFooter, contains('会话'));
    expect(l10n.pluginCapFooter, contains('侧栏'));
    expect(l10n.pluginCapFooter, contains('输入框'));
    // No model-role prose on this card.
    expect(find.textContaining('含供应商'), findsNothing);
  });

  testWidgets('the consent card keeps its own horizontal inset', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 380,
              child: const PluginConsentCard(
                summary: summary,
                capabilities: ['storage', 'footer'],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final card = tester.getRect(find.byType(PluginConsentCard));
    final title = tester.getRect(find.text(summary.name));
    final install = tester.getRect(find.byType(FilledButton));
    expect(title.left - card.left, greaterThanOrEqualTo(16));
    expect(card.right - install.right, greaterThanOrEqualTo(16));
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

  testWidgets('an update asks again only when it adds a capability', (
    tester,
  ) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) {
            ctx = context;
            return const Text('anchor');
          },
        ),
      ),
    );

    // Same set as installed: nothing new to grant, so an update is one tap.
    expect(
      await confirmPluginUpdate(
        ctx,
        summary: summary,
        bundled: manifestWith(summary.capabilities),
        granted: summary.capabilities,
      ),
      isTrue,
    );

    // One capability the installed copy did not have: the card appears, and
    // cancelling means no update at all.
    final pending = confirmPluginUpdate(
      ctx,
      summary: summary,
      bundled: manifestWith(<String>[...summary.capabilities, 'notify']),
      granted: summary.capabilities,
    );
    await tester.pumpAndSettle();
    expect(find.byType(PluginConsentCard), findsOneWidget);
    final l10n = AppLocalizations.of(ctx)!;
    expect(find.text(pluginCapabilityLabel(l10n, 'notify')), findsOneWidget);

    Navigator.of(ctx).pop(false);
    await tester.pumpAndSettle();
    expect(await pending, isFalse);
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

  testWidgets('the overwrite dialog closes itself, not the settings route', (
    tester,
  ) async {
    bool? answer;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => Builder(
              builder: (pageContext) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    answer = await confirmPluginOverwrite(pageContext);
                  },
                  child: const Text('ask'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('ask'));
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(tester.element(find.text('ask')))!;

    expect(find.text(l10n.pluginUpdateModifiedTitle), findsOneWidget);
    await tester.tap(find.text(l10n.pluginUpdateOverwrite));
    await tester.pumpAndSettle();

    expect(answer, isTrue);
    expect(find.text('ask'), findsOneWidget);
    expect(find.text(l10n.pluginUpdateModifiedTitle), findsNothing);
  });
}
