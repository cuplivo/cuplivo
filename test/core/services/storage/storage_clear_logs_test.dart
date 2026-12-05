import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/logging/daily_log_file.dart';
import 'package:Cuplivo/core/services/storage/storage_usage_service.dart';
import 'package:Cuplivo/core/services/sync/sync_session_log.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';
}

void main() {
  testWidgets('clearing logs closes the sync writer, and the next write '
      'reopens the file', (tester) async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('sync-logs-clear');
        addTearDown(() async {
          try {
            await root.delete(recursive: true);
          } catch (_) {}
        });
        PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
        final logs = Directory('${root.path}/logs');
        await logs.create(recursive: true);

        final logger = SyncSessionFileLogger(
          file: DailyLogFile(
            activeFileName: 'sync_logs.txt',
            rotatedFilePrefix: 'sync_logs_',
            directory: () async => logs,
          ),
        );
        SyncSessionTrace trace(String id) => SyncSessionTrace(
          id: id,
          peerId: 'peer',
          peerName: 'Mac',
          role: 'initiator',
          startedAt: DateTime(2026, 12, 10, 14, 0),
        );

        logger.started(trace('s1'));
        await logger.flush();
        final file = File('${logs.path}/sync_logs.txt');
        expect(await file.exists(), isTrue);

        // Without closing the writer first this either fails (Windows) or writes
        // to an unlinked inode (Unix) and the log page goes blank until reboot.
        await StorageUsageService.clearLogs();
        expect(await file.exists(), isFalse);

        logger.started(trace('s2'));
        await logger.flush();
        expect(
          await file.exists(),
          isTrue,
          reason: 'the next write reopens it',
        );

        // The second clear is the regression: the sink that the write just
        // reopened has to be closed again, or the delete lands on a file a
        // writer still holds (Windows leaves a truncated file, Unix an
        // unlinked inode whose next line nobody can read).
        await StorageUsageService.clearLogs();
        expect(
          await file.exists(),
          isFalse,
          reason: 'the second clear closed the reopened writer',
        );

        logger.started(trace('s3'));
        await logger.flush();
        await logger.close();
        final bytes = await file.readAsBytes();
        expect(bytes, isNotEmpty);
        expect(
          bytes.first,
          isNot(0),
          reason:
              'a truncation instead of a delete puts a NUL where the next '
              'JSON line begins, and the tail reader drops the line',
        );
        final lines = await file.readAsLines();
        expect(lines, hasLength(1));
        expect(jsonDecode(lines.single)['id'], 's3');
      });
    } finally {
      debugDefaultTargetPlatformOverride = previousPlatform;
    }
  });
}
