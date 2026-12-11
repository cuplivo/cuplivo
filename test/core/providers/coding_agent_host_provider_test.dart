import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/coding_agent_host.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';

import '../../support/business_test_harness.dart';
import 'package:Cuplivo/core/providers/coding_agent_host_provider.dart';
import 'package:Cuplivo/core/services/coding_agent/connection_factory.dart';
import 'package:Cuplivo/core/services/coding_agent/host_secrets_store.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/paseo_connection.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/server_info.dart';

/// A loaded-assistant view without the Drift-backed store, keeping the same
/// contract [CodingAgentHostProvider] relies on (rows, getById, update,
/// notify). Mirrors the harness widget test's in-memory provider.
final class _InMemoryAssistantProvider extends AssistantProvider {
  _InMemoryAssistantProvider({required super.preferences});

  final List<Assistant> _rows = <Assistant>[];

  @override
  List<Assistant> get assistants => List<Assistant>.unmodifiable(_rows);

  @override
  List<Assistant> get chatAssistants => List<Assistant>.unmodifiable(
    _rows.where((assistant) => !assistant.isRemoteAgentHost),
  );

  @override
  Assistant? getById(String id) {
    for (final row in _rows) {
      if (row.id == id) return row;
    }
    return null;
  }

  void seed(Assistant assistant) => _rows.add(assistant);

  @override
  Future<void> updateAssistant(Assistant updated) async {
    final index = _rows.indexWhere((row) => row.id == updated.id);
    if (index < 0) return;
    _rows[index] = updated;
    notifyListeners();
  }

  /// Simulates a peer/sync edit landing from outside the provider.
  void replaceExternally(Assistant updated) {
    final index = _rows.indexWhere((row) => row.id == updated.id);
    if (index < 0) return;
    _rows[index] = updated;
    notifyListeners();
  }

  void removeRow(String id) {
    _rows.removeWhere((row) => row.id == id);
    notifyListeners();
  }
}

final class _FakeSecretsStore implements CodingAgentHostSecretsStore {
  final Map<String, String> passwords = <String, String>{};
  final List<String> forgotten = <String>[];

  @override
  Future<String?> passwordFor(String assistantId) async =>
      passwords[assistantId];

  @override
  Future<void> storePassword(String assistantId, String password) async {
    passwords[assistantId] = password;
  }

  @override
  Future<void> forget(String assistantId) async {
    forgotten.add(assistantId);
    passwords.remove(assistantId);
  }
}

/// A factory whose probe answers arrive when the test says so, and whose
/// live-connection build is scriptable.
final class _FakeFactory extends CodingAgentConnectionFactory {
  _FakeFactory() : super(secrets: _FakeSecretsStore());

  final List<CodingAgentHost> probed = <CodingAgentHost>[];
  final List<Completer<CodingAgentConnectionProbe>> calls =
      <Completer<CodingAgentConnectionProbe>>[];
  final List<String?> passwordOverrides = <String?>[];

  /// When non-null, [buildConnection] hands out this connection (or null).
  PaseoConnection? liveConnection;
  bool liveConnectionThrows = false;

  @override
  Future<CodingAgentConnectionProbe> probe(
    String assistantId,
    CodingAgentHost candidate, {
    String? expectedServerId,
    String? passwordOverride,
  }) {
    probed.add(candidate);
    passwordOverrides.add(passwordOverride);
    final completer = Completer<CodingAgentConnectionProbe>();
    calls.add(completer);
    return completer.future;
  }

  @override
  Future<PaseoConnection?> buildConnection(
    String assistantId,
    CodingAgentHost host,
  ) async {
    if (liveConnectionThrows) throw StateError('no transport');
    return liveConnection;
  }

  void answer(int call, CodingAgentConnectionProbe result) {
    calls[call].complete(result);
  }
}

const _serverInfo = PaseoServerInfo(
  serverId: 'daemon-1',
  version: '0.20.2',
  passwordConfigured: true,
);

CodingAgentHost _host({bool withRelay = false, String serverId = 'daemon-1'}) =>
    CodingAgentHost(
      serverId: serverId,
      transports: <CodingAgentTransport>[
        if (withRelay)
          const RelayCodingAgentTransport(endpoint: 'relay.example:443')
        else
          const DirectCodingAgentTransport(url: 'ws://10.0.0.1:6767/ws'),
      ],
    );

