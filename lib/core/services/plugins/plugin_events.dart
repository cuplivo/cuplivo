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
  void emitMessage(ChatMessage message, {Conversation? conversation}) {
    if (message.role != 'assistant') return;
    final usage = message.finishUsage ?? message.tokenUsage;
    if (!usage.hasReportedTokens) return;

    // promptTokens already includes the cache reads; the plugin's four
    // components must not overlap, so miss = prompt - cacheRead.
    final cacheRead = usage.cachedTokens;
    final miss = (usage.promptTokens - cacheRead).clamp(0, 1 << 30);
    _controller.add(
      PluginUsageEvent(
        at: message.timestamp,
        providerId: message.providerId ?? '',
        providerName: message.providerId ?? '',
        modelId: message.modelId,
        modelName: message.modelId,
        assistantId: conversation?.assistantId,
        assistantName: null,
        conversationId: conversation?.id ?? '',
        conversationTitle: conversation?.title ?? '',
        inputTokens: miss,
        outputTokens: usage.completionTokens,
        cacheReadTokens: cacheRead,
        cacheWriteTokens: usage.cacheWriteTokens,
        totalTokens: usage.totalTokens,
      ),
    );
  }
}
