import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/transport/direct_websocket_transport.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/paseo_transport.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/unix_socket_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Loopback smoke tests for the two concrete transports. Everything binds to
/// 127.0.0.1 or a temp-dir unix socket: no external network, ever.
///
/// No fixed sleeps: every wait polls a condition with a named timeout.

Future<PaseoFrame> _next(StreamIterator<PaseoFrame> frames) async {
  // One in-flight moveNext at a time: re-entering moveNext while a previous
  // call is pending is legal but pointless; simply await the next frame.
  if (!await frames.moveNext()) throw StateError('frame stream closed early');
  return frames.current;
}

void main() {
  group('DirectWebSocketTransport (loopback)', () {
    late HttpServer server;
    WebSocket? peer;
    // Stage markers: every real-IO wait names the stage it timed out at,
    // so a CI timeout points at the exact handshake step.
    final stages = <String>[];

    // Bound inside each test body (not setUp): async setUp registration of
    // real socket listeners interacts badly with the test binding's zone.
    // network_tts_test.dart binds the same way.
    Future<HttpServer> bindEchoServer() async {
      stages.add('binding');
      final bound = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      bound.listen((request) async {
        if (!WebSocketTransformer.isUpgradeRequest(request)) {
          request.response.statusCode = HttpStatus.badRequest;
          await request.response.close();
          return;
        }
        final socket = await WebSocketTransformer.upgrade(request);
        stages.add('upgraded');
        peer = socket;
        socket.listen((dynamic data) {
          if (data is String) socket.add('echo:$data');
          if (data is List<int>) socket.add(data);
        });
      });
      return bound;
    }

    tearDown(() async {
      await peer?.close();
      peer = null;
      await server.close(force: true);
    });

    test('connects, exchanges text + binary, closes with our code', () async {
      server = await bindEchoServer();
      final transport =
          await DirectWebSocketTransport.connect(
            'ws://127.0.0.1:${server.port}/ws',
          ).timeout(
            const Duration(seconds: 10),
            onTimeout: () => throw StateError(
              'direct loopback connect never completed; stages=$stages',
            ),
          );
      addTearDown(() => transport.close());

      expect(transport.isClosed, isFalse);
      expect(transport.closeCode, isNull);

      final frames = StreamIterator<PaseoFrame>(transport.messages);
      stages.add('echo-requested');
      await transport.sendText('hello');
      final echo = await _next(frames).timeout(
        const Duration(seconds: 10),
        onTimeout: () =>
            throw StateError('first echo never arrived; stages=$stages'),
      );
      stages.add('echo-received');
      expect(echo.isText, isTrue);
      expect(echo.text, 'echo:hello');

      await transport.sendBinary(Uint8List.fromList(<int>[1, 2, 3]));
      final binary = await _next(frames);
      expect(binary.isText, isFalse);
      expect(binary.data, <int>[1, 2, 3]);

      await transport.close(1000, 'done');
      expect(transport.isClosed, isTrue);
      expect(transport.closeCode, 1000);
      expect(transport.closeReason, 'done');
      expect(await frames.moveNext(), isFalse);
    });

    test('send after close throws StateError', () async {
      server = await bindEchoServer();
      final transport =
          await DirectWebSocketTransport.connect(
            'ws://127.0.0.1:${server.port}/ws',
          ).timeout(
            const Duration(seconds: 10),
            onTimeout: () => throw StateError(
              'direct loopback connect never completed; stages=$stages',
            ),
          );
      await transport.close();
      await expectLater(transport.sendText('late'), throwsStateError);
    });

    test(
      'refused connection surfaces PaseoTransportError without the URL',
      () async {
        // Port 1 on loopback refuses immediately; the error must name only the
        // sanitized description, never the dialed URL.
        await expectLater(
          DirectWebSocketTransport.connect(
            'ws://127.0.0.1:1/ws',
            description: 'loopback daemon',
          ),
          throwsA(
            isA<PaseoTransportError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('loopback daemon'),
                isNot(contains('127.0.0.1:1')),
              ),
            ),
          ),
        );
      },
    );
  });

  group('UnixSocketTransport (temp-dir socket)', () {
    test(
      'handshakes /ws, echoes a text frame, closes',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'paseo_transport_test_',
        );
        addTearDown(() => dir.delete(recursive: true));
        final path = '${dir.path}/daemon.sock';

        final serverSocket = await ServerSocket.bind(
          InternetAddress(path, type: InternetAddressType.unix),
          0,
        );
        addTearDown(serverSocket.close);

        final transportFuture = UnixSocketTransport.connect(path);
        final accepted = await serverSocket.first.timeout(
          const Duration(seconds: 10),
          onTimeout: () =>
              throw StateError('unix transport never connected to $path'),
        );
        addTearDown(accepted.destroy);
        _serveUnixPeer(accepted);

        final transport = await transportFuture;
        addTearDown(() => transport.close());
        expect(transport.path, path);
        expect(transport.isClosed, isFalse);

        final frames = StreamIterator<PaseoFrame>(transport.messages);
        await transport.sendText('ping');
        final echoed = await _next(frames);
        expect(echoed.isText, isTrue);
        expect(echoed.text, 'ping');

        await transport.close(1000);
        expect(transport.isClosed, isTrue);
        expect(transport.closeCode, 1000);
      },
      skip: Platform.isWindows ? 'unix sockets need POSIX in this smoke' : null,
    );
  });
}

