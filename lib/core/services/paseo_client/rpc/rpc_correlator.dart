/// RPC correlation layer (pure Dart).
///
/// Dart port of the daemon-client `sendRequest` / `sendCorrelatedRequest`
/// waiter pair (daemon-client-core.ts, p1-protocol-notes §4/§9):
///
/// - A pending waiter matches either a response of the expected `type`
///   whose `payload.requestId` equals the request id, or an `rpc_error`
///   whose `payload.requestId` equals it. `rpc_error` maps to a typed
///   [PaseoRpcError].
/// - The deadline runs from registration (i.e. it covers send/queue time),
///   defaulting to 60 s ([defaultRpcTimeout]) with per-request overrides
///   ([RpcTimeouts] categories) — e.g. sending an agent message waits
///   150 s (`SEND_AGENT_MESSAGE_TIMEOUT_MS`).
/// - On disconnect, every pending waiter is rejected with
///   [PaseoConnectionLostError]; a waiter whose send already failed is
///   settled by that send error instead.
/// - Push messages (no waiter matches) return `false` from [handleMessage]
///   so the caller can route them into state/subscription handling.

library;

import 'dart:async';

import 'rpc_errors.dart';
import 'request_id.dart';

/// Default session RPC timeout (60 s; `DEFAULT_SESSION_RPC_TIMEOUT_MS`).
const Duration defaultRpcTimeout = Duration(seconds: 60);

/// Category timeouts mirroring the daemon-client constants. Callers pass
/// the category duration as the per-request timeout; the correlator itself
/// only needs plain [Duration]s.
abstract final class RpcTimeouts {
  /// Default for ordinary requests.
  static const Duration standard = defaultRpcTimeout;

  /// Sending a message to an agent (`SEND_AGENT_MESSAGE_TIMEOUT_MS`): the
  /// daemon may wait up to 120 s for a run to start.
  static const Duration sendAgentMessage = Duration(seconds: 150);

  /// Recent provider sessions (`RECENT_PROVIDER_SESSIONS_TIMEOUT_MS`):
  /// the daemon allows 90 s per provider.
  static const Duration recentProviderSessions = Duration(seconds: 100);

  /// Push-token revocation acknowledgement.
  static const Duration pushTokenRevocation = Duration(seconds: 2);
}

/// A selector extracts a value from a decoded response message, returning
/// null when the message is not the awaited response.
typedef RpcSelector<T> = T? Function(Map<String, dynamic> message);

/// Extracts `payload.requestId` from a decoded session message.
String? payloadRequestId(Map<String, dynamic> message) {
  final payload = message['payload'];
  if (payload is Map) {
    final requestId = payload['requestId'];
    if (requestId is String) return requestId;
  }
  return null;
}

/// Builds the standard correlated selector: the message `type` must equal
/// [responseType] and `payload.requestId` must equal [requestId]; the
/// payload map is the result.
RpcSelector<Map<String, dynamic>> correlatedPayloadSelector({
  required String responseType,
  required String requestId,
}) {
  return (message) {
    if (message['type'] != responseType) return null;
    if (payloadRequestId(message) != requestId) return null;
    final payload = message['payload'];
    if (payload is! Map) return null;
    return Map<String, dynamic>.from(payload);
  };
}

/// One in-flight request.
class _PendingRequest {
  _PendingRequest({
    required this.requestId,
    required this.requestType,
    required this.timeout,
    required this.selector,
    required this.completer,
  });

  final String requestId;
  final String requestType;
  final Duration timeout;
  final RpcSelector<Object?> selector;
  final Completer<Object?> completer;
  Timer? timer;
  bool settled = false;
}

/// Correlates outbound requests with inbound responses/errors.
///
/// Typical wiring in the connection layer:
///
/// ```dart
/// final future = correlator.send(
///   message: {'type': 'fetch_agents_request', 'requestId': id, ...},
///   responseType: 'fetch_agents_response',
/// );
/// // inbound session message:
/// if (!correlator.handleMessage(msg) && owned.owns(msg)) owned.receive(msg);
/// // on disconnect:
/// correlator.rejectAllPending();
/// ```
class RpcCorrelator {
  RpcCorrelator({
    RequestIdGenerator? requestIdGenerator,
    String? Function()? serverId,
    Timer Function(Duration, void Function())? timerFactory,
  }) : _requestIds = requestIdGenerator ?? RequestIdGenerator(),
       // ignore: prefer_initializing_formals
       _serverId = serverId,
       _timerFactory = timerFactory ?? _defaultTimer;

  final RequestIdGenerator _requestIds;
  final String? Function()? _serverId;
  final Timer Function(Duration, void Function()) _timerFactory;

  final Map<String, _PendingRequest> _pending = <String, _PendingRequest>{};

  /// Number of in-flight requests (tests/diagnostics).
  int get pendingCount => _pending.length;

