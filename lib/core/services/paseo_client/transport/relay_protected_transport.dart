import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../crypto/noise_nk.dart';
import '../crypto/protected_records.dart';
import 'daemon_endpoints.dart';
import 'paseo_transport.dart';

/// Close codes for the protected relay channel, ported from
/// `ref/paseo/packages/relay/src/secure-channel.ts` (browser-safe 4000–4999
/// for client-initiated failures; 1008 when the daemon demands protected
/// mode and the client still speaks plaintext).
const int protectedModeRequiredCloseCode = 1008;
const String protectedModeRequiredCloseReason =
    'protected endpoint security required';

/// The Noise handshake failed; the channel is closed with this code.
const int protectedHandshakeFailedCloseCode = 4002;

/// A protected record failed to decode (auth or framing); the channel is
/// closed with this code.
const int protectedRecordFailedCloseCode = 4003;

/// Prologue for the Noise_NK handshake both sides mix in
/// (`"paseo-relay-e2ee/1"`, `secure-channel.ts`).
final Uint8List relayNoisePrologue = Uint8List.fromList(
  utf8.encode('paseo-relay-e2ee/1'),
);

/// Security negotiation outcome for one relay connection.
///
/// The relay itself never sees which mode was negotiated; the daemon learns
/// it from the first Noise message existing at all, and a daemon in
/// `requireProtectedSecurity` mode closes plaintext clients with
/// [protectedModeRequiredCloseCode]. [minimumSecurityMode] comes from the
/// pairing offer: when it pins `"protected"`, this client must refuse to
/// fall back to plaintext ever (the offer is the pin).
enum RelaySecurityMode {
  /// Unprotected: frames cross the relay in cleartext.
  plaintext,

  /// Protected: Noise_NK handshake, then authenticated records
  /// ([encodeProtectedRecord] / [decodeProtectedRecord]).
  protectedMode,
}

/// Decides the security mode for a relay connection from its offer.
///
/// - Offer pins `protected` → [RelaySecurityMode.protectedMode], no fallback.
/// - Otherwise the caller negotiates: a daemon that requires protected mode
///   announces it by closing plaintext with
///   [protectedModeRequiredCloseCode]; the connection layer then retries
///   through this wrapper. Until that retry path exists, [negotiate] is the
///   single decision point and the wrapper below refuses plaintext when the
///   offer pins protected.
RelaySecurityMode negotiateRelaySecurityMode(ConnectionOffer offer) =>
    offer.requiresProtected
    ? RelaySecurityMode.protectedMode
    : RelaySecurityMode.plaintext;

/// A [PaseoTransport] that runs the Noise_NK protected handshake over an
/// inner relay socket and then carries application frames as authenticated
/// protected records.
///
/// **Status: skeleton.** The negotiation decision ([negotiateRelaySecurityMode])
/// is final; the handshake is not wired yet, for one concrete reason: the
/// reference initiator writes its ephemeral message synchronously, and this
/// package's `NoiseHandshake` also takes a *synchronous* key-pair generator,
/// while `CryptographyX25519.generateKeyPair()` is async (the `cryptography`
/// backend has no synchronous `newKeyPair`). A synchronous X25519 key
/// generation needs a seed-based derivation (generate the seed with a secure
/// RNG, derive the pair from it synchronously — `keyPairFromSecret` already
/// does the derivation half). Until that lands, [connect] throws
/// [UnsupportedError] rather than pretending: a silent plaintext fallback
/// would defeat the pin the offer may carry. TODO(p1-relay-e2ee): wire
/// `connect` once the synchronous seed path exists in `crypto/`.
class RelayProtectedTransport implements PaseoTransport {
  RelayProtectedTransport._(
    this._inner,
    this._sendCipher,
    this._receiveCipher,
  ) {
    _pumpInner();
  }

  /// Wraps [inner] for a protected session whose transport ciphers are
  /// already split — the construction the handshake completes with, once it
  /// lands. The constructor is private on purpose: nothing outside this
  /// library may fabricate a protected transport without the handshake.
  static RelayProtectedTransport _established(
    PaseoTransport inner,
    CipherState sendCipher,
    CipherState receiveCipher,
  ) => RelayProtectedTransport._(inner, sendCipher, receiveCipher);

  /// Connects through [inner] (already dialed to the relay socket) using the
  /// daemon static key from [offer].
  ///
  /// Throws [UnsupportedError] until the synchronous ephemeral-key path
  /// exists (see the class doc). The negotiation helper
  /// [negotiateRelaySecurityMode] is the part that is ready today.
  static Future<RelayProtectedTransport> connect(
    PaseoTransport inner,
    ConnectionOffer offer,
  ) async {
    // Referenced so the established constructor stays reachable from the
    // future handshake body; the throw below is the honest current state.
    RelayProtectedTransport._established(inner, CipherState(), CipherState());
    throw UnsupportedError(
      'Relay protected handshake is not wired yet (task-5 skeleton): '
      'crypto/ lacks a synchronous X25519 key-generation path.',
    );
  }

  final PaseoTransport _inner;
  final CipherState _sendCipher;
  final CipherState _receiveCipher;

  final StreamController<PaseoFrame> _outgoing = StreamController<PaseoFrame>();
  StreamSubscription<PaseoFrame>? _innerSubscription;
  bool _closed = false;

  @override
  Stream<PaseoFrame> get messages => _outgoing.stream;

  @override
  bool get isClosed => _closed || _inner.isClosed;

  @override
  int? get closeCode => _inner.closeCode;

  @override
  String? get closeReason => _inner.closeReason;

  @override
  Future<void> sendText(String text) async {
    _throwIfClosed();
    final record = encodeProtectedRecord(
      FrameKind.text,
      Uint8List.fromList(utf8.encode(text)),
      _sendCipher,
    );
    await _inner.sendBinary(record);
  }

  @override
  Future<void> sendBinary(Uint8List data) async {
    _throwIfClosed();
    final record = encodeProtectedRecord(FrameKind.binary, data, _sendCipher);
    await _inner.sendBinary(record);
  }

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    if (_closed) return;
    _closed = true;
    await _innerSubscription?.cancel();
    // Fire-and-forget: StreamController.close()'s future completes only
    // once the listener consumes the done event, which may wait for this
    // close() to return first.
    if (!_outgoing.isClosed) _outgoing.close().catchError((_) {});
    await _inner.close(code, reason);
  }

  /// Pumps decoded inner frames into [messages]. Wired by the handshake
  /// completion path; an authentication or framing failure closes with
  /// [protectedRecordFailedCloseCode] and surfaces nothing partial.
  void _pumpInner() {
    _innerSubscription = _inner.messages.listen(
      (frame) {
        if (frame.data == null) {
          unawaited(
            close(
              protectedRecordFailedCloseCode,
              'protected channel received a non-record frame',
            ),
          );
          return;
        }
        try {
          final decoded = decodeProtectedRecord(frame.data!, _receiveCipher);
          _outgoing.add(
            decoded.kind == FrameKind.text
                ? PaseoFrame.text(utf8.decode(decoded.data))
                : PaseoFrame.binary(decoded.data),
          );
        } on NoiseProtocolError catch (e) {
          unawaited(
            close(
              protectedRecordFailedCloseCode,
              'protected record failed: $e',
            ),
          );
        }
      },
      onError: (Object error) {
        if (!_outgoing.isClosed) _outgoing.addError(error);
      },
      onDone: () {
        if (!_outgoing.isClosed) _outgoing.close().catchError((_) {});
      },
    );
  }

  void _throwIfClosed() {
    if (isClosed) throw StateError('Relay protected transport is closed');
  }
}
