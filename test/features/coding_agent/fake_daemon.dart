import 'package:flutter_test/flutter_test.dart';

import '../../core/services/paseo_client/connection/fake_transport.dart';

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

Map<String, dynamic> entryWire(
  int seq,
  String text, {
  String type = 'assistant_message',
}) {
  return <String, dynamic>{
    'provider': 'fake-acp',
    'item': <String, dynamic>{
      'type': type,
      'id': 'msg-$seq',
      'text': text,
      'messageId': 'msg-$seq',
    },
    'timestamp': '2026-01-01T00:00:00Z',
    'seqStart': seq,
    'seqEnd': seq,
    'sourceSeqRanges': <dynamic>[],
    'collapsed': <dynamic>[],
  };
}

/// Plays the daemon side for the controller: handshake, directory pages,
/// subscribe verdicts, timeline pages and live pushes. Every correlated
/// request is answered by request index (never "last") so polling loops
/// cannot hang on a re-answered requestId.
class FakeDaemon {
  FakeDaemon(this.transport);

  final FakePaseoTransport transport;

  void answerHandshake() {
    transport.injectSession(<String, dynamic>{
      'type': 'status',
      'payload': <String, dynamic>{
        'status': 'server_info',
        'serverId': 'srv-fake',
        'features': <String, dynamic>{
          'ownedSubscriptions': true,
          'timelineFreshnessCheck': true,
          'wholeTurnTimeline': true,
          'providerOptionControls': true,
          'directorySync': true,
        },
      },
    });
  }

  void answerAgentsPage(
    int index, {
    required List<Map<String, dynamic>> agents,
    required String? nextCursor,
  }) {
    transport.respondToRequestAt(
      index,
      'fetch_agents_request',
      'fetch_agents_response',
      (id) => <String, dynamic>{
        'entries': <dynamic>[
          for (final a in agents)
            <String, dynamic>{
              'agent': _agentWire(
                id: a['id'] as String,
                status: a['status'] as String? ?? 'idle',
              ),
            },
        ],
        'pageInfo': <String, dynamic>{
          'hasMore': nextCursor != null,
          'nextCursor': nextCursor,
        },
        'sync': <String, dynamic>{
          'generation': 'g1',
          'headSeq': agents.length,
          'mode': 'snapshot',
          'removals': <dynamic>[],
        },
      },
    );
  }

  void answerSubscribe(
    int index, {
    required String agentId,
    required bool behind,
    String subscriptionId = 'sub-1',
  }) {
    transport.respondToRequestAt(
      index,
      'agent.timeline.set_subscription.request',
      'agent.timeline.set_subscription.response',
      (id) => <String, dynamic>{
        'subscriptionId': subscriptionId,
        'agentIds': <dynamic>[agentId],
        'timelines': <String, dynamic>{agentId: behind ? 'behind' : 'current'},
      },
    );
  }

  void answerTimelinePage(
    int index, {
    required String agentId,
    required List<Map<String, dynamic>> entries,
    required bool hasNewer,
    bool reset = true,
    int epochSeqBase = 0,
  }) {
    final firstSeq = entries.isEmpty
        ? epochSeqBase + 1
        : entries.first['seqStart'] as int;
    final lastSeq = entries.isEmpty
        ? epochSeqBase
        : entries.last['seqStart'] as int;
    transport.respondToRequestAt(
      index,
      'fetch_agent_timeline_request',
      'fetch_agent_timeline_response',
      (id) => <String, dynamic>{
        'agentId': agentId,
        'direction': reset ? 'tail' : 'after',
        'projection': 'projected',
        'epoch': 'e1',
        'reset': reset,
        'staleCursor': false,
        'gap': false,
        'window': <String, dynamic>{
          'minSeq': firstSeq,
          'maxSeq': lastSeq,
          'nextSeq': lastSeq + 1,
        },
        'startCursor': <String, dynamic>{'epoch': 'e1', 'seq': firstSeq},
        'endCursor': <String, dynamic>{'epoch': 'e1', 'seq': lastSeq},
        'hasOlder': false,
        'hasNewer': hasNewer,
        'entries': entries,
        'error': null,
      },
    );
  }

  void pushLiveRow({
    required String agentId,
    required int seq,
    required String text,
    String type = 'assistant_message',
  }) {
    transport.injectSession(<String, dynamic>{
      'type': 'agent_stream',
      'payload': <String, dynamic>{
        'subscriptionId': 'sub-1',
        'agentId': agentId,
        'epoch': 'e1',
        'seq': seq,
        'timestamp': '2026-01-01T00:00:00Z',
        'event': <String, dynamic>{
          'type': 'timeline',
          'provider': 'fake-acp',
          'item': <String, dynamic>{
            'type': type,
            'id': 'live-$seq',
            'text': text,
            'messageId': 'live-$seq',
          },
        },
      },
    });
  }
}

/// Polls [condition] with real event-loop turns; fails naming what never
/// appeared (no fixed sleeps, per AGENTS.md working rules).
Future<void> until(
  bool Function() condition,
  String what, {
  int maxTurns = 200,
}) async {
  for (var i = 0; i < maxTurns; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('timed out waiting for: $what');
}
