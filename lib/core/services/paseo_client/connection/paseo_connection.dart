/// Connection orchestrator: hello handshake, server_info gate, liveness,
/// reconnect scheduling, inbound routing (pure Dart).
///
/// Lifecycle (p1-protocol-notes §1/§2/§5):
///
/// 1. `connect()` dials via the transport factory and sends `hello` as the
///    first frame (15 s handshake deadline).
/// 2. `server_info` arrival runs the [ServerRequirements] gate for the
///    connection's [PaseoTransportKind]: satisfied → `connected` state,
///    owned subscriptions restored, liveness probing started; missing →
///    `needsUpgrade` state carrying the missing features (terminal — no
///    reconnect, no silent degradation).
/// 3. `hello.rejected` (any reason) is terminal: state `rejected`, socket
///    closed, pending RPCs rejected, no reconnect.
/// 4. Socket close schedules a reconnect with exponential backoff, except
///    for the no-reconnect close codes (4002/4003/4401) and manual closes.
/// 5. Liveness death (2 consecutive missed probes, or the foreground
///    double-window check) tears the socket down and routes through the
///    same reconnect path. Any inbound frame records liveness.
///
/// Inbound routing order: every wire frame first passes the `0x31`
/// envelope assembler (`../frame/frame_transport.dart`); a completed
/// logical frame then routes by kind. Text: WS-level frames
/// (`ping`→`pong` reply, `hello.rejected`) handled here; session frames
/// first offered to the RPC correlator, then to owned subscriptions
/// (`owns`), then to [onPushMessage] for state-layer consumers. Binary:
/// demuxed by opcode (`../frame/binary_demux.dart`) — plugin events go
/// to their owned subscription, every other domain (and unknown
/// opcodes) to [onBinaryFrame] for consumers that register one.
///
/// Transport seam: `../transport/paseo_transport.dart` — a message-oriented
/// channel (`messages` stream of [PaseoFrame], `sendText`/`sendBinary`,
/// `close`, `closeCode`). The orchestrator never dials directly; the
/// factory produces a fresh transport per attempt so reconnects do not
/// fight a half-dead channel.

library;

// Injection parameter names intentionally omit the private-field prefix
// (same convention as HarnessConnectionProvider / SyncProvider).
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../frame/binary_demux.dart';
import '../frame/frame_transport.dart';
import '../rpc/rpc_correlator.dart';
import '../rpc/rpc_errors.dart';
import '../rpc/request_id.dart';
import '../server_requirements.dart';
import '../transport/paseo_transport.dart';
import 'hello.dart';
import 'liveness.dart';
import 'owned_subscriptions.dart';
import 'reconnect_policy.dart';
import 'server_info.dart';

/// Handshake deadline: hello → server_info (`DEFAULT_CONNECT_TIMEOUT_MS`).
const Duration kConnectTimeout = Duration(seconds: 15);

/// Connection lifecycle states.
enum PaseoConnectionState {
  /// No attempt running.
  disconnected,

  /// Socket open, hello sent, awaiting server_info (or rejection).
  connecting,

  /// Handshake passed the requirements gate; subscriptions live.
  connected,

  /// server_info arrived but required features are missing. Terminal for
  /// this attempt; the host must be upgraded. No reconnect is scheduled.
  needsUpgrade,

  /// The daemon rejected the hello (or the close code forbids reconnect).
  /// Terminal; surface [PaseoConnection.rejection] / close info to the user.
  rejected,

  /// Waiting out the backoff delay before the next attempt.
  reconnecting,
}

/// Host hooks for the orchestrator's fatal/soft failure reports.
abstract interface class PaseoConnectionHost {
  /// Reports a non-fatal failure (observer error, malformed frame, ...).
  /// Implementations must not throw.
  void failed(Object error);
}

