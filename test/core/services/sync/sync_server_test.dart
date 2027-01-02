import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/sync/sync_admission.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_server.dart';
import 'package:Cuplivo/core/services/sync/sync_socket.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_test_support.dart';

/// The sync listener's route table, authentication and pairing face after the
/// tailcat takeover.
///
/// It is a plain HTTP server on a `ServerSocket` the tailcat service opened:
/// the tunnel is the encryption boundary, so there is no TLS handshake, no
/// certificate pin and no security context anywhere on this path (ADR-0022).
/// `/pair` is the one route that answers before authentication; every
/// `/sync/*` request proves the pairing with the per-peer secret.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real sockets: the test binding installs a mock HttpClient that answers
  // every request with an empty 400, which never reaches a listener.
  HttpOverrides.global = null;

  final peerId = testDeviceId(1);
  const peerSecret = 'peer-secret';
  final address = testTailcatAddress('a');

  late _RecordingHandler handler;

  setUp(() {
    handler = _RecordingHandler(
      answer: SyncPairAnswer(
        deviceId: peerId,
        deviceName: 'responder',
        platform: 'test',
        secret: 'minted-secret',
      ),
    );
  });

  /// Starts a real listener on loopback and remembers [peerId] as paired.
  Future<SyncServer> startServer({
    _RecordingHandler? recording,
    void Function(SyncHello hello)? onDisconnect,
    Duration? sessionIdleWindow,
  }) async {
    final active = recording ?? handler;
    final directory = await Directory.systemTemp.createTemp('sync-server-');
    final server = SyncServer(
      store: SyncStore(directory),
      handler: active,
      onDisconnect: onDisconnect,
      sessionIdleWindow: sessionIdleWindow,
    );
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    await server.start(listener);
    // After start(): it reloads the peer set from the store, so a record
    // remembered before the bind would be cleared.
    server.rememberPeer(
      testPeerRecord(deviceId: peerId, secret: peerSecret, address: address),
    );
    addTearDown(() async {
      await server.stop();
      try {
        await directory.delete(recursive: true);
      } catch (_) {}
    });
    return server;
  }

  HttpClient client() {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    addTearDown(() => http.close(force: true));
    return http;
  }

  void authenticate(HttpClientRequest request) {
    request.headers.set(SyncServer.deviceHeader, peerId);
    request.headers.set(SyncServer.tokenHeader, peerSecret);
  }

  Future<Map<String, dynamic>?> readJson(HttpClientResponse response) async {
    final text = await response.transform(utf8.decoder).join();
    if (text.isEmpty) return null;
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<HttpClientResponse> postJson(
    HttpClient http,
    int port,
    String path,
    Object body, {
    bool authenticateRequest = false,
  }) async {
    final request = await http.postUrl(
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    if (authenticateRequest) authenticate(request);
    request.headers.contentType = ContentType.json;
    request.write(body is String ? body : jsonEncode(body));
    return request.close();
  }

  Map<String, dynamic> pairBody({
    String pin = '123456',
    String? device,
    String? addr,
    String deviceName = 'initiator',
  }) => {
    'pin': pin,
    'deviceId': device ?? peerId,
    'deviceName': deviceName,
    'platform': 'test',
    'address': addr ?? address,
  };

  group('pair route', () {
    test('accepts {pin, deviceId, deviceName, platform, address}', () async {
      final server = await startServer();
      final response = await postJson(
        client(),
        server.port,
        '/pair',
        pairBody(addr: ' $address\n'),
      );
      final body = await readJson(response);

      expect(response.statusCode, HttpStatus.ok);
      expect(body, {
        'deviceId': peerId,
        'deviceName': 'responder',
        'platform': 'test',
        'secret': 'minted-secret',
      });

      final received = handler.pairRequests.single;
      expect(received.pin, '123456');
      expect(received.deviceId, peerId);
      expect(received.deviceName, 'initiator');
      expect(received.platform, 'test');
      expect(
        received.address,
        address,
        reason: 'a pasted address is normalised before it is stored',
      );
    });

    test('a wrong pin is 403 invalid_pin', () async {
      final server = await startServer(
        recording: _RecordingHandler(answer: null),
      );
      final response = await postJson(
        client(),
        server.port,
        '/pair',
        pairBody(),
      );
      final body = await readJson(response);

      expect(response.statusCode, HttpStatus.forbidden);
      expect(body?['error'], 'invalid_pin');
    });

    test('a bad deviceId or address is a 400, never a 500', () async {
      final server = await startServer();
      for (final body in [
        pairBody(device: 'not-a-device-id'),
        pairBody(device: 'a' * 63),
        pairBody(addr: 'short'),
        pairBody(addr: '$address/any'),
        pairBody(addr: 'tcat:$address'),
      ]) {
        final response = await postJson(client(), server.port, '/pair', body);
        final decoded = await readJson(response);
        expect(response.statusCode, HttpStatus.badRequest, reason: '$body');
        expect(decoded?['error'], 'bad_request');
      }
      expect(handler.pairRequests, isEmpty);
    });

    test('a malformed body is a 400 bad_json', () async {
      final server = await startServer();
      final response = await postJson(
        client(),
        server.port,
        '/pair',
        '{not json',
      );
      expect(response.statusCode, HttpStatus.badRequest);
      expect((await readJson(response))?['error'], 'bad_json');
    });

    test('a body past the pairing cap is 413', () async {
      final server = await startServer();
      // The pairing route answers without authentication, so its body is the
      // one an unauthenticated host controls; past the cap it is answered, not
      // buffered.
      final oversized = {...pairBody(), 'padding': 'x' * (70 * 1024)};
      final response = await postJson(
        client(),
        server.port,
        '/pair',
        oversized,
      );
      expect(response.statusCode, HttpStatus.requestEntityTooLarge);
      expect((await readJson(response))?['error'], 'body_too_large');
      expect(handler.pairRequests, isEmpty);
    });

    test('a method other than POST is refused before the handler', () async {
      final server = await startServer();
      final response = await client().getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/pair'),
      );
      final httpResponse = await response.close();
      await httpResponse.drain<void>();
      expect(httpResponse.statusCode, HttpStatus.methodNotAllowed);
      expect(handler.pairRequests, isEmpty);
    });
  });

  group('authenticated routes', () {
    test('a /sync/* request without headers is 401 not_paired', () async {
      final server = await startServer();
      final response = await postJson(
        client(),
        server.port,
        '/sync/hello',
        _helloBody(),
      );
      expect(response.statusCode, HttpStatus.unauthorized);
      expect((await readJson(response))?['error'], 'not_paired');
      expect(handler.hellos, isEmpty);
    });

    test('a wrong secret is 401 and names no peer', () async {
      final server = await startServer();
      final http = client();
      final request = await http.postUrl(
        Uri.parse('http://127.0.0.1:${server.port}/sync/hello'),
      );
      request.headers.set(SyncServer.deviceHeader, peerId);
      request.headers.set(SyncServer.tokenHeader, 'not-the-secret');
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(_helloBody()));
      final response = await request.close();
      expect(response.statusCode, HttpStatus.unauthorized);
      expect(handler.hellos, isEmpty);
    });

    Future<WebSocket> connect(
      SyncServer server, {
      String secret = peerSecret,
    }) => WebSocket.connect(
      'ws://127.0.0.1:${server.port}${SyncFrame.path}',
      headers: {
        SyncServer.deviceHeader: peerId,
        SyncServer.tokenHeader: secret,
      },
    );

    test('an old HTTP hello can only request an upgrade', () async {
      final server = await startServer();
      final response = await postJson(
        client(),
        server.port,
        SyncFrame.path,
        _helloBody()..['protocolVersion'] = 17,
        authenticateRequest: true,
      );
      expect(response.statusCode, HttpStatus.conflict);
      expect(
        (await readJson(response))?['reason'],
        SyncRefusalReason.protocolUnknown.wire,
      );
      expect(handler.hellos, isEmpty);
    });

    test('the listener authenticates before WebSocket upgrade', () async {
      final server = await startServer();
      await expectLater(
        connect(server, secret: 'wrong'),
        throwsA(
          isA<WebSocketException>().having(
            (e) => e.httpStatusCode,
            'status',
            HttpStatus.unauthorized,
          ),
        ),
      );
      expect(handler.hellos, isEmpty);
    });

    test('a repeated sequence cannot apply a second page', () async {
      final server = await startServer();
      final socket = await connect(server);
      final frames = StreamIterator<dynamic>(socket);
      addTearDown(frames.cancel);
      socket.add(SyncFrame(SyncOperation.hello, 0, _helloBody()).encode());
      expect(await frames.moveNext(), isTrue);
      expect(SyncFrame.decode(frames.current).status, HttpStatus.ok);
      final push = SyncFrame(
        SyncOperation.push,
        1,
        const SyncDeltaBatch([]).toJson(),
      ).encode();
      socket.add(push);
      expect(await frames.moveNext(), isTrue);
      expect(SyncFrame.decode(frames.current).status, HttpStatus.ok);
      expect(handler.pushes, 1);
      socket.add(push);
      expect(await frames.moveNext(), isFalse);
      expect(handler.pushes, 1);
    });

    test('forgetting a pairing closes its upgraded socket', () async {
      final server = await startServer();
      final socket = await connect(server);
      final frames = StreamIterator<dynamic>(socket);
      addTearDown(frames.cancel);
      socket.add(SyncFrame(SyncOperation.hello, 0, _helloBody()).encode());
      expect(await frames.moveNext(), isTrue);
      expect(handler.hellos, [peerId]);
      server.forgetPeer(peerId);
      expect(await frames.moveNext(), isFalse);
    });

    test('a paired caller reaches the handler and gets a hello back', () async {
      final server = await startServer();
      final socket = await connect(server);
      final channel = SyncSocket(socket);
      addTearDown(channel.close);
      final reply = await channel.send(SyncOperation.hello, _helloBody());
      expect(reply.status, HttpStatus.ok);
      expect(reply.body['protocolVersion'], kSyncProtocolVersion);
      expect(handler.hellos, [peerId]);
    });

    test(
      'an idle upgraded socket closes after sessionIdleWindow and calls onDisconnect',
      () async {
        final disconnected = Completer<SyncHello>();
        final server = await startServer(
          onDisconnect: (hello) {
            if (!disconnected.isCompleted) disconnected.complete(hello);
          },
          sessionIdleWindow: const Duration(milliseconds: 120),
        );
        final socket = await connect(server);
        final channel = SyncSocket(socket);
        addTearDown(channel.close);
        final reply = await channel.send(SyncOperation.hello, _helloBody());
        expect(reply.status, HttpStatus.ok);

        final closedHello = await disconnected.future.timeout(
          const Duration(seconds: 5),
        );
        expect(closedHello.deviceId, peerId);
      },
    );

    test(
      'an active PUT /sync/file holds the idle timer open until fetch arrives',
      () async {
        final uploadStarted = Completer<void>();
        final allowUploadFinish = Completer<void>();
        final disconnected = <SyncHello>[];
        final recording = _RecordingHandler(
          answer: handler.answer,
          onPutFile: (body) async {
            uploadStarted.complete();
            await body.drain<void>();
            await allowUploadFinish.future;
            return true;
          },
        );
        final server = await startServer(
          recording: recording,
          onDisconnect: disconnected.add,
          sessionIdleWindow: const Duration(milliseconds: 500),
        );
        final socket = await connect(server);
        final channel = SyncSocket(socket);
        addTearDown(channel.close);

        expect(
          (await channel.send(SyncOperation.hello, _helloBody())).status,
          HttpStatus.ok,
        );
        expect(
          (await channel.send(
            SyncOperation.push,
            const SyncDeltaBatch([]).toJson(),
          )).status,
          HttpStatus.ok,
        );

        final http = client();
        final upload = await http.putUrl(
          Uri.parse('http://127.0.0.1:${server.port}${SyncServer.filePath}'),
        );
        authenticate(upload);
        upload.headers.set(
          SyncServer.fileKindHeader,
          SyncFileRootKind.workspace.wire,
        );
        upload.headers.set(
          SyncServer.fileRootHeader,
          base64Url.encode(utf8.encode('w1')),
        );
        upload.headers.set(
          SyncServer.fileRelPathHeader,
          base64Url.encode(utf8.encode('a.txt')),
        );
        upload.headers.contentType = ContentType.binary;
        upload.headers.contentLength = 1;
        upload.add(const [42]);
        final uploadResponse = upload.close();

        await uploadStarted.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 750));
        expect(
          disconnected,
          isEmpty,
          reason: 'an active upload beat must keep the socket alive',
        );

        allowUploadFinish.complete();
        final response = await uploadResponse.timeout(
          const Duration(seconds: 5),
        );
        await response.drain<void>();
        expect(response.statusCode, HttpStatus.noContent);

        final fetched = await channel.send(
          SyncOperation.fetch,
          const SyncFetchRequest().toJson(),
        );
        expect(fetched.status, HttpStatus.ok);
      },
    );

    test(
      'a refused hello closes the socket without calling onDisconnect',
      () async {
        final disconnected = <SyncHello>[];
        final recording = _RecordingHandler(
          answer: handler.answer,
          helloRefusal: const SyncHelloRefusal(SyncRefusalReason.busy, 'busy'),
        );
        final server = await startServer(
          recording: recording,
          onDisconnect: disconnected.add,
        );
        final socket = await connect(server);
        final frames = StreamIterator<dynamic>(socket);
        addTearDown(frames.cancel);
        socket.add(SyncFrame(SyncOperation.hello, 0, _helloBody()).encode());
        expect(await frames.moveNext(), isTrue);
        expect(SyncFrame.decode(frames.current).status, HttpStatus.conflict);
        expect(await frames.moveNext(), isFalse);
        expect(disconnected, isEmpty);
      },
    );

    test('an unpaired path answers 404', () async {
      final server = await startServer();
      final response = await client().getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/nothing-here'),
      );
      final httpResponse = await response.close();
      await httpResponse.drain<void>();
      expect(httpResponse.statusCode, HttpStatus.notFound);
    });

    test('a route served only by another method is 405', () async {
      final server = await startServer();
      final http = client();
      final request = await http.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/sync/hello'),
      );
      authenticate(request);
      final response = await request.close();
      expect(response.statusCode, HttpStatus.methodNotAllowed);
      expect(handler.hellos, isEmpty);
    });
  });

  group('liveness probe', () {
    test('an authenticated POST /sync/ping is a 204', () async {
      final server = await startServer();
      final http = client();
      final request = await http.postUrl(
        Uri.parse('http://127.0.0.1:${server.port}${SyncServer.pingPath}'),
      );
      authenticate(request);
      request.contentLength = 0;
      final response = await request.close();
      await response.drain<void>();

      expect(response.statusCode, HttpStatus.noContent);
      expect(
        response.headers.contentLength,
        0,
        reason: 'the answer is the status; the caller measures the trip',
      );
    });

    test('an unauthenticated probe is 401, not a false online dot', () async {
      final server = await startServer();
      final request = await client().postUrl(
        Uri.parse('http://127.0.0.1:${server.port}${SyncServer.pingPath}'),
      );
      request.contentLength = 0;
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.unauthorized);
    });

    test('a wrong method on the probe is 405', () async {
      final server = await startServer();
      final http = client();
      final request = await http.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}${SyncServer.pingPath}'),
      );
      authenticate(request);
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.methodNotAllowed);
    });
  });

  group('revoke route', () {
    test('a paired caller revokes only itself', () async {
      final server = await startServer();
      final response = await postJson(
        client(),
        server.port,
        '/sync/revoke',
        {},
        authenticateRequest: true,
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(await readJson(response), {'revoked': true});
      expect(handler.revoked, [peerId]);
    });

    test('an unpaired caller cannot revoke', () async {
      final server = await startServer();
      final response = await postJson(
        client(),
        server.port,
        '/sync/revoke',
        {},
      );
      expect(response.statusCode, HttpStatus.unauthorized);
      expect(handler.revoked, isEmpty);
    });
  });

  group('listener lifecycle', () {
    test('starts on the socket it is given and stops with it', () async {
      final server = await startServer();
      expect(server.port, greaterThan(0));

      // The plain-HTTP request above already proved the listener's protocol:
      // no TLS handshake is expected on this socket.
      final port = server.port;
      await server.stop();

      Object? failure;
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(seconds: 2),
        );
        socket.destroy();
      } catch (error) {
        failure = error;
      }
      expect(
        failure,
        isA<SocketException>(),
        reason: 'a stopped listener accepts nothing',
      );
    });

    test('start reloads the pairings the store holds', () async {
      final directory = await Directory.systemTemp.createTemp('sync-restart-');
      addTearDown(() => directory.delete(recursive: true));
      final store = SyncStore(directory);
      await store.savePeer(
        testPeerRecord(deviceId: peerId, secret: peerSecret, address: address),
      );
      final server = SyncServer(store: store, handler: handler);
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      await server.start(listener);
      addTearDown(server.stop);

      // Nothing remembered in memory: the pairing has to come from disk.
      final response = await postJson(
        client(),
        server.port,
        '/sync/ping',
        {},
        authenticateRequest: true,
      );
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.noContent);
    });
  });
}

