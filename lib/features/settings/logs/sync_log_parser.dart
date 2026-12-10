import 'dart:convert';
import 'dart:io';

import '../../../core/services/logging/reverse_log_reader.dart';

/// One row of the sync log: a session (its two lines merged) or a folded run of
/// identical failures.
class SyncLogEntry {
  const SyncLogEntry({
    this.sessionId,
    required this.peerId,
    required this.peerName,
    required this.role,
    required this.at,
    this.startedAt,
    this.result,
    this.durationMs,
    this.phases = const {},
    this.stoppedAt,
    this.counts = const {},
    this.path,
    this.failureReason,
    this.foldCount,
    this.foldFirstAt,
  });

  /// Null on a folded failure row; those have no session.
  final String? sessionId;
  final String peerId;
  final String peerName;

  /// `initiator` / `responder`; empty on a folded failure.
  final String role;

  /// A session's end (or its start when unfinished); a folded failure's newest
  /// occurrence.
  final DateTime at;
  final DateTime? startedAt;

  /// Null means the session never wrote its end: killed, or still running.
  final String? result;
  final int? durationMs;
  final Map<String, int> phases;
  final String? stoppedAt;
  final Map<String, int> counts;
  final SyncLogPath? path;

  /// Set on a folded row: the shared failure reason and how many happened.
  final String? failureReason;
  final int? foldCount;
  final DateTime? foldFirstAt;

  bool get isFolded => failureReason != null;
  bool get unfinished => sessionId != null && result == null;
}

class SyncLogPath {
  const SyncLogPath({
    required this.direct,
    this.relayRegion,
    required this.latencyMs,
  });

  final bool direct;
  final String? relayRegion;
  final int latencyMs;
}

class SyncLogTailCursor {
  const SyncLogTailCursor({this.position, this.snapshot});
  final LogFileSnapshot? snapshot;
  final int? position;
  bool get isExhausted => position != null && position! <= 0;
}

class SyncLogTailPage {
  const SyncLogTailPage({required this.entries, required this.cursor});
  final List<SyncLogEntry> entries;
  final SyncLogTailCursor cursor;
  bool get hasMore => !cursor.isExhausted;
}

/// Reads `sync_logs.txt` from its tail backwards, one page at a time.
///
/// The file is append-only JSONL: `s` starts a session, `e` ends it, `f` is a
/// repeated failure. Reading backwards means an `e` is met before its `s`, so
/// the two merge within a page; when a page boundary splits them the viewer
/// merges the two halves by session id (the ended half already has everything).
class SyncLogTailReader {
  static const int defaultPageSize = 30;
  static const int defaultChunkSize = 128 * 1024;

  static Future<SyncLogTailPage> readPage({
    required File file,
    SyncLogTailCursor cursor = const SyncLogTailCursor(),
    int limit = defaultPageSize,
    int chunkSize = defaultChunkSize,
    bool Function(Map<String, dynamic> event)? keep,
  }) async {
    if (limit <= 0 || !await file.exists()) {
      return SyncLogTailPage(
        entries: const [],
        cursor: cursor.isExhausted
            ? cursor
            : const SyncLogTailCursor(position: 0),
      );
    }
    final reader = await ReverseLogReader.open(
      file,
      end: cursor.position,
      chunkSize: chunkSize,
      snapshot: cursor.snapshot,
    );
    try {
      final entries = <SyncLogEntry>[];
      final indexById = <String, int>{};
      final sessions = <String, _SessionBuilder>{};
      _FailureRun? run;
      var lines = 0;

      void flushRun() {
        final current = run;
        run = null;
        if (current == null) return;
        entries.add(
          SyncLogEntry(
            peerId: current.peerId,
            peerName: current.peerName,
            role: '',
            at: current.newestAt ?? DateTime.fromMillisecondsSinceEpoch(0),
            failureReason: current.reason,
            foldCount: current.count,
            foldFirstAt: current.oldestAt,
          ),
        );
      }

      while (reader.position > 0 && lines < limit) {
        final line = await reader.readLine();
        if (line == null) break;
        lines++;
        Map<String, dynamic>? event;
        try {
          final decoded = jsonDecode(
            utf8.decode(line.bytes, allowMalformed: true),
          );
          if (decoded is Map) event = Map<String, dynamic>.from(decoded);
        } catch (_) {
          continue;
        }
        if (event == null) continue;
        if (keep != null && !keep(event)) continue;
        final type = event['t'];
        if (type == 'f') {
          final key =
              '${event['peer']}\u0000${event['reason']}\u0000${event['name']}';
          final at = _time(event['at']);
          final count = (event['count'] as num?)?.toInt() ?? 0;
          if (run?.key == key) {
            run!.oldestAt = at ?? run!.oldestAt;
          } else {
            flushRun();
            run = _FailureRun(
              key: key,
              peerId: (event['peer'] as String?) ?? '',
              peerName: (event['name'] as String?) ?? '',
              reason: (event['reason'] as String?) ?? '',
              newestAt: at,
              oldestAt: at,
              count: count,
            );
          }
          continue;
        }
        flushRun();
        final id = event['id'] as String?;
        if (id == null) continue;
        if (type == 'e') {
          final builder = sessions.putIfAbsent(id, _SessionBuilder.new);
          builder.mergeEnded(event);
          if (!indexById.containsKey(id)) {
            indexById[id] = entries.length;
            entries.add(builder.build());
          } else {
            entries[indexById[id]!] = builder.build();
          }
        } else if (type == 's') {
          final builder = sessions.putIfAbsent(id, _SessionBuilder.new);
          builder.mergeStarted(event);
          final index = indexById[id];
          if (index == null) {
            indexById[id] = entries.length;
            entries.add(builder.build());
          } else {
            entries[index] = builder.build();
          }
        }
      }
      flushRun();
      return SyncLogTailPage(
        entries: entries,
        cursor: SyncLogTailCursor(
          position: reader.position,
          snapshot: reader.snapshot,
        ),
      );
    } finally {
      await reader.close();
    }
  }
}

