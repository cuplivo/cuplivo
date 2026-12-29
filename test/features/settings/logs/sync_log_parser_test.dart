import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/logging/daily_log_file.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_session_log.dart';
import 'package:Cuplivo/features/settings/logs/sync_log_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// The sync log is the issue's evidence: two lines per session, a folded
/// failure is one row, and neither an address nor an exception ever reaches the
/// file.
void main() {
  late Directory dir;
  late File file;
  late SyncSessionFileLogger logger;

  SyncSessionTrace trace({
    String id = 's1',
    String peer = 'peer-1',
    String name = 'Living room Mac',
    String role = 'initiator',
    DateTime? at,
    SyncLoggedPath? path,
  }) => SyncSessionTrace(
    id: id,
    peerId: peer,
    peerName: name,
    role: role,
    startedAt: at ?? DateTime(2026, 12, 10, 14, 0),
    path: path,
  );

  SyncSessionReport okReport() => const SyncSessionReport(
    success: true,
    summary: 'ok',
    conversationsSent: 2,
    conversationsReceived: 1,
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sync-log');
    file = File('${dir.path}/sync_logs.txt');
    logger = SyncSessionFileLogger(
      file: DailyLogFile(
        activeFileName: 'sync_logs.txt',
        rotatedFilePrefix: 'sync_logs_',
        directory: () async => dir,
        now: () => DateTime(2026, 12, 10, 14, 0),
      ),
    );
  });

  tearDown(() async {
    await logger.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('a session writes a start and an end, merged by id', () async {
    final t = trace();
    logger.started(t);
    logger.ended(
      t,
      report: okReport(),
      phases: const {
        SyncSessionPhase.connecting: Duration(milliseconds: 200),
        SyncSessionPhase.sending: Duration(milliseconds: 1800),
      },
      stoppedAt: SyncSessionPhase.sending,
      at: DateTime(2026, 12, 10, 14, 0, 2),
    );
    await logger.close();

    final lines = await file.readAsLines();
    expect(lines, hasLength(2));
    expect(jsonDecode(lines.first)['t'], 's');
    expect(jsonDecode(lines.last)['t'], 'e');

    final page = await SyncLogTailReader.readPage(file: file);
    expect(page.entries, hasLength(1));
    final entry = page.entries.single;
    expect(entry.result, 'ok');
    expect(entry.durationMs, 2000);
    expect(entry.phases[SyncSessionPhase.sending.name], 1800);
    expect(entry.counts['sent'], 2);
  });

  test('a start with no end is the unfinished session', () async {
    logger.started(trace());
    await logger.close();

    final page = await SyncLogTailReader.readPage(file: file);
    expect(page.entries, hasLength(1));
    expect(page.entries.single.unfinished, isTrue);
    expect(page.entries.single.result, isNull);
  });

  test(
    'repeated failures fold: first line, then at most one per window',
    () async {
      final t0 = DateTime(2026, 12, 10, 15, 0);
      logger.failed(
        peerId: 'peer-1',
        peerName: 'Living room Mac',
        reason: SyncLogResult.unreachable,
        at: t0,
      );
      logger.failed(
        peerId: 'peer-1',
        peerName: 'Living room Mac',
        reason: SyncLogResult.unreachable,
        at: t0.add(const Duration(minutes: 1)),
      );
      logger.failed(
        peerId: 'peer-1',
        peerName: 'Living room Mac',
        reason: SyncLogResult.unreachable,
        at: t0.add(const Duration(minutes: 11)),
      );
      await logger.close();

      final lines = await file.readAsLines();
      expect(
        lines,
        hasLength(2),
        reason: 'one write per window, not per attempt',
      );
      expect(jsonDecode(lines.last)['count'], 3);

      final page = await SyncLogTailReader.readPage(file: file);
      expect(page.entries, hasLength(1));
      final row = page.entries.single;
      expect(row.isFolded, isTrue);
      expect(row.foldCount, 3);
      expect(
        row.foldFirstAt!.difference(t0),
        Duration.zero,
        reason: 'the row is the whole span, not the last attempt',
      );
    },
  );

  test('an identity refusal is its own result, and folds on its own', () {
    const report = SyncSessionReport(
      success: false,
      summary: 'refused:identity_mismatch',
      refusal: SyncRefusalReason.identityMismatch,
    );
    expect(resultOf(report), SyncLogResult.identity);
    expect(SyncLogResult.isFoldable(SyncLogResult.identity), isTrue);
    expect(SyncLogResult.isFoldable(SyncLogResult.cancelled), isFalse);
    expect(SyncLogResult.isFoldable(SyncLogResult.ok), isFalse);
  });

  test(
    'a failed session writes one ended line, not a fold plus a session',
    () async {
      final t = trace();
      logger.started(t);
      logger.ended(
        t,
        report: const SyncSessionReport(
          success: false,
          summary: 'unreachable',
          failure: SyncFailureReason.unreachable,
        ),
        phases: const {},
        stoppedAt: SyncSessionPhase.connecting,
        at: DateTime(2026, 12, 10, 14, 0, 1),
      );
      await logger.close();

      final lines = await file.readAsLines();
      expect(lines, hasLength(2), reason: 'one started, one ended');
      expect(lines.where((line) => jsonDecode(line)['t'] == 'f'), isEmpty);
      final page = await SyncLogTailReader.readPage(file: file);
      expect(page.entries.single.isFolded, isFalse);
      expect(page.entries.single.result, SyncLogResult.unreachable);
    },
  );

  test('busy and superseded reports are not log results', () {
    expect(
      resultOf(
        const SyncSessionReport(
          success: false,
          summary: 'refused:busy',
          refusal: SyncRefusalReason.busy,
        ),
      ),
      isNull,
    );
    expect(
      resultOf(
        const SyncSessionReport(
          success: false,
          summary: 'superseded',
          refusal: SyncRefusalReason.superseded,
        ),
      ),
      isNull,
    );
  });

  test(
    'a page that begins at the end line does not call its time the start',
    () async {
      final t = trace();
      logger.started(t);
      logger.ended(
        t,
        report: okReport(),
        phases: const {},
        stoppedAt: null,
        at: DateTime(2026, 12, 10, 14, 0, 2),
      );
      await logger.close();

      // Two lines' worth of page: the reader consumes the file's trailing
      // newline as an empty first line, so the ended line is the one real line
      // this page parses — and the started line stays on the next page.
      final endOnly = await SyncLogTailReader.readPage(file: file, limit: 2);
      expect(endOnly.entries, hasLength(1));
      expect(endOnly.entries.single.startedAt, isNull);
      expect(endOnly.entries.single.at, DateTime(2026, 12, 10, 14, 0, 2));

      // The whole file still merges both lines and recovers the real start.
      final merged = await SyncLogTailReader.readPage(file: file);
      expect(merged.entries.single.startedAt, DateTime(2026, 12, 10, 14, 0));
    },
  );

  test('a folded run split by a page boundary stays one row', () async {
    final t0 = DateTime(2026, 12, 10, 15, 0);
    // Three writes of one streak, each ten-plus minutes apart (the repeat
    // window), so all three reach the file with counts 1, 2, 3.
    for (var i = 0; i < 3; i++) {
      logger.failed(
        peerId: 'peer-1',
        peerName: 'Living room Mac',
        reason: SyncLogResult.unreachable,
        at: t0.add(Duration(minutes: 11 * i)),
      );
    }
    await logger.close();
    expect(await file.readAsLines(), hasLength(3));

    final newest = await SyncLogTailReader.readPage(file: file, limit: 2);
    expect(newest.entries, hasLength(1));
    expect(newest.entries.single.foldCount, 3);

    // The older page continues the same streak. Its count is the *oldest*
    // line's, so emitting it would show the same run twice as "×1".
    final older = await SyncLogTailReader.readPage(
      file: file,
      cursor: newest.cursor,
      limit: 2,
    );
    expect(older.entries, isEmpty);
    expect(
      newest.cursor.pendingRun,
      isNotNull,
      reason: 'the unclosed run travels with the cursor',
    );
    expect(older.cursor.isExhausted, isTrue);
  });

  test('no address and no exception text ever reaches the file', () async {
    // The report's summary is exactly where an exception would arrive, and this
    // one carries a capability-shaped string.
    final t = trace();
    logger.started(t);
    logger.ended(
      t,
      report: const SyncSessionReport(
        success: false,
        summary:
            'error: SocketException: Connection refused, address = '
            '3a7f9c2e5b1d8046a4c6e8f0b2d4a6c8',
        failure: SyncFailureReason.internal,
      ),
      phases: const {},
      stoppedAt: null,
      at: DateTime(2026, 12, 10, 14, 0, 1),
    );
    await logger.close();

    final raw = await file.readAsString();
    expect(raw, isNot(contains('3a7f9c2e')));
    expect(raw, isNot(contains('SocketException')));
    expect(raw, isNot(contains('address =')));
  });
}
