import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/sync/sync_client.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_server.dart';
import 'package:Cuplivo/core/services/sync/sync_socket.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_test_support.dart';

/// The initiator's half of the pairing and the session, over the loopback
/// transport: what is on the wire, and what a status becomes.
///
/// The transport is a stand-in for the tunnel, but everything the client sends
/// is the production shape: `/pair` is unauthenticated by nature and carries
/// the initiator's own address, every `/sync/*` request proves the pairing with
/// `x-cuplivo-device` / `x-cuplivo-token`, and the JSON bodies are gzipped.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory identityRoot;
  late SyncDeviceIdentity identity;
  late _FakeResponder responder;
  late LoopbackTailcatTransport transport;
  late String peerAddress;
  late SyncPeerRecord peer;

  setUpAll(() async {
    // The identity is created through the same loadOrCreate an app uses.
    identityRoot = await Directory.systemTemp.createTemp('sync-client-id-');
    identity = await SyncDeviceIdentity.loadOrCreate(
      identityRoot,
      fallbackName: 'this-device',
    );
  });

  tearDownAll(() async {
    try {
      await identityRoot.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    responder = _FakeResponder();
    await responder.start();
    transport = LoopbackTailcatTransport();
    peerAddress = testTailcatAddress('peer');
    transport.register(peerAddress, responder.port);
    peer = testPeerRecord(
      deviceId: testDeviceId(2),
      secret: 'peer-secret',
      address: peerAddress,
    );
  });

  tearDown(() async {
    await responder.stop();
  });

  SyncClient newClient({String? myAddress}) => SyncClient(
    identity: identity,
    transport: transport,
    myAddress: myAddress,
  );

  group('pair', () {
    test(
      'sends the pairing data and the initiator address, unauthenticated',
      () async {
        final myAddress = testTailcatAddress('mine');
        responder.handler = (_) async => (
          status: HttpStatus.ok,
          body: {
            'deviceId': testDeviceId(2),
            'deviceName': 'the peer',
            'platform': 'test',
            'secret': 'minted-secret',
          },
        );

        final answer = await newClient(
          myAddress: myAddress,
        ).pair(address: peerAddress, pin: '123456');

        expect(answer.deviceId, testDeviceId(2));
        expect(answer.deviceName, 'the peer');
        expect(answer.platform, 'test');
        expect(answer.secret, 'minted-secret');

        final request = responder.requests.single;
        expect(request.method, 'POST');
        expect(request.path, '/pair');
        final body = request.body!;
        expect(body.keys.toSet(), {
          'pin',
          'deviceId',
          'deviceName',
          'platform',
          'address',
        });
        expect(body['pin'], '123456');
        expect(body['deviceId'], identity.deviceId);
        expect(body['deviceName'], identity.name);
        expect(body['platform'], isA<String>());
        expect(body['platform'], isNotEmpty);
        expect(
          body['address'],
          myAddress,
          reason:
              'the responder needs the initiator\'s own address to dial back',
        );
        // A pairing has no secret yet: the request must not pretend to have one.
        expect(request.header(SyncServer.deviceHeader), isNull);
        expect(request.header(SyncServer.tokenHeader), isNull);
      },
    );

    test('a deviceId that is not the id shape is refused', () async {
      // A remote answer becomes a peer record key and, in the store, a file
      // name. `../identity` is the shortest path out of the peers directory;
      // it must never reach the engine.
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: {
          'deviceId': '../identity',
          'deviceName': 'the peer',
          'platform': 'test',
          'secret': 'minted-secret',
        },
      );

      await expectLater(
        newClient(
          myAddress: testTailcatAddress('mine'),
        ).pair(address: peerAddress, pin: '123456'),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'pair_malformed_response',
          ),
        ),
      );
    });

    test('an empty secret is refused before it can be stored', () async {
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: {
          'deviceId': testDeviceId(2),
          'deviceName': 'the peer',
          'platform': 'test',
          'secret': '',
        },
      );

      await expectLater(
        newClient(
          myAddress: testTailcatAddress('mine'),
        ).pair(address: peerAddress, pin: '123456'),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'pair_malformed_response',
          ),
        ),
      );
    });

    test('a missing deviceId is refused, not a cast error', () async {
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: {'deviceName': 'the peer', 'secret': 'minted-secret'},
      );

      await expectLater(
        newClient(
          myAddress: testTailcatAddress('mine'),
        ).pair(address: peerAddress, pin: '123456'),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'pair_malformed_response',
          ),
        ),
      );
    });

    test('a stopped listener cannot pair, and dials nothing', () async {
      // The responder dials the initiator back later, so a pairing sent from a
      // stopped listener would have no return address.
      await expectLater(
        newClient().pair(address: peerAddress, pin: '123456'),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'pair_listener_unavailable',
          ),
        ),
      );
      expect(responder.requests, isEmpty);
      expect(transport.dialCount, 0);
    });

    test('a wrong pin maps to its own 403 code', () async {
      responder.handler = (_) async =>
          (status: HttpStatus.forbidden, body: {'error': 'invalid_pin'});

      await expectLater(
        newClient(
          myAddress: testTailcatAddress('mine'),
        ).pair(address: peerAddress, pin: '000000'),
        throwsA(
          isA<SyncClientException>()
              .having((error) => error.message, 'message', 'invalid_pin')
              .having(
                (error) => error.statusCode,
                'statusCode',
                HttpStatus.forbidden,
              ),
        ),
      );
    });

    test('an error status without a code is still a pair failure', () async {
      responder.handler = (_) async =>
          (status: HttpStatus.internalServerError, body: null);

      await expectLater(
        newClient(
          myAddress: testTailcatAddress('mine'),
        ).pair(address: peerAddress, pin: '123456'),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'pair_failed',
          ),
        ),
      );
    });

    test('an answer naming another device is an identity mismatch', () async {
      // A scan binds a code to one device: the address answered, but as a
      // different identity than the QR named.
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: {
          'deviceId': testDeviceId(3),
          'deviceName': 'someone else',
          'platform': 'test',
          'secret': 'minted-secret',
        },
      );

      await expectLater(
        newClient(myAddress: testTailcatAddress('mine')).pair(
          address: peerAddress,
          pin: '123456',
          expectedDeviceId: testDeviceId(2),
        ),
        throwsA(
          isA<SyncClientException>()
              .having(
                (error) => error.message,
                'message',
                'pair_identity_mismatch',
              )
              .having(
                (error) => error.statusCode,
                'statusCode',
                HttpStatus.forbidden,
              ),
        ),
      );
    });

    test('a matching expected identity pairs', () async {
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: {
          'deviceId': testDeviceId(2),
          'deviceName': 'the peer',
          'platform': 'test',
          'secret': 'minted-secret',
        },
      );

      final answer = await newClient(myAddress: testTailcatAddress('mine'))
          .pair(
            address: peerAddress,
            pin: '123456',
            expectedDeviceId: testDeviceId(2).toUpperCase(),
          );
      expect(answer.deviceId, testDeviceId(2));
    });
  });

  group('session', () {
    test('ping deadline includes the lazy tunnel dial', () async {
      final dial = Completer<ConnectionTask<Socket>>();
      final client = HttpClient()
        ..findProxy = ((_) => 'DIRECT')
        ..connectionFactory = (_, _, _) => dial.future;
      final session = SyncClientSession(
        client,
        'http://tailcat',
        deviceId: identity.deviceId,
        token: peer.secret,
        pingDeadline: Duration.zero,
      );
      try {
        await expectLater(session.ping(), throwsA(isA<TimeoutException>()));
      } finally {
        session.close();
        dial.completeError(const SocketException('closed'));
      }
    });

    test('every request carries the device and token headers', () async {
      responder.handler = (request) async => switch (request.path) {
        '/sync/ping' => (status: HttpStatus.noContent, body: null),
        _ => (
          status: HttpStatus.ok,
          body: _helloBody(deviceId: testDeviceId(2), name: 'the peer'),
        ),
      };
      final session = newClient().openSession(peer);
      addTearDown(session.close);

      await session.ping();
      final outcome = await session.hello(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: 5,
          deviceId: identity.deviceId,
          deviceName: identity.name,
          platform: 'test',
          manifest: const SyncManifest({}),
        ),
      );

      expect(outcome.hello, isNotNull);
      expect(outcome.refusal, isNull);
      expect(outcome.hello!.deviceName, 'the peer');

      expect(responder.requests, hasLength(2));
      for (final request in responder.requests) {
        expect(request.header(SyncServer.deviceHeader), identity.deviceId);
        expect(request.header(SyncServer.tokenHeader), peer.secret);
      }
      expect(
        transport.dialCount,
        1,
        reason: 'one session reuses one tunneled client',
      );
    });

    test('hello is the first binary WebSocket message', () async {
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: _helloBody(deviceId: testDeviceId(2), name: 'the peer'),
      );
      final session = newClient().openSession(peer);
      addTearDown(session.close);

      final mine = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 5,
        deviceId: identity.deviceId,
        deviceName: identity.name,
        platform: 'test',
        manifest: const SyncManifest({}),
        clockUs: 1700000000000000,
      );
      await session.hello(mine);

      final request = responder.requests.single;
      expect(request.method, 'GET');
      expect(request.path, SyncFrame.path);
      expect(request.body, mine.toJson());
    });

    test('an incompatible reply cannot start a session', () async {
      responder.handler = (_) async => (
        status: HttpStatus.ok,
        body: _helloBody(deviceId: peer.deviceId, name: 'peer')
          ..['protocolVersion'] = kSyncProtocolVersion + 1,
      );
      final session = newClient().openSession(peer);
      addTearDown(session.close);
      final outcome = await session.hello(
        SyncHello.fromJson(
          _helloBody(deviceId: identity.deviceId, name: 'this device'),
        ),
      );
      expect(responder.requests, hasLength(1));
      expect(outcome.refusal?.reason, SyncRefusalReason.protocolUnknown);
      expect(outcome.hello, isNull);
    });

    test('a hello refusal comes back as a refusal, not a failure', () async {
      responder.handler = (_) async => (
        status: HttpStatus.conflict,
        body: const SyncHelloRefusal(
          SyncRefusalReason.protocolUnknown,
          'protocol 11 is not 12',
        ).toJson(),
      );
      final session = newClient().openSession(peer);
      addTearDown(session.close);

      final outcome = await session.hello(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: 5,
          deviceId: identity.deviceId,
          deviceName: identity.name,
          platform: 'test',
          manifest: const SyncManifest({}),
        ),
      );

      expect(outcome.hello, isNull);
      expect(outcome.refusal?.reason, SyncRefusalReason.protocolUnknown);
      expect(outcome.refusal?.message, 'protocol 11 is not 12');
    });

    test('a 401 at hello is "no longer paired", a localized refusal', () async {
      responder.handler = (_) async =>
          (status: HttpStatus.unauthorized, body: {'error': 'not_paired'});
      final session = newClient().openSession(peer);
      addTearDown(session.close);

      final outcome = await session.hello(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: 5,
          deviceId: identity.deviceId,
          deviceName: identity.name,
          platform: 'test',
          manifest: const SyncManifest({}),
        ),
      );

      expect(outcome.refusal?.reason, SyncRefusalReason.notPaired);
    });

    test('a 405 upgrade refusal comes back as protocolUnknown', () async {
      responder.refuseUpgradeStatus = HttpStatus.methodNotAllowed;
      final session = newClient().openSession(peer);
      addTearDown(session.close);

      final outcome = await session.hello(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: 5,
          deviceId: identity.deviceId,
          deviceName: identity.name,
          platform: 'test',
          manifest: const SyncManifest({}),
        ),
      );

      expect(outcome.hello, isNull);
      expect(outcome.refusal?.reason, SyncRefusalReason.protocolUnknown);
    });

    test('hello after close throws without dialing the transport', () async {
      final session = newClient().openSession(peer);
      final before = transport.dialCount;
      session.close();

      await expectLater(
        session.hello(
          SyncHello(
            protocolVersion: kSyncProtocolVersion,
            schemaVersion: 5,
            deviceId: identity.deviceId,
            deviceName: identity.name,
            platform: 'test',
            manifest: const SyncManifest({}),
          ),
        ),
        throwsA(isA<SocketException>()),
      );
      expect(transport.dialCount, before);
      expect(responder.requests, isEmpty);
    });

    test(
      'a ping answer is the status: 204 online, 503 busy, 401 unpaired',
      () async {
        var status = HttpStatus.noContent;
        responder.handler = (_) async => (status: status, body: null);
        final session = newClient().openSession(peer);
        addTearDown(session.close);

        await session.ping(); // 204: online and still paired

        status = HttpStatus.serviceUnavailable;
        await expectLater(
          session.ping(),
          throwsA(
            isA<SyncClientException>()
                .having((error) => error.message, 'message', 'ping_busy')
                .having(
                  (error) => error.statusCode,
                  'statusCode',
                  HttpStatus.serviceUnavailable,
                ),
          ),
        );

        status = HttpStatus.unauthorized;
        await expectLater(
          session.ping(),
          throwsA(
            isA<SyncClientException>().having(
              (error) => error.message,
              'message',
              'not_paired',
            ),
          ),
        );

        status = HttpStatus.internalServerError;
        await expectLater(
          session.ping(),
          throwsA(
            isA<SyncClientException>().having(
              (error) => error.message,
              'message',
              'ping_failed',
            ),
          ),
        );
      },
    );
  });

  group('revoke', () {
    test('names the caller and proves the pairing', () async {
      responder.handler = (_) async =>
          (status: HttpStatus.ok, body: {'revoked': true});

      await newClient().revoke(peer: peer);

      final request = responder.requests.single;
      expect(request.method, 'POST');
      expect(request.path, '/sync/revoke');
      expect(request.header(SyncServer.deviceHeader), identity.deviceId);
      expect(request.header(SyncServer.tokenHeader), peer.secret);
    });

    test('a failed revoke is reported, not swallowed', () async {
      responder.handler = (_) async =>
          (status: HttpStatus.internalServerError, body: null);

      await expectLater(
        newClient().revoke(peer: peer),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'revoke_failed',
          ),
        ),
      );
    });
  });
}