class _SessionBuilder {
  String? id;
  String peerId = '';
  String peerName = '';
  String role = '';
  DateTime? startedAt;
  DateTime? endedAt;
  String? result;
  int? durationMs;
  Map<String, int> phases = const {};
  String? stoppedAt;
  Map<String, int> counts = const {};
  SyncLogPath? path;

  void mergeStarted(Map<String, dynamic> event) {
    id ??= event['id'] as String?;
    peerId = peerId.isEmpty ? (event['peer'] as String? ?? '') : peerId;
    peerName = peerName.isEmpty ? (event['name'] as String? ?? '') : peerName;
    role = role.isEmpty ? (event['role'] as String? ?? '') : role;
    startedAt ??= _time(event['at']);
    path ??= _path(event['path']);
  }

  void mergeEnded(Map<String, dynamic> event) {
    mergeStarted(event);
    endedAt = _time(event['at']) ?? endedAt;
    result = event['result'] as String?;
    durationMs = (event['ms'] as num?)?.toInt();
    final rawPhases = event['phases'];
    if (rawPhases is List) {
      final parsed = <String, int>{};
      for (final item in rawPhases) {
        if (item is List && item.length == 2 && item[0] is String) {
          parsed[item[0] as String] = (item[1] as num?)?.toInt() ?? 0;
        }
      }
      phases = parsed;
    }
    stoppedAt = event['stop'] as String?;
    final rawCounts = event['counts'];
    if (rawCounts is Map) {
      counts = {
        for (final entry in rawCounts.entries)
          if (entry.key is String && entry.value is num)
            entry.key as String: (entry.value as num).toInt(),
      };
    }
    path ??= _path(event['path']);
  }

  SyncLogEntry build() => SyncLogEntry(
    sessionId: id,
    peerId: peerId,
    peerName: peerName,
    role: role,
    at: endedAt ?? startedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
    startedAt: startedAt,
    result: result,
    durationMs: durationMs,
    phases: phases,
    stoppedAt: stoppedAt,
    counts: counts,
    path: path,
  );
}

class _FailureRun {
  _FailureRun({
    required this.key,
    required this.peerId,
    required this.peerName,
    required this.reason,
    required this.newestAt,
    required this.oldestAt,
    required this.count,
  });

  final String key;
  final String peerId;
  final String peerName;
  final String reason;
  final DateTime? newestAt;
  DateTime? oldestAt;
  int count;
}

DateTime? _time(Object? value) {
  if (value is! String) return null;
  return DateTime.tryParse(value)?.toLocal();
}

SyncLogPath? _path(Object? value) {
  if (value is! Map) return null;
  final direct = value['direct'];
  final ms = value['ms'];
  if (direct is! bool || ms is! num) return null;
  return SyncLogPath(
    direct: direct,
    relayRegion: value['region'] as String?,
    latencyMs: ms.toInt(),
  );
}
