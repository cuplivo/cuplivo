import 'dart:convert';

import '../../../core/models/chat_message.dart';
import '../../../core/models/conversation.dart';
import '../../../core/models/message_part.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../widgets/plugin_tool_context.dart';

/// What one `cuplivo.submit` may write, and the order it is checked in.
///
/// The contract has two halves and no third:
///
/// - **the address is in the invitation.** The payload never carries a call id
///   or a conversation id: the call id comes from `callId#turn`, which the host
///   stamped into the tool result, and the conversation comes from the page's
///   own context.
/// - **the evidence is the turn.** A submission is accepted only for the turn
///   the result currently records; answering it again is a `duplicate`, a turn
///   that has not arrived is refused.
///
/// A11d widened one thing: the page is the conversation's, not one call's, so
/// the invitation may name *any* call in this conversation instead of the call
/// that opened the page. Nothing else widened — the call must still be in this
/// conversation, its tool must belong to this plugin, and its turn must be the
/// current one.
///
/// Every check runs before anything is written. A write we cannot follow with a
/// reply would leave a step the model never saw, and a write into the wrong
/// message has no undo, so a refusal is always the cheaper answer.
class PluginSubmitService {
  PluginSubmitService({
    required this.chat,
    required this.triggerReply,
    required this.replyBlocker,
    this.isSelectedVersion,
    this.findMessage,
  });

  final ChatService chat;

  /// Starts the reply that follows a written step. Injected because the surface
  /// that owns generation is a feature, and a test must count the triggers
  /// without a widget tree.
  final void Function(ChatMessage message, Conversation conversation)
  triggerReply;

  /// Why a reply cannot be started in this conversation right now, or null.
  ///
  /// Returns `no_chat_surface` when nothing can start a generation at all and
  /// `conversation_busy` while a turn is in flight.
  final String? Function(String conversationId) replyBlocker;

  /// Whether [message] is the version the conversation is showing. A reply to a
  /// version nobody is looking at would be written where the user cannot see it.
  final bool Function(Conversation conversation, ChatMessage message)?
  isSelectedVersion;

  /// The `callId` lookup. Null uses [findCall].
  final Future<ChatMessage?> Function(String conversationId, String callId)?
  findMessage;

  /// The answer the page gets: `{ok: true, result: {...}}` or
  /// `{ok: false, error: '<code>'}`.
  Future<Map<String, Object?>> submit({
    required String pluginId,
    required PluginPageContext context,
    required String invitation,
    required Map<String, Object?> result,
  }) async {
    final conversation = chat.getConversation(context.conversationId);
    if (conversation == null) return _refuse('conversation_missing');

    final asked = _parseInvitation(invitation);
    if (asked == null) return _refuse('not_this_call');
    final callId = asked.callId;

    final message = await (findMessage ?? findCall)(
      context.conversationId,
      callId,
    );
    if (message == null) return _refuse('call_not_found');
    // `updateFinishedMessageParts` addresses a message id alone and does not
    // check the conversation, so this check is ours to make.
    if (message.conversationId != context.conversationId) {
      return _refuse('conversation_mismatch');
    }

    final blocker = replyBlocker(context.conversationId);
    if (blocker != null) return _refuse(blocker);
    if (!(isSelectedVersion ?? _selectedVersion)(conversation, message)) {
      return _refuse('call_not_current');
    }

    final part = toolCallPart(message, callId);
    if (part == null) return _refuse('call_not_found');
    final payload = _decode(part.payloadJson);
    if (payload == null) return _refuse('call_not_found');
    // The page may answer a call of its own conversation, never a sibling
    // plugin's in the same conversation.
    final functionName = payload['name']?.toString() ?? '';
    if (!functionName.startsWith(pluginToolFamily(pluginId))) {
      return _refuse('not_this_plugin');
    }

    final turn = turnOf(part);
    if (asked.turn != turn) {
      // A turn that was already answered is not an error the user caused; the
      // page is told so and does not repaint as if it had come from the model.
      if (asked.turn < turn) {
        return <String, Object?>{
          'ok': true,
          'result': <String, Object?>{'accepted': true, 'duplicate': true},
        };
      }
      return _refuse('that turn is already answered');
    }

    final nextTurn = turn + 1;
    final written = await chat.updateFinishedMessageParts(message.id, (parts) {
      return <MessagePart>[
        for (final candidate in parts)
          if (candidate is ToolCallPart && _callIdOf(candidate) == callId)
            ToolCallPart(
              jsonEncode(<String, Object?>{
                ...payload,
                'content': jsonEncode(<String, Object?>{
                  ...result,
                  'pluginTurn': nextTurn,
                }),
              }),
            )
          else
            candidate,
      ];
    });
    if (!written) return _refuse('call_finished_or_missing');

    final updated = await _readBack(message);
    triggerReply(updated, conversation);
    return <String, Object?>{
      'ok': true,
      'result': <String, Object?>{
        'accepted': true,
        'duplicate': false,
        'invitation': '$callId#$nextTurn',
      },
    };
  }

