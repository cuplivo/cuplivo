import "../../../support/business_test_harness.dart";
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Cuplivo/core/database/usage_ledger_repository.dart';
import 'package:Cuplivo/core/models/usage_event.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/utils/model_cost.dart';
import 'package:Cuplivo/features/stats/models/stats_models.dart';
import 'package:Cuplivo/features/stats/pages/stats_page.dart';
import 'package:Cuplivo/features/stats/services/stats_aggregation_service.dart';
import 'package:Cuplivo/features/stats/widgets/stats_heatmap.dart';
import 'package:Cuplivo/features/stats/widgets/stats_labels.dart';
import 'package:Cuplivo/features/stats/widgets/stats_requests_view.dart';
import 'package:Cuplivo/features/stats/widgets/stats_segmented.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';

import '../services/stats_aggregation_service_test.dart' show day;

StatsSnapshot _snapshot(List<UsageDayTotal> days) {
  final now = DateTime.now();
  final today = usageLocalDay(now);
  return StatsAggregationService.buildSnapshot(
    now: now,
    range: StatsDateRange.of(StatsDateRangePreset.last7Days, now),
    currency: const UsageCurrency(),
    stats: UsageStats(
      days: [
        for (final row in days)
          day(
            today,
            model: row.modelId,
            purpose: row.purpose,
            currency: row.currency,
            cost: row.costMicros,
            input: row.inputTokens,
            output: row.outputTokens,
            cacheRead: row.cacheReadTokens,
          ),
      ],
      previousCostMicros: null,
      heatmap: [UsageHeatDay(localDay: today, messages: 4, tokens: 1100)],
      conversations: const [
        UsageConversationTotal(
          conversationId: 'c1',
          title: 'Refactor stats',
          purpose: UsagePurpose.chat,
          requests: 2,
          tokens: 1100,
          costMicros: 1500000,
        ),
      ],
      modelActivity: [
        for (var i = 0; i < 7; i++)
          UsageActivityRank(
            id: 'rank-model-$i',
            providerId: 'p1',
            count: 9 - i,
          ),
      ],
      assistantActivity: const [UsageActivityRank(id: '', count: 3)],
      topicActivity: const [
        UsageActivityRank(id: 'c1', title: 'Ranked topic', count: 12),
        UsageActivityRank(id: 'c2', title: '', count: 4),
      ],
    ),
  );
}

Future<void> _pump(
  WidgetTester tester,
  StatsSnapshot snapshot,
  Size size, {
  bool showAppBar = true,
  Locale locale = const Locale('en'),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  return tester.pumpWidget(
    ChangeNotifierProvider(
      create: (_) => SettingsProvider(createBusinessTestPreferences()),
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: showAppBar
            ? StatsPage(snapshotOverride: snapshot)
            : Scaffold(
                body: StatsPage(snapshotOverride: snapshot, showAppBar: false),
              ),
      ),
    ),
  );
}

