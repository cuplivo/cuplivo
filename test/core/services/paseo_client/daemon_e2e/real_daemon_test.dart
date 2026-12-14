/// Real-daemon integration suite for the Cupaseo protocol layer.
///
/// Talks to a real `@getpaseo/cli@0.20.2` daemon over a loopback
/// WebSocket, with the built-in providers disabled and one fake ACP
/// provider (`fake-acp`, see `fixtures/fake_acp_agent.cjs`) registered
/// in the daemon config. The daemon is started by the
/// `cupaseo-daemon-e2e` workflow; this file only consumes the
/// environment it exports:
///
/// * `CUPASEO_TEST_WS_URL` — `ws://127.0.0.1:<port>/ws`
/// * `CUPASEO_TEST_WORKSPACE` — scratch cwd for created agents/terminals
///
/// Lives under `test/` (not `integration_test/`) so the workflow runs
/// it as a host unit test with plain `flutter test`: `integration_test/`
/// forces a device build, and on a bare runner the tool refuses to
/// pick between the linux and chrome devices. The suite itself is
/// pure protocol Dart and skips cleanly when no endpoint is exported.
///
/// Design: `docs/design/cupaseo/p0-daemon-integration.md`. When no
/// endpoint is exported the daemon group skips (that is also what
/// `pr-check.yml` sees: it runs the whole `test/` tree without a
/// daemon). The hard fail-loud contract lives only inside the
/// `cupaseo-daemon-e2e` workflow, which sets `CUPASEO_DAEMON_E2E=1`
/// for the suite run: a missing export there must never masquerade
/// as a pass.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/api/paseo_api.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/paseo_connection.dart';
import 'package:Cuplivo/core/services/paseo_client/frame/binary_demux.dart';
import 'package:Cuplivo/core/services/paseo_client/models/agent_snapshot.dart';
import 'package:Cuplivo/core/services/paseo_client/models/timeline_item.dart';
import 'package:Cuplivo/core/services/paseo_client/server_requirements.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/timeline_fetch_plan.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/timeline_replica.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/direct_websocket_transport.dart';
import 'package:flutter_test/flutter_test.dart';

const _fakeProvider = 'fake-acp';
const _pinnedDaemonVersion = '0.20.2';

String? _entryText(Object? item) {
  if (item is UserMessageItem) return item.text;
  if (item is AssistantMessageItem) return item.text;
  if (item is ReasoningItem) return item.text;
  return null;
}

/// Polls [condition] until it holds or [timeout] elapses; the failure
/// names what never appeared (AGENTS.md: no fixed sleeps, no silent
/// short ceilings).
Future<T> _pollFor<T>(
  String what,
  Future<T?> Function() condition, {
  Duration timeout = const Duration(seconds: 60),
  Duration interval = const Duration(milliseconds: 250),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final value = await condition();
    if (value != null) return value;
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out after $timeout waiting for: $what');
    }
    await Future<void>.delayed(interval);
  }
}

