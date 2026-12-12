import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'paseo_transport.dart';

/// A [PaseoTransport] over a direct `ws://` / `wss://` connection (the daemon
/// endpoint, or a relay socket before the E2EE wrapper is applied).
///
/// Backed by `dart:io`'s [WebSocket]: Cuplivo targets VM platforms only (no
/// web build), the project already speaks `dart:io` WebSocket in TTS/ASR,
/// and `web_socket_channel` is only a transitive lock entry — promoting it
/// would cost a pubspec change for no capability gain here.
class DirectWebSocketTransport implements PaseoTransport {
  DirectWebSocketTransport._(this._socket, this._description) {
    _subscription = _socket.listen(
      _onData,
      onError: (Object error) => _finish(error: error),
      onDone: _onDone,
    );
  }

  /// Connects to [url] (`ws://host:port/ws` or `wss://…`).
  ///
  /// [description] is the credential-free label used in error messages; it
  /// defaults to the URL's origin. [headers] ride the upgrade request — the
  /// daemon password, when present, is sent by the connection layer as an
  /// Authorization header, never baked into [url] by this transport.
  static Future<DirectWebSocketTransport> connect(
    String url, {
    Map<String, String>? headers,
    HttpClient? httpClient,
    String? description,
    Duration? timeout,
  }) async {
    final WebSocket socket;
    try {
      socket = await WebSocket.connect(
        url,
        headers: headers,
        customClient: httpClient,
      ).timeout(timeout ?? const Duration(seconds: 15));
    } catch (e) {
      throw PaseoTransportError(
        'Could not connect to ${description ?? _originOf(url)}',
        cause: e,
      );
    }
    return DirectWebSocketTransport._(socket, description ?? _originOf(url));
  }

  /// Wraps an already-connected socket (Unix-socket transport, tests).
  factory DirectWebSocketTransport.wrap(
    WebSocket socket, {
    String? description,
  }) => DirectWebSocketTransport._(socket, description ?? 'websocket');

  final WebSocket _socket;
  final String _description;
  final StreamController<PaseoFrame> _controller =
      StreamController<PaseoFrame>();
  late final StreamSubscription<dynamic> _subscription;

  int? _closeCode;
  String? _closeReason;
  bool _closed = false;
  Completer<void>? _doneCompleter;

  String get description => _description;

  @override
  Stream<PaseoFrame> get messages => _controller.stream;

  @override
  bool get isClosed => _closed || _socket.readyState == WebSocket.closed;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  /// Completes when the underlying socket is finished (done or errored).
  Future<void> get done => (_doneCompleter ??= Completer<void>()).future;

  @override
  Future<void> sendText(String text) async {
    _throwIfClosed();
    try {
      _socket.add(text);
    } catch (e) {
      throw PaseoTransportError('Send failed on $_description', cause: e);
    }
  }

  @override
  Future<void> sendBinary(Uint8List data) async {
    _throwIfClosed();
    try {
      _socket.add(data);
    } catch (e) {
      throw PaseoTransportError('Send failed on $_description', cause: e);
    }
  }

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    if (_closed) return;
    _closed = true;
    _closeCode ??= code;
    _closeReason ??= reason;
    try {
      await _socket.close(code, reason);
    } catch (_) {
      // The socket is going away either way; disposal below settles it.
    }
    await _subscription.cancel();
    // Fire-and-forget, matching _finish: StreamController.close()'s future
    // completes only once the listener consumes the done event, and a
    // listener may be pumping moveNext() only after close() returns.
    if (!_controller.isClosed) _controller.close().catchError((_) {});
    _finish(error: null, alreadyClosed: true);
  }

  void _onData(dynamic data) {
    if (data is String) {
      _controller.add(PaseoFrame.text(data));
    } else if (data is List<int>) {
      _controller.add(PaseoFrame.binary(Uint8List.fromList(data)));
    }
  }

  void _onDone() {
    _closeCode ??= _socket.closeCode ?? 1006;
    _closeReason ??= _socket.closeReason;
    _finish(error: null);
  }

  void _finish({Object? error, bool alreadyClosed = false}) {
    if (!alreadyClosed) {
      _closed = true;
      _closeCode ??= 1006;
      if (error != null && !_controller.isClosed) {
        _controller.addError(
          PaseoTransportError(
            'Transport to $_description failed',
            cause: error,
          ),
        );
      }
      if (!_controller.isClosed) {
        // Fire-and-forget: the listen must not leak an unhandled error if the
        // owner abandoned the stream without cancelling.
        _controller.close().catchError((_) {});
      }
    }
    final completer = _doneCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  void _throwIfClosed() {
    if (isClosed) throw StateError('Transport to $_description is closed');
  }

  static String _originOf(String url) {
    // Uri.origin only applies to http/https and throws StateError for ws(s)://;
    // build the credential-free origin by hand instead (scheme://host:port).
    try {
      final uri = Uri.parse(url);
      final host = uri.host;
      if (host.isEmpty) return 'websocket endpoint';
      final hostPart = host.contains(':') ? '[$host]' : host;
      final portPart = uri.hasPort ? ':${uri.port}' : '';
      return '${uri.scheme}://$hostPart$portPart';
    } on FormatException {
      return 'websocket endpoint';
    }
  }
}