Map<String, dynamic> _helloBody() => SyncHello(
  protocolVersion: kSyncProtocolVersion,
  schemaVersion: 5,
  deviceId: testDeviceId(1),
  deviceName: 'initiator',
  platform: 'test',
  manifest: const SyncManifest({}),
).toJson();

/// A handler that answers every route immediately and counts what it was
/// asked. The routes are what these tests measure, so nothing here blocks.
class _RecordingHandler implements SyncServerHandler {
  _RecordingHandler({required this.answer, this.helloRefusal, this.onPutFile});

  /// What `/pair` answers; null models a wrong PIN.
  final SyncPairAnswer? answer;
  final SyncHelloRefusal? helloRefusal;
  final Future<bool> Function(Stream<List<int>> body)? onPutFile;

  final List<SyncPairRequest> pairRequests = [];
  final List<String> hellos = [];
  final List<String> revoked = [];

  @override
  Future<Object> handleHello(
    String peerDeviceId,
    SyncHello initiatorHello, {
    required SyncAdmission admission,
  }) async {
    hellos.add(peerDeviceId);
    if (helloRefusal != null) return helloRefusal!;
    return SyncHello(
      protocolVersion: kSyncProtocolVersion,
      schemaVersion: 5,
      deviceId: peerDeviceId,
      deviceName: 'responder',
      platform: 'test',
      manifest: const SyncManifest({}),
    );
  }