/// Minimal raw-socket peer for [UnixSocketTransport]: answers the HTTP
/// upgrade with a 101 status line, then echoes each masked client text
/// frame back as one unmasked server text frame. It deliberately speaks
/// only what the transport under test checks.
void _serveUnixPeer(Socket socket) {
  final pending = <int>[];
  var upgraded = false;
  socket.listen((data) {
    pending.addAll(data);
    if (!upgraded) {
      final text = latin1.decode(pending);
      final headerEnd = text.indexOf('\r\n\r\n');
      if (headerEnd == -1) return;
      if (!text.startsWith('GET /ws ')) {
        socket.destroy();
        return;
      }
      upgraded = true;
      pending.removeRange(0, headerEnd + 4);
      socket.write(
        'HTTP/1.1 101 Switching Protocols\r\n'
        'Upgrade: websocket\r\n'
        'Connection: Upgrade\r\n'
        '\r\n',
      );
      unawaited(socket.flush());
    }
    _drainEcho(socket, pending);
  });
}

void _drainEcho(Socket socket, List<int> pending) {
  while (pending.length >= 2) {
    final opcode = pending[0] & 0x0F;
    final masked = pending[1] & 0x80 != 0;
    var length = pending[1] & 0x7F;
    var offset = 2;
    if (length == 126) {
      if (pending.length < 4) return;
      length = (pending[2] << 8) | pending[3];
      offset = 4;
    } else if (length == 127) {
      if (pending.length < 10) return;
      var wide = 0;
      for (var i = 0; i < 8; i++) {
        wide = (wide << 8) | pending[2 + i];
      }
      length = wide;
      offset = 10;
    }
    final maskLength = masked ? 4 : 0;
    if (pending.length < offset + maskLength + length) return;
    final payload = pending.sublist(
      offset + maskLength,
      offset + maskLength + length,
    );
    if (masked) {
      for (var i = 0; i < payload.length; i++) {
        payload[i] ^= pending[offset + (i % 4)];
      }
    }
    pending.removeRange(0, offset + maskLength + length);
    if (opcode == 0x8) {
      socket.destroy();
      return;
    }
    if (opcode != 0x1 && opcode != 0x2) continue;
    socket.add(_serverFrame(opcode, payload));
  }
}

Uint8List _serverFrame(int opcode, List<int> payload) {
  final header = <int>[0x80 | opcode];
  if (payload.length < 126) {
    header.add(payload.length);
  } else if (payload.length <= 0xFFFF) {
    header
      ..add(126)
      ..add((payload.length >> 8) & 0xFF)
      ..add(payload.length & 0xFF);
  } else {
    header.add(127);
    for (var shift = 56; shift >= 0; shift -= 8) {
      header.add((payload.length >> shift) & 0xFF);
    }
  }
  return Uint8List.fromList(<int>[...header, ...payload]);
}
