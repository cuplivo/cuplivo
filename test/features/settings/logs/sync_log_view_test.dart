import 'package:Cuplivo/features/settings/logs/sync_log_parser.dart';
import 'package:Cuplivo/features/settings/logs/sync_log_view.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppLocalizations l10n;
  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });

  testWidgets('the phase bar is proportional to the measured durations', (
    tester,
  ) async {
    final entry = SyncLogEntry(
      sessionId: 's1',
      peerId: 'p1',
      peerName: 'Living room Mac',
      role: 'initiator',
      at: DateTime(2026, 12, 10, 14, 0, 2),
      startedAt: DateTime(2026, 12, 10, 14, 0),
      result: 'ok',
      durationMs: 2000,
      phases: const {'connecting': 100, 'sending': 300},
      counts: const {'sent': 1},
      stoppedAt: 'sending',
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: SyncLogDetailPage(entry: entry, title: 'sync_logs.txt'),
      ),
    );
    await tester.pump();

    final connecting = tester.widget<Expanded>(
      find.byKey(const Key('sync_log_phase_connecting')),
    );
    final sending = tester.widget<Expanded>(
      find.byKey(const Key('sync_log_phase_sending')),
    );
    expect(connecting.flex, 100);
    expect(sending.flex, 300);
    expect(
      find.text(syncLogDuration(l10n, 100)),
      findsWidgets,
      reason: 'the legend carries each phase\'s own duration',
    );
    expect(find.text(l10n.syncLogFactStopped), findsOneWidget);
    expect(find.text(l10n.syncLogFactKept), findsOneWidget);
    expect(find.text(l10n.syncLogFactNext), findsOneWidget);
  });

  testWidgets('a folded failure is one row with its count', (tester) async {
    final entry = SyncLogEntry(
      peerId: 'p1',
      peerName: 'Living room Mac',
      role: '',
      at: DateTime(2026, 12, 10, 18, 32),
      failureReason: 'unreachable',
      foldCount: 27,
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => Text(
              '${syncLogResultLabel(AppLocalizations.of(context)!, entry.failureReason)}'
              ' ${AppLocalizations.of(context)!.syncLogFoldCount(entry.foldCount!)}',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('${l10n.syncLogResultUnreachable} × 27'), findsOneWidget);
  });
}