/// The connection orchestrator. One instance serves one host endpoint for
/// the app lifetime; call [connect] to start and [close] to stop for good.
class PaseoConnection implements OwnedSubscriptionsHost {
  PaseoConnection({
    required PaseoTransport Function() transportFactory,
    required this.kind,
    required String clientId,
    this.clientType = PaseoClientType.mobile,
    this.auth,
    this.appVersion,
    this.clientInfo,
    this.capabilities,
    PaseoConnectionHost? host,
    RequestIdGenerator? requestIdGenerator,
    LivenessConfig liveness = LivenessConfig.defaults,
    Duration connectTimeout = kConnectTimeout,
    void Function(Map<String, dynamic> message)? onPushMessage,
    void Function(Uint8List payload)? onBinaryFrame,
    Timer Function(Duration, void Function())? timerFactory,
    DateTime Function()? now,
  }) : _transportFactory = transportFactory,
       _clientId = clientId,
       _host = host,
       _requestIds = requestIdGenerator ?? RequestIdGenerator(),
       _livenessConfig = liveness,
       _connectTimeout = connectTimeout,
       onPushMessage = onPushMessage,
       _onBinaryFrame = onBinaryFrame,
       _timerFactory = timerFactory ?? _defaultTimer,
       _now = now ?? DateTime.now {
    _correlator = RpcCorrelator(
      requestIdGenerator: _requestIds,
      serverId: () => _serverInfo?.serverId,
      timerFactory: _timerFactory,
    );
    owned = OwnedSubscriptions(this);
    _liveness = LivenessMonitor(
      sendPing: _sendPing,
      onDead: _onLivenessDead,
      constants: _livenessConfig,
      now: _now,
      timerFactory: _timerFactory,
    );
    _foreground = ForegroundLivenessCheck(
      onVerdict: _onForegroundVerdict,
      constants: _livenessConfig,
      now: _now,
      timerFactory: _timerFactory,
    );
  }

  final PaseoTransport Function() _transportFactory;

  /// Transport path kind for the requirements gate.
  final PaseoTransportKind kind;

  /// Session identifier sent in every hello.
  final String _clientId;

  /// Client kind sent in every hello.
  final PaseoClientType clientType;

  /// Auth sent in every hello (null = omit the field).
  final PaseoHelloAuth? auth;

  final String? appVersion;
  final PaseoClientInfo? clientInfo;
  final Map<String, dynamic>? capabilities;

  final PaseoConnectionHost? _host;
  final RequestIdGenerator _requestIds;
  final LivenessConfig _livenessConfig;
  final Duration _connectTimeout;

  /// The push-message sink. The constructor value is the initial sink;
  /// state-layer owners rebind it once the typed api facade exists,
  /// because `PaseoApi.handlePushMessage` cannot be named before the
  /// connection it wraps. One owner at a time: writing replaces the
  /// previous sink outright.
  void Function(Map<String, dynamic> message)? onPushMessage;

  final void Function(Uint8List payload)? _onBinaryFrame;
  final Timer Function(Duration, void Function()) _timerFactory;
  final DateTime Function() _now;

  late final RpcCorrelator _correlator;

  /// The owned-subscriptions registry driven by this connection.
  late final OwnedSubscriptions owned;

  late final LivenessMonitor _liveness;
  late final ForegroundLivenessCheck _foreground;

  final ReconnectPolicy _reconnectPolicy = ReconnectPolicy();

  final StreamController<PaseoConnectionState> _stateController =
      StreamController<PaseoConnectionState>.broadcast();

  PaseoConnectionState _state = PaseoConnectionState.disconnected;
  PaseoServerInfo? _serverInfo;
  HelloRejected? _rejection;
  List<String> _missingFeatures = const <String>[];

  PaseoTransport? _transport;
  StreamSubscription<PaseoFrame>? _transportSub;

