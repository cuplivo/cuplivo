import 'package:Cuplivo/features/chat/widgets/selection_quick_toolbar.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('two plugin actions stay primary and the rest go to More', (
    tester,
  ) async {
    final tapped = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          body: Center(
            child: SelectionQuickToolbar(
              onQuote: null,
              onTranslate: () {},
              pluginActions: [
                SelectionPluginAction(
                  id: 'remember',
                  label: 'Remember',
                  onTap: () => tapped.add('remember'),
                ),
                SelectionPluginAction(
                  id: 'origin',
                  label: 'Origin',
                  onTap: () => tapped.add('origin'),
                ),
                SelectionPluginAction(
                  id: 'example',
                  label: 'Example',
                  onTap: () => tapped.add('example'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(find.text('Remember'), findsOneWidget);
    expect(find.text('Origin'), findsOneWidget);
    expect(find.text('Example'), findsNothing);
    expect(find.text('More'), findsOneWidget);

    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    expect(find.text('Example'), findsOneWidget);
    await tester.tap(find.text('Example'));
    await tester.pumpAndSettle();
    expect(tapped, ['example']);
  });
}