Assistant _pairedRow(
  CodingAgentHost host, {
  String id = 'host-1',
  bool passwordRequired = false,
}) => Assistant.codingAgentHostAssistant(
  id: id,
  name: 'My daemon',
  codingAgentHost: host.copyWith(passwordRequired: passwordRequired),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _InMemoryAssistantProvider assistants;
  late _FakeSecretsStore secrets;
  late _FakeFactory factory;
  late CodingAgentHostProvider connections;

  setUp(() async {
    final harness = await createBusinessTestHarness();
    assistants = _InMemoryAssistantProvider(preferences: harness.preferences);
    addTearDown(assistants.dispose);
    secrets = _FakeSecretsStore();
    factory = _FakeFactory();
    connections = CodingAgentHostProvider(
      assistants: assistants,
      secrets: secrets,
      factory: factory,
    );
    addTearDown(connections.dispose);
  });

  group('CodingAgentHostProvider', () {
    test(
      'probeNow moves unknown → connecting → connected and notifies',
      () async {
        final row = _pairedRow(_host());
        assistants.seed(row);
        final phases = <HostPhase>[];
        connections.addListener(() {
          phases.add(connections.phaseOf(row.id));
        });

        expect(connections.phaseOf(row.id), HostPhase.unknown);

        final pending = connections.probeNow(row.id);
        expect(connections.phaseOf(row.id), HostPhase.connecting);

        factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
        await pending;

        // A production build failure after the probe does not erase the
        // verdict: the phase stays connected (the factory returns null here).
        expect(connections.phaseOf(row.id), HostPhase.connected);
        expect(connections.failureOf(row.id), isNull);
        expect(phases, contains(HostPhase.connecting));
        expect(phases.last, HostPhase.connected);
      },
    );

    test(
      'a needsPassword verdict lands as needsAuth with its failure',
      () async {
        final row = _pairedRow(_host());
        assistants.seed(row);

        final pending = connections.probeNow(row.id);
        factory.answer(
          0,
          CodingAgentConnectionProbe.failed(
            CodingAgentConnectionFailure.needsPassword,
          ),
        );
        await pending;

        expect(connections.phaseOf(row.id), HostPhase.needsAuth);
        expect(
          connections.failureOf(row.id),
          CodingAgentConnectionFailure.needsPassword,
        );
        expect(connections.isConnected(row.id), isFalse);
      },
    );

    test('a needsUpgrade verdict lands as needsUpgrade', () async {
      final row = _pairedRow(_host());
      assistants.seed(row);

      final pending = connections.probeNow(row.id);
      factory.answer(
        0,
        CodingAgentConnectionProbe.failed(
          CodingAgentConnectionFailure.needsUpgrade,
        ),
      );
      await pending;

      expect(connections.phaseOf(row.id), HostPhase.needsUpgrade);
      expect(
        connections.failureOf(row.id),
        CodingAgentConnectionFailure.needsUpgrade,
      );
    });

    test('ensureChecked probes only paired hosts with no answer yet', () async {
      final paired = _pairedRow(_host(), id: 'host-paired');
      final unpaired = Assistant.codingAgentHostAssistant(
        id: 'host-bare',
        name: 'Bare',
      );
      final local = const Assistant(id: 'local-1', name: 'Local');
      assistants.seed(paired);
      assistants.seed(unpaired);
      assistants.seed(local);

      connections.ensureChecked(assistants.assistants);
      connections.ensureChecked(assistants.assistants);

      expect(factory.probed, hasLength(1));
      expect(factory.probed.single.serverId, 'daemon-1');
      expect(connections.phaseOf(paired.id), HostPhase.connecting);
      expect(connections.phaseOf(unpaired.id), HostPhase.unknown);
      expect(connections.phaseOf(local.id), HostPhase.unknown);

      factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
      await pumpEventQueue();
      expect(connections.phaseOf(paired.id), HostPhase.connected);

      // An answered host is not probed again by list surfaces.
      connections.ensureChecked(assistants.assistants);
      expect(factory.probed, hasLength(1));
    });

    test(
      'a successful probe pins protected for relay hosts and records '
      'passwordRequired/lastSeenVersion without invalidating its own answer',
      () async {
        final row = _pairedRow(_host(withRelay: true));
        assistants.seed(row);

        final pending = connections.probeNow(row.id);
        factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
        await pending;

        final stored = assistants.getById(row.id)!.codingAgentHost!;
        expect(stored.pinnedProtected, isTrue);
        expect(stored.passwordRequired, isTrue);
        expect(stored.lastSeenVersion, '0.20.2');

        // The provider's own write-back must not read as a re-pair: the
        // connected answer survives it.
        await pumpEventQueue();
        expect(connections.phaseOf(row.id), HostPhase.connected);
        expect(factory.probed, hasLength(1));
      },
    );

    test('proveAndStore stores the password only after a successful proof and '
        'pins the daemon identity', () async {
      final shell = Assistant.codingAgentHostAssistant(
        id: 'host-new',
        name: 'New daemon',
      );
      assistants.seed(shell);
      final candidate = _host(serverId: '');

      final pending = connections.proveAndStore(
        shell,
        candidate,
        password: 's3cret',
      );
      factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
      final result = await pending;

      expect(result.success, isTrue);
      expect(factory.passwordOverrides, <String?>['s3cret']);
      expect(secrets.passwords, <String, String>{'host-new': 's3cret'});
      final stored = assistants.getById('host-new')!.codingAgentHost!;
      expect(stored.serverId, 'daemon-1');
      expect(stored.passwordRequired, isTrue);
      expect(stored.lastSeenVersion, '0.20.2');
      expect(connections.phaseOf('host-new'), HostPhase.connected);
    });

    test(
      'a failed proof stores no password and keeps the shell unpaired',
      () async {
        final shell = Assistant.codingAgentHostAssistant(
          id: 'host-new',
          name: 'New daemon',
        );
        assistants.seed(shell);

        final pending = connections.proveAndStore(
          shell,
          _host(serverId: ''),
          password: 'wrong',
        );
        factory.answer(
          0,
          CodingAgentConnectionProbe.failed(
            CodingAgentConnectionFailure.incorrectPassword,
          ),
        );
        final result = await pending;

        expect(result.success, isFalse);
        expect(secrets.passwords, isEmpty);
        expect(assistants.getById('host-new')!.codingAgentHost, isNull);
        expect(connections.phaseOf('host-new'), HostPhase.needsAuth);
        expect(
          connections.failureOf('host-new'),
          CodingAgentConnectionFailure.incorrectPassword,
        );
      },
    );

    test(
      'an answer does not survive an edit to the stored transports',
      () async {
        final row = _pairedRow(_host());
        assistants.seed(row);
        await secrets.storePassword(row.id, 'keep-me');

        final pending = connections.probeNow(row.id);
        factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
        await pending;
        expect(connections.phaseOf(row.id), HostPhase.connected);

        final edited = row.copyWith(
          codingAgentHost: _host().copyWith(
            transports: const <CodingAgentTransport>[
              DirectCodingAgentTransport(url: 'ws://10.0.0.2:6767/ws'),
            ],
          ),
        );
        assistants.replaceExternally(edited);

        expect(connections.phaseOf(row.id), HostPhase.unknown);
        // The edit invalidates the answer, not the credential: the password
        // the user typed for this host stays on this device.
        expect(secrets.passwords, <String, String>{row.id: 'keep-me'});
        expect(secrets.forgotten, isEmpty);
      },
    );

    test(
      'reset forgets the answer but keeps the device-local password',
      () async {
        final row = _pairedRow(_host());
        assistants.seed(row);
        await secrets.storePassword(row.id, 'keep-me');

        final pending = connections.probeNow(row.id);
        factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
        await pending;
        expect(connections.phaseOf(row.id), HostPhase.connected);

        connections.reset(row.id);

        expect(connections.phaseOf(row.id), HostPhase.unknown);
        expect(connections.failureOf(row.id), isNull);
        expect(secrets.passwords, <String, String>{row.id: 'keep-me'});
      },
    );

    test(
      'deleting the assistant prunes its answer and drops the password',
      () async {
        final row = _pairedRow(_host());
        assistants.seed(row);
        await secrets.storePassword(row.id, 'gone');

        final pending = connections.probeNow(row.id);
        factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
        await pending;
        expect(connections.phaseOf(row.id), HostPhase.connected);

        assistants.removeRow(row.id);

        expect(connections.phaseOf(row.id), HostPhase.unknown);
        expect(connections.failureOf(row.id), isNull);
        expect(secrets.forgotten, <String>[row.id]);
        expect(secrets.passwords, isEmpty);
      },
    );

    test('forget drops the device-local password exactly once', () async {
      final row = _pairedRow(_host());
      assistants.seed(row);
      await secrets.storePassword(row.id, 'gone');

      connections.forget(row.id);

      expect(secrets.passwords, isEmpty);
      expect(secrets.forgotten, <String>[row.id]);
      expect(connections.phaseOf(row.id), HostPhase.unknown);
    });

    test('a slow earlier probe cannot overwrite a newer answer', () async {
      final row = _pairedRow(_host());
      assistants.seed(row);

      final slow = connections.probeNow(row.id);
      final fast = connections.probeNow(row.id);
      expect(factory.calls, hasLength(2));

      factory.answer(
        1,
        CodingAgentConnectionProbe.failed(
          CodingAgentConnectionFailure.unreachable,
        ),
      );
      await fast;
      expect(connections.phaseOf(row.id), HostPhase.failed);

      factory.answer(0, CodingAgentConnectionProbe.succeeded(_serverInfo));
      await slow;

      expect(connections.phaseOf(row.id), HostPhase.failed);
      expect(
        connections.failureOf(row.id),
        CodingAgentConnectionFailure.unreachable,
      );
    });
  });
}