  /// Receive-side `0x31` envelope assembler for the current attempt.
  /// Recreated per attempt (chunk state must not cross sockets);
  /// `enabled` follows `server_info.features.binaryChunkingV1` once
  /// negotiated (see [ServerRequirements.binaryChunkingV1]).
  FrameTransportAssembler _frameAssembler = FrameTransportAssembler();
  Timer? _connectTimer;
  Timer? _reconnectTimer;
  bool _manuallyClosed = false;
  bool _disposed = false;

  /// Current lifecycle state.
  PaseoConnectionState get state => _state;

  /// State transitions (broadcast).
  Stream<PaseoConnectionState> get states => _stateController.stream;

  /// The accepted `server_info` payload, once connected.
  PaseoServerInfo? get serverInfo => _serverInfo;

  /// The terminal hello rejection, when state is `rejected` via a
  /// `hello.rejected` frame.
  HelloRejected? get rejection => _rejection;

  /// Missing required features, when state is `needsUpgrade`.
  List<String> get missingFeatures => _missingFeatures;

  /// The RPC correlator (session-layer seam).
  RpcCorrelator get rpc => _correlator;

  /// Starts connecting (idempotent while an attempt is alive or scheduled).
  void connect() {
    if (_disposed || _manuallyClosed) return;
    if (_state == PaseoConnectionState.connecting ||
        _state == PaseoConnectionState.connected ||
        _state == PaseoConnectionState.reconnecting) {
      return;
    }
    _manuallyClosed = false;
    _startAttempt();
  }

  /// Stops for good. Mirrors the daemon-client `close()` order
  /// (daemon-client-core.ts:2132): stop reconnects, dispose the transport
  /// first, then reject pending waiters, then tear down owned
  /// subscriptions. `release()` on a disconnected socket completes without
  /// sending (the daemon-client release checks `isConnected` first), so
  /// owned teardown after transport disposal never pretends a release
  /// round-trip succeeded. No reconnect afterwards.
  Future<void> close() async {
    _manuallyClosed = true;
    _disposed = true;
    _connectTimer?.cancel();
    _reconnectTimer?.cancel();
    _liveness.stop();
    _foreground.cancel();
    final transport = _transport;
    _transport = null;
    await _transportSub?.cancel();
    _transportSub = null;
    if (transport != null && !transport.isClosed) {
      await transport.close();
    }
    _setState(PaseoConnectionState.disconnected);
    _correlator.rejectAllPending();
    await owned.close();
    await _stateController.close();
  }

  /// Sends a session request and waits for its correlated response.
  ///
  /// Thin convenience over [RpcCorrelator.sendCorrelated]: wraps [message]
  /// in the `{"type":"session","message":{...}}` envelope and hands it to
  /// the transport. The deadline covers send time (daemon-client
  /// semantics).
  Future<Map<String, dynamic>> sendRequest({
    required Map<String, dynamic> message,
    required String responseType,
    Duration? timeout,
    String? requestId,
  }) {
    final resolvedId = _requestIds.next(
      requestId ?? message['requestId'] as String?,
    );
    final wire = <String, dynamic>{...message, 'requestId': resolvedId};
    return _correlator.send<Map<String, dynamic>>(
      message: wire,
      responseType: responseType,
      requestId: resolvedId,
      timeout: timeout,
      send: (outgoing) async => _sendSessionMessage(outgoing),
    );
  }

  /// Sends a fire-and-forget session message (no `requestId` correlation).
  void sendSessionMessage(Map<String, dynamic> message) {
    _sendSessionMessage(message);
  }

  /// Routes a binary payload to its owned subscription. Called by the
  /// demux in [_routeBinaryFrame] for plugin events; frames without a
  /// subscription fall through to the [onBinaryFrame] callback.
  void receiveBinary(String subscriptionId, Uint8List payload) {
    if (owned.hasRoute(subscriptionId)) {
      owned.receiveBinary(subscriptionId, payload);
    } else {
      _onBinaryFrame?.call(payload);
    }
  }

