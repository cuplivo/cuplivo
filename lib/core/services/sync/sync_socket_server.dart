part of 'sync_server.dart';

/// A peer may have one pending mutation. The listener owns the write queue
/// shared with HTTP file uploads and revoke. Never hold it between frames.
class _SessionChannel {
  _SessionChannel(this.server, this.peer, this.socket, this.enqueue);

  final SyncServer server;
  final String peer;
  final WebSocket socket;
  final void Function(Future<void> Function()) enqueue;
  int _next = 0;
  int _externalBeats = 0;
  SyncAdmission? _active;
  SyncHello? _hello;
  Timer? _idle;
  bool _closed = false;

  void start() {
    socket.pingInterval = kSyncPingDeadline;
    _idle = Timer(server._deadlineFor(SyncFrame.path), close);
    socket.listen(_receive, onError: (Object _) => close(), onDone: close);
  }

  void beginExternalBeat() {
    if (_closed) return;
    _externalBeats++;
    _idle?.cancel();
    _idle = null;
  }

  void endExternalBeat() {
    if (_closed) return;
    if (_externalBeats > 0) _externalBeats--;
    if (_externalBeats == 0 && _active == null && _next > 0) {
      _armIdle();
    }
  }

  void _armIdle() {
    _idle?.cancel();
    _idle = Timer(server._sessionIdleWindow, close);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _idle?.cancel();
    _idle = null;
    _active?.lose();
    if (server._channels[peer] == this) server._channels.remove(peer);
    socket.close().ignore();
    final hello = _hello;
    if (hello != null && server._server != null) {
      server.onDisconnect?.call(hello);
    }
  }

  void _receive(dynamic data) {
    if (_closed) return;
    _idle?.cancel();
    _idle = null;
    try {
      if (_active != null) return close();
      final frame = SyncFrame.decode(data);
      final hello = frame.operation == SyncOperation.hello;
      if (frame.status != 0 ||
          frame.sequence != _next ||
          hello != (_next == 0)) {
        return close();
      }
      final admission = SyncAdmission(
        budget: server._deadlineFor(hello ? SyncFrame.path : '/sync/subtrees'),
      );
      _active = admission;
      enqueue(() => _run(frame, admission));
    } catch (_) {
      close();
    }
  }

  Future<void> _run(SyncFrame frame, SyncAdmission admission) async {
    if (_closed) return;
    try {
      final SyncFrame reply;
      try {
        reply = await admission.io(() => _dispatch(frame, admission));
      } on SyncAdmissionLost {
        _reject(frame, HttpStatus.gatewayTimeout, 'timeout');
        return;
      } on SyncRequestRefusal catch (error) {
        _reject(frame, error.statusCode, error.error);
        return;
      } catch (_) {
        _reject(frame, HttpStatus.internalServerError, 'session_error');
        return;
      }
      if (_closed) return;
      _active = null;
      _next++;
      socket.add(reply.encode());
      if (reply.status != HttpStatus.ok ||
          frame.operation == SyncOperation.fetch) {
        close();
      } else if (_externalBeats == 0) {
        _armIdle();
      }
    } catch (_) {
      // Socket and encoding errors must never break the shared write queue.
      close();
    }
  }

  void _reject(SyncFrame frame, int status, String error) {
    if (!_closed) socket.add(frame.reply(status, {'error': error}).encode());
    close();
  }

  Future<SyncFrame> _dispatch(SyncFrame frame, SyncAdmission admission) async {
    final handler = server.handler;
    switch (frame.operation) {
      case SyncOperation.hello:
        final hello = _hello = SyncHello.fromJson(frame.body);
        final answer = await handler.handleHello(
          peer,
          hello,
          admission: admission,
        );
        if (answer is SyncHelloRefusal) {
          _hello = null;
          return frame.reply(HttpStatus.conflict, answer.toJson());
        }
        return frame.reply(HttpStatus.ok, (answer as SyncHello).toJson());
      case SyncOperation.push:
        final ack = await handler.handleApplySubtrees(
          peer,
          SyncDeltaBatch.fromJson(frame.body),
          admission: admission,
        );
        return frame.reply(HttpStatus.ok, ack.toJson());
      case SyncOperation.fetch:
        final batch = await handler.handleFetchSubtrees(
          peer,
          SyncFetchRequest.fromJson(frame.body),
          admission: admission,
        );
        return frame.reply(HttpStatus.ok, batch.toJson());
    }
  }
}
