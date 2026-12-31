import 'dart:async';

import '../../models/chat_message.dart';
import '../../models/conversation.dart';

/// One finished generation, as the plugin layer sees it.
///
/// Deliberately content-free: counts, ids and display labels only. Message text
/// never crosses this type; a plugin that holds `chat.read` gets the text from
/// its own event subscription instead.
class PluginUsageEvent {
  const PluginUsageEvent({
    required this.at,
    required this.providerId,
    required this.providerName,
    required this.modelId,
    required this.modelName,
    required this.assistantId,
    required this.assistantName,
    required this.conversationId,
    required this.conversationTitle,
    required this.inputTokens,
    required this.outputTokens,
    required this.cacheReadTokens,
    required this.cacheWriteTokens,
    required this.totalTokens,
    this.userText,
    this.assistantText,
  });

  final DateTime at;
  final String providerId;
  final String providerName;
  final String? modelId;
  final String? modelName;
  final String? assistantId;
  final String? assistantName;
  final String conversationId;
  final String conversationTitle;
  final int inputTokens;
  final int outputTokens;
  final int cacheReadTokens;
  final int cacheWriteTokens;
  final int totalTokens;

  /// The content tier. Both are null for every event that is not delivered
  /// with the `chat.read` grant; the payload method is the one place that
  /// decides whether they may cross the bridge.
  final String? userText;
  final String? assistantText;

  /// The event as the page receives it.
  ///
  /// Kept content-free unless [withContent] is true *and* this round actually
  /// carried both texts: a missing user message never becomes a lie in the
  /// payload, and a plugin cannot widen its grant by asking for the object.
  Map<String, Object?> toPayload({required bool withContent}) {
    final payload = <String, Object?>{
      'at': at.millisecondsSinceEpoch,
      'provider': <String, Object?>{'id': providerId, 'name': providerName},
      'model': modelId == null
          ? null
          : <String, Object?>{'id': modelId, 'name': modelName ?? modelId},
      'assistant': assistantId == null
          ? null
          : <String, Object?>{
              'id': assistantId,
              'name': assistantName ?? assistantId,
            },
      'conversation': <String, Object?>{
        'id': conversationId,
        'title': conversationTitle,
      },
      'usage': <String, Object?>{
        'input': inputTokens,
        'output': outputTokens,
        'cacheRead': cacheReadTokens,
        'cacheWrite': cacheWriteTokens,
        'total': totalTokens,
      },
    };
    if (withContent && userText != null && assistantText != null) {
      payload['content'] = <String, Object?>{
        'user': userText,
        'assistant': assistantText,
      };
    }
    return payload;
  }
}

/// Process-wide fan-out for plugin events.
///
/// A global bus (the same shape as `ChatActionBus`) keeps `ChatService` free of
/// any knowledge of plugins: it publishes, and whoever runs plugin services
/// subscribes whenever it is created.
class PluginEvents {
  PluginEvents._();

  static final PluginEvents instance = PluginEvents._();

  final _controller = StreamController<PluginUsageEvent>.broadcast();

  Stream<PluginUsageEvent> get generated => _controller.stream;

  /// Called from the one place an assistant message becomes durable.
  void emitMessage(
    ChatMessage message, {
    Conversation? conversation,
    String? userText,
  }) {
    if (message.role != 'assistant') return;
    final usage = message.finishUsage ?? message.tokenUsage;
    if (!usage.hasReportedTokens) return;

    // promptTokens already includes the cache reads; the plugin's four
    // components must not overlap, so miss = prompt - cacheRead.
    final cacheRead = usage.cachedTokens;
    final miss = (usage.promptTokens - cacheRead).clamp(0, 1 << 30);
    // The message's own conversation id is authoritative: a draft or temporary
    // conversation may not be in the persisted cache when this fires, and an
    // event that lost its id would be filed under "".
    final conversationId = message.conversationId.isNotEmpty
        ? message.conversationId
        : (conversation?.id ?? '');
    _controller.add(
      PluginUsageEvent(
        at: message.timestamp,
        providerId: message.providerId ?? '',
        providerName: message.providerId ?? '',
        modelId: message.modelId,
        modelName: message.modelId,
        assistantId: conversation?.assistantId,
        assistantName: null,
        conversationId: conversationId,
        conversationTitle: conversation?.title ?? '',
        inputTokens: miss,
        outputTokens: usage.completionTokens,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: usage.cacheWriteTokens,
        totalTokens: usage.totalTokens,
        userText: userText,
        assistantText: message.content,
      ),
    );
  }
}
