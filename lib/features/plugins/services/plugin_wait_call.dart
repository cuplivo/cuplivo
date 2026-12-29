import 'dart:convert';

import '../../../core/services/api/tool_call_cancellation.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_tool_replies.dart';
import 'plugin_pages.dart';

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

/// Refuses a second `wait` on one page, or returns null to let it wait.
///
/// A page is (plugin, conversation): it holds one call context
/// (`plugin_web_client.dart:507`, `:318-324`) and an answer resolves by page key
/// (`plugin_capability_gate.dart:233-254`), so a second registered wait could
/// never be answered and would take the page away from the call already waiting.
/// Two different plugins in one conversation own two pages, so each may wait.
/// The handler asks this synchronously right before [awaitToolReply], whose
/// registration happens before its first await: two calls for one page cannot
/// slip past the check.
///
/// The same call id is not a second wait — a retry of one tool call is
/// idempotent — so it is left to the registry's own deduplication.
String? pluginWaitRefusal({
  required String pluginId,
  required String conversationId,
  required String callId,
}) {
  final waiting = PluginToolReplies.instance.waitingCallId(
    pluginId: pluginId,
    conversationId: conversationId,
  );
  if (waiting == null || waiting == callId) return null;
  return jsonEncode(<String, Object?>{
    'ok': false,
    'error': 'another call is already waiting on this page',
  });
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
  // Registered synchronously, before anything can be awaited: a reply that
  // arrives while the owner is being negotiated still finds its call.
  final answer = replies.wait(
    conversationId: conversationId,
    callId: callId,
    pluginId: pluginId,
  );
  // The page this call waits on is kept alive by the call itself: releasing the
  // side panel or the route must not pull the board out from under a user who
  // is about to answer (round A11k). Each blocked call is its own reference, and
  // the handler refuses a second wait on one page (`pluginWaitRefusal`), so a
  // page usually holds exactly one.
  final pageKey = PluginRuntimeKey.conversation(pluginId, conversationId);
  final pageToken = Object();
  await PluginPages.instance.acquire(
    pageKey,
    PluginPageOwner.wait,
    token: pageToken,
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
    await PluginPages.instance.release(
      pageKey,
      PluginPageOwner.wait,
      token: pageToken,
    );
  }
}
