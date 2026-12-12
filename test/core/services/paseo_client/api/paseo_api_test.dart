import 'dart:convert';

import 'package:Cuplivo/core/services/paseo_client/api/paseo_api.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/paseo_connection.dart';
import 'package:Cuplivo/core/services/paseo_client/models/agent_snapshot.dart';
import 'package:Cuplivo/core/services/paseo_client/models/timeline_cursor.dart';
import 'package:Cuplivo/core/services/paseo_client/server_requirements.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/directory_sync.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/timeline_fetch_plan.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/timeline_replica.dart';
import 'package:flutter_test/flutter_test.dart';

import '../connection/fake_transport.dart';

/// Drives a real [PaseoConnection] over [FakePaseoTransport] and plays
/// the daemon side of the session RPCs the api layer issues. Responses
/// are injected as session-wrapped frames correlated by `requestId`.
class _Harness {
  _Harness() {
    connection = PaseoConnection(
      transportFactory: () {
        final transport = FakePaseoTransport();
        transports.add(transport);
        return transport;
      },
      kind: PaseoTransportKind.direct,
      clientId: 'api-test-client',
      onPushMessage: (message) {
        pushed.add(message);
        api.handlePushMessage(message);
      },
    );
    api = PaseoApi(connection);
  }

  final List<FakePaseoTransport> transports = [];
  final List<Map<String, dynamic>> pushed = [];
  late final PaseoConnection connection;
  late final PaseoApi api;

  FakePaseoTransport get transport => transports.last;

  Future<void> connect() async {
    connection.connect();
    await pump();
    transport.injectSession(<String, dynamic>{
      'type': 'status',
      'payload': <String, dynamic>{
        'status': 'server_info',
        'serverId': 'srv-api',
        'features': <String, dynamic>{
          ServerRequirements.ownedSubscriptions: true,
          ServerRequirements.timelineFreshnessCheck: true,
          ServerRequirements.wholeTurnTimeline: true,
          ServerRequirements.providerOptionControls: true,
          ServerRequirements.directorySync: true,
        },
      },
    });
    await pump();
    expect(connection.state, PaseoConnectionState.connected);
  }

  /// Last inner session message of [type] the client sent.
  Map<String, dynamic> lastSentOfType(String type) =>
      transport.sentOfType(type).last;

  /// Answers the most recent request of [requestType] with a payload
  /// built by [payloadFor] (receives the request's requestId).
  void respondPayload(
    String requestType,
    String responseType,
    Map<String, dynamic> Function(String requestId) payloadFor,
  ) {
    final request = lastSentOfType(requestType);
    final requestId = request['requestId'] as String;
    transport.injectSession(<String, dynamic>{
      'type': responseType,
      'payload': <String, dynamic>{
        'requestId': requestId,
        ...payloadFor(requestId),
      },
    });
  }

  Future<void> close() async {
    await pump();
    await connection.close();
  }
}

Map<String, dynamic> _agentWire({String status = 'idle', String id = 'agt-1'}) {
  return <String, dynamic>{
    'id': id,
    'provider': 'fake-acp',
    'cwd': '/tmp/ws',
    'model': 'fake-model',
    'createdAt': '2026-01-01T00:00:00Z',
    'updatedAt': '2026-01-01T00:01:00Z',
    'lastUserMessageAt': null,
    'status': status,
    'currentModeId': 'default',
    'availableModes': <dynamic>[],
    'pendingPermissions': <dynamic>[],
    'capabilities': <String, dynamic>{},
    'title': null,
    'labels': <String, dynamic>{},
  };
}

