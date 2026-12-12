import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'paseo_transport.dart';

/// A [PaseoTransport] over a local IPC socket: a Unix-domain socket path on
/// POSIX platforms, or a Windows named pipe under `\\.\pipe\…`.
///
/// The daemon serves the same `/ws` WebSocket endpoint over the socket, so
/// this transport performs the RFC 6455 client handshake itself (the bytes
/// the `ws` npm package exchanges for `ws+unix://<path>:/ws`) and then speaks
/// plain WebSocket framing. No TCP port is ever involved.
///
/// `Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0)`
/// is the dial path — the same construction the project's HTTP layer already
/// uses for unix-socket proxies. [connectionFactory] is injectable so tests
/// can substitute an in-memory socket pair.
class UnixSocketTransport implements PaseoTransport {
  UnixSocketTransport._(this._socket, this.path) {
    _subscription = _socket.listen(
      _onData,
      onError: (Object error) => _finish(error: error),
      onDone: _onDone,
    );
  }

  /// Connects to the daemon's local socket at [path] and negotiates `/ws`.
  static Future<UnixSocketTransport> connect(
    String path, {
    Future<Socket> Function(String path)? connectionFactory,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final Socket socket;
    try {
      socket =
          await (connectionFactory?.call(path) ??
                  Socket.connect(
                    InternetAddress(path, type: InternetAddressType.unix),
                    0,
                  ))
              .timeout(timeout);
    } catch (e) {
      throw PaseoTransportError(
        'Could not connect to local socket $path',
        cause: e,
      );
    }

    final transport = UnixSocketTransport._(socket, path);
    try {
      await transport._handshake().timeout(timeout);
    } catch (e) {
      await transport.close(1006);
      if (e is PaseoTransportError) rethrow;
      throw PaseoTransportError(
        'WebSocket handshake with the local daemon at $path failed',
        cause: e,
      );
    }
    return transport;
  }

  /// The socket path (or pipe path) this transport is bound to.
  final String path;

  final Socket _socket;
  final StreamController<PaseoFrame> _incoming = StreamController<PaseoFrame>();
  final _FrameParser _parser = _FrameParser();
  final BytesBuilder _handshakeBuffer = BytesBuilder(copy: false);

  late final StreamSubscription<List<int>> _subscription;
  final Completer<void> _handshakeCompleter = Completer<void>();
  bool _handshakeDone = false;
  bool _closed = false;
  int? _closeCode;
  String? _closeReason;
  Completer<void>? _doneCompleter;

  static final Random _random = Random.secure();

  @override
  Stream<PaseoFrame> get messages => _incoming.stream;

  @override
  bool get isClosed => _closed;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  /// Completes when the underlying socket settles (done or errored).
  Future<void> get done => (_doneCompleter ??= Completer<void>()).future;

  @override
  Future<void> sendText(String text) async {
    _throwIfClosed();
    _socket.add(_encodeFrame(0x1, utf8.encode(text)));
  }

  @override
  Future<void> sendBinary(Uint8List data) async {
    _throwIfClosed();
    _socket.add(_encodeFrame(0x2, data));
  }

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    if (_closed) return;
    _closed = true;
    _closeCode ??= code;
    _closeReason ??= reason;
    try {
      _socket.add(_encodeFrame(0x8, _closePayload(code, reason)));
      await _socket.flush();
    } catch (_) {
      // The socket is going away either way.
    }
    try {
      await _socket.close();
    } catch (_) {
      _socket.destroy();
    }
    await _subscription.cancel();
    // Fire-and-forget: StreamController.close()'s future completes only
    // once the listener consumes the done event, which may wait for this
    // close() to return first.
    if (!_incoming.isClosed) _incoming.close().catchError((_) {});
    _settleDone();
  }

  Future<void> _handshake() async {
    final key = base64Encode(
      List<int>.generate(16, (_) => _random.nextInt(256)),
    );
    _socket.write(
      'GET /ws HTTP/1.1\r\n'
      'Host: localhost\r\n'
      'Upgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Key: $key\r\n'
      'Sec-WebSocket-Version: 13\r\n'
      '\r\n',
    );
    await _socket.flush();
    await _handshakeCompleter.future;
  }

  void _onData(List<int> data) {
    if (_closed) return;
    if (!_handshakeDone) {
      _handshakeBuffer.add(data);
      _tryCompleteHandshake();
      return;
    }
    _parser.add(data, _onFrame);
  }

  void _tryCompleteHandshake() {
    final bytes = _handshakeBuffer.takeBytes();
    final text = latin1.decode(bytes);
    final headerEnd = text.indexOf('\r\n\r\n');
    if (headerEnd == -1) {
      _handshakeBuffer.add(bytes);
      return;
    }
    _handshakeDone = true;
    final statusLine = text.substring(0, text.indexOf('\r\n'));
    if (!statusLine.contains(' 101 ')) {
      final error = PaseoTransportError(
        'Local daemon refused the WebSocket upgrade at $path',
      );
      if (!_handshakeCompleter.isCompleted) {
        _handshakeCompleter.completeError(error);
      }
      _finish(error: error);
      return;
    }
    if (!_handshakeCompleter.isCompleted) _handshakeCompleter.complete();
    final rest = bytes.sublist(headerEnd + 4);
    if (rest.isNotEmpty) _parser.add(rest, _onFrame);
  }

