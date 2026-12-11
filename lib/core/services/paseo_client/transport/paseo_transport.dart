import 'dart:async';
import 'dart:typed_data';

/// The message-oriented channel every Paseo host connection reduces to:
/// text and binary frames in, text and binary frames out, a close with a
/// code and an optional reason.
///
/// Pure Dart (no Flutter import) so the whole protocol layer stays
/// unit-testable without a widget binding. Implementations: a direct
/// WebSocket ([DirectWebSocketTransport]), a Unix-socket / named-pipe
/// WebSocket ([UnixSocketTransport]), and the relay E2EE wrapper
/// ([RelayProtectedTransport], whose Noise_NK handshake is wired).
///
/// Contract for implementations:
/// - [messages] yields each received frame exactly once, in arrival order,
///   and completes after the channel closes (by either side or by error).
///   It must never yield after [closeCode] is known.
/// - Sending on a closed channel throws [StateError]; sending is otherwise
///   fire-and-forget (the returned future completes when the frame has been
///   handed to the wire).
/// - [close] is idempotent. The close [code] is the peer's code when the peer
///   closed, our own code when we initiated, and 1006 (abnormal closure)
///   when the channel died without a close frame. [closeReason] carries the
///   peer's reason string, or null.
abstract class PaseoTransport {
  /// Inbound frames, in arrival order. Completes when the channel closes.
  Stream<PaseoFrame> get messages;

  /// True once the channel is closed (or closing) and can no longer send.
  bool get isClosed;

  /// The close code once known; null while the channel is open.
  int? get closeCode;

  /// The peer's close reason, when it sent one.
  String? get closeReason;

  /// Sends one text frame.
  Future<void> sendText(String text);

  /// Sends one binary frame.
  Future<void> sendBinary(Uint8List data);

  /// Closes the channel. [code] should be 1000 (normal) unless there is a
  /// specific failure to report: the protected-relay handshake failure codes
  /// live in `relay_protected_transport.dart`.
  Future<void> close([int code = 1000, String? reason]);
}

/// One inbound frame. Exactly one of [text] / [data] is non-null: [text] for
/// a text frame, [data] for a binary frame.
class PaseoFrame {
  const PaseoFrame.text(this.text) : data = null, isText = true;
  const PaseoFrame.binary(this.data) : text = null, isText = false;

  final bool isText;
  final String? text;
  final Uint8List? data;

  @override
  String toString() => isText
      ? 'PaseoFrame.text(${text!.length} chars)'
      : 'PaseoFrame.binary(${data!.length} bytes)';
}

/// Thrown when a transport cannot be established (DNS, refused, TLS, …) or
/// dies mid-flight. [message] must never carry credentials: callers build it
/// from the sanitized description, never from the raw URL.
class PaseoTransportError implements Exception {
  PaseoTransportError(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'PaseoTransportError: $message'
      : 'PaseoTransportError: $message ($cause)';
}
