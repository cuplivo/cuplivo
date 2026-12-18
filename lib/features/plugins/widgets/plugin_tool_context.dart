import 'dart:convert';

import '../../../core/models/chat_message.dart';
import '../../../core/models/message_part.dart';

/// The 1-based message index containing [callId], or null when the tool call is
/// not in the loaded message list. The host never invents a number here.
int? pluginMessageIndexForCall(List<ChatMessage> messages, String callId) {
  for (var i = 0; i < messages.length; i++) {
    for (final part in messages[i].parts) {
      if (part is! ToolCallPart) continue;
      try {
        final decoded = jsonDecode(part.payloadJson);
        if (decoded is Map && decoded['id']?.toString() == callId) {
          return i + 1;
        }
      } on FormatException {
        // A malformed older call cannot own this id.
      }
    }
  }
  return null;
}

/// The tool result's structured payload, verbatim. A non-object result yields
/// an empty map; the host does not shape or invent fields.
Map<String, Object?> pluginParamsFromResult(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const <String, Object?>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, Object?>.from(decoded);
  } on FormatException {
    // Leave params empty rather than showing a partial object.
  }
  return const <String, Object?>{};
}

String pluginAnchorLabel(int? messageIndex) =>
    messageIndex == null ? '工具调用' : '第 $messageIndex 条消息';