  /// The message carrying [callId] in [conversationId], from the loaded window
  /// first and from the table second.
  ///
  /// A card is drawn from a message that is on screen, so the loaded window
  /// almost always answers; the fallback walks the ids because a tool call id
  /// has no index of its own. Not found is a refusal — a page whose call cannot
  /// be found has nowhere honest to write.
  Future<ChatMessage?> findCall(String conversationId, String callId) async {
    final loaded = chat.getMessages(conversationId);
    final index = pluginMessageIndexForCall(loaded, callId);
    if (index != null && index >= 1 && index <= loaded.length) {
      return loaded[index - 1];
    }
    final repo = chat.chatRepositoryOrNull;
    if (repo == null) return null;
    for (final id in await chat.getMessageIds(conversationId)) {
      final message = await repo.getMessage(id);
      if (message != null && toolCallPart(message, callId) != null) {
        return message;
      }
    }
    return null;
  }

  /// The tool-call part whose payload id is [callId], or null.
  static ToolCallPart? toolCallPart(ChatMessage message, String callId) {
    for (final part in message.parts) {
      if (part is ToolCallPart && _callIdOf(part) == callId) return part;
    }
    return null;
  }

  /// The turn recorded in [part]'s content, or 0 for a result written before
  /// the invitation existed.
  static int turnOf(ToolCallPart part) {
    final payload = _decode(part.payloadJson);
    if (payload == null) return 0;
    final content = payload['content'];
    final decoded = content is String ? _decode(content) : content;
    final turn = decoded is Map ? decoded['pluginTurn'] : null;
    return turn is num ? turn.toInt() : 0;
  }

  static String? _callIdOf(ToolCallPart part) =>
      _decode(part.payloadJson)?['id']?.toString();

  static Map<String, Object?>? _decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, Object?>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  static ({String callId, int turn})? _parseInvitation(String invitation) {
    final split = invitation.lastIndexOf('#');
    if (split <= 0 || split == invitation.length - 1) return null;
    final turn = int.tryParse(invitation.substring(split + 1));
    if (turn == null || turn < 0) return null;
    return (callId: invitation.substring(0, split), turn: turn);
  }

  static bool _selectedVersion(Conversation conversation, ChatMessage message) {
    // The same rule the subagent report uses: the selected version of the
    // group this message belongs to, defaulting to the message's own.
    return (conversation.versionSelections[message.groupId ?? message.id] ??
            message.version) ==
        message.version;
  }

  Future<ChatMessage> _readBack(ChatMessage message) async {
    for (final candidate in chat.getMessages(message.conversationId)) {
      if (candidate.id == message.id) return candidate;
    }
    final loaded = await chat.loadMessagesByIds(<String>[message.id]);
    return loaded.isEmpty ? message : loaded.first;
  }

  static Map<String, Object?> _refuse(String code) => <String, Object?>{
    'ok': false,
    'error': code,
  };
}
