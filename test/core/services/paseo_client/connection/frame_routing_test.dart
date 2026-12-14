import 'dart:convert';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/connection/liveness.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/owned_subscriptions.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/paseo_connection.dart';
import 'package:Cuplivo/core/services/paseo_client/frame/binary_demux.dart';
import 'package:Cuplivo/core/services/paseo_client/frame/frame_transport.dart';
import 'package:Cuplivo/core/services/paseo_client/server_requirements.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_transport.dart';

class _RecordingHost implements PaseoConnectionHost {
  final List<Object> failures = <Object>[];

  @override
  void failed(Object error) => failures.add(error);
}

class _Harness {
  _Harness({bool chunking = false}) {
    _chunking = chunking;
    connection = PaseoConnection(
      transportFactory: () {
        final transport = FakePaseoTransport();
        transports.add(transport);
        return transport;
      },
      kind: PaseoTransportKind.direct,
      clientId: 'frame-routing-client',
      host: host,
      liveness: const LivenessConfig(
        heartbeatInterval: Duration(minutes: 10),
        heartbeatTimeout: Duration(minutes: 10),
        foregroundWindow: Duration(minutes: 10),
        suspendedSlack: Duration(seconds: 2),
        failureThreshold: 2,
      ),
      timerFactory: timers.call,
      now: timers.now,
      onPushMessage: pushed.add,
      onBinaryFrame: rawBinary.add,
    );
  }

  final _RecordingHost host = _RecordingHost();
  final FakeTimers timers = FakeTimers();
  final List<FakePaseoTransport> transports = <FakePaseoTransport>[];
  final List<Map<String, dynamic>> pushed = <Map<String, dynamic>>[];
  final List<Uint8List> rawBinary = <Uint8List>[];
  late final PaseoConnection connection;
  late final bool _chunking;

  FakePaseoTransport get transport => transports.last;

  Future<void> connect({Map<String, dynamic>? extraFeatures}) async {
    connection.connect();
    await pump();
    transport.injectSession(<String, dynamic>{
      'type': 'status',
      'payload': <String, dynamic>{
        'status': 'server_info',
        'serverId': 'srv-frame',
        'features': <String, dynamic>{
          ServerRequirements.ownedSubscriptions: true,
          ServerRequirements.timelineFreshnessCheck: true,
          ServerRequirements.wholeTurnTimeline: true,
          ServerRequirements.providerOptionControls: true,
          ServerRequirements.directorySync: true,
          if (_chunking) ServerRequirements.binaryChunkingV1: true,
          ...?extraFeatures,
        },
      },
    });
    await pump();
  }

  /// Answers every `subscription.release.request` the client has sent
  /// so far with its correlated response. `handle.release()` awaits
  /// that response (the connection layer's host.release is a real
  /// RPC), so a fake daemon that never answers leaves the test
  /// hanging until the 30s test timeout — the failure mode of runs
  /// 48836568448 / 48857546409.
  void answerReleaseRequests() {
    for (final request in transport.sentOfType(
      'subscription.release.request',
    )) {
      transport.injectSession(<String, dynamic>{
        'type': 'subscription.release.response',
        'payload': <String, dynamic>{
          'requestId': request['requestId'],
          'subscriptionId': request['subscriptionId'],
        },
      });
    }
  }

  /// Registers an owned subscription whose snapshot lands immediately.
  Future<OwnedSubscription> observeSubscription(String subscriptionId) async {
    final handle = connection.owned.observe((accept) async {
      accept(<String, dynamic>{'subscriptionId': subscriptionId});
      return <String, dynamic>{'subscriptionId': subscriptionId};
    });
    await handle.ready;
    return handle;
  }
}