void main() {
  for (final compact in [true, false]) {
    testWidgets(
      'request costs show matching tiers in the ${compact ? "compact" : "wide"} list',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(compact ? 360 : 1100, 680);
        addTearDown(tester.view.reset);
        final now = DateTime.now();
        UsageRequestRow request(int input, int cost) => UsageRequestRow(
          id: input,
          localDay: usageLocalDay(now),
          timestamp: now,
          purpose: UsagePurpose.chat,
          providerId: 'p',
          modelId: 'm',
          conversationTitle: null,
          inputTokens: input,
          outputTokens: 0,
          cacheReadTokens: 0,
          cacheWriteTokens: 0,
          estimated: false,
          status: UsageStatus.ok,
          durationMs: null,
          ttftMs: null,
          costMicros: cost,
          currency: 'USD',
          backfilled: false,
        );
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Builder(
              builder: (context) => Scaffold(
                body: StatsRequestsView(
                  range: StatsDateRange.of(StatsDateRangePreset.today, now),
                  compact: compact,
                  labels: StatsLabels(
                    l10n: AppLocalizations.of(context)!,
                    providerNames: const {},
                    assistantNames: const {},
                    modelName: (_, _) => null,
                  ),
                  revision: 0,
                  priceOf: (_, _) =>
                      const UsagePrice(
                        input: 1,
                        output: 5,
                        cacheRead: .1,
                        cacheWrite: 1,
                        currency: 'USD',
                        tiers: [
                          (
                            threshold: 100000,
                            input: 5,
                            output: 25,
                            cacheRead: .5,
                            cacheWrite: 5,
                          ),
                        ],
                      ),
                  load: (_, _) async => [
                    request(100000, 100000),
                    request(120000, 600000),
                    request(130000, 130000),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Base'), findsOneWidget);
        expect(find.text('> 100,000'), findsOneWidget);
        expect(find.text(r'$0.60'), findsOneWidget);
        expect(find.text(r'$0.13'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  final rows = [
    day(0, cost: 1500000),
    day(0, model: 'm2', currency: ''),
    day(0, purpose: UsagePurpose.title, input: 20, output: 2, cost: 40000),
  ];

  for (final locale in const [Locale('en'), Locale('zh')]) {
    testWidgets('phone date ranges are readable and selectable in $locale', (
      tester,
    ) async {
      await _pump(
        tester,
        _snapshot(const []),
        const Size(360, 800),
        locale: locale,
      );
      await tester.pumpAndSettle();

      final ranges = find.byType(StatsSegmented<StatsDateRangePreset>);
      final l10n = AppLocalizations.of(tester.element(ranges))!;
      final today = find.text(l10n.statsPageRangeToday);
      for (final label in [
        l10n.statsPageRangeLast30Days,
        l10n.statsPageRangeThisMonth,
        l10n.statsPageRangeToday,
        l10n.statsPageRangeLast7Days,
        l10n.statsPageRangeAllTime,
      ]) {
        final text = find.descendant(of: ranges, matching: find.text(label));
        expect(text.hitTestable(), findsOneWidget, reason: label);
        expect(
          tester.renderObject<RenderParagraph>(text).didExceedMaxLines,
          isFalse,
          reason: label,
        );
        if (locale.languageCode == 'zh') {
          expect(tester.getCenter(text).dy, tester.getCenter(today).dy);
        }
      }

      await tester.tap(find.text(l10n.statsPageRangeThisMonth));
      await tester.pumpAndSettle();
      expect(
        tester.widget<StatsSegmented<StatsDateRangePreset>>(ranges).selected,
        StatsDateRangePreset.thisMonth,
      );
    });
  }

  testWidgets('every slice is listed once the legend is expanded', (
    tester,
  ) async {
    await _pump(
      tester,
      _snapshot([
        for (var i = 0; i < 14; i++)
          day(0, model: 'slice-$i', cost: 1000000 - i * 50000),
      ]),
      const Size(390, 3200),
    );
    await tester.pump();

    await tester.tap(find.text('Model').first);
    await tester.pump();

    final toggle = find.byKey(const ValueKey('stats-legend-toggle'));
    expect(find.text('Show more (8)'), findsOneWidget);
    expect(find.text('slice-13'), findsNothing);

    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();

    expect(find.text('slice-13'), findsOneWidget);
    expect(find.text('Show less'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  for (final size in const [Size(1200, 2400), Size(390, 2800)]) {
    testWidgets('overview renders at ${size.width.toInt()} px', (tester) async {
      await _pump(tester, _snapshot(rows), size);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byType(StatsHeatmap), findsOneWidget);
      expect(find.byKey(const ValueKey('stats-cost-total')), findsOneWidget);
      expect(find.text(r'$1.54'), findsWidgets);
      expect(find.text('Trend'), findsOneWidget);
      expect(find.text('Titles'), findsWidgets);
      expect(find.text('No price'), findsOneWidget);
      expect(find.text('Refactor stats'), findsOneWidget);

      await tester.tap(find.text('Refactor stats'));
      await tester.pump();
      expect(find.text('2 requests'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('summary, composition and model show partial cache hits', (
    tester,
  ) async {
    await _pump(
      tester,
      _snapshot([day(0, input: 10000, cacheRead: 9999)]),
      const Size(1200, 2400),
    );
    await tester.pump();
    expect(find.text('Cache hit >99.9%'), findsNWidgets(2));
    expect(find.text('>99.9%'), findsOneWidget);
  });

  testWidgets('a narrow pane without an app bar keeps the custom range', (
    tester,
  ) async {
    await _pump(tester, _snapshot(rows), const Size(390, 2800));
    expect(find.text('Custom'), findsNothing);

    await _pump(
      tester,
      _snapshot(rows),
      const Size(780, 2800),
      showAppBar: false,
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Custom'), findsOneWidget);
  });

  testWidgets('a model priced partway through shows its cost and the gap', (
    tester,
  ) async {
    await _pump(
      tester,
      _snapshot([day(0, cost: 1500000), day(0, currency: '')]),
      const Size(1200, 2400),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('No price'), findsOneWidget);
    expect(find.text(r'$1.50'), findsWidgets);
    // Its provider is gone, so there is nowhere left to set a price.
    expect(find.text('Set price'), findsNothing);
  });

  for (final width in const [390.0, 1200.0]) {
    testWidgets('the history rankings open in full at ${width.toInt()} px', (
      tester,
    ) async {
      await _pump(tester, _snapshot(rows), Size(width, 3600));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('Model Usage'), findsOneWidget);
      expect(find.text('Assistant Usage'), findsOneWidget);
      expect(find.text('Topic Volume'), findsOneWidget);
      expect(find.text('Untitled Topic'), findsOneWidget);
      expect(find.text('rank-model-4'), findsOneWidget);
      expect(find.text('rank-model-5'), findsNothing);
      // Only the ranking with more than five rows offers the full list.
      await tester.tap(find.text('Show all'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('rank-model-6'), findsOneWidget);
      // A phone opens a page; a wide screen keeps the statistics behind a
      // dialog.
      expect(
        find.byKey(const ValueKey('stats-cost-total')),
        width < 560 ? findsNothing : findsOneWidget,
      );
    });
  }

  testWidgets('an empty range keeps the heatmap and explains itself', (
    tester,
  ) async {
    await _pump(tester, _snapshot(const []), const Size(1200, 1600));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byType(StatsHeatmap), findsOneWidget);
    expect(find.text('No usage recorded'), findsOneWidget);
    expect(find.byKey(const ValueKey('stats-cost-total')), findsNothing);
  });
}
