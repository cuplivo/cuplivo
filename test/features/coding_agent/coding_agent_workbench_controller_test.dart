import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/coding_agent_host_provider.dart';
import 'package:Cuplivo/core/services/coding_agent/connection_factory.dart';
import 'package:Cuplivo/core/services/coding_agent/host_secrets_store.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/paseo_connection.dart';
import 'package:Cuplivo/core/services/paseo_client/server_requirements.dart';
import 'package:Cuplivo/features/coding_agent/controllers/coding_agent_workbench_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../core/services/paseo_client/connection/fake_transport.dart';
import '../../support/business_test_harness.dart';
import 'fake_daemon.dart';

/// 主机替身：相位与连接可手动切换，每次切换都通知监听者——与真实
/// provider 的 `_setPhase` 同一契约。
final class _StubHosts extends CodingAgentHostProvider {
  _StubHosts({required super.assistants, required super.secrets});

  HostPhase _phase = HostPhase.unknown;
  PaseoConnection? _connection;
  final List<String> probedNow = <String>[];

  @override
  HostPhase phaseOf(String assistantId) => _phase;

  @override
  CodingAgentConnectionFailure? failureOf(String assistantId) => null;

  @override
  PaseoConnection? connectionFor(String assistantId) => _connection;

  @override
  Future<void> probeNow(String assistantId) async {
    probedNow.add(assistantId);
  }

  void setPhase(HostPhase phase, {PaseoConnection? connection}) {
    _phase = phase;
    _connection = connection;
    notifyListeners();
  }
}

final class _FakeSecretsStore implements CodingAgentHostSecretsStore {
  final Map<String, String> passwords = <String, String>{};

  @override
  Future<String?> passwordFor(String assistantId) async =>
      passwords[assistantId];

  @override
  Future<void> storePassword(String assistantId, String password) async {
    passwords[assistantId] = password;
  }

  @override
  Future<void> forget(String assistantId) async {
    passwords.remove(assistantId);
  }
}

class _InMemoryAssistantProvider extends AssistantProvider {
  _InMemoryAssistantProvider()
    : super(preferences: createBusinessTestPreferences());

  final List<Assistant> _rows = <Assistant>[];

  void seedRow(Assistant assistant) {
    _rows.add(assistant);
    notifyListeners();
  }

  @override
  List<Assistant> get assistants => List<Assistant>.unmodifiable(_rows);

  @override
  Assistant? getById(String id) {
    for (final row in _rows) {
      if (row.id == id) return row;
    }
    return null;
  }
}

class _Rig {
  _Rig() {
    hosts = _StubHosts(assistants: assistants, secrets: _FakeSecretsStore());
    controller = CodingAgentWorkbenchController(
      hosts: hosts,
      assistantId: 'host-1',
    );
  }

  final _InMemoryAssistantProvider assistants = _InMemoryAssistantProvider();
  late final _StubHosts hosts;
  late final CodingAgentWorkbenchController controller;

  PaseoConnection? connection;
  FakePaseoTransport? transport;
  FakeDaemon? daemon;
  final List<FakePaseoTransport> transports = <FakePaseoTransport>[];

  /// 以假传输建真连接，交给替身 hosts 标为已连接并返回传输；调用方随后
  /// 演 daemon 侧握手。
  FakePaseoTransport openConnection() {
    connection = PaseoConnection(
      transportFactory: () {
        final t = FakePaseoTransport();
        transports.add(t);
        return t;
      },
      kind: PaseoTransportKind.direct,
      clientId: 'wb-test-client',
    );
    connection!.connect();
    hosts.setPhase(HostPhase.connected, connection: connection);
    transport = transports.last;
    daemon = FakeDaemon(transport!);
    return transport!;
  }

  Future<void> answerPage(int index) async {
    daemon!.answerAgentsPage(
      index,
      agents: const <Map<String, dynamic>>[
        <String, dynamic>{'id': 'agt-1', 'status': 'idle'},
        <String, dynamic>{'id': 'agt-2', 'status': 'running'},
      ],
      nextCursor: null,
    );
    await pump();
  }

