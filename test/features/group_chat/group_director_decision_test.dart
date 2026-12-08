import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../support/business_test_harness.dart';
import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/group_chat.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/api/chat_api_service.dart';
import 'package:Cuplivo/features/group_chat/services/group_director.dart';

/// The director on a decision model: one choice question instead of a tool
/// call. What the request may contain — and what it must never contain — is
/// checked here, because a decision model cannot ask a follow-up question.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late SettingsProvider settings;
  final requests = <({String path, Map<String, dynamic> body})>[];

  // What the fake decision endpoint answers with.
  late int status;
  late Map<String, dynamic> answer;

  /// How long the fake endpoint takes to answer, for the Stop test.
  late Duration delay;

  final members = [
    Assistant(id: 'a', name: 'A'),
    Assistant(id: 'b', name: 'B'),
    Assistant(id: 'c', name: 'C'),
  ];
  final group = GroupChat(
    id: 'g1',
    name: '阅读会',
    memberIds: const ['a', 'b', 'c'],
    maxSpeakerTurns: 3,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
  final transcript = [
    ChatMessage(
      id: 'u1',
      role: 'user',
      content: '第三章谁在读？',
      timestamp: DateTime.utc(2026),
      conversationId: 'c1',
    ),
  ];

  Assistant? resolve(String? senderId) {
    for (final member in members) {
      if (member.id == senderId) return member;
    }
    return null;
  }

  setUp(() async {
    HttpOverrides.global = null;
    requests.clear();
    status = 200;
    delay = Duration.zero;
    answer = {
      'answers': {
        'next_speaker': {
          'type': 'choice',
          'choice': 'b',
          'confidence': 0.9,
          'probabilities': {'b': 0.9, 'end_round': 0.1},
        },
      },
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((
        path: request.uri.path,
        body: jsonDecode(raw) as Map<String, dynamic>,
      ));
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      if (delay > Duration.zero) {
        await Future<void>.delayed(delay);
      }
      try {
        request.response.write(jsonEncode(answer));
        await request.response.close();
      } catch (_) {
        // The client aborted: closing a response nobody reads is expected.
      }
    });

    final prefs = createBusinessTestPreferences();
    await prefs.load();
    settings = SettingsProvider(prefs);
    await settings.loaded;
    await settings.setProviderConfig(
      'Fake',
      ProviderConfig(
        id: 'Fake',
        enabled: true,
        name: 'Fake',
        apiKey: 'decision-test-key',
        baseUrl: 'http://${server.address.address}:${server.port}/v1',
        providerType: ProviderKind.openai,
        // No tools: a decision model answers a typed question, so the director
        // must not ask it for a tool call.
        modelOverrides: const {
          'judge': {'type': 'decision'},
        },
      ),
    );
    await settings.setDirectorModel('Fake', 'judge');
  });

  tearDown(() async {
    try {
      await server.close(force: true);
    } catch (_) {}
  });

  Future<GroupDirectorDecision> decide({int remainingTurns = 3}) {
    return GroupDirector(settings: settings).decide(
      group: group,
      members: members,
      transcript: transcript,
      resolve: resolve,
      remainingTurns: remainingTurns,
    );
  }

  Map<String, dynamic> questionOf(
    ({String path, Map<String, dynamic> body}) r,
  ) {
    final questions = r.body['questions'] as Map<String, dynamic>;
    return questions['next_speaker'] as Map<String, dynamic>;
  }

  test(
    'asks the decision endpoint once and returns the chosen member',
    () async {
      final decision = await decide();

      expect(decision, isA<GroupDirectorSpeak>());
      expect((decision as GroupDirectorSpeak).assistantId, 'b');
      expect(requests, hasLength(1));
      expect(requests.single.path, '/v1/systemone');
      expect(requests.single.body['model'], 'judge');
    },
  );

  test('offers every member on every step', () async {
    await decide();

    final criteria =
        questionOf(requests.single)['criteria'] as Map<String, dynamic>;
    // A round is not a roll call: a member who already spoke is still a valid
    // next speaker, so the option set never shrinks.
    expect(
      criteria.keys,
      containsAll(['a', 'b', 'c', GroupDirector.endTurnChoice]),
    );
  });

  test('a description travels only for the members that have one', () async {
    // The roster is the only place a selector learns what an assistant is for;
    // an empty description is left out so an unchanged install sends the same
    // bytes it always did.
    final described = [
      const Assistant(id: 'a', name: 'A'),
      const Assistant(id: 'b', name: 'B', description: '写 SQL\n并解释执行计划'),
      const Assistant(id: 'c', name: 'C'),
    ];
    await GroupDirector(settings: settings).decide(
      group: group,
      members: described,
      transcript: transcript,
      resolve: (id) {
        for (final member in described) {
          if (member.id == id) return member;
        }
        return null;
      },
      remainingTurns: 3,
    );

    final state = requests.single.body['state'] as Map<String, dynamic>;
    final byId = <String, Map<String, dynamic>>{
      for (final member in state['members'] as List)
        (member as Map)['id'] as String: member.cast<String, dynamic>(),
    };
    expect(byId['b']!['description'], '写 SQL 并解释执行计划');
    expect(byId['a']!.containsKey('description'), isFalse);
  });

  test('Stop aborts the decision request instead of waiting it out', () async {
    delay = const Duration(seconds: 3);
    const requestId = 'conversation-1';
    final stopwatch = Stopwatch()..start();
    final pending = GroupDirector(settings: settings).decide(
      group: group,
      members: members,
      transcript: transcript,
      resolve: resolve,
      remainingTurns: 3,
      requestId: requestId,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // Exactly what the Stop button does for a chat stream.
    ChatApiService.cancelRequest(requestId);
    final decision = await pending;
    stopwatch.stop();

    // Production also flips `isCancelled`, so the round reads "cancelled";
    // what matters here is that the request was aborted, not waited out.
    expect(decision, isA<GroupDirectorUnavailable>());
    expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 1500)));
  });

  test(
    'roster and state carry no per-step flags, so the prefix is stable',
    () async {
      await decide();

      final state = requests.single.body['state'] as Map<String, dynamic>;
      expect(state.containsKey('replies_remaining'), isFalse);
      for (final member in state['members'] as List) {
        expect((member as Map).containsKey('already_replied'), isFalse);
      }
      final instructions =
          questionOf(requests.single)['instructions'] as String;
      expect(instructions.contains('more replies'), isFalse);
    },
  );

  test('a member who already replied is still a valid pick', () async {
    // The option set never shrinks: nothing on the previous steps removes a
    // member, so the decision endpoint is asked the same question each time and
    // its own answer decides who speaks.
    answer = {
      'answers': {
        'next_speaker': {
          'type': 'choice',
          'choice': 'a',
          'confidence': 0.8,
          'probabilities': {'a': 0.8},
        },
      },
    };

    final decision = await decide();

    expect(decision, isA<GroupDirectorSpeak>());
    expect((decision as GroupDirectorSpeak).assistantId, 'a');
    expect(requests, hasLength(1));
  });

  test('end_round is a decision, not a failure', () async {
    answer = {
      'answers': {
        'next_speaker': {
          'type': 'choice',
          'choice': GroupDirector.endTurnChoice,
          'confidence': 0.8,
          'probabilities': {GroupDirector.endTurnChoice: 0.8},
        },
      },
    };

    expect(await decide(), isA<GroupDirectorEndTurn>());
  });

  test(
    'a choice the question never offered is reported, not trusted',
    () async {
      answer = {
        'answers': {
          'next_speaker': {
            'type': 'choice',
            'choice': 'someone-else',
            'confidence': 0.4,
            'probabilities': {'someone-else': 0.4},
          },
        },
      };

      final decision = await decide();
      expect(decision, isA<GroupDirectorUnavailable>());
      expect((decision as GroupDirectorUnavailable).failure, 'unknown_speaker');
    },
  );

  test('an endpoint failure is unavailable, never a made-up speaker', () async {
    status = 500;
    answer = const {};

    final decision = await decide();
    expect(decision, isA<GroupDirectorUnavailable>());
    expect((decision as GroupDirectorUnavailable).failure, 'failed');
  });

  test(
    'an OpenAI decision model is asked at /decisions, in its own shape',
    () async {
      await settings.setProviderConfig(
        'Fake',
        settings
            .getProviderConfig('Fake')
            .copyWith(
              modelOverrides: const {
                'judge': {'type': 'decision', 'decisionDialect': 'openai'},
              },
            ),
      );
      answer = {
        'answers': [
          {
            'type': 'choice',
            'name': 'next_speaker',
            'choice': 'c',
            'confidence': 0.7,
            'probabilities': [
              {'value': 'c', 'probability': 0.7},
            ],
          },
        ],
      };

      final decision = await decide();
      expect((decision as GroupDirectorSpeak).assistantId, 'c');
      expect(requests.single.path, '/v1/decisions');
      final question =
          (requests.single.body['questions'] as List).single as Map;
      expect(question['name'], 'next_speaker');
      // `input` is the text a decisions endpoint evaluates, so the state is
      // encoded rather than sent as a nested object.
      expect(requests.single.body['input'], isA<String>());
      expect(
        jsonDecode(requests.single.body['input'] as String),
        containsPair('group', '阅读会'),
      );
    },
  );

  test(
    'a chat model without tools still reports no_tools (path unchanged)',
    () async {
      await settings.setProviderConfig(
        'Fake',
        settings
            .getProviderConfig('Fake')
            .copyWith(
              modelOverrides: const {
                'judge': {'type': 'chat'},
              },
            ),
      );

      final decision = await decide();
      expect(decision, isA<GroupDirectorUnavailable>());
      expect((decision as GroupDirectorUnavailable).failure, 'no_tools');
      expect(requests, isEmpty);
    },
  );
}
