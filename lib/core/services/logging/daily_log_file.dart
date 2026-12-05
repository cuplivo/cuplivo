import 'dart:async';
import 'dart:io';

import '../../../utils/app_directories.dart';

/// A JSONL log file that rotates once per day, the shape every log in `logs/`
/// already has.
///
/// One implementation for the writers that need it: the active file is renamed
/// to `<prefix><yyyy-MM-dd>.txt` when its last write was on an earlier day, and
/// a collision gets a `_1`, `_2` suffix rather than overwriting the day's first
/// file.
class DailyLogFile {
  DailyLogFile({
    required this.activeFileName,
    required this.rotatedFilePrefix,
    Future<Directory> Function()? directory,
    DateTime Function()? now,
  }) : _directory = directory ?? _defaultDirectory,
       _now = now ?? DateTime.now;

  final String activeFileName;
  final String rotatedFilePrefix;

  final Future<Directory> Function() _directory;
  final DateTime Function() _now;

  IOSink? _sink;
  DateTime? _sinkDate;

  static Future<Directory> _defaultDirectory() async {
    final root = await AppDirectories.getContentDirectory();
    final logs = Directory('${root.path}/logs');
    if (!await logs.exists()) await logs.create(recursive: true);
    return logs;
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
  static DateTime _dayOf(DateTime dt) => DateTime(dt.year, dt.month, dt.day);
  static String _formatDate(DateTime dt) =>
      '${dt.year}-${_two(dt.month)}-${_two(dt.day)}';

  /// Appends one JSONL line and flushes it, so a session that is killed right
  /// after a write still leaves that line on disk.
  Future<void> appendLine(List<int> line) async {
    final sink = await _ensureSink();
    sink.add(line);
    sink.add(const [10]);
    await sink.flush();
  }

  Future<IOSink> _ensureSink() async {
    final today = _dayOf(_now());
    if (_sink != null && _sinkDate == today) return _sink!;
    await close();
    _sinkDate = today;

    final logsDir = await _directory();
    final active = File('${logsDir.path}/$activeFileName');
    if (await active.exists()) {
      try {
        final stat = await active.stat();
        final fileDay = _dayOf(stat.modified.toLocal());
        if (fileDay != today) {
          final suffix = _formatDate(fileDay);
          var rotated = File('${logsDir.path}/$rotatedFilePrefix$suffix.txt');
          if (await rotated.exists()) {
            var i = 1;
            while (await File(
              '${logsDir.path}/$rotatedFilePrefix${suffix}_$i.txt',
            ).exists()) {
              i++;
            }
            rotated = File(
              '${logsDir.path}/$rotatedFilePrefix${suffix}_$i.txt',
            );
          }
          await active.rename(rotated.path);
        }
      } catch (_) {}
    }
    _sink = active.openWrite(mode: FileMode.append);
    return _sink!;
  }

  Future<void> close() async {
    final sink = _sink;
    _sink = null;
    _sinkDate = null;
    if (sink == null) return;
    try {
      await sink.flush();
    } catch (_) {}
    try {
      await sink.close();
    } catch (_) {}
  }
}
