import 'dart:async';
import 'dart:convert';

import '../logging/daily_log_file.dart';
import 'sync_limits.dart';
import 'sync_engine.dart';
import 'sync_models.dart';

/// The measured path of a session, kept in the log for the detail page.
///
/// Path only: the address is a capability and never reaches this file — the
/// entry that opens this log is a diagnostic one, not a credential store.
class SyncLoggedPath {
  const SyncLoggedPath({
    required this.direct,
    this.relayRegion,
    required this.latencyMs,
  });

  final bool direct;
  final String? relayRegion;
  final int latencyMs;
}

/// One session's identity, created when it starts and carried to its end.
class SyncSessionTrace {
  const SyncSessionTrace({
    required this.id,
    required this.peerId,
    required this.peerName,
    required this.role,
    required this.startedAt,
    this.path,
  });

  final String id;
  final String peerId;
  final String peerName;

  /// `initiator` or `responder`.
  final String role;
  final DateTime startedAt;
  final SyncLoggedPath? path;
}

/// Where sessions are recorded.
///
/// An interface because the engine is also built in tests and harnesses where a
/// file on disk is noise; production hands it a [SyncSessionFileLogger].
abstract class SyncSessionLogger {
  void started(SyncSessionTrace trace);

  /// [stoppedAt] is the phase the session was in when it ended (the cancel
  /// point for a cancellation); [phases] are the durations spent in each.
  void ended(
    SyncSessionTrace trace, {
    required SyncSessionReport report,
    required Map<SyncSessionPhase, Duration> phases,
    required SyncSessionPhase? stoppedAt,
    required DateTime at,
  });

  /// An attempt that never became a session: a dial that did not reach the peer,
  /// or a hello the peer refused. Recorded as a foldable failure, because
  /// "unreachable × 27" is one incident and not 27 sessions.
  void failed({
    required String peerId,
    required String peerName,
    required String reason,
    required DateTime at,
  });

  Future<void> close();
}

/// The on-disk session log: `logs/sync_logs.txt`, JSONL, rotated daily by the
/// same [DailyLogFile] every other log uses.
///
/// Two lines per session — `s` at the start and `e` at the end — merged by id
/// when read. A session with an `s` and no `e` is the only trace a killed
/// process can leave, which is exactly what #1142 needs it for.
///
/// Repeated failures are folded in the file too: the first failure of a streak
/// is written at once, later ones at most every [repeatWindow] (ten automatic
/// rounds, derived from the 60 s cadence). Each folded line carries the running
/// count, so the reader shows the last count and the streak's span.
class SyncSessionFileLogger implements SyncSessionLogger {
  SyncSessionFileLogger({DailyLogFile? file, Duration? repeatWindow})
    : _file =
          file ??
          DailyLogFile(
            activeFileName: activeFileName,
            rotatedFilePrefix: rotatedFilePrefix,
          ),
      repeatWindow = repeatWindow ?? kSyncFailureLogRepeat {
    _instances.add(this);
  }

  static final Set<SyncSessionFileLogger> _instances = {};

  /// Closes every open writer, so "clear logs" deletes the file instead of
  /// leaving a handle on an unlinked inode (Windows: a locked file that cannot
  /// be removed at all).
  ///
  /// A closed logger is not retired: the next write reopens its sink (see
  /// [_enqueue]), and that reopen registers it again. "Clear logs" can run more
  /// than once in a process, so the set has to describe the writers that are
  /// *open now*, not the ones that were constructed at some point.
  static Future<void> closeAll() async {
    for (final logger in List<SyncSessionFileLogger>.of(_instances)) {
      await logger.close();
    }
  }

  static const String activeFileName = 'sync_logs.txt';
  static const String rotatedFilePrefix = 'sync_logs_';

  final DailyLogFile _file;

  /// At most one folded failure line per streak in this window.
  final Duration repeatWindow;

  Future<void> _queue = Future<void>.value();
  final Map<String, _FailureStreak> _streaks = {};

  @override
  void started(SyncSessionTrace trace) {
    // A session beginning ends every failure streak for this peer ("no session
    // started in between" is what makes a streak one streak).
    _streaks.removeWhere((key, _) => key.startsWith('${trace.peerId}\u0000'));
    _enqueue({
      't': 's',
      'id': trace.id,
      'at': trace.startedAt.toUtc().toIso8601String(),
      'peer': trace.peerId,
      'name': trace.peerName,
      'role': trace.role,
      if (trace.path != null) 'path': _pathJson(trace.path!),
    });
  }

