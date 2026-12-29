import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../support/recovery_snapshot_fixture.dart';

/// Every removed conversation releases the plugin pages and waits that named
/// it — persisted deletes, subtask removals, drafts/temporary chats and a
/// reload that confirms a sync peer deleted one (round A11k follow-up).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpRecoverySnapshotPaths();
  late ChatService chat;
  late PluginProvider pluginProvider;
  final pages = PluginPages.instance;
  final replies = PluginToolReplies.instance;
  final removed = <String>[];
  final stopped = <String>[];
  final watchedConversations = <String>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    chat = ChatService();
    await chat.init();
    pluginProvider = PluginProvider(
      directoryLoader: () async => Directory.systemTemp,
    );
    removed.clear();
    stopped.clear();
    watchedConversations.clear();
    pages.bind(
      cancelWaits: (key, reason) => replies.cancelPage(
        pluginId: key.pluginId,
        conversationId: key.conversationId,
        reason: reason,
      ),
      unmount: (_) {},
      stop: (key) async => stopped.add(key.id),
    );
    chat.onConversationRemoved = (id) {
      removed.add(id);
      unawaited(pluginProvider.releaseConversationPages(id));
    };
  });

  tearDown(() async {
    replies.cancelAll(reason: 'test reset');
    for (final id in watchedConversations) {
      await pages.releaseConversation(id);
    }
    pluginProvider.dispose();
    await chat.close();
  });

  Future<({Future<Map<String, Object?>> answer, PluginRuntimeKey key})>
  watchConversation(String conversationId, {required String callId}) async {
    watchedConversations.add(conversationId);
    final key = PluginRuntimeKey.conversation('cpl-othello', conversationId);
    await pages.acquire(key, PluginPageOwner.sidePanel);
    await pages.acquire(key, PluginPageOwner.wait);
    final answer = replies.wait(
      conversationId: conversationId,
      callId: callId,
      pluginId: 'cpl-othello',
    );
    return (answer: answer, key: key);
  }

  for (final temporary in [true, false]) {
    test(
      'deleting a ${temporary ? 'temporary' : 'draft'} conversation releases '
      'its plugin page and wait',
      () async {
        final conversation = await chat.createDraftConversation(
          assistantId: 'owner',
          temporary: temporary,
        );
        final watch = await watchConversation(
          conversation.id,
          callId: temporary ? 'wait-temporary' : 'wait-draft',
        );

        await chat.deleteConversation(conversation.id);

        expect(removed, contains(conversation.id));
        final result = await watch.answer;
        expect(result['error'], 'cancelled');
        expect(result['reason'], 'the conversation was deleted');
        expect(pages.ownersOf(watch.key), isEmpty);
        expect(pages.isPinned(watch.key), isFalse);
        expect(stopped, contains(watch.key.id));
      },
    );
  }

  test(
    'deleting the assistant that owns a temporary conversation releases its wait',
    () async {
      final conversation = await chat.createDraftConversation(
        assistantId: 'owner',
        temporary: true,
      );
      final watch = await watchConversation(
        conversation.id,
        callId: 'wait-assistant-temporary',
      );

      await chat.deleteConversationsForAssistant('owner');

      expect(removed, contains(conversation.id));
      final result = await watch.answer;
      expect(result['error'], 'cancelled');
      expect(result['reason'], 'the conversation was deleted');
      expect(pages.ownersOf(watch.key), isEmpty);
    },
  );

  test(
    'deleting a parent message releases its delegated child page and wait',
    () async {
      final parent = await chat.createConversation(title: 'Parent');
      final message = await chat.addMessage(
        conversationId: parent.id,
        role: 'assistant',
        content: 'delegate',
      );
      final child = Conversation(
        id: 'child-${parent.id}',
        title: 'Task',
        extras: {
          'subagent': {
            'parent': parent.id,
            'message': message.id,
            'group': message.id,
          },
        },
      );
      await chat.createSubtasks(parent.id, message.id, [child]);
      final parentWatch = await watchConversation(
        parent.id,
        callId: 'wait-parent',
      );
      final childWatch = await watchConversation(
        child.id,
        callId: 'wait-child-deleted',
      );

      await chat.deleteMessages(
        conversationId: parent.id,
        messageIds: {message.id},
        versionSelectionChanges: const {},
      );

      expect(removed, contains(child.id));
      expect(removed, isNot(contains(parent.id)));
      final result = await childWatch.answer;
      expect(result['error'], 'cancelled');
      expect(result['reason'], 'the conversation was deleted');
      expect(pages.ownersOf(childWatch.key), isEmpty);
      expect(replies.isWaiting(child.id, 'wait-child-deleted'), isFalse);
      expect(
        replies.isWaiting(parent.id, 'wait-parent'),
        isTrue,
        reason: 'the parent conversation still exists',
      );
      expect(pages.ownersOf(parentWatch.key), isNotEmpty);
    },
  );

  test(
    'regenerating a parent message releases its delegated child page and wait',
    () async {
      final parent = await chat.createConversation(title: 'Parent');
      final message = await chat.addMessage(
        conversationId: parent.id,
        role: 'assistant',
        content: 'delegate',
      );
      final child = Conversation(
        id: 'child-${parent.id}',
        title: 'Task',
        extras: {
          'subagent': {
            'parent': parent.id,
            'message': message.id,
            'group': message.id,
          },
        },
      );
      await chat.createSubtasks(parent.id, message.id, [child]);
      final childWatch = await watchConversation(
        child.id,
        callId: 'wait-child-regenerated',
      );

      await chat.beginRegeneration(
        conversationId: parent.id,
        modelId: 'model',
        providerId: 'provider',
        groupId: message.id,
        version: 1,
        truncateFuture: false,
      );

      expect(removed, contains(child.id));
      final result = await childWatch.answer;
      expect(result['error'], 'cancelled');
      expect(result['reason'], 'the conversation was deleted');
      expect(pages.ownersOf(childWatch.key), isEmpty);
    },
  );

  test(
    'a sync peer deletion releases only the page the reload confirms gone',
    () async {
      final gone = await chat.createConversation(title: 'Gone');
      final kept = await chat.createConversation(title: 'Kept');
      final goneWatch = await watchConversation(
        gone.id,
        callId: 'wait-sync-gone',
      );
      final keptWatch = await watchConversation(
        kept.id,
        callId: 'wait-sync-kept',
      );
      final repository = chat.chatRepositoryOrNull!;

      expect(await repository.syncApplyPeerDeletion(gone.id), isTrue);
      expect(
        removed,
        isEmpty,
        reason: 'the row write alone is not a confirmed chat-cache removal',
      );
      expect(replies.isWaiting(gone.id, 'wait-sync-gone'), isTrue);

      await chat.reloadAfterExternalChange(touchedConversations: {gone.id});

      expect(removed, [gone.id]);
      expect(removed, isNot(contains(kept.id)));
      final result = await goneWatch.answer;
      expect(result['error'], 'cancelled');
      expect(result['reason'], 'the conversation was deleted');
      expect(pages.ownersOf(goneWatch.key), isEmpty);
      expect(replies.isWaiting(kept.id, 'wait-sync-kept'), isTrue);
      expect(pages.ownersOf(keptWatch.key), isNotEmpty);
    },
  );

  test(
    'a normal persisted delete announces the parent and child once',
    () async {
      final parent = await chat.createConversation(title: 'Parent');
      final message = await chat.addMessage(
        conversationId: parent.id,
        role: 'assistant',
        content: 'delegate',
      );
      final child = Conversation(
        id: 'child-${parent.id}',
        title: 'Task',
        extras: {
          'subagent': {
            'parent': parent.id,
            'message': message.id,
            'group': message.id,
          },
        },
      );
      await chat.createSubtasks(parent.id, message.id, [child]);

      await chat.deleteConversation(parent.id);
      await chat.reloadAfterExternalChange();

      expect(removed.where((id) => id == parent.id), hasLength(1));
      expect(removed.where((id) => id == child.id), hasLength(1));
    },
  );
}