void main() {
  group('PaseoConnection frame routing', () {
    test('plugin event goes to owned subscription payload only', () async {
      final harness = _Harness();
      await harness.connect();
      final handle = await harness.observeSubscription('sub-1');
      final binary = <Uint8List>[];
      final unsubscribe = handle.subscribe(
        OwnedSubscriptionObserver(
          snapshot: (_) {},
          update: (_) {},
          binary: binary.add,
        ),
      );

      final payload = Uint8List.fromList(<int>[10, 20, 30]);
      harness.transport.injectBinary(encodePluginEventFrame('sub-1', payload));
      await pump();

      expect(binary, hasLength(1));
      expect(binary.single, payload);
      expect(harness.rawBinary, isEmpty);
      expect(harness.host.failures, isEmpty);

      unsubscribe();
      final releasing = handle.release();
      await pump();
      harness.answerReleaseRequests();
      await releasing;
      await harness.connection.close();
    });

    test('non-plugin binary falls through raw to onBinaryFrame', () async {
      final harness = _Harness();
      await harness.connect();
      final handle = await harness.observeSubscription('sub-1');
      final binary = <Uint8List>[];
      final unsubscribe = handle.subscribe(
        OwnedSubscriptionObserver(
          snapshot: (_) {},
          update: (_) {},
          binary: binary.add,
        ),
      );

      final terminal = encodeTerminalFrame(
        opcode: TerminalOpcode.output,
        slot: 3,
        payload: utf8.encode('screen-bytes'),
      );
      harness.transport.injectBinary(terminal);
      await pump();

      expect(binary, isEmpty);
      expect(harness.rawBinary, hasLength(1));
      expect(harness.rawBinary.single, terminal);
      expect(harness.host.failures, isEmpty);

      unsubscribe();
      final releasing = handle.release();
      await pump();
      harness.answerReleaseRequests();
      await releasing;
      await harness.connection.close();
    });

    test('unknown opcode falls through raw to onBinaryFrame', () async {
      final harness = _Harness();
      await harness.connect();

      final unknown = Uint8List.fromList(const <int>[0x77, 1, 2, 3]);
      harness.transport.injectBinary(unknown);
      await pump();

      expect(harness.rawBinary, hasLength(1));
      expect(harness.rawBinary.single, unknown);
      expect(harness.host.failures, isEmpty);
      await harness.connection.close();
    });

    test('malformed diff is reported and skipped, not raw', () async {
      final harness = _Harness();
      await harness.connect();

      // 0x40 diff begin, version byte 9 -> InvalidDiffFrameError.
      harness.transport.injectBinary(
        Uint8List.fromList(const <int>[DiffOpcode.begin, 0, 9, 0]),
      );
      await pump();

      expect(harness.rawBinary, isEmpty);
      expect(
        harness.host.failures.whereType<InvalidDiffFrameError>(),
        hasLength(1),
      );
      expect(harness.transport.isClosed, isFalse);
      await harness.connection.close();
    });

    test('0x31 chunks reassemble into one text frame when enabled', () async {
      final harness = _Harness(chunking: true);
      await harness.connect();

      final inner = jsonEncode(<String, dynamic>{
        'type': 'session',
        'message': <String, dynamic>{
          'type': 'agent_stream',
          'payload': <String, dynamic>{'agentId': 'agt-1'},
        },
      });
      final chunks = chunkTransportFrame(
        utf8.encode(inner),
        isText: true,
        frameBytes: 12,
      );
      expect(chunks.length, greaterThan(1));
      for (final chunk in chunks) {
        harness.transport.injectBinary(chunk);
      }
      await pump();

      expect(harness.pushed, hasLength(1));
      expect(harness.pushed.single['type'], 'agent_stream');
      expect(harness.host.failures, isEmpty);
      await harness.connection.close();
    });

    test('0x31 envelope while disabled closes with 4003', () async {
      final harness = _Harness();
      await harness.connect();

      final chunks = chunkTransportFrame(
        utf8.encode('{"type":"x"}'),
        isText: true,
        frameBytes: 8,
      );
      expect(chunks, isNotEmpty);
      harness.transport.injectBinary(chunks.first);
      await pump();

      expect(
        harness.host.failures.whereType<FrameTransportProtocolError>(),
        hasLength(1),
      );
      expect(harness.transport.isClosed, isTrue);
      expect(harness.transport.closeCode, 4003);
      expect(harness.pushed, isEmpty);
      await harness.connection.close();
    });

    test('text frames still route after frame wiring', () async {
      final harness = _Harness();
      await harness.connect();
      harness.transport.injectSession(<String, dynamic>{
        'type': 'agent_stream',
        'payload': <String, dynamic>{'agentId': 'agt-9'},
      });
      await pump();
      expect(harness.pushed, hasLength(1));
      expect(harness.pushed.single['type'], 'agent_stream');
      await harness.connection.close();
    });
  });
}
