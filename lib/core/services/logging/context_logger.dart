import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show compute;

import 'context_log_models.dart';
import 'daily_log_file.dart';

typedef _PreparedLog = ({
  List<Map<String, dynamic>> messages,
  DateTime timestamp,
  String conversationId,
  String assistantName,
  String provider,
  String model,
});

class ContextLogger {
  ContextLogger._();

  static const String activeFileName = 'context_logs.txt';
  static const String rotatedFilePrefix = 'context_logs_';

  static bool _enabled = false;
  static bool get enabled => _enabled;
  static bool _writeErrorReported = false;

  static Future<void> setEnabled(bool v) async {
    if (_enabled != v) {
      _enabled = v;
      if (v) {
        _writeErrorReported = false;
      } else {
        _writeQueue = _writeQueue.then((_) => _closeSink());
      }
    }
    if (!v) await _writeQueue;
  }

  static final DailyLogFile _file = DailyLogFile(
    activeFileName: activeFileName,
    rotatedFilePrefix: rotatedFilePrefix,
  );
  static Future<void> _writeQueue = Future<void>.value();

  static Future<void> _closeSink() => _file.close();

  static ContextLogSnapshot buildSnapshot({
    required List<Map<String, dynamic>> apiMessages,
    required String conversationId,
    required String assistantName,
    required String provider,
    required String model,
    DateTime? timestamp,
  }) {
    final messages = <ContextLogMessage>[
      for (final message in apiMessages)
        ContextLogMessage(
          role: (message['role'] ?? '').toString(),
          segments: segmentsFromTaggedMessage(message),
        ),
    ];
    return ContextLogSnapshot(
      timestamp: timestamp ?? DateTime.now(),
      conversationId: conversationId,
      assistantName: assistantName,
      provider: provider,
      model: model,
      messages: messages,
      totalTokens: messages.fold(0, (sum, m) => sum + m.tokens),
    );
  }

  static List<int> _encodePrepared(_PreparedLog input) =>
      JsonUtf8Encoder().convert(
        buildSnapshot(
          apiMessages: input.messages,
          conversationId: input.conversationId,
          assistantName: input.assistantName,
          provider: input.provider,
          model: input.model,
          timestamp: input.timestamp,
        ).toJson(),
      );

  // Only copy mutable containers. Attachment strings can be shared even when
  // the provider subsequently modifies its message maps or removes the tags.
  static Object? _copyValue(Object? value) {
    if (value is List) return [for (final item in value) _copyValue(item)];
    if (value is Map) {
      return {
        for (final entry in value.entries) entry.key: _copyValue(entry.value),
      };
    }
    return value;
  }

  static void logPrepared({
    required List<Map<String, dynamic>> apiMessages,
    required String conversationId,
    required String assistantName,
    required String provider,
    required String model,
  }) {
    if (!_enabled) return;
    final input = (
      messages: [
        for (final message in apiMessages)
          <String, dynamic>{
            for (final key in const [
              'role',
              'content',
              'tool_calls',
              kelivoContextSegmentsKey,
            ])
              if (message.containsKey(key)) key: _copyValue(message[key]),
          },
      ],
      conversationId: conversationId,
      assistantName: assistantName,
      provider: provider,
      model: model,
      timestamp: DateTime.now(),
    );
    _writeQueue = _writeQueue.then((_) async {
      try {
        final bytes = await compute(_encodePrepared, input);
        await _file.appendLine(bytes);
      } catch (_) {
        await _closeSink();
        if (!_writeErrorReported) {
          _writeErrorReported = true;
          try {
            stderr.writeln(
              '[ContextLogger] write failed; further write errors will be suppressed.',
            );
          } catch (_) {}
        }
      }
    });
  }
}
