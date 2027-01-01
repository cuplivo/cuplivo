import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'sync_limits.dart';

/// Protocol 18. A socket carries one hello, zero or more pushes and one
/// terminal fetch. Every reply echoes the operation and sequence number.
/// Status zero distinguishes requests from responses. WebSocket negotiates
/// compression, so the byte budget describes the actual uncompressed JSON.
enum SyncOperation { hello, push, fetch }

class SyncFrame {
  const SyncFrame(this.operation, this.sequence, this.body, {this.status = 0});

  static const path = '/sync/hello';
  static const _header = 7;
  static const maxBytes = kSyncMaxBodyBytes + _header;

  final SyncOperation operation;
  final int sequence;
  final int status;
  final Map<String, dynamic> body;

  SyncFrame reply(int code, Map<String, dynamic> data) =>
      SyncFrame(operation, sequence, data, status: code);

  Uint8List encode() {
    final bytes = utf8.encode(jsonEncode(body));
    if (bytes.length > kSyncMaxBodyBytes) {
      throw const FormatException('sync frame too large');
    }
    final packet = Uint8List(_header + bytes.length);
    ByteData.sublistView(packet)
      ..setUint8(0, operation.index)
      ..setUint32(1, sequence)
      ..setUint16(5, status);
    packet.setRange(_header, packet.length, bytes);
    return packet;
  }

  static SyncFrame decode(Object? message) {
    if (message is! List<int> ||
        message.length <= _header ||
        message.length > maxBytes ||
        message.first >= SyncOperation.values.length) {
      throw const FormatException('invalid sync frame');
    }
    final packet = message is Uint8List ? message : Uint8List.fromList(message);
    final header = ByteData.sublistView(packet);
    final body = jsonDecode(
      utf8.decode(Uint8List.sublistView(packet, _header)),
    );
    if (body is! Map<String, dynamic>) {
      throw const FormatException('invalid sync body');
    }
    return SyncFrame(
      SyncOperation.values[packet.first],
      header.getUint32(1),
      body,
      status: header.getUint16(5),
    );
  }
}

/// One in-flight request. Losing a reply terminates the socket. Replaying
/// an unacknowledged mutation on a fresh connection is never safe here.
class SyncSocket {
  SyncSocket(this._socket) {
    _socket.pingInterval = kSyncPingDeadline;
    _socket.listen(_receive, onError: (Object _) => close(), onDone: close);
  }

  final WebSocket _socket;
  int _next = 0;
  bool _closed = false;
  SyncOperation? _operation;
  Completer<SyncFrame>? _pending;

  Future<SyncFrame> send(SyncOperation operation, Map<String, dynamic> body) {
    if (_closed) throw const SocketException('sync socket closed');
    if (_pending != null) throw StateError('sync request in flight');
    final bytes = SyncFrame(operation, _next, body).encode();
    _operation = operation;
    _socket.add(bytes);
    final pending = _pending = Completer<SyncFrame>();
    return pending.future;
  }

  void _receive(dynamic data) {
    try {
      final reply = SyncFrame.decode(data);
      final pending = _pending;
      if (pending == null ||
          reply.sequence != _next ||
          reply.operation != _operation ||
          reply.status == 0) {
        close();
        return;
      }
      _pending = null;
      _operation = null;
      _next++;
      pending.complete(reply);
    } catch (_) {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _pending?.completeError(const SocketException('sync socket closed'));
    _pending = null;
    _operation = null;
    _socket.close().ignore();
  }
}
