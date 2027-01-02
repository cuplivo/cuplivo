import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_socket.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('SyncFrame', () {
    test('round-trips every operation with a big-endian 7-byte header', () {
      for (final operation in SyncOperation.values) {
        final original = SyncFrame(operation, 0x01020304, {
          'op': operation.name,
          'ok': true,
        }, status: 200);
        final bytes = original.encode();
        final header = ByteData.sublistView(bytes);
        expect(header.getUint8(0), operation.index);
        expect(header.getUint32(1), 0x01020304);
        expect(header.getUint16(5), 200);

        final decoded = SyncFrame.decode(bytes);
        expect(decoded.operation, operation);
        expect(decoded.sequence, 0x01020304);
        expect(decoded.status, 200);
        expect(decoded.body, original.body);
      }
    });

    test('reply preserves operation and sequence with the given status', () {
      const request = SyncFrame(SyncOperation.push, 7, {'a': 1});
      final reply = request.reply(HttpStatus.ok, {'applied': 3});
      expect(reply.operation, SyncOperation.push);
      expect(reply.sequence, 7);
      expect(reply.status, HttpStatus.ok);
      expect(reply.body, {'applied': 3});
    });

    test('rejects malformed, short, unknown-opcode and non-object frames', () {
      expect(() => SyncFrame.decode('text'), throwsFormatException);
      expect(
        () => SyncFrame.decode(Uint8List(7)),
        throwsFormatException,
        reason: 'header without a JSON body is invalid',
      );
      final unknownOpcode = Uint8List.fromList([
        SyncOperation.values.length,
        0,
        0,
        0,
        0,
        0,
        0,
        ...utf8.encode('{}'),
      ]);
      expect(() => SyncFrame.decode(unknownOpcode), throwsFormatException);

      final listBody = Uint8List.fromList([
        SyncOperation.hello.index,
        0,
        0,
        0,
        0,
        0,
        0,
        ...utf8.encode('[]'),
      ]);
      expect(() => SyncFrame.decode(listBody), throwsFormatException);
    });

    test('rejects frames exceeding kSyncMaxBodyBytes', () {
      expect(SyncFrame.maxBytes, kSyncMaxBodyBytes + 7);
      final oversized = _OversizedFrame(SyncFrame.maxBytes + 1);
      expect(() => SyncFrame.decode(oversized), throwsFormatException);
    });
  });

  group('SyncSocket', () {
    Future<({HttpServer server, WebSocket client, WebSocket peer})>
    openPair() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = Completer<WebSocket>();
      unawaited(() async {
        await for (final request in server) {
          accepted.complete(await WebSocketTransformer.upgrade(request));
        }
      }());
      final client = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}${SyncFrame.path}',
      );
      final peer = await accepted.future;
      addTearDown(() async {
        await client.close();
        await peer.close();
        await server.close(force: true);
      });
      return (server: server, client: client, peer: peer);
    }

    test('exchanges sequenced replies across operations', () async {
      final pair = await openPair();
      final socket = SyncSocket(pair.client);
      addTearDown(socket.close);

      pair.peer.listen((data) {
        final frame = SyncFrame.decode(data);
        expect(frame.status, 0);
        pair.peer.add(
          frame.reply(HttpStatus.ok, {'seq': frame.sequence}).encode(),
        );
      });

      final first = await socket.send(SyncOperation.hello, {'step': 0});
      final second = await socket.send(SyncOperation.push, {'step': 1});
      expect(first.sequence, 0);
      expect(first.body, {'seq': 0});
      expect(second.sequence, 1);
      expect(second.body, {'seq': 1});
    });

    test('rejects concurrent sends and sends after close', () async {
      final pair = await openPair();
      final socket = SyncSocket(pair.client);
      addTearDown(socket.close);

      final first = socket.send(SyncOperation.hello, {});
      expect(
        () => socket.send(SyncOperation.push, {}),
        throwsA(isA<StateError>()),
      );
      socket.close();
      await expectLater(first, throwsA(isA<SocketException>()));
      expect(
        () => socket.send(SyncOperation.hello, {}),
        throwsA(isA<SocketException>()),
      );
    });

    test('closes on mismatched sequence, operation or zero status', () async {
      for (final mode in ['sequence', 'operation', 'status']) {
        final pair = await openPair();
        final socket = SyncSocket(pair.client);
        addTearDown(socket.close);

        pair.peer.listen((data) {
          final frame = SyncFrame.decode(data);
          final bad = switch (mode) {
            'sequence' => SyncFrame(
              frame.operation,
              frame.sequence + 1,
              {},
              status: HttpStatus.ok,
            ),
            'operation' => SyncFrame(
              SyncOperation.fetch,
              frame.sequence,
              {},
              status: HttpStatus.ok,
            ),
            _ => SyncFrame(frame.operation, frame.sequence, {}, status: 0),
          };
          pair.peer.add(bad.encode());
        });

        await expectLater(
          socket.send(SyncOperation.hello, {}),
          throwsA(isA<SocketException>()),
          reason: 'mismatch mode: $mode',
        );
      }
    });

    test('fails pending send when the remote closes', () async {
      final pair = await openPair();
      final socket = SyncSocket(pair.client);
      addTearDown(socket.close);

      final pending = socket.send(SyncOperation.hello, {});
      await pair.peer.close();
      await expectLater(pending, throwsA(isA<SocketException>()));
    });
  });
}

class _OversizedFrame extends ListBase<int> {
  _OversizedFrame(this._length);

  final int _length;

  @override
  int get length => _length;

  @override
  set length(int newLength) => throw UnsupportedError('fixed length');

  @override
  int operator [](int index) => index == 0 ? SyncOperation.hello.index : 0;

  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('read-only');
}
