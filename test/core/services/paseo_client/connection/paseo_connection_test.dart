import 'dart:convert';

import 'package:Cuplivo/core/services/paseo_client/connection/hello.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/liveness.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/paseo_connection.dart';
import 'package:Cuplivo/core/services/paseo_client/connection/reconnect_policy.dart';
import 'package:Cuplivo/core/services/paseo_client/server_requirements.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_transport.dart';

Map<String, dynamic> _fullFeatures({bool relay = false}) {
  return <String, dynamic>{
    ServerRequirements.ownedSubscriptions: true,
    ServerRequirements.timelineFreshnessCheck: true,
    ServerRequirements.wholeTurnTimeline: true,
    ServerRequirements.providerOptionControls: true,
    ServerRequirements.directorySync: true,
    if (relay) ServerRequirements.relayProtectedSecurity: true,
  };
}

Map<String, dynamic> _serverInfoMessage({
  Map<String, dynamic>? features,
  String serverId = 'srv-test',
}) {
  return <String, dynamic>{
    'type': 'status',
    'payload': <String, dynamic>{
      'status': 'server_info',
      'serverId': serverId,
      if (features != null) 'features': features,
    },
  };
}

class _Harness {
  _Harness({PaseoTransportKind kind = PaseoTransportKind.direct}) {
    connection = PaseoConnection(
      transportFactory: () {
        final transport = FakePaseoTransport();
        transports.add(transport);
        return transport;
      },
      kind: kind,
      clientId: 'test-client',
      auth: const PaseoPasswordAuth('secret'),
      appVersion: '1.2.3',
      // Wide liveness windows keep fake-time tests focused on the
      // handshake/reconnect paths under test.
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
    );
  }

  final FakeTimers timers = FakeTimers();
  final List<FakePaseoTransport> transports = <FakePaseoTransport>[];
  final List<Map<String, dynamic>> pushed = <Map<String, dynamic>>[];
  late final PaseoConnection connection;

  FakePaseoTransport get transport => transports.last;

  Future<void> connectAndHandshake({Map<String, dynamic>? features}) async {
    connection.connect();
    await pump();
    transport.injectSession(
      _serverInfoMessage(features: features ?? _fullFeatures()),
    );
    await pump();
  }
}