void main() {
  group('fetchProvidersSnapshot', () {
    test('parses entries into typed rows', () async {
      final h = _Harness();
      await h.connect();
      final future = h.api.fetchProvidersSnapshot();
      await pump();
      expect(h.lastSentOfType('get_providers_snapshot_request'), isNotNull);
      h.respondPayload(
        'get_providers_snapshot_request',
        'get_providers_snapshot_response',
        (id) => <String, dynamic>{
          'entries': <dynamic>[
            <String, dynamic>{
              'provider': 'fake-acp',
              'status': 'ready',
              'models': <dynamic>[
                <String, dynamic>{'id': 'fake-model'},
              ],
              'modes': <dynamic>[
                <String, dynamic>{'id': 'default'},
              ],
            },
            <String, dynamic>{'provider': 'claude', 'status': 'loading'},
          ],
        },
      );
      final rows = await future;
      expect(rows, hasLength(2));
      expect(rows[0].provider, 'fake-acp');
      expect(rows[0].isReady, isTrue);
      expect(rows[0].modelIds, ['fake-model']);
      expect(rows[0].modeIds, ['default']);
      expect(rows[1].isReady, isFalse);
      await h.close();
    });

    test('awaitProvidersReady polls until ready', () async {
      final h = _Harness();
      await h.connect();
      var calls = 0;
      final future = h.api.awaitProvidersReady(
        providers: {'fake-acp'},
        timeout: const Duration(seconds: 30),
        pollInterval: const Duration(milliseconds: 1),
      );
      // Answer successive snapshot requests by index until ready. The
      // third answer is ready; index-based answering means a slow
      // polling loop under CI load cannot re-answer a spent requestId
      // and stall until the timeout (the fixed-pump version did).
      var answered = 0;
      for (var guard = 0; guard < 200; guard++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        final sent = h.transport.sentOfType('get_providers_snapshot_request');
        if (sent.length <= answered) continue;
        answered = sent.length;
        calls++;
        final ready = calls >= 3;
        h.transport.respondToRequestAt(
          answered - 1,
          'get_providers_snapshot_request',
          'get_providers_snapshot_response',
          (id) => <String, dynamic>{
            'entries': <dynamic>[
              <String, dynamic>{
                'provider': 'fake-acp',
                'status': ready ? 'ready' : 'loading',
              },
            ],
          },
        );
        if (ready) break;
      }
      final rows = await future;
      expect(rows.single.isReady, isTrue);
      await h.close();
    });
  });

  group('fetchAgents + directory fold', () {
    test('snapshot page parses, folds syncSeq, applies to replica', () async {
      final h = _Harness();
      await h.connect();
      final sync = DirectorySync<AgentSnapshot>(
        idOf: (a) => a.id,
        seqOf: (a) => a.syncSeq,
      );
      final future = h.api.fetchAgentsInto(sync);
      await pump();
      h.respondPayload(
        'fetch_agents_request',
        'fetch_agents_response',
        (id) => <String, dynamic>{
          'entries': <dynamic>[
            <String, dynamic>{
              'agent': _agentWire(id: 'agt-1'),
              'project': <String, dynamic>{},
              'syncSeq': 3,
            },
            <String, dynamic>{
              'agent': _agentWire(id: 'agt-2', status: 'running'),
              'project': <String, dynamic>{},
              'syncSeq': 4,
            },
          ],
          'pageInfo': <String, dynamic>{'hasMore': false},
          'sync': <String, dynamic>{
            'generation': 'g1',
            'headSeq': 4,
            'mode': 'snapshot',
            'removals': <dynamic>[],
          },
        },
      );
      final page = await future;
      expect(page.entries, hasLength(2));
      expect(page.entries[0].syncSeq, 3);
      expect(page.entries[1].syncSeq, 4);
      expect(sync.length, 2);
      expect(sync['agt-1']?.status, 'idle');
      expect(sync.requestCursor?.generation, 'g1');
      await h.close();
    });
  });

  group('createAgent + sendAgentMessage', () {
    test('create parses the agent snapshot', () async {
      final h = _Harness();
      await h.connect();
      final future = h.api.createAgent(
        const CreateAgentParams(
          provider: 'fake-acp',
          cwd: '/tmp/ws',
          model: 'fake-model',
        ),
      );
      await pump();
      final request = h.lastSentOfType('agent.create.request');
      expect((request['config'] as Map)['provider'], 'fake-acp');
      h.respondPayload(
        'agent.create.request',
        'agent.create.response',
        (id) => <String, dynamic>{
          'agent': _agentWire(id: 'agt-new'),
          'error': null,
        },
      );
      final agent = await future;
      expect(agent.id, 'agt-new');
      expect(agent.provider, 'fake-acp');
      await h.close();
    });

    test('create surfaces daemon error as PaseoApiError', () async {
      final h = _Harness();
      await h.connect();
      final future = h.api.createAgent(
        const CreateAgentParams(provider: 'fake-acp', cwd: '/tmp/ws'),
      );
      await pump();
      h.respondPayload(
        'agent.create.request',
        'agent.create.response',
        (id) => <String, dynamic>{'agent': null, 'error': 'no such cwd'},
      );
      await expectLater(future, throwsA(isA<PaseoApiError>()));
      await h.close();
    });

    test('sendAgentMessage returns accepted/error', () async {
      final h = _Harness();
      await h.connect();
      final future = h.api.sendAgentMessage(
        agentId: 'agt-1',
        text: 'hello there',
        messageId: 'm-1',
      );
      await pump();
      final request = h.lastSentOfType('send_agent_message_request');
      expect(request['text'], 'hello there');
      h.respondPayload(
        'send_agent_message_request',
        'send_agent_message_response',
        (id) => <String, dynamic>{
          'agentId': 'agt-1',
          'accepted': true,
          'error': null,
        },
      );
      final result = await future;
      expect(result.accepted, isTrue);
      expect(result.error, isNull);
      await h.close();
    });
  });

  group('respondToPermission', () {
    test('allow sends the allow behavior shape', () async {
      final h = _Harness();
      await h.connect();
      h.api.respondToPermission(
        agentId: 'agt-1',
        permissionRequestId: 'perm-1',
        allow: true,
      );
      await pump();
      final sent = h.lastSentOfType('agent_permission_response');
      expect(sent['agentId'], 'agt-1');
      expect(sent['requestId'], 'perm-1');
      expect((sent['response'] as Map)['behavior'], 'allow');
      await h.close();
    });

    test('deny carries the message', () async {
      final h = _Harness();
      await h.connect();
      h.api.respondToPermission(
        agentId: 'agt-1',
        permissionRequestId: 'perm-2',
        allow: false,
        message: 'nope',
      );
      await pump();
      final sent = h.lastSentOfType('agent_permission_response');
      final response = sent['response'] as Map;
      expect(response['behavior'], 'deny');
      expect(response['message'], 'nope');
      await h.close();
    });
  });

  group('timeline fetch + subscribe', () {
    Map<String, dynamic> timelineEntryWire(int seq, String text) {
      return <String, dynamic>{
        'provider': 'fake-acp',
        'item': <String, dynamic>{
          'type': 'assistant_message',
          'id': 'msg-$seq',
          'text': text,
          'messageId': 'msg-$seq',
        },
        'timestamp': '2026-01-01T00:0$seq:00Z',
        'seqStart': seq,
        'seqEnd': seq,
        'sourceSeqRanges': <dynamic>[],
        'collapsed': <dynamic>[],
      };
    }

    test('fetchTimelineInto applies a tail page to the replica', () async {
      final h = _Harness();
      await h.connect();
      final replica = TimelineReplica();
      final future = h.api.fetchTimelineInto(
        replica,
        TimelineFetchPlan.tail(),
        agentId: 'agt-1',
      );
      await pump();
      final request = h.lastSentOfType('fetch_agent_timeline_request');
      expect(request['direction'], 'tail');
      h.respondPayload(
        'fetch_agent_timeline_request',
        'fetch_agent_timeline_response',
        (id) => <String, dynamic>{
          'agentId': 'agt-1',
          'direction': 'tail',
          'projection': 'projected',
          'epoch': 'e1',
          'reset': true,
          'staleCursor': false,
          'gap': false,
          'window': <String, dynamic>{'minSeq': 1, 'maxSeq': 2, 'nextSeq': 3},
          'startCursor': <String, dynamic>{'epoch': 'e1', 'seq': 1},
          'endCursor': <String, dynamic>{'epoch': 'e1', 'seq': 2},
          'hasOlder': false,
          'hasNewer': false,
          'entries': <dynamic>[
            timelineEntryWire(1, 'one'),
            timelineEntryWire(2, 'two'),
          ],
          'error': null,
        },
      );
      final page = await future;
      expect(page.entries, hasLength(2));
      expect(replica.length, 2);
      expect(replica.endCursor?.seq, 2);
      await h.close();
    });

    test(
      'subscribeTimeline routes live agent_stream rows to replica',
      () async {
        final h = _Harness();
        await h.connect();
        final future = h.api.subscribeTimeline(
          agentId: 'agt-1',
          cursor: const AgentTimelineCursor(epoch: 'e1', seq: 0),
        );
        await pump();
        final request = h.lastSentOfType(
          'agent.timeline.set_subscription.request',
        );
        expect(request['agentIds'], ['agt-1']);
        h.respondPayload(
          'agent.timeline.set_subscription.request',
          'agent.timeline.set_subscription.response',
          (id) => <String, dynamic>{
            'subscriptionId': 'sub-1',
            'agentIds': <dynamic>['agt-1'],
            'timelines': <String, dynamic>{'agt-1': 'current'},
          },
        );
        final result = await future;
        expect(result.freshness, TimelineFreshness.current);
        expect(result.subscription.replica.isEmpty, isTrue);

        // Live timeline push for our agent lands in the replica.
        h.transport.injectSession(<String, dynamic>{
          'type': 'agent_stream',
          'payload': <String, dynamic>{
            'subscriptionId': 'sub-1',
            'agentId': 'agt-1',
            'epoch': 'e1',
            'seq': 1,
            'timestamp': '2026-01-01T00:00:01Z',
            'event': <String, dynamic>{
              'type': 'timeline',
              'provider': 'fake-acp',
              'item': <String, dynamic>{
                'type': 'assistant_message',
                'id': 'live-1',
                'text': 'live hello',
                'messageId': 'live-1',
              },
            },
          },
        });
        await pump();
        expect(result.subscription.replica.displayRows, hasLength(1));
        final row = result.subscription.replica.displayRows.single;
        expect(row.seqStart, 1);

        // Close releases the subscription. The release is a real
        // correlated RPC on the wire, so the fake daemon must answer
        // it (unanswered, close() hangs until the test timeout).
        final closing = result.subscription.close();
        await pump();
        h.transport.answerReleaseRequests();
        await closing;
        expect(result.subscription.isClosed, isTrue);
        await h.close();
      },
    );

    test('subscribeTimeline reports behind freshness', () async {
      final h = _Harness();
      await h.connect();
      final future = h.api.subscribeTimeline(agentId: 'agt-1');
      await pump();
      h.respondPayload(
        'agent.timeline.set_subscription.request',
        'agent.timeline.set_subscription.response',
        (id) => <String, dynamic>{
          'agentIds': <dynamic>['agt-1'],
          'timelines': <String, dynamic>{'agt-1': 'behind'},
        },
      );
      final result = await future;
      expect(result.freshness, TimelineFreshness.behind);
      // No subscriptionId in this response: close() is local-only.
      await result.subscription.close();
      await h.close();
    });
  });

  group('waitForIdle', () {
    test('polls fetch_agents until idle', () async {
      final h = _Harness();
      await h.connect();
      var calls = 0;
      final future = h.api.waitForIdle(
        agentId: 'agt-1',
        timeout: const Duration(seconds: 5),
        pollInterval: const Duration(milliseconds: 1),
      );
      for (var i = 0; i < 10; i++) {
        // Wait until poll #i has actually been sent, then answer it
        // by position. A fixed number of pump() rounds races the
        // 1ms poll timer: answering "the last request" can re-answer
        // an already-settled requestId, and breaking out on 'idle'
        // leaves the next poll unanswered (60s RPC timeout).
        var guard = 0;
        while (h.transport.sentOfType('fetch_agents_request').length <= i) {
          await pump();
          if (++guard > 10000) {
            fail('poll request #$i never sent');
          }
        }
        calls++;
        final status = calls >= 3 ? 'idle' : 'running';
        h.transport.respondToRequestAt(
          i,
          'fetch_agents_request',
          'fetch_agents_response',
          (id) => <String, dynamic>{
            'entries': <dynamic>[
              <String, dynamic>{
                'agent': _agentWire(id: 'agt-1', status: status),
                'project': <String, dynamic>{},
              },
            ],
            'pageInfo': <String, dynamic>{'hasMore': false},
          },
        );
        await pump();
        if (status == 'idle') break;
      }
      final agent = await future;
      expect(agent.status, 'idle');
      await h.close();
    });
  });

  test('json harness sanity (utf8 keys survive)', () {
    expect(jsonEncode({'a': 'héllo'}), contains('héllo'));
  });
}