Map<String, dynamic> _helloBody({
  required String deviceId,
  required String name,
}) => SyncHello(
  protocolVersion: kSyncProtocolVersion,
  schemaVersion: 5,
  deviceId: deviceId,
  deviceName: name,
  platform: 'test',
  manifest: const SyncManifest({}),
).toJson();

/// One request a fake peer was asked, decoded to the shape the production
/// client sends.
class _RecordedRequest {
  _RecordedRequest({
    required this.method,
    required this.path,
    required this.headers,
    required this.body,
  });

  final String method;
  final String path;
  final Map<String, String> headers;

  /// The gzip-decoded JSON body, or null when the request had none.
  final Map<String, dynamic>? body;

  String? header(String name) => headers[name];
}

/// A loopback HTTP peer that answers via [handler] and records every request.
/// The request's headers as a lowercased name -> value map.
///
/// `HttpHeaders` has no `names` getter; `forEach` is the SDK's way to walk it.
Map<String, String> _headersOf(HttpHeaders headers) {
  final result = <String, String>{};
  headers.forEach((name, values) {
    result[name.toLowerCase()] = values.join(', ');
  });
  return result;
}

class _FakeResponder {
  HttpServer? _server;

  final List<_RecordedRequest> requests = [];

  /// What to answer; a test sets it per case. Null answers a bare 404.
  Future<({int status, Object? body})> Function(_RecordedRequest request)?
  handler;

