import 'dart:convert';

import '../../../core/services/api/tool_call_cancellation.dart';
import '../../../core/services/plugins/plugin_tool_replies.dart';

/// The snapshot a `wait` tool returned, or null when it did not answer one.
///
/// A blocking tool's first call is only an opening state when it **succeeded**.
/// A refusal (`{ok: false, error: …}`) is the tool's answer to the model — the
/// model asked to wait on its own turn, say — and there is nothing to open and
/// nobody to wait for. A page drawn from an error is exactly what the fifth
/// device run showed: an empty board and a line about the required format.
///
/// The host does not look for a board in here: it has no idea what a page needs
/// (a board is one plugin's business), so "success" is the whole test. A page
/// whose params are unusable says so in its own words.
Map<String, Object?>? pluginWaitSnapshot(String result) {
  Object? decoded;
  try {
    decoded = jsonDecode(result);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  if (decoded['ok'] != true) return null;
  return Map<String, Object?>.from(decoded);
}

/// One `wait` tool call: block on the page when the handler answered a snapshot,
/// otherwise hand its own answer back unchanged.
///
/// One function, so no caller can decide on its own to block on a refusal —
/// [block] is never reached unless the tool said `ok: true`, which is why a
/// refusal cannot leave a registration behind or open a page.
Future<String> runPluginWaitTool({
  required String result,
  required Future<String> Function(Map<String, Object?> snapshot) block,
}) async {
  final snapshot = pluginWaitSnapshot(result);
  if (snapshot == null) return result;
  return block(snapshot);
}

/// Runs the blocking half of a `wait` tool: registers the call, opens the page
/// that will answer it, and returns the page's answer as the tool's result.
///
/// The call is **not** finished while the user is thinking, which is the whole
/// point: a result that has not ended yet is a context that has not moved on.
///
/// Every way out is an answer, never a hang:
/// - the page replies — that payload is the result;
/// - the page goes away (closed, panel collapsed, conversation switched) —
///   `{ok: false, error: "cancelled", reason: "the page was closed"}`;
/// - the page could not be opened at all — the same shape, so nothing stays
///   registered for a page that is not on screen;
/// - the generation is stopped — the same shape, named for the stop. This rides
///   the existing zone cancellation ([ToolCallCancellation.onCancel]), not a
///   second abort mechanism.
///
/// There is deliberately **no timeout**: a user away from the keyboard has not
/// withdrawn their move, and a timer would spend it for them.
Future<Map<String, Object?>> awaitToolReply({
  required String pluginId,
  required String conversationId,
  required String callId,
  required Future<bool> Function() openPage,
  ToolCallCancellation? cancellation,
}) async {
  final replies = PluginToolReplies.instance;
  final answer = replies.wait(
    conversationId: conversationId,
    callId: callId,
    pluginId: pluginId,
  );
  void cancel(String reason) => replies.cancel(
    conversationId: conversationId,
    callId: callId,
    reason: reason,
  );

  final stop = cancellation ?? ToolCallCancellation.current;
  // `onCancel` fires immediately when the round is already cancelled, so the
  // registration is the only place this has to be written.
  final unregister = stop?.onCancel(() => cancel('the generation was stopped'));
  try {
    if (!replies.isWaiting(conversationId, callId)) {
      // Cancelled before the page opened: opening one would show a board whose
      // answer nobody is listening for.
      return await answer;
    }
    try {
      final opened = await openPage();
      if (!opened) {
        cancel('the page could not be opened');
      }
    } catch (error) {
      cancel('the page could not be opened: $error');
    }
    return await answer;
  } finally {
    unregister?.call();
  }
}
