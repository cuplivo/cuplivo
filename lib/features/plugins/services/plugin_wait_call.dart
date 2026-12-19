import '../../../core/services/api/tool_call_cancellation.dart';
import '../../../core/services/plugins/plugin_tool_replies.dart';

/// Runs one blocking plugin tool call (round A11g).
///
/// The tool's handler has already run once for a snapshot; this registers the
/// call, opens the page that will answer it, and returns the page's answer as
/// the tool's result. The call is **not** finished while the user is thinking,
/// which is the whole point: a result that has not ended yet is a context that
/// has not moved on.
///
/// Every way out is an answer, never a hang:
/// - the page replies — that payload is the result;
/// - the page goes away (closed, panel collapsed, conversation switched) —
///   `{ok: false, error: "cancelled", reason: "the page was closed"}`;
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
  required Future<void> Function() openPage,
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
      await openPage();
    } catch (error) {
      cancel('the page could not be opened: $error');
    }
    return await answer;
  } finally {
    unregister?.call();
  }
}