  /// When set, refuses WebSocket upgrade requests with this HTTP status before
  /// upgrading (models a pre-v18 HTTP-only listener).
  int? refuseUpgradeStatus;

  int get port => _server!.port;

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    unawaited(() async {
      await for (final request in server) {
        if (WebSocketTransformer.isUpgradeRequest(request)) {
          final refuseStatus = refuseUpgradeStatus;
          if (refuseStatus != null) {
            request.response.statusCode = refuseStatus;
            request.response.contentLength = 0;
            await request.response.close();
            continue;
          }
          final socket = await WebSocketTransformer.upgrade(request);
          await for (final message in socket) {
            final frame = SyncFrame.decode(message);
            final recorded = _RecordedRequest(
              method: request.method,
              path: request.uri.path,
              headers: _headersOf(request.headers),
              body: frame.body,
            );
            requests.add(recorded);
            final answer = await handler!(recorded);
            socket.add(
              frame
                  .reply(
                    answer.status,
                    (answer.body as Map<String, dynamic>?) ?? {},
                  )
                  .encode(),
            );
          }
          continue;
        }
        final body = await _readJsonBody(request);
        final recorded = _RecordedRequest(
          method: request.method,
          path: request.uri.path,
          headers: _headersOf(request.headers),
          body: body,
        );
        requests.add(recorded);
        final answer = handler == null
            ? (status: HttpStatus.notFound, body: null)
            : await handler!(recorded);
        request.response.statusCode = answer.status;
        if (answer.body == null) {
          request.response.contentLength = 0;
        } else {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(answer.body));
        }
        await request.response.close();
      }
    }());
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  static Future<Map<String, dynamic>?> _readJsonBody(
    HttpRequest request,
  ) async {
    final source =
        request.headers.value(HttpHeaders.contentEncodingHeader) == 'gzip'
        ? request.cast<List<int>>().transform(gzip.decoder)
        : request.cast<List<int>>();
    final bytes = await source.expand((chunk) => chunk).toList();
    if (bytes.isEmpty) return null;
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }
}
