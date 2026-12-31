import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/token_usage.dart';
import 'package:Cuplivo/core/services/plugins/plugin_events.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage assistantMessage({
  required TokenUsage usage,
  String providerId = 'deepseek',
  String? modelId = 'deepseek-v3',
}) {
  return ChatMessage(
    id: 'm1',
    role: 'assistant',
    conversationId: 'c1',
    content: 'hello',
    timestamp: DateTime(2026, 11, 29, 14, 12),
    providerId: providerId,
    modelId: modelId,
    finishUsage: usage,
  );
}

void main() {
  test(
    'the four components do not overlap: miss = prompt - cacheRead',
    () async {
      final events = <PluginUsageEvent>[];
      final sub = PluginEvents.instance.generated.listen(events.add);
      addTearDown(sub.cancel);

      PluginEvents.instance.emitMessage(
        assistantMessage(
          usage: const TokenUsage(
            promptTokens: 100,
            completionTokens: 20,
            cachedTokens: 60,
            cacheWriteTokens: 5,
          ),
        ),
        conversation: Conversation(id: 'c1', title: '周报草稿', assistantId: 'a1'),
      );

      await Future<void>.delayed(Duration.zero);
      final event = events.single;
      expect(event.inputTokens, 40); // 100 prompt - 60 cache read
      expect(event.cacheReadTokens, 60);
      expect(event.outputTokens, 20);
      expect(event.cacheWriteTokens, 5);
      expect(event.conversationTitle, '周报草稿');
      expect(event.assistantId, 'a1');
    },
  );

  test(
    'nothing is emitted for a user message or a message without usage',
    () async {
      final events = <PluginUsageEvent>[];
      final sub = PluginEvents.instance.generated.listen(events.add);
      addTearDown(sub.cancel);

      PluginEvents.instance.emitMessage(
        ChatMessage(
          id: 'u1',
          role: 'user',
          content: 'hi',
          conversationId: 'c1',
          timestamp: DateTime(2026),
        ),
      );
      PluginEvents.instance.emitMessage(
        assistantMessage(usage: const TokenUsage()),
      );

      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);
    },
  );

  test(
    'the basic payload is content-free; content only crosses on request',
    () {
      final event = PluginUsageEvent(
        at: DateTime(2026, 11, 29, 14, 12),
        providerId: 'deepseek',
        providerName: 'DeepSeek',
        modelId: 'deepseek-v3',
        modelName: 'DeepSeek V3',
        assistantId: 'a1',
        assistantName: '默认助手',
        conversationId: 'c1',
        conversationTitle: '周报草稿',
        inputTokens: 40,
        outputTokens: 20,
        cacheReadTokens: 60,
        cacheWriteTokens: 5,
        totalTokens: 125,
        userText: '写周报',
        assistantText: '好的',
      );

      final basic = event.toPayload(withContent: false);
      expect(basic['content'], isNull);
      expect(basic.containsKey('content'), isFalse);
      expect((basic['provider']! as Map)['name'], 'DeepSeek');
      expect((basic['model']! as Map)['name'], 'DeepSeek V3');
      expect((basic['assistant']! as Map)['name'], '默认助手');
      expect((basic['conversation']! as Map)['title'], '周报草稿');
      expect((basic['usage']! as Map)['input'], 40);

      final content = event.toPayload(withContent: true);
      expect((content['content']! as Map)['user'], '写周报');
      expect((content['content']! as Map)['assistant'], '好的');
    },
  );

  test(
    'the message conversation id survives a missing conversation object',
    () async {
      final events = <PluginUsageEvent>[];
      final sub = PluginEvents.instance.generated.listen(events.add);
      addTearDown(sub.cancel);

      PluginEvents.instance.emitMessage(
        assistantMessage(
          usage: const TokenUsage(promptTokens: 10, completionTokens: 2),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(events.single.conversationId, 'c1');
      expect(events.single.conversationTitle, isEmpty);
    },
  );
}