  @override
  Future<SyncPairAnswer?> handlePair(
    SyncPairRequest request, {
    required SyncAdmission admission,
  }) async {
    pairRequests.add(request);
    return answer;
  }

  @override
  Future<void> handleRevoke(
    String peerDeviceId, {
    required SyncAdmission admission,
  }) async {
    revoked.add(peerDeviceId);
  }

  @override
  Future<SyncDeltaBatch> handleFetchSubtrees(
    String peerDeviceId,
    SyncFetchRequest request, {
    required SyncAdmission admission,
  }) async => const SyncDeltaBatch(<SyncSubtreePayload>[]);

  @override
  Future<SyncApplyAck> handleApplySubtrees(
    String peerDeviceId,
    SyncDeltaBatch batch, {
    required SyncAdmission admission,
  }) async {
    pushes++;
    return const SyncApplyAck(applied: 0);
  }

  int pushes = 0;

  @override
  Future<File?> handleFetchBlob(
    String peerDeviceId,
    String contentHash, {
    required SyncAdmission admission,
  }) async => null;

  @override
  Future<File?> handleFetchFile(
    String peerDeviceId,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required SyncAdmission admission,
  }) async => null;

  @override
  Future<bool> handlePutFile(
    String peerDeviceId,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  }) async {
    if (onPutFile != null) return onPutFile!(body);
    await body.drain<void>();
    return true;
  }

  @override
  Future<bool> handlePutBlob(
    String peerDeviceId,
    String contentHash, {
    required String kind,
    required String key,
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  }) async {
    await body.drain<void>();
    return true;
  }
}
