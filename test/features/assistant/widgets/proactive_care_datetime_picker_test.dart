import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/features/assistant/widgets/proactive_care_datetime_picker.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';

import '../../../support/business_test_harness.dart';

void main() {
  testWidgets('non-future selection shows feedback and keeps picker open', (
    tester,
  ) async {
    DateTime? result;
    final storage = await createBusinessTestHarness();
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => SettingsProvider(storage.preferences),
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showProactiveCareDateTimePicker(
                    context,
                    initial: DateTime.now().add(const Duration(days: 1)),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    tester
        .widget<CupertinoDatePicker>(find.byType(CupertinoDatePicker))
        .onDateTimeChanged(today);
    // Select only the custom hour/minute wheels. CupertinoDatePicker has its
    // own internal CupertinoPickers (default itemExtent 32) earlier in the
    // tree; on 12/31 the old `wheels.first` was the month wheel, which used its
    // still-initial (tomorrow) year and re-emitted Jan 1 as a future date,
    // overwriting `today` and letting Save through. The time wheels are the
    // only pickers with itemExtent 42.
    final timeWheels = tester
        .widgetList<CupertinoPicker>(find.byType(CupertinoPicker))
        .where((wheel) => wheel.itemExtent == 42)
        .toList();
    expect(timeWheels, hasLength(2));
    timeWheels.first.onSelectedItemChanged?.call(0); // hour
    timeWheels.last.onSelectedItemChanged?.call(0); // minute
    await tester.pump();

    // The selection is today at 00:00, not the initial tomorrow.
    final context = tester.element(find.byType(CupertinoDatePicker));
    final material = MaterialLocalizations.of(context);
    final expectedPreview =
        '${material.formatMediumDate(today)} '
        '${TimeOfDay.fromDateTime(today).format(context)}';
    expect(find.text(expectedPreview), findsOneWidget);

    final l10n = AppLocalizations.of(context)!;
    await tester.tap(find.text(l10n.backupPageSave));
    await tester.pump();

    expect(result, isNull);
    expect(find.byType(CupertinoDatePicker), findsOneWidget);
    expect(
      AppSnackBarManager().activeToasts.first.notification.message,
      l10n.assistantEditProactiveCareTimeMustBeFuture,
    );

    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('showProactiveCareDateTimePicker opens dialog on desktop', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final storage = await createBusinessTestHarness();
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => SettingsProvider(storage.preferences),
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showProactiveCareDateTimePicker(
                  context,
                  initial: DateTime.now().add(const Duration(days: 1)),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(CupertinoDatePicker), findsOneWidget);
  });
}
