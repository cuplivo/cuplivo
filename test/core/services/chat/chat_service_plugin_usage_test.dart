import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/token_usage.dart';
import 'package:Cuplivo/core/database/generation_run.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_events.dart';
import 'package:Cuplivo/utils/sandbox_path_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  final services = <ChatService>[];

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp(
      'cuplivo_chat_plugin_usage_test_',
    );
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    SandboxPathResolver.debugSetDirs(
      docsDir: tempDir.path,
      supportDir: tempDir.path,
    );
  });

  tearDown(() async {
    for (final service in services) {
      await service.close();
    }
    services.clear();
    await Hive.close();
    SandboxPathResolver.debugSetDirs(docsDir: null, supportDir: null);
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  ChatService createService() {
    final service = ChatService();
    services.add(service);
    return service;
  }

  const usage = TokenUsage(
    promptTokens: 100,
    completionTokens: 20,
    cachedTokens: 60,
    cacheWriteTokens: 5,
  );

  Future<ChatMessage> addCompleted(
    ChatService chat,
    String conversationId,
  ) async {
    final added = await chat.addMessage(
      conversationId: conversationId,
      role: 'assistant',
      content: 'answer',
      isStreaming: true,
    );
    return added.copyWith(isStreaming: false, finishUsage: usage);
  }

  test(
    'an event belongs to the conversation that finished, not the one shown',
    () async {
      final chat = createService();
      await chat.init();
      final a = await chat.createConversation(title: 'A');
      final b = await chat.createConversation(title: 'B');
      chat.setCurrentConversation(a.id);
      chat.setCurrentConversation(b.id);
      final message = await addCompleted(chat, a.id);
      final events = <PluginUsageEvent>[];
      final sub = PluginEvents.instance.generated.listen(events.add);
      addTearDown(sub.cancel);

      await chat.finalizeGenerationRunSilent(
        message: message,
        toolEvents: const [],
        generationRunId: null,
        expectedState: null,
        expectedStateRevision: null,
        terminalState: GenerationRunState.completed,
      );
      await Future<void>.delayed(Duration.zero);

      expect(chat.currentConversationId, b.id);
      expect(events.single.conversationId, a.id);
      expect(events.single.conversationTitle, 'A');
    },
  );

  for (final temporary in [false, true]) {
    test(
      'a ${temporary ? 'temporary' : 'draft'} conversation event carries its id and title',
      () async {
        final chat = createService();
        await chat.init();
        final conversation = await chat.createDraftConversation(
          title: temporary ? 'Temporary Chat' : 'Draft Chat',
          assistantId: 'a1',
          temporary: temporary,
        );
        expect(conversation.id, isNotEmpty);
        final message = await addCompleted(chat, conversation.id);
        final events = <PluginUsageEvent>[];
        final sub = PluginEvents.instance.generated.listen(events.add);
        addTearDown(sub.cancel);

        await chat.finalizeGenerationRunSilent(
          message: message,
          toolEvents: const [],
          generationRunId: null,
          expectedState: null,
          expectedStateRevision: null,
          terminalState: GenerationRunState.completed,
        );
        await Future<void>.delayed(Duration.zero);

        expect(events.single.conversationId, conversation.id);
        expect(events.single.conversationId, isNotEmpty);
        expect(events.single.conversationTitle, conversation.title);
        expect(events.single.assistantId, 'a1');
      },
    );
  }
}