  /// App resumed to the foreground: run the double-window liveness check
  /// (only meaningful while connected/connecting).
  void onAppForeground() {
    if (_state == PaseoConnectionState.connected ||
        _state == PaseoConnectionState.connecting) {
      _foreground.start();
    }
  }

  /// App backgrounded: cancel any foreground window (its silence would be
  /// suspension, not evidence).
  void onAppBackground() {
    _foreground.cancel();
  }

  // ---- OwnedSubscriptionsHost ----

  @override
  Future<void> release(String subscriptionId) async {
    // Real wire protocol (messages.ts SubscriptionReleaseRequestSchema /
    // SubscriptionReleaseResponseSchema): a correlated
    // `subscription.release.request {requestId, subscriptionId}` awaiting
    // `subscription.release.response {requestId, subscriptionId}`.
    // Like the daemon-client release, a dead socket completes silently —
    // the daemon already dropped the subscription with the connection.
    final transport = _transport;
    if (transport == null || transport.isClosed || _disposed) return;
    if (_state != PaseoConnectionState.connected) return;
    final attemptTransport = transport;
    try {
      await sendRequest(
        message: <String, dynamic>{
          'type': 'subscription.release.request',
          'subscriptionId': subscriptionId,
        },
        responseType: 'subscription.release.response',
      );
    } catch (error) {
      // close() rejects in-flight requests after dropping the transport;
      // that failure says nothing about a live connection and must not
      // abort teardown midway (daemon-client-core.ts release path).
      if (!identical(_transport, attemptTransport)) return;
      _host?.failed(error);
      rethrow;
    }
  }

  @override
  void failed(Object error) {
    _host?.failed(error);
  }

  // ---- attempt lifecycle ----

  void _startAttempt() {
    _rejection = null;
    _missingFeatures = const <String>[];
    _setState(PaseoConnectionState.connecting);
    final transport = _transportFactory();
    _transport = transport;
    _frameAssembler = FrameTransportAssembler();
    _transportSub = transport.messages.listen(
      (frame) => _onFrame(transport, frame),
      onError: (Object error) => _onTransportDone(transport, error: error),
      onDone: () => _onTransportDone(transport),
      cancelOnError: false,
    );
    _armConnectTimer();
    _sendHello(transport);
  }

  void _sendHello(PaseoTransport transport) {
    final hello = buildHello(
      clientId: _clientId,
      clientType: clientType,
      auth: auth,
      appVersion: appVersion,
      capabilities: capabilities,
      clientInfo: clientInfo,
    );
    unawaited(
      transport.sendText(jsonEncode(hello)).catchError((Object error) {
        _host?.failed(error);
        return null;
      }),
    );
  }

  void _armConnectTimer() {
    _connectTimer?.cancel();
    _connectTimer = _timerFactory(_connectTimeout, () {
      if (_state != PaseoConnectionState.connecting) return;
      _host?.failed(
        const PaseoConnectionLostError('No server_info within connect timeout'),
      );
      unawaited(
        _teardownSocket().then((_) {
          if (!_disposed &&
              !_manuallyClosed &&
              _state == PaseoConnectionState.connecting) {
            _scheduleReconnect();
          }
        }),
      );
    });
  }

  Future<void> _teardownSocket() async {
    _connectTimer?.cancel();
    _liveness.stop();
    _foreground.cancel();
    _reconnectTimer?.cancel();
    _correlator.rejectAllPending();
    owned.disconnected();
    final transport = _transport;
    _transport = null;
    await _transportSub?.cancel();
    _transportSub = null;
    if (transport != null && !transport.isClosed) {
      await transport.close();
    }
  }

