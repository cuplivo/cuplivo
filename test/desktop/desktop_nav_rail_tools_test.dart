import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Cuplivo/core/models/sidebar_layout.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/user_provider.dart';
import 'package:Cuplivo/desktop/desktop_nav_rail.dart';
import 'package:Cuplivo/desktop/desktop_tab.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';

import '../support/business_test_harness.dart';

void main() {
  Future<List<SidebarEntry>> pumpRail(
    WidgetTester tester, {
    Map<SidebarEntry, SidebarVisibility>? layout,
  }) async {
    final preferences = createBusinessTestPreferences();
    final settings = SettingsProvider(preferences);
    final user = UserProvider(preferences: preferences);
    addTearDown(settings.dispose);
    addTearDown(user.dispose);
    await settings.loaded;
    if (layout != null) settings.setDesktopRailEntries(layout);

    final selected = <SidebarEntry>[];
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<UserProvider>.value(value: user),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Row(
              children: [
                DesktopNavRail(
                  activeTab: DesktopTab.chat,
                  globalSearchActive: false,
                  onTapChat: () {},
                  onTapEntry: selected.add,
                  onTapSettings: () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return selected;
  }

  testWidgets('the rail shows the entries the reader keeps on it', (
    tester,
  ) async {
    final selected = await pumpRail(tester);

    // The upstream four are on the rail; history is reached from chat, and the
    // fork's two tools start in the overflow so the rail keeps its length.
    expect(find.byTooltip('Global Search'), findsOneWidget);
    expect(find.byTooltip('Create'), findsOneWidget);
    expect(find.byTooltip('Translate'), findsOneWidget);
    expect(find.byTooltip('Storage'), findsOneWidget);
    expect(find.byTooltip('History'), findsNothing);
    expect(find.byTooltip('Markdown image'), findsNothing);
    expect(find.byTooltip('More'), findsOneWidget);

    await tester.tap(find.byTooltip('Translate'));
    await tester.pumpAndSettle();
    expect(selected, [SidebarEntry.translate]);
    expect(desktopTabForEntry(SidebarEntry.translate), DesktopTab.translate);
  });

  testWidgets('an entry promoted to the rail is one tap away', (tester) async {
    final selected = await pumpRail(
      tester,
      layout: {
        ...defaultDesktopSidebarEntries,
        SidebarEntry.markdownImage: SidebarVisibility.show,
      },
    );

    expect(find.byTooltip('Markdown image'), findsOneWidget);
    await tester.tap(find.byTooltip('Markdown image'));
    await tester.pumpAndSettle();
    expect(selected, [SidebarEntry.markdownImage]);
    expect(
      desktopTabForEntry(SidebarEntry.markdownImage),
      DesktopTab.markdownImage,
    );
  });

  testWidgets('a hidden entry is on neither the rail nor More', (tester) async {
    await pumpRail(
      tester,
      layout: {
        ...defaultDesktopSidebarEntries,
        SidebarEntry.storage: SidebarVisibility.hidden,
      },
    );

    expect(find.byTooltip('Storage'), findsNothing);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    // The overflow still holds the fork's two tools, and not the hidden one.
    expect(find.text('Markdown image'), findsOneWidget);
    expect(find.text('Convenient Sync'), findsOneWidget);
    expect(find.text('Storage'), findsNothing);
  });
}
