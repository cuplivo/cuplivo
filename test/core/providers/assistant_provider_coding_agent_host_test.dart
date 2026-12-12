import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/coding_agent_host.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';

import '../../support/business_test_harness.dart';

const _localA = Assistant(id: 'local-a', name: 'Local A');
const _localB = Assistant(id: 'local-b', name: 'Local B');

const _pairedHost = CodingAgentHost(
  serverId: 'daemon-1',
  transports: <CodingAgentTransport>[
    DirectCodingAgentTransport(url: 'ws://10.0.0.1:6767/ws'),
  ],
  passwordRequired: true,
  lastSeenVersion: '0.20.2',
);

final _paired = Assistant.codingAgentHostAssistant(
  id: 'host',
  name: 'My daemon',
  codingAgentHost: _pairedHost,
);

Future<BusinessTestHarness> _seed({
  required List<Assistant> assistants,
  String? currentAssistantId,
}) => createBusinessTestHarness(
  initial: <String, Object?>{
    'assistants_v1': Assistant.encodeList(assistants),
    if (currentAssistantId != null)
      'current_assistant_id_v1': currentAssistantId,
  },
);

Future<AssistantProvider> _openProvider(BusinessTestHarness harness) async {
  final provider = AssistantProvider(preferences: harness.preferences);
  addTearDown(provider.dispose);
  await provider.loaded;
  return provider;
}