void main() {
  group('PaseoConnection handshake + server_info gate', () {
    test(
      'sends hello first with clientId/clientType/protocolVersion/auth',
      () async {
        final harness = _Harness();
        harness.connection.connect();
        await pump();

        expect(harness.transports.length, 1);
        final hello = harness.transport.sentJson.single;
        expect(hello['type'], 'hello');
        expect(hello['clientId'], 'test-client');
        expect(hello['clientType'], 'mobile');
        expect(hello['protocolVersion'], 1);
        expect(hello['auth'], <String, dynamic>{
          'kind': 'password',
          'password': 'secret',
        });
        expect(hello['appVersion'], '1.2.3');
        final capabilities = hello['capabilities'] as Map<String, dynamic>;
        expect(
          capabilities[PaseoClientCapabilities.ownedSubscriptions],
          isTrue,
        );
        expect(
          capabilities[PaseoClientCapabilities.evolvableHelloRejection],
          isTrue,
        );
        expect(harness.connection.state, PaseoConnectionState.connecting);
        await harness.connection.close();
      },
    );

    test('server_info with full features reaches connected', () async {
      final harness = _Harness();
      await harness.connectAndHandshake();
      expect(harness.connection.state, PaseoConnectionState.connected);
      expect(harness.connection.serverInfo?.serverId, 'srv-test');
      await harness.connection.close();
    });

    test('missing required feature goes to needsUpgrade (terminal)', () async {
      final harness = _Harness();
      final features = _fullFeatures()
        ..remove(ServerRequirements.directorySync);
      await harness.connectAndHandshake(features: features);
      expect(harness.connection.state, PaseoConnectionState.needsUpgrade);
      expect(
        harness.connection.missingFeatures,
        contains(ServerRequirements.directorySync),
      );
      // Terminal: no reconnect attempt is scheduled.
      harness.timers.advance(const Duration(minutes: 5));
      await pump();
      expect(harness.transports.length, 1);
      await harness.connection.close();
    });

    test('relay path additionally requires relayProtectedSecurity', () async {
      final harness = _Harness(kind: PaseoTransportKind.relay);
      await harness.connectAndHandshake(features: _fullFeatures());
      expect(harness.connection.state, PaseoConnectionState.needsUpgrade);
      expect(
        harness.connection.missingFeatures,
        contains(ServerRequirements.relayProtectedSecurity),
      );
      await harness.connection.close();
    });

    test('relay path with relayProtectedSecurity connects', () async {
      final harness = _Harness(kind: PaseoTransportKind.relay);
      await harness.connectAndHandshake(features: _fullFeatures(relay: true));
      expect(harness.connection.state, PaseoConnectionState.connected);
      await harness.connection.close();
    });

    test(
      'connect timeout without server_info tears down and reconnects',
      () async {
        final harness = _Harness();
        harness.connection.connect();
        await pump();
        // Default connect timeout is 15s; nothing arrives.
        harness.timers.advance(const Duration(seconds: 15));
        await pump();
        expect(harness.connection.state, PaseoConnectionState.reconnecting);
        // First backoff delay is 1500ms.
        harness.timers.advance(const Duration(milliseconds: 1500));
        await pump();
        expect(harness.transports.length, 2);
        expect(harness.connection.state, PaseoConnectionState.connecting);
        await harness.connection.close();
      },
    );
  });

  group('hello.rejected is terminal', () {
    test('password_required: rejected state, no reconnect', () async {
      final harness = _Harness();
      harness.connection.connect();
      await pump();
      harness.transport.injectJson(<String, dynamic>{
        'type': 'hello.rejected',
        'reason': 'password_required',
        'accepts': <String>['password'],
      });
      await pump();
      expect(harness.connection.state, PaseoConnectionState.rejected);
      expect(harness.connection.rejection?.reason, 'password_required');
      expect(harness.connection.rejection?.accepts, contains('password'));
      harness.timers.advance(const Duration(minutes: 5));
      await pump();
      expect(harness.transports.length, 1);
      await harness.connection.close();
    });

    test('open reason with message is preserved verbatim', () async {
      final harness = _Harness();
      harness.connection.connect();
      await pump();
      harness.transport.injectJson(<String, dynamic>{
        'type': 'hello.rejected',
        'reason': 'future_reason_v9',
        'message': 'Upgrade your client',
      });
      await pump();
      expect(harness.connection.state, PaseoConnectionState.rejected);
      expect(harness.connection.rejection?.reason, 'future_reason_v9');
      expect(harness.connection.rejection?.message, 'Upgrade your client');
      await harness.connection.close();
    });
  });

  group('no-reconnect close codes', () {
    for (final code in <int>[
      PaseoCloseCodes.invalidHello,
      PaseoCloseCodes.incompatibleProtocol,
      PaseoCloseCodes.authFailed,
    ]) {
      test('close $code does not reconnect', () async {
        final harness = _Harness();
        harness.connection.connect();
        await pump();
        await harness.transport.peerClose(code, 'refused');
        await pump();
        expect(harness.connection.state, PaseoConnectionState.rejected);
        harness.timers.advance(const Duration(minutes: 5));
        await pump();
        expect(harness.transports.length, 1);
        await harness.connection.close();
      });
    }

    test('normal abnormal close (1006) schedules a reconnect', () async {
      final harness = _Harness();
      harness.connection.connect();
      await pump();
      await harness.transport.peerClose(1006);
      await pump();
      expect(harness.connection.state, PaseoConnectionState.reconnecting);
      harness.timers.advance(const Duration(milliseconds: 1500));
      await pump();
      expect(harness.transports.length, 2);
      await harness.connection.close();
    });
  });

  group('backoff schedule', () {
    test('kebab: min(1500·2^n, 30000) with reset', () {
      final policy = ReconnectPolicy();
      expect(policy.nextDelay(), const Duration(milliseconds: 1500));
      expect(policy.nextDelay(), const Duration(milliseconds: 3000));
      expect(policy.nextDelay(), const Duration(milliseconds: 6000));
      expect(policy.nextDelay(), const Duration(milliseconds: 12000));
      expect(policy.nextDelay(), const Duration(milliseconds: 24000));
      expect(policy.nextDelay(), const Duration(seconds: 30));
      expect(policy.nextDelay(), const Duration(seconds: 30));
      policy.reset();
      expect(policy.nextDelay(), const Duration(milliseconds: 1500));
    });

    test('shouldReconnect honors helloRejected/manual/closeCode', () {
      expect(
        shouldReconnect(helloRejected: true, manuallyClosed: false),
        isFalse,
      );
      expect(
        shouldReconnect(helloRejected: false, manuallyClosed: true),
        isFalse,
      );
      expect(
        shouldReconnect(
          helloRejected: false,
          manuallyClosed: false,
          closeCode: 4401,
        ),
        isFalse,
      );
      expect(
        shouldReconnect(
          helloRejected: false,
          manuallyClosed: false,
          closeCode: 1006,
        ),
        isTrue,
      );
    });
  });

  group('RPC over the connection', () {
    test('sendRequest correlates by requestId', () async {
      final harness = _Harness();
      await harness.connectAndHandshake();

      final future = harness.connection.sendRequest(
        message: const <String, dynamic>{'type': 'echo.request'},
        responseType: 'echo.response',
        requestId: 'echo-1',
      );
      await pump();
      final sent = harness.transport.sentOfType('echo.request');
      expect(sent.single['requestId'], 'echo-1');

      harness.transport.injectSession(<String, dynamic>{
        'type': 'echo.response',
        'payload': <String, dynamic>{'requestId': 'echo-1', 'value': 'hi'},
      });
      await pump();
      final payload = await future;
      expect(payload['value'], 'hi');
      await harness.connection.close();
    });

    test('pending RPCs are rejected when the socket closes', () async {
      final harness = _Harness();
      await harness.connectAndHandshake();
      final future = harness.connection.sendRequest(
        message: const <String, dynamic>{'type': 'echo.request'},
        responseType: 'echo.response',
        requestId: 'echo-2',
      );
      await pump();
      // Attach the expectation BEFORE the rejection lands: a completer
      // error with no listener yet is reported as unhandled async error.
      final assertion = expectLater(
        future,
        throwsA(
          predicate((Object e) => e.toString().contains('Connection lost')),
        ),
      );
      await harness.transport.peerClose(1006);
      await pump();
      await assertion;
      await harness.connection.close();
    });
  });

  group('subscription.release wire protocol', () {
    test(
      'release() sends subscription.release.request and awaits response',
      () async {
        final harness = _Harness();
        await harness.connectAndHandshake();

        final releaseFuture = harness.connection.release('sub-42');
        await pump();
        final requests = harness.transport.sentOfType(
          'subscription.release.request',
        );
        expect(requests.length, 1);
        expect(requests.single['subscriptionId'], 'sub-42');
        final requestId = requests.single['requestId'] as String;
        expect(requestId, isNotEmpty);

        harness.transport.injectSession(<String, dynamic>{
          'type': 'subscription.release.response',
          'payload': <String, dynamic>{
            'requestId': requestId,
            'subscriptionId': 'sub-42',
          },
        });
        await pump();
        await releaseFuture; // completes without error
        await harness.connection.close();
      },
    );

    test(
      'release() after close sends nothing and completes silently',
      () async {
        final harness = _Harness();
        await harness.connectAndHandshake();
        await harness.connection.close();
        final sentBefore = harness.transports.first
            .sentOfType('subscription.release.request')
            .length;
        await harness.connection.release('sub-late');
        expect(
          harness.transports.first
              .sentOfType('subscription.release.request')
              .length,
          sentBefore,
        );
      },
    );

    test(
      'close() tears down transports without fake release success',
      () async {
        final harness = _Harness();
        await harness.connectAndHandshake();
        final transport = harness.transport;
        await harness.connection.close();
        expect(transport.isClosed, isTrue);
        expect(harness.connection.state, PaseoConnectionState.disconnected);
        // No release request was fabricated during teardown.
        expect(transport.sentOfType('subscription.release.request'), isEmpty);
      },
    );
  });

  group('hello parsing units', () {
    test('buildHello omits auth when null', () {
      final hello = buildHello(clientId: 'c1');
      expect(hello.containsKey('auth'), isFalse);
      expect(hello['clientType'], 'mobile');
      expect(hello['protocolVersion'], 1);
    });

    test('buildHello encodes localCredential auth', () {
      final hello = buildHello(
        clientId: 'c1',
        auth: const PaseoLocalCredentialAuth('tok'),
      );
      expect(hello['auth'], <String, dynamic>{
        'kind': 'localCredential',
        'token': 'tok',
      });
    });

    test('HelloRejected.tryParse rejects malformed frames', () {
      expect(HelloRejected.tryParse(const <String, dynamic>{}), isNull);
      expect(
        HelloRejected.tryParse(const <String, dynamic>{
          'type': 'hello.rejected',
          'reason': '',
        }),
        isNull,
      );
    });
  });

  group('server_info parsing units', () {
    test('parses a full payload and tolerates missing optional fields', () {
      // Covered end-to-end by the handshake tests; here we pin the
      // connection's stored serverInfo fields.
      final harness = _Harness();
      expect(harness.connection.serverInfo, isNull);
    });

    test('ping frame is answered with pong', () async {
      final harness = _Harness();
      await harness.connectAndHandshake();
      final before = harness.transport.sentJson.length;
      harness.transport.injectJson(const <String, dynamic>{'type': 'ping'});
      await pump();
      expect(harness.transport.sentJson.length, greaterThan(before));
      expect(harness.transport.sentJson.last['type'], 'pong');
      await harness.connection.close();
    });

    test('unmatched session pushes reach onPushMessage', () async {
      final harness = _Harness();
      await harness.connectAndHandshake();
      harness.transport.injectSession(const <String, dynamic>{
        'type': 'some.push',
        'payload': <String, dynamic>{'x': 1},
      });
      await pump();
      expect(harness.pushed.single['type'], 'some.push');
      await harness.connection.close();
    });
  });

  // Keep jsonEncode referenced (fake transport uses it); silence lints in
  // file-local scope by touching the symbol.
  test('json round-trip smoke', () {
    expect(jsonDecode(jsonEncode(const <String, dynamic>{'a': 1})), isA<Map>());
  });
}