  Future<void> settleDirectory() async {
    await until(
      () => transport!.sentOfType('fetch_agents_request').isNotEmpty,
      'directory fetch request',
    );
    await answerPage(0);
    await until(
      () => controller.agents.length == 2,
      'directory loaded with 2 agents',
    );
  }

  Future<void> tearDown() async {
    controller.dispose();
    await connection?.close();
  }
}

Future<void> pump() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'directory loads on connect; explicit refresh re-pages by index',
    () async {
      final rig = _Rig();
      rig.openConnection();
      rig.daemon!.answerHandshake();
      await pump();
      await rig.settleDirectory();

      expect(
        rig.controller.agents.map((a) => a.id),
        containsAll(<String>['agt-1', 'agt-2']),
      );
      // The controller bound its push sink on the connection.
      expect(rig.connection!.onPushMessage, isNotNull);

      final refreshing = rig.controller.refreshDirectory();
      await until(
        () => rig.transport!.sentOfType('fetch_agents_request').length >= 2,
        'second directory fetch',
      );
      await rig.answerPage(1);
      await refreshing;
      expect(rig.controller.agents, hasLength(2));
      await rig.tearDown();
    },
  );

  test('selectAgent subscribes, catches up behind, lands live rows', () async {
    final rig = _Rig();
    rig.openConnection();
    rig.daemon!.answerHandshake();
    await pump();
    await rig.settleDirectory();

    final selecting = rig.controller.selectAgent('agt-1');
    await until(
      () => rig.transport!
          .sentOfType('agent.timeline.set_subscription.request')
          .isNotEmpty,
      'subscribe request',
    );
    rig.daemon!.answerSubscribe(0, agentId: 'agt-1', behind: true);
    await until(
      () =>
          rig.transport!.sentOfType('fetch_agent_timeline_request').isNotEmpty,
      'catch-up fetch',
    );
    rig.daemon!.answerTimelinePage(
      0,
      agentId: 'agt-1',
      entries: <Map<String, dynamic>>[entryWire(1, 'one'), entryWire(2, 'two')],
      hasNewer: false,
    );
    await selecting;

    expect(rig.controller.rows, hasLength(2));
    expect(rig.controller.rows.map((r) => r.seqStart), <int>[1, 2]);

    // Live row arrives through the bound push sink.
    rig.daemon!.pushLiveRow(agentId: 'agt-1', seq: 3, text: 'live three');
    await pump();
    expect(rig.controller.rows, hasLength(3));
    expect(rig.controller.rows.last.seqStart, 3);

    await rig.tearDown();
  });

  test('switching agents releases the previous subscription', () async {
    final rig = _Rig();
    rig.openConnection();
    rig.daemon!.answerHandshake();
    await pump();
    await rig.settleDirectory();

    // Subscribe agt-1 (current, no catch-up needed).
    final first = rig.controller.selectAgent('agt-1');
    await until(
      () => rig.transport!
          .sentOfType('agent.timeline.set_subscription.request')
          .isNotEmpty,
      'first subscribe',
    );
    rig.daemon!.answerSubscribe(0, agentId: 'agt-1', behind: false);
    await first;
    expect(rig.controller.selectedAgentId, 'agt-1');

    final second = rig.controller.selectAgent('agt-2');
    await until(
      () =>
          rig.transport!
              .sentOfType('agent.timeline.set_subscription.request')
              .length >=
          2,
      'second subscribe',
    );
    // The release for sub-1 must be on the wire before the new subscribe
    // completes; answer it so close() does not hang.
    rig.transport!.answerReleaseRequests();
    rig.daemon!.answerSubscribe(
      1,
      agentId: 'agt-2',
      behind: false,
      subscriptionId: 'sub-2',
    );
    await second;

    expect(rig.controller.selectedAgentId, 'agt-2');
    expect(
      rig.transport!.sentOfType('subscription.release.request'),
      isNotEmpty,
    );

    await rig.tearDown();
  });
}