/// The bytes a provider would read on the next launch, not its in-memory list.
Future<List<Assistant>> _persistedAssistants(
  BusinessTestHarness harness,
) async {
  final preferences = BusinessPreferences(harness.repository);
  await preferences.load();
  final raw = preferences.getString('assistants_v1');
  return raw == null ? const <Assistant>[] : Assistant.decodeList(raw);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AssistantProvider coding-agent host support', () {
    test(
      'addCodingAgentHostAssistant persists an unpaired shell and notifies',
      () async {
        final harness = await _seed(
          assistants: <Assistant>[_localA, _localB],
          currentAssistantId: 'local-a',
        );
        final provider = await _openProvider(harness);
        var notifications = 0;
        provider.addListener(() {
          notifications++;
        });

        final id = await provider.addCodingAgentHostAssistant(
          name: '  My daemon  ',
        );

        expect(notifications, 1);
        final added = provider.getById(id)!;
        expect(added.kind, AssistantKind.codingAgentHost);
        expect(added.isCodingAgentHost, isTrue);
        expect(added.isRemoteAgentHost, isTrue);
        expect(added.codingAgentHost, isNull);
        expect(added.name, 'My daemon');
        // Pairing is a later step; the chat owner does not move.
        expect(provider.currentAssistantId, 'local-a');

        final persisted = await _persistedAssistants(harness);
        expect(persisted, hasLength(3));
        final saved = persisted.firstWhere((assistant) => assistant.id == id);
        expect(saved.kind, AssistantKind.codingAgentHost);
        expect(saved.codingAgentHost, isNull);
      },
    );

    test(
      'a paired host is listed but never offered as a chat assistant',
      () async {
        final harness = await _seed(
          assistants: <Assistant>[_localA, _paired, _localB],
          currentAssistantId: 'local-b',
        );
        final provider = await _openProvider(harness);

        // The stored kind and host facts survive the JSON round-trip.
        final restored = provider.getById('host')!;
        expect(restored.kind, AssistantKind.codingAgentHost);
        expect(restored.codingAgentHost, _pairedHost);
        expect(provider.assistants.map((assistant) => assistant.id), <String>[
          'local-a',
          'host',
          'local-b',
        ]);
        expect(
          provider.chatAssistants.map((assistant) => assistant.id),
          <String>['local-a', 'local-b'],
        );
        expect(provider.currentAssistantId, 'local-b');
        expect(provider.currentAssistant!.isCodingAgentHost, isFalse);
      },
    );

    test(
      'selecting a host does not take the chat owner away from the local assistant',
      () async {
        final harness = await _seed(
          assistants: <Assistant>[_localA, _paired, _localB],
          currentAssistantId: 'local-a',
        );
        final provider = await _openProvider(harness);
        var notifications = 0;
        provider.addListener(() {
          notifications++;
        });

        await provider.setCurrentAssistant('host');

        expect(notifications, 0);
        expect(provider.currentAssistantId, 'local-a');
        expect(
          harness.preferences.getString('current_assistant_id_v1'),
          'local-a',
        );

        // A local id is still accepted, so the no-op is specific to host rows.
        await provider.setCurrentAssistant('local-b');
        expect(provider.currentAssistantId, 'local-b');
      },
    );

    test(
      'a persisted current id naming a host falls back to the first local assistant',
      () async {
        final harness = await _seed(
          assistants: <Assistant>[_paired, _localA, _localB],
          currentAssistantId: 'host',
        );

        final provider = await _openProvider(harness);

        expect(provider.currentAssistantId, 'local-a');
        expect(provider.currentAssistant!.isCodingAgentHost, isFalse);
        // The stored pointer is repaired, so the next launch does not repeat it.
        expect(
          harness.preferences.getString('current_assistant_id_v1'),
          'local-a',
        );
      },
    );

    test(
      'deleting the current local assistant falls back to another local, not the host',
      () async {
        final harness = await _seed(
          assistants: <Assistant>[_localA, _paired, _localB],
          currentAssistantId: 'local-a',
        );
        final provider = await _openProvider(harness);

        expect(await provider.deleteAssistant('local-a'), isTrue);

        expect(provider.currentAssistantId, 'local-b');
        expect(provider.currentAssistant!.isCodingAgentHost, isFalse);
        expect(
          harness.preferences.getString('current_assistant_id_v1'),
          'local-b',
        );
      },
    );

    test('a conversation naming a host resolves to a local owner', () async {
      final harness = await _seed(
        assistants: <Assistant>[_localA, _paired, _localB],
        currentAssistantId: 'local-a',
      );
      final provider = await _openProvider(harness);

      // An imported/synced conversation may name the host as its owner; it
      // still needs a local assistant to chat with.
      expect(provider.resolveConversationAssistant('host')!.id, 'local-a');
      expect(provider.resolveConversationAssistant('local-b')!.id, 'local-b');
      expect(provider.resolveConversationAssistant(null)!.id, 'local-a');
    });

    test('a host is deletable even when it is the only remote row', () async {
      final harness = await _seed(
        assistants: <Assistant>[_localA, _paired],
        currentAssistantId: 'local-a',
      );
      final provider = await _openProvider(harness);

      // Only one chat assistant exists; the host pointer is not the last
      // chat owner, so the floor must not protect it.
      expect(provider.chatAssistants, hasLength(1));
      expect(await provider.deleteAssistant('host'), isTrue);
      expect(provider.getById('host'), isNull);
      expect(provider.currentAssistantId, 'local-a');
    });

    test('the last local assistant is still protected beside a host', () async {
      final harness = await _seed(
        assistants: <Assistant>[_localA, _paired],
        currentAssistantId: 'local-a',
      );
      final provider = await _openProvider(harness);

      // The host does not count toward the floor: deleting the sole local
      // assistant is refused even though a host row remains.
      expect(await provider.deleteAssistant('local-a'), isFalse);
      expect(provider.getById('local-a'), isNotNull);
      expect(provider.currentAssistantId, 'local-a');
    });

    test('a persisted orphaned id naming a host is not adopted', () async {
      final harness = await _seed(
        assistants: <Assistant>[_localA, _paired, _localB],
        currentAssistantId: 'local-b',
      );
      await harness.preferences.setString(
        'orphaned_conversations_assistant_id_v1',
        'host',
      );

      final provider = await _openProvider(harness);

      // Symmetric with the current restore: the orphaned pointer must name
      // a chat assistant. The first chat assistant is adopted and the stored
      // value is repaired, so a conversation-less id never resolves to the
      // host through the orphaned path either.
      expect(
        harness.preferences.getString('orphaned_conversations_assistant_id_v1'),
        'local-a',
      );
      expect(provider.resolveConversationAssistant('host')!.id, 'local-a');
    });
  });
}