  void _onFrame(_Frame frame) {
    switch (frame.opcode) {
      case 0x1:
        _incoming.add(PaseoFrame.text(utf8.decode(frame.payload)));
      case 0x2:
        _incoming.add(PaseoFrame.binary(Uint8List.fromList(frame.payload)));
      case 0x8:
        _closeCode ??= frame.payload.length >= 2
            ? (frame.payload[0] << 8) | frame.payload[1]
            : 1005;
        if (frame.payload.length > 2) {
          _closeReason ??= utf8.decode(frame.payload.sublist(2));
        }
        unawaited(_peerClosed());
      case 0x9: // ping -> pong with the same payload
        if (!_closed) _socket.add(_encodeFrame(0xA, frame.payload));
      case 0xA: // pong: nothing to do
        break;
      default:
        _finish(
          error: PaseoTransportError(
            'Unknown WebSocket opcode ${frame.opcode} from local socket $path',
          ),
        );
    }
  }

  Future<void> _peerClosed() async {
    _closed = true;
    try {
      await _socket.close();
    } catch (_) {
      _socket.destroy();
    }
    await _subscription.cancel();
    // Fire-and-forget, as in close(): the done event may only be consumed
    // after the caller of the close path stops awaiting us.
    if (!_incoming.isClosed) _incoming.close().catchError((_) {});
    _settleDone();
  }

  void _onDone() => _finish();

  void _finish({Object? error}) {
    if (_closed) {
      _settleDone();
      return;
    }
    _closed = true;
    _closeCode ??= 1006;
    if (error != null && !_incoming.isClosed) _incoming.addError(error);
    if (!_incoming.isClosed) _incoming.close().catchError((_) {});
    _settleDone();
  }

  void _settleDone() {
    final completer = _doneCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  void _throwIfClosed() {
    if (isClosed) throw StateError('Transport to local socket $path is closed');
  }

  static Uint8List _encodeFrame(int opcode, List<int> payload) {
    final mask = List<int>.generate(4, (_) => _random.nextInt(256));
    final length = payload.length;
    final header = <int>[0x80 | opcode];
    if (length < 126) {
      header.add(0x80 | length);
    } else if (length <= 0xFFFF) {
      header
        ..add(0x80 | 126)
        ..add((length >> 8) & 0xFF)
        ..add(length & 0xFF);
    } else {
      header.add(0x80 | 127);
      for (var shift = 56; shift >= 0; shift -= 8) {
        header.add((length >> shift) & 0xFF);
      }
    }
    header.addAll(mask);
    final masked = Uint8List(length);
    for (var i = 0; i < length; i++) {
      masked[i] = payload[i] ^ mask[i % 4];
    }
    return Uint8List.fromList(<int>[...header, ...masked]);
  }

  static Uint8List _closePayload(int code, String? reason) {
    final reasonBytes = reason == null ? const <int>[] : utf8.encode(reason);
    return Uint8List.fromList(<int>[
      (code >> 8) & 0xFF,
      code & 0xFF,
      ...reasonBytes,
    ]);
  }
}

/// Incremental WebSocket frame parser for the socket's byte stream. Handles
/// fragmentation (continuation frames reassemble into one message) and both
/// masked and unmasked frames. A claimed length above the cap is a protocol
/// error — the parser refuses to buffer unbounded attacker bytes.
class _FrameParser {
  static const int _maxFrameBytes = 32 * 1024 * 1024;

  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int? _fragmentOpcode;
  final BytesBuilder _fragmentData = BytesBuilder(copy: false);

  void add(List<int> data, void Function(_Frame) onFrame) {
    _buffer.add(data);
    _drain(onFrame);
  }

  void _drain(void Function(_Frame) onFrame) {
    while (true) {
      final bytes = _buffer.takeBytes();
      if (bytes.length < 2) {
        _buffer.add(bytes);
        return;
      }
      final fin = bytes[0] & 0x80 != 0;
      final opcode = bytes[0] & 0x0F;
      final masked = bytes[1] & 0x80 != 0;
      var length = bytes[1] & 0x7F;
      var offset = 2;
      if (length == 126) {
        if (bytes.length < 4) {
          _buffer.add(bytes);
          return;
        }
        length = (bytes[2] << 8) | bytes[3];
        offset = 4;
      } else if (length == 127) {
        if (bytes.length < 10) {
          _buffer.add(bytes);
          return;
        }
        var wide = 0;
        for (var i = 0; i < 8; i++) {
          wide = (wide << 8) | bytes[2 + i];
        }
        length = wide;
        offset = 10;
      }
      if (length > _maxFrameBytes) {
        throw PaseoTransportError('WebSocket frame too large ($length bytes)');
      }
      final maskLength = masked ? 4 : 0;
      if (bytes.length < offset + maskLength + length) {
        _buffer.add(bytes);
        return;
      }
      final payloadStart = offset + maskLength;
      final payload = Uint8List.fromList(
        bytes.sublist(payloadStart, payloadStart + length),
      );
      if (masked) {
        for (var i = 0; i < payload.length; i++) {
          payload[i] ^= bytes[offset + (i % 4)];
        }
      }
      final rest = bytes.sublist(payloadStart + length);
      _buffer.add(rest);

      if (opcode == 0x0) {
        // Continuation: append to the in-flight fragmented message.
        _fragmentData.add(payload);
        if (fin) {
          final assembled = _Frame(
            _fragmentOpcode ?? 0x2,
            _fragmentData.takeBytes(),
          );
          _fragmentOpcode = null;
          onFrame(assembled);
        }
      } else if ((opcode == 0x1 || opcode == 0x2) && !fin) {
        _fragmentOpcode = opcode;
        _fragmentData.add(payload);
      } else {
        onFrame(_Frame(opcode, payload));
      }
    }
  }
}

class _Frame {
  const _Frame(this.opcode, this.payload);
  final int opcode;
  final Uint8List payload;
}