  /// Sends [message] (a request map, which must carry `requestId` — add it
  /// via the caller's map or pass [requestId]) through [send], then waits
  /// for the correlated response.
  ///
  /// [send] performs the actual wire write; it may throw (e.g. socket
  /// closed), in which case the waiter is cancelled with that error.
  /// [select] customises response extraction; when omitted, the standard
  /// type+requestId payload selector is used. [timeout] defaults to
  /// [defaultRpcTimeout].
  Future<T> send<T>({
    required Map<String, dynamic> message,
    required String responseType,
    String? requestId,
    Duration? timeout,
    RpcSelector<T>? select,
    required Future<void> Function(Map<String, dynamic> message) send,
  }) async {
    final resolved = _requestIds.next(
      requestId ?? message['requestId'] as String?,
    );
    final wire = <String, dynamic>{...message, 'requestId': resolved};
    final requestType = wire['type'] as String? ?? '';

    final effectiveSelect =
        select ?? _payloadSelector<T>(responseType, resolved);
    final completer = Completer<Object?>();
    final pending = _PendingRequest(
      requestId: resolved,
      requestType: requestType,
      timeout: timeout ?? defaultRpcTimeout,
      selector: (msg) => effectiveSelect(msg),
      completer: completer,
    );
    pending.timer = _timerFactory(pending.timeout, () => _onTimeout(pending));
    _pending[resolved] = pending;

    try {
      await send(wire);
    } catch (error) {
      _settleWithError(pending, error);
      // The completer now holds the send error; await it below to surface
      // it (avoids an unhandled async error racing the send failure).
    }
    final result = await completer.future;
    if (result is T) return result;
    if (result == null && null is T) return result as T;
    throw StateError(
      'RPC $resolved (${pending.requestType}) settled with '
      '${result.runtimeType}, expected $T',
    );
  }

  /// Convenience used by call sites that already built the request map
  /// (including its `requestId`): resolves the id from the map, sends via
  /// [sendRaw], and awaits the correlated response payload.
  Future<Map<String, dynamic>> sendCorrelated({
    required Map<String, dynamic> message,
    required String responseType,
    Duration? timeout,
    required Future<void> Function(Map<String, dynamic> message) sendRaw,
  }) {
    final requestId = message['requestId'] as String?;
    return send<Map<String, dynamic>>(
      message: message,
      responseType: responseType,
      requestId: requestId,
      timeout: timeout,
      send: sendRaw,
    );
  }

  /// Offers a decoded session [message] to the pending waiters.
  ///
  /// Returns true when a waiter consumed it (response or `rpc_error`).
  bool handleMessage(Map<String, dynamic> message) {
    // rpc_error settles by requestId alone.
    if (message['type'] == 'rpc_error') {
      final error = PaseoRpcError.tryParse(
        message,
        serverId: _serverId?.call(),
      );
      if (error == null) return false;
      final pending = _pending[error.requestId];
      if (pending == null || pending.settled) return false;
      _settleWithError(pending, error);
      return true;
    }
    final requestId = payloadRequestId(message);
    if (requestId == null) return false;
    final pending = _pending[requestId];
    if (pending == null || pending.settled) return false;
    Object? value;
    try {
      value = pending.selector(message);
    } catch (_) {
      return false;
    }
    if (value == null) return false;
    _settleWithValue(pending, value);
    return true;
  }

  /// Rejects every pending waiter with [PaseoConnectionLostError]
  /// (disconnect / close semantics).
  void rejectAllPending() {
    final all = _pending.values.toList();
    _pending.clear();
    for (final pending in all) {
      if (pending.settled) continue;
      pending.settled = true;
      pending.timer?.cancel();
      pending.completer.completeError(const PaseoConnectionLostError());
    }
  }

  void _onTimeout(_PendingRequest pending) {
    if (pending.settled) return;
    _pending.remove(pending.requestId);
    pending.settled = true;
    pending.completer.completeError(
      PaseoRpcTimeoutError(
        requestId: pending.requestId,
        timeout: pending.timeout,
      ),
    );
  }

  void _settleWithValue(_PendingRequest pending, Object? value) {
    if (pending.settled) return;
    pending.settled = true;
    pending.timer?.cancel();
    _pending.remove(pending.requestId);
    pending.completer.complete(value);
  }

  void _settleWithError(_PendingRequest pending, Object error) {
    if (pending.settled) return;
    pending.settled = true;
    pending.timer?.cancel();
    _pending.remove(pending.requestId);
    pending.completer.completeError(error);
  }

  /// Default selector: payload cast to [T]. A payload that is not a [T]
  /// yields null (no match) — never a throw inside `handleMessage`.
  static RpcSelector<T> _payloadSelector<T>(
    String responseType,
    String requestId,
  ) {
    return (message) {
      final payload = correlatedPayloadSelector(
        responseType: responseType,
        requestId: requestId,
      )(message);
      if (payload == null) return null;
      if (payload is T) return payload as T;
      return null;
    };
  }

  static Timer _defaultTimer(Duration duration, void Function() callback) {
    return Timer(duration, callback);
  }
}