  void _onTransportDone(PaseoTransport source, {Object? error}) {
    if (_disposed) return;
    // Identity guard: a stale stream from a replaced transport must not
    // settle the current attempt.
    if (!identical(source, _transport)) return;
    final transport = _transport;
    final code = transport?.closeCode;
    final wasRejected = _state == PaseoConnectionState.rejected;
    final wasNeedsUpgrade = _state == PaseoConnectionState.needsUpgrade;
    _connectTimer?.cancel();
    _liveness.stop();
    _foreground.cancel();
    _correlator.rejectAllPending();
    owned.disconnected();
    _transport = null;
    _transportSub = null;

    if (wasRejected || wasNeedsUpgrade) return; // terminal states stick
    if (!shouldReconnect(
      helloRejected: false,
      manuallyClosed: _manuallyClosed,
      closeCode: code,
    )) {
      if (!_manuallyClosed &&
          code != null &&
          PaseoCloseCodes.isNoReconnectCode(code)) {
        _setState(PaseoConnectionState.rejected);
      } else if (!_manuallyClosed) {
        _setState(PaseoConnectionState.disconnected);
      }
      return;
    }
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed || _manuallyClosed) return;
    final delay = _reconnectPolicy.nextDelay();
    _setState(PaseoConnectionState.reconnecting);
    _reconnectTimer?.cancel();
    _reconnectTimer = _timerFactory(delay, () {
      if (_disposed || _manuallyClosed) return;
      _startAttempt();
    });
  }

  void _rejectHello(HelloRejected rejection) {
    _rejection = rejection;
    _setState(PaseoConnectionState.rejected);
    _connectTimer?.cancel();
    _correlator.rejectAllPending();
    owned.disconnected();
    unawaited(_closeTransportOnly());
  }

  Future<void> _closeTransportOnly([int code = 1000, String? reason]) async {
    final transport = _transport;
    if (transport != null && !transport.isClosed) {
      await transport.close(code, reason);
    }
  }

  // ---- inbound ----

  void _onFrame(PaseoTransport source, PaseoFrame frame) {
    if (_disposed || !identical(source, _transport)) return;
    _liveness.recordInbound();
    _foreground.recordInbound();
    final TransportFrame? assembled;
    try {
      assembled = _frameAssembler.feed(
        frame.isText ? frame.text! : frame.data!,
      );
    } on FrameTransportProtocolError catch (error) {
      // Reference parity (daemon-client-core onProtocolError): an
      // envelope violation closes the physical socket with 4003 — the
      // byte stream can no longer be trusted, so no silent skip. 4003 is
      // a no-reconnect code, so the dead stream stays dead.
      _host?.failed(error);
      unawaited(_closeTransportOnly(4003, 'Invalid frame transport'));
      return;
    }
    if (assembled == null) return; // incomplete chunk sequence
    if (assembled is BinaryTransportFrame) {
      _routeBinaryFrame(assembled.data);
      return;
    }
    final text = (assembled as TextTransportFrame).text;
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (error) {
      _host?.failed(error);
      return;
    }
    if (decoded is! Map) return;
    final message = Map<String, dynamic>.from(decoded);
    _handleTextMessage(message);
  }

  /// Routes one assembled binary frame by opcode (demux.ts parity):
  /// plugin *events* carry their subscription id and go to the owned
  /// route; every other domain (terminal/file/plugin-output/host-route/
  /// diff) and unknown opcodes fall through to [onBinaryFrame] with the
  /// raw bytes, so consumers that register one see exactly the wire
  /// frame. A malformed diff frame is reported, not fatal — the
  /// reference client demuxes per-frame and skips what it cannot read.
  void _routeBinaryFrame(Uint8List data) {
    final BinaryFrame? decoded;
    try {
      decoded = decodeBinaryFrame(data);
    } on InvalidDiffFrameError catch (error) {
      _host?.failed(error);
      return;
    }
    if (decoded is PluginEventFrame) {
      receiveBinary(decoded.subscriptionId, decoded.payload);
      return;
    }
    _onBinaryFrame?.call(data);
  }

  void _handleTextMessage(Map<String, dynamic> message) {
    final type = message['type'];
    if (type == 'ping') {
      // WS-level liveness probe from the daemon: answer with pong.
      final transport = _transport;
      if (transport != null && !transport.isClosed) {
        unawaited(
          transport
              .sendText(jsonEncode(<String, dynamic>{'type': 'pong'}))
              .catchError((Object e) {
                _host?.failed(e);
                return null;
              }),
        );
      }
      return;
    }
    if (type == 'hello.rejected') {
      final rejection = HelloRejected.tryParse(message);
      if (rejection != null) _rejectHello(rejection);
      return;
    }
    if (type == 'session') {
      final inner = message['message'];
      if (inner is Map) {
        _handleSessionMessage(Map<String, dynamic>.from(inner));
      }
      return;
    }
    // Bare session message (some transports deliver inner frames directly).
    _handleSessionMessage(message);
  }

  void _handleSessionMessage(Map<String, dynamic> message) {
    // Handshake signal first. This also protects against a stale
    // `{type:status}` frame arriving after the gate already settled.
    final serverInfo = PaseoServerInfo.tryParseMessage(message);
    if (serverInfo != null) {
      if (_state == PaseoConnectionState.connecting) {
        _onServerInfo(serverInfo);
      }
      return;
    }
    if (_correlator.handleMessage(message)) return;
    if (owned.owns(message)) {
      owned.receive(message);
      return;
    }
    onPushMessage?.call(message);
  }

  void _onServerInfo(PaseoServerInfo info) {
    _connectTimer?.cancel();
    _serverInfo = info;
    final result = ServerRequirements.evaluate(info.features, kind);
    if (!result.satisfied) {
      _missingFeatures = result.missingFeatures;
      _setState(PaseoConnectionState.needsUpgrade);
      _correlator.rejectAllPending();
      unawaited(_closeTransportOnly());
      return;
    }
    _reconnectPolicy.reset();
    // Envelope negotiation (daemon-client-core applyServerFrameNegotiation):
    // the daemon advertises chunking support in server_info; we never
    // declare binary_chunking_v1 in hello, so it never chunk-sends to us,
    // but the receive path honours the flag exactly like the reference.
    _frameAssembler.enabled =
        info.features[ServerRequirements.binaryChunkingV1] == true;
    _setState(PaseoConnectionState.connected);
    owned.restore();
    _liveness.start();
  }

  // ---- liveness ----

  void _sendPing() {
    final transport = _transport;
    if (transport == null || transport.isClosed) return;
    unawaited(
      transport
          .sendText(jsonEncode(<String, dynamic>{'type': 'ping'}))
          .catchError((Object e) {
            _host?.failed(e);
            return null;
          }),
    );
  }

  void _onLivenessDead() {
    if (_disposed) return;
    _host?.failed(const PaseoConnectionLostError('Liveness probe failed'));
    // _teardownSocket rejects pending RPCs and disconnects owned routes,
    // then the backoff policy schedules the next attempt.
    unawaited(
      _teardownSocket().then((_) {
        if (!_disposed && !_manuallyClosed) _scheduleReconnect();
      }),
    );
  }

  void _onForegroundVerdict(LivenessVerdict verdict) {
    if (verdict == LivenessVerdict.dead) _onLivenessDead();
  }

  // ---- send helpers ----

  void _sendSessionMessage(Map<String, dynamic> message) {
    final transport = _transport;
    if (transport == null || transport.isClosed) {
      throw const PaseoConnectionLostError();
    }
    final envelope = <String, dynamic>{'type': 'session', 'message': message};
    unawaited(
      transport.sendText(jsonEncode(envelope)).catchError((Object error) {
        _host?.failed(error);
        return null;
      }),
    );
  }

  void _setState(PaseoConnectionState next) {
    if (_state == next) return;
    _state = next;
    if (!_stateController.isClosed) _stateController.add(next);
  }

  static Timer _defaultTimer(Duration duration, void Function() callback) {
    return Timer(duration, callback);
  }
}