void main() {
  final wsUrl = Platform.environment['CUPASEO_TEST_WS_URL'];
  final workspace =
      Platform.environment['CUPASEO_TEST_WORKSPACE'] ??
      Directory.systemTemp.path;
  // The fail-loud contract applies only inside the daemon-e2e
  // workflow, which exports CUPASEO_DAEMON_E2E=1. pr-check.yml runs
  // every test/ file without a daemon: gating on the generic CI flag
  // there turned the whole-tree run red while the dedicated workflow
  // passed (run 48850047330).
  final inDaemonWorkflow = Platform.environment['CUPASEO_DAEMON_E2E'] == '1';
  final skipReason = wsUrl == null
      ? (inDaemonWorkflow
            ? 'CUPASEO_TEST_WS_URL missing in the daemon-e2e workflow — '
                  'it must export the endpoint before this suite runs'
            : 'no real daemon endpoint exported (daemon-e2e workflow / '
                  'local run only)')
      : null;

  group('real daemon integration', skip: skipReason, () {
    late PaseoConnection connection;
    late PaseoApi api;
    // Live pushes are recorded for permission assertions and fed into
    // every timeline subscription the api layer creates.
    late DirectWebSocketTransport transport;
    final pushes = <Map<String, dynamic>>[];
    final rawBinary = <Uint8List>[];
    AgentSnapshot? created;

    setUpAll(() async {
      transport = await DirectWebSocketTransport.connect(wsUrl!);
      connection = PaseoConnection(
        transportFactory: () => transport,
        kind: PaseoTransportKind.direct,
        clientId: 'cupaseo-e2e-client',
        appVersion: _pinnedDaemonVersion,
        onPushMessage: (message) {
          pushes.add(message);
          api.handlePushMessage(message);
        },
        onBinaryFrame: rawBinary.add,
      );
      api = PaseoApi(connection);
      connection.connect();
      await _pollFor(
        'connected state',
        () async => connection.state == PaseoConnectionState.connected
            ? connection.state
            : null,
      );
    });

    tearDownAll(() async {
      await connection.close();
    });

    test('hello / server_info version and required features', () async {
      final info = connection.serverInfo;
      expect(info, isNotNull, reason: 'server_info must be recorded');
      expect(info!.version, _pinnedDaemonVersion);
      final missing = ServerRequirements.missingFeatures(
        info.features,
        PaseoTransportKind.direct,
      );
      expect(missing, isEmpty);
    });

    test('initial agent list is empty on a fresh daemon', () async {
      final page = await api.fetchAgents();
      expect(page.entries, isEmpty);
    });

    test('fake provider snapshot becomes ready with fake-model', () async {
      final rows = await api.awaitProvidersReady(
        providers: {_fakeProvider},
        timeout: const Duration(seconds: 90),
      );
      final entry = rows.firstWhere((e) => e.provider == _fakeProvider);
      expect(entry.modelIds, contains('fake-model'));
    });

    test('create agent and find it in the directory', () async {
      created = await api.createAgent(
        CreateAgentParams(
          provider: _fakeProvider,
          cwd: workspace,
          model: 'fake-model',
          clientMessageId: 'cupaseo-e2e-create',
        ),
      );
      expect(created!.id, isNotEmpty);
      expect(created!.status, isNot('error'));

      final page = await api.fetchAgents();
      expect(page.entries.map((e) => e.id), contains(created!.id));
    });

    test('send message: live echo appears and agent returns to idle', () async {
      final agent = created!;
      final result = await api.subscribeTimeline(agentId: agent.id);
      addTearDown(result.subscription.close);

      final sent = await api.sendAgentMessage(
        agentId: agent.id,
        text: 'hello cupaseo',
        messageId: 'cupaseo-e2e-msg-1',
      );
      expect(sent.accepted, isTrue, reason: 'send refused: ${sent.error}');

      final replica = result.subscription.replica;
      await _pollFor('live echo in replica', () async {
        final hit = replica.rows
            .map((e) => _entryText(e.item))
            .whereType<String>()
            .where((t) => t.contains('echo: hello cupaseo'))
            .toList();
        return hit.isEmpty ? null : hit.first;
      });
      await api.waitForIdle(agentId: agent.id);
    });

    test('authoritative timeline fetch carries the same turn', () async {
      final agent = created!;
      final replica = TimelineReplica();
      final page = await _pollFor('timeline page with echo', () async {
        final fetched = await api.fetchTimelineInto(
          replica,
          TimelineFetchPlan.tail(),
          agentId: agent.id,
        );
        final texts = fetched.entries
            .map((e) => _entryText(e.item))
            .whereType<String>()
            .toList();
        return texts.any((t) => t.contains('echo: hello cupaseo'))
            ? fetched
            : null;
      });
      final texts = page.entries
          .map((e) => _entryText(e.item))
          .whereType<String>()
          .toList();
      expect(texts, contains('hello cupaseo'));
    });

    test('permission allow round-trips through the fake ACP', () async {
      final agent = created!;
      final result = await api.subscribeTimeline(agentId: agent.id);
      addTearDown(result.subscription.close);
      pushes.clear();

      final sent = await api.sendAgentMessage(
        agentId: agent.id,
        text: 'please __permission__ now',
        messageId: 'cupaseo-e2e-perm-1',
      );
      expect(sent.accepted, isTrue, reason: 'send refused: ${sent.error}');

      // daemon 0.20.2 wraps stream events in agent_stream pushes:
      // {type:'agent_stream', payload:{agentId, event:{type:
      // 'permission_requested', provider, request:{id,...}}}}
      // (messages.ts AgentStreamMessageSchema + AgentPermission-
      // RequestPayloadSchema; confirmed against the live daemon in
      // run 48840087118 whose metrics show outbound
      // permission_requested via agent_stream).
      final permission = await _pollFor('permission_requested push', () async {
        for (final message in pushes) {
          if (message['type'] != 'agent_stream') continue;
          final payload = message['payload'];
          if (payload is! Map) continue;
          final event = payload['event'];
          if (event is Map && event['type'] == 'permission_requested') {
            return event;
          }
        }
        return null;
      }, timeout: const Duration(seconds: 90));
      final request = permission['request'] as Map;
      final requestId = request['id'] as String;
      expect(requestId, isNotEmpty);

      api.respondToPermission(
        agentId: agent.id,
        permissionRequestId: requestId,
        allow: true,
      );

      final replica = result.subscription.replica;
      // The fake ACP echoes the selected optionId into its next
      // chunk ("permission-result:<optionId>"). The daemon-side
      // outcome shape ({outcome:'selected', optionId}) is the ACP
      // SDK's RequestPermissionResponse; the fixture reads both the
      // nested and flat forms so this poll names the option the
      // daemon actually selected, not a fixture-side guess.
      await _pollFor('an assistant reply after the permission', () async {
        // displayRows (canonical + live-head buffered): a fresh
        // subscription's replica has no epoch anchor, so the echo
        // row lands in the live head until a page covers it. Polling
        // canonical rows only timed out while the reply sat buffered
        // (run 48841439135; daemon metrics showed the reply, idle).
        final texts = replica.displayRows
            .map((e) => _entryText(e.item))
            .whereType<String>()
            .where((t) => t.startsWith('permission-result:'))
            .toList();
        return texts.isEmpty ? null : texts.first;
      }).then((reply) {
        expect(reply, 'permission-result:allow_once');
      });
      await api.waitForIdle(agentId: agent.id);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('terminal create/subscribe/write echoes back', () async {
      final createPayload = await connection.sendRequest(
        message: <String, dynamic>{
          'type': 'create_terminal_request',
          'cwd': workspace,
        },
        responseType: 'create_terminal_response',
      );
      final terminal = createPayload['terminal'] as Map?;
      expect(
        terminal,
        isNotNull,
        reason: 'create_terminal error: ${createPayload['error']}',
      );
      final terminalId = terminal!['id'] as String;

      final subPayload = await connection.sendRequest(
        message: <String, dynamic>{
          'type': 'subscribe_terminal_request',
          'terminalId': terminalId,
          'restore': <String, dynamic>{
            'mode': 'live',
            'size': <String, dynamic>{'rows': 24, 'cols': 80},
          },
        },
        responseType: 'subscribe_terminal_response',
      );
      final slot = (subPayload['slot'] as num?)?.toInt();
      expect(
        slot,
        isNotNull,
        reason: 'subscribe error: ${subPayload['error']}',
      );
      expect(subPayload['terminalId'], terminalId);

      final marker = 'cupaseo-terminal-marker';
      await transport.sendBinary(
        encodeTerminalFrame(
          opcode: TerminalOpcode.input,
          slot: slot!,
          payload: utf8.encode('echo $marker\n'),
        ),
      );

      await _pollFor('terminal output containing marker', () async {
        for (final frame in rawBinary) {
          final decoded = decodeBinaryFrame(frame);
          if (decoded is TerminalFrame &&
              decoded.opcode == TerminalOpcode.output) {
            if (utf8.decode(decoded.payload).contains(marker)) {
              return decoded;
            }
          }
        }
        return null;
      });
      rawBinary.clear();
    });

    test('directory still lists the agent idle at the end', () async {
      final agent = created!;
      final idle = await _pollFor('agent status idle in directory', () async {
        final page = await api.fetchAgents();
        for (final e in page.entries) {
          if (e.id == agent.id && e.status == 'idle') return e;
        }
        return null;
      });
      expect(idle.id, agent.id);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  test('environment contract', () {
    if (inDaemonWorkflow) {
      expect(
        wsUrl,
        isNotNull,
        reason: 'CUPASEO_TEST_WS_URL must be exported by the workflow',
      );
      expect(Platform.environment['CUPASEO_TEST_WORKSPACE'], isNotNull);
    }
  });
}
