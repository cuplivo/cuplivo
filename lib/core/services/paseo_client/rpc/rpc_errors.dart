/// Typed RPC errors (pure Dart).
///
/// Wire reference: `RpcErrorMessageSchema`
/// (`ref/paseo/packages/protocol/src/messages.ts:4696`):
/// `{type:"rpc_error", payload:{requestId, requestType?, error, code?}}`.
/// The connection-lost rejection mirrors the daemon-client message
/// `"Connection lost before message could be sent"`
/// (`DaemonConnectionError`, daemon-client-core.ts).

/// An `rpc_error` response mapped to a typed error.
class PaseoRpcError implements Exception {
  const PaseoRpcError({
    required this.requestId,
    required this.error,
    this.requestType,
    this.code,
    this.serverId,
  });

  /// The `requestId` this error answers.
  final String requestId;

  /// The request `type` that failed, when the daemon included it.
  final String? requestType;

  /// The daemon's human-readable error string.
  final String error;

  /// Optional machine-readable code.
  final String? code;

  /// The daemon `serverId` the request was sent to (client-side context).
  final String? serverId;

  /// Parses a decoded `rpc_error` frame, or returns null when [message]
  /// is not one (wrong type, missing payload/requestId/error).
  static PaseoRpcError? tryParse(
    Map<String, dynamic> message, {
    String? serverId,
  }) {
    if (message['type'] != 'rpc_error') return null;
    final payload = message['payload'];
    if (payload is! Map) return null;
    final map = Map<String, dynamic>.from(payload);
    final requestId = map['requestId'];
    final error = map['error'];
    if (requestId is! String || error is! String) return null;
    final requestType = map['requestType'];
    final code = map['code'];
    return PaseoRpcError(
      requestId: requestId,
      requestType: requestType is String ? requestType : null,
      error: error,
      code: code is String ? code : null,
      serverId: serverId,
    );
  }

  @override
  String toString() =>
      'PaseoRpcError(requestId: $requestId, requestType: $requestType, '
      'code: $code, error: $error)';
}

/// A pending RPC was rejected because the connection dropped (or the
/// client was closed with requests in flight).
class PaseoConnectionLostError implements Exception {
  const PaseoConnectionLostError([
    this.message = 'Connection lost before message could be sent',
  ]);

  final String message;

  @override
  String toString() => 'PaseoConnectionLostError: $message';
}

/// A correlated RPC exceeded its deadline. The deadline covers the whole
/// round trip, including any time spent waiting to send (backpressure /
/// queue) — matching the daemon-client `sendRequest` behaviour.
class PaseoRpcTimeoutError implements Exception {
  const PaseoRpcTimeoutError({required this.requestId, required this.timeout});

  final String requestId;
  final Duration timeout;

  @override
  String toString() =>
      'PaseoRpcTimeoutError(requestId: $requestId, '
      'timeout: ${timeout.inMilliseconds}ms)';
}

library;
