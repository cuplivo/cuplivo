import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/features/plugins/services/plugin_submit_service.dart';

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

/// `cuplivo.submit` against a real database: the checks, the one write, and the
/// one reply it starts. The reply itself is injected, so no widget tree and no
/// model are involved — what is tested here is the boundary, not the generation.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late ChatService chat;
  late Conversation conversation;
  late String callId;

  const result = <String, Object?>{
    'ok': true,
    'black': 4,
    'white': 1,
    'turn': 'white',
  };

  PluginPageContext contextFor(
    Conversation target,
    String call, {
    int turn = 0,
  }) => PluginPageContext(
    conversationId: target.id,
    conversationTitle: target.title,
    callId: call,
    messageIndex: 1,
    params: const <String, Object?>{},
    locale: 'zh-Hans',
    invitation: '$call#$turn',
  );

  Future<ToolCallPart> savedPart() async {
    await chat.loadMessages(conversation.id);
    final message = chat
        .getMessages(conversation.id)
        .firstWhere(
          (m) => m.id.isNotEmpty && m.parts.any((p) => p is ToolCallPart),
        );
    return message.parts.whereType<ToolCallPart>().single;
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('plugin_submit_test_');
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    chat = ChatService();
    await chat.init();
    conversation = await chat.createConversation(title: 'Othello');
    callId = 'call_othello_1';
    await chat.addMessage(
      conversationId: conversation.id,
      role: 'assistant',
      parts: <MessagePart>[
        ToolCallPart(
          jsonEncode(<String, Object?>{
            'id': callId,
            'name': 'plg__cpl_othello__board',
            'arguments': const <String, Object?>{'line': '开局。'},
            'content': jsonEncode(const <String, Object?>{
              'ok': true,
              'black': 2,
              'white': 2,
              'pluginTurn': 0,
            }),
          }),
        ),
      ],
    );
  });

  tearDown(() async {
    await chat.close();
    await Hive.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('an accepted step is written once, and answered once', () async {
    var replies = 0;
    final service = PluginSubmitService(
      chat: chat,
      triggerReply: (message, owner) {
        replies++;
        expect(owner.id, conversation.id);
        expect(message.conversationId, conversation.id);
      },
      replyBlocker: (_) => null,
    );

    final answer = await service.submit(
      context: contextFor(conversation, callId),
      invitation: '$callId#0',
      result: result,
    );
    expect(answer['ok'], isTrue);
    expect(answer['result'], {
      'accepted': true,
      'duplicate': false,
      'invitation': '$callId#1',
    });
    expect(replies, 1);

    // The step is the submitted result plus the turn it answered, and the call
    // keeps its id, name and arguments.
    final part = await savedPart();
    final payload = jsonDecode(part.payloadJson) as Map;
    expect(payload['id'], callId);
    expect(payload['name'], 'plg__cpl_othello__board');
    expect(payload['arguments'], {'line': '开局。'});
    expect(jsonDecode(payload['content'] as String), {
      ...result,
      'pluginTurn': 1,
    });

    // The same invitation again is a duplicate: no second write, no second
    // reply, and the bytes do not move.
    final before = part.payloadJson;
    final duplicate = await service.submit(
      context: contextFor(conversation, callId),
      invitation: '$callId#0',
      result: const <String, Object?>{'black': 9},
    );
    expect(duplicate['ok'], isTrue);
    expect(duplicate['result'], {'accepted': true, 'duplicate': true});
    expect((await savedPart()).payloadJson, before);
    expect(replies, 1);

    // The next invitation — the one the accepted answer handed back — is the
    // one that may play the next step.
    final next = await service.submit(
      context: contextFor(conversation, callId, turn: 1),
      invitation: '$callId#1',
      result: const <String, Object?>{'black': 5, 'white': 0},
    );
    expect((next['result']! as Map)['invitation'], '$callId#2');
    expect(replies, 2);
    expect(
      jsonDecode((await savedPart()).payloadJson)['content'],
      contains('"pluginTurn":2'),
    );
  });

  test('a refusal writes nothing and starts nothing', () async {
    var replies = 0;
    final service = PluginSubmitService(
      chat: chat,
      triggerReply: (_, _) => replies++,
      replyBlocker: (_) => null,
    );
    final before = (await savedPart()).payloadJson;

    Future<Map<String, Object?>> refuse(
      String what,
      PluginPageContext context,
      String invitation, {
      PluginSubmitService? withService,
    }) async {
      final answer = await (withService ?? service).submit(
        context: context,
        invitation: invitation,
        result: result,
      );
      expect(answer['ok'], isFalse, reason: what);
      expect((await savedPart()).payloadJson, before, reason: what);
      expect(replies, 0, reason: what);
      return answer;
    }

    final other = await chat.createConversation(title: 'Another');

    // A conversation id that does not exist.
    final missingConversation = await service.submit(
      context: PluginPageContext(
        conversationId: 'nope',
        conversationTitle: '',
        callId: callId,
        messageIndex: null,
        params: const <String, Object?>{},
        locale: 'zh-Hans',
        invitation: '$callId#0',
      ),
      invitation: '$callId#0',
      result: result,
    );
    expect(missingConversation['error'], 'conversation_missing');

    // Another call's invitation.
    final anotherCall = await refuse(
      'another call',
      contextFor(conversation, callId),
      'call_else#0',
    );
    expect(anotherCall['error'], 'not_this_call');

    // A call id that is not in this conversation at all.
    final notFound = await refuse(
      'no such call',
      contextFor(conversation, 'call_missing'),
      'call_missing#0',
    );
    expect(notFound['error'], 'call_not_found');

    // The message lives in another conversation: the check that
    // `updateFinishedMessageParts` does not make for us.
    await chat.loadMessages(conversation.id);
    final message = chat.getMessages(conversation.id).single;
    final mismatched = PluginSubmitService(
      chat: chat,
      triggerReply: (_, _) => replies++,
      replyBlocker: (_) => null,
      findMessage: (_, _) async => message,
    );
    final mismatch = await refuse(
      'conversation mismatch',
      contextFor(other, callId),
      '$callId#0',
      withService: mismatched,
    );
    expect(mismatch['error'], 'conversation_mismatch');

    // Generating, or no surface that can generate.
    final busy = PluginSubmitService(
      chat: chat,
      triggerReply: (_, _) => replies++,
      replyBlocker: (_) => 'conversation_busy',
    );
    final busyAnswer = await refuse(
      'busy',
      contextFor(conversation, callId),
      '$callId#0',
      withService: busy,
    );
    expect(busyAnswer['error'], 'conversation_busy');

    // Nobody is looking at this version.
    final stale = PluginSubmitService(
      chat: chat,
      triggerReply: (_, _) => replies++,
      replyBlocker: (_) => null,
      isSelectedVersion: (_, _) => false,
    );
    final staleAnswer = await refuse(
      'not the selected version',
      contextFor(conversation, callId),
      '$callId#0',
      withService: stale,
    );
    expect(staleAnswer['error'], 'call_not_current');

    // A turn from the future is not an answer to the current one.
    final future = await refuse(
      'a turn that has not come',
      contextFor(conversation, callId, turn: 2),
      '$callId#2',
    );
    expect(future['error'], 'that turn is already answered');
  });

  test(
    'a result written before the invitation is still answerable once',
    () async {
      // 0.2.x results have no `pluginTurn`; the card computes `callId#0` and the
      // host reads the missing field as turn 0, so an upgrade does not freeze the
      // board that is already on screen.
      await chat.loadMessages(conversation.id);
      final message = chat.getMessages(conversation.id).single;
      final part = message.parts.whereType<ToolCallPart>().single;
      final payload = jsonDecode(part.payloadJson) as Map<String, dynamic>;
      payload['content'] = jsonEncode(const <String, Object?>{
        'ok': true,
        'black': 2,
        'white': 2,
      });
      await chat.updateFinishedMessageParts(
        message.id,
        (parts) => <MessagePart>[
          for (final candidate in parts)
            candidate is ToolCallPart
                ? ToolCallPart(jsonEncode(payload))
                : candidate,
        ],
      );

      final service = PluginSubmitService(
        chat: chat,
        triggerReply: (_, _) {},
        replyBlocker: (_) => null,
      );
      final answer = await service.submit(
        context: contextFor(conversation, callId),
        invitation: '$callId#0',
        result: result,
      );
      expect(answer['ok'], isTrue);
      expect((answer['result']! as Map)['invitation'], '$callId#1');
    },
  );
}