  @override
  void ended(
    SyncSessionTrace trace, {
    required SyncSessionReport report,
    required Map<SyncSessionPhase, Duration> phases,
    required SyncSessionPhase? stoppedAt,
    required DateTime at,
  }) {
    // A session writes exactly one `e`, whatever its result: `f` is for
    // attempts that never became sessions (no hello), and folding a failed
    // session into one of those would show it twice and count it as an attempt.
    _streaks.removeWhere((key, _) => key.startsWith('${trace.peerId}\u0000'));
    _enqueue({
      't': 'e',
      'id': trace.id,
      'at': at.toUtc().toIso8601String(),
      'peer': trace.peerId,
      'name': trace.peerName,
      'role': trace.role,
      'result': resultOf(report) ?? SyncLogResult.failed,
      'ms': at.difference(trace.startedAt).inMilliseconds,
      if (phases.isNotEmpty)
        'phases': [
          for (final entry in phases.entries)
            if (entry.value > Duration.zero)
              [entry.key.name, entry.value.inMilliseconds],
        ],
      if (stoppedAt != null) 'stop': stoppedAt.name,
      'counts': {
        'sent': report.conversationsSent,
        'received': report.conversationsReceived,
        'upserted': report.messagesUpserted,
        'deleted': report.messagesDeleted,
        'deferred': report.deferred,
        'entities': report.entityRows,
        'prefs': report.preferenceRows,
        'blobs': report.blobsMoved,
        'files': report.workspaceFiles,
        'bytes': report.workspaceBytes,
      },
      if (trace.path != null) 'path': _pathJson(trace.path!),
    });
  }

  @override
  void failed({
    required String peerId,
    required String peerName,
    required String reason,
    required DateTime at,
  }) {
    final key = '$peerId\u0000$reason';
    final streak = _streaks[key];
    if (streak == null) {
      _streaks[key] = _FailureStreak(count: 1, lastWrittenAt: at);
      _enqueue({
        't': 'f',
        'at': at.toUtc().toIso8601String(),
        'peer': peerId,
        'name': peerName,
        'reason': reason,
        'count': 1,
      });
      return;
    }
    streak.count++;
    if (at.difference(streak.lastWrittenAt) < repeatWindow) return;
    streak.lastWrittenAt = at;
    _enqueue({
      't': 'f',
      'at': at.toUtc().toIso8601String(),
      'peer': peerId,
      'name': peerName,
      'reason': reason,
      'count': streak.count,
    });
  }

  /// Waits for every queued line to reach the file, without closing it. A test
  /// needs this to observe a write before the sink is closed.
  Future<void> flush() => _queue;

  @override
  Future<void> close() async {
    _instances.remove(this);
    await _queue;
    await _file.close();
  }

  void _enqueue(Map<String, dynamic> line) {
    // The sink may have been closed by "clear logs" and is reopened by the
    // write this queues. Registering here — not only in the constructor — is
    // what lets the *next* clear close that reopened sink: the instance set is
    // the set of live writers, so one that was closed and wrote again belongs
    // in it.
    _instances.add(this);
    final bytes = JsonUtf8Encoder().convert(line);
    _queue = _queue.then((_) async {
      try {
        await _file.appendLine(bytes);
      } catch (_) {
        // A log that cannot be written must not disturb the session; the next
        // line reopens the file.
      }
    });
  }

  static Map<String, dynamic> _pathJson(SyncLoggedPath path) => {
    'direct': path.direct,
    if (path.relayRegion != null) 'region': path.relayRegion,
    'ms': path.latencyMs,
  };
}

class _FailureStreak {
  _FailureStreak({required this.count, required this.lastWrittenAt});

  int count;
  DateTime lastWrittenAt;
}

/// The stable result vocabulary the log and its reader share.
abstract final class SyncLogResult {
  static const ok = 'ok';
  static const cancelled = 'cancelled';
  static const unreachable = 'unreachable';
  static const timeout = 'timeout';
  static const identity = 'identity';
  static const refused = 'refused';
  static const failed = 'failed';

  /// Results that describe a failure worth folding into one row. A cancellation,
  /// a success, a busy refusal and a superseded round are each one-off events.
  static bool isFoldable(String result) => switch (result) {
    unreachable || timeout || identity || refused || failed => true,
    _ => false,
  };
}

/// The log's result for [report], or null when the report is not something the
/// log records: a busy refusal and a superseded round never became sessions and
/// are not failures, so they write nothing.
String? resultOf(SyncSessionReport report) {
  if (report.cancelled) return SyncLogResult.cancelled;
  if (report.success) return SyncLogResult.ok;
  if (report.refusal != null) {
    return switch (report.refusal!) {
      SyncRefusalReason.identityMismatch => SyncLogResult.identity,
      SyncRefusalReason.busy || SyncRefusalReason.superseded => null,
      _ => SyncLogResult.refused,
    };
  }
  return switch (report.failure) {
    SyncFailureReason.unreachable => SyncLogResult.unreachable,
    SyncFailureReason.timeout => SyncLogResult.timeout,
    SyncFailureReason.peerError => SyncLogResult.refused,
    SyncFailureReason.internal || null => SyncLogResult.failed,
  };
}

/// How often a repeated failure may be appended.
///
/// Ten automatic rounds: the automatic cadence is one round per
/// [kSyncAutoRoundInterval], and a failure that repeats faster than ten of them
/// is one incident in the list, not ten lines.
final Duration kSyncFailureLogRepeat = kSyncAutoRoundInterval * 10;
