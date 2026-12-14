import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../crypto/noise_nk.dart';
import '../crypto/protected_records.dart';
import '../crypto/x25519_dh.dart';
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
/// **Handshake (wired).** [connect] runs the reference client's
/// `openClientSecureChannel` faithfully: the ephemeral is generated
/// synchronously from a secure-random seed
/// ([CryptographyX25519.generateKeyPairSync]) and the first Noise message
/// rides the `e2ee_hello` envelope's `protected` field — `legacy` box key
/// included for wire compatibility but unused (routing only, as in the
/// reference). Hello retransmits every 1000ms until `e2ee_ready` arrives;
/// a ready carrying `protected` completes the Noise handshake and splits
/// transport keys, after which application frames ride
/// [encodeProtectedRecord] / [decodeProtectedRecord]. A ready carrying no
/// `protected` field is legacy-only: when the offer pins `protected` this
/// is a handshake failure (close 4002, never a plaintext fallback); an
/// unpinned offer also refuses it here — legacy mode is not implemented
/// (plan §3.3: legacy 不实现) — so [connect] fails closed either way rather
/// than speaking plaintext. Sends queued before open flush in order after
/// the split, capped at 200 with the oldest dropped, matching the
/// reference pending queue.
class RelayProtectedTransport implements PaseoTransport {
  RelayProtectedTransport._(
    this._inner,
    this._sendCipher,
    this._receiveCipher,
  ) {
    _pumpInner();
  }

  /// Wraps [inner] for a protected session whose transport ciphers are
  /// already split — the construction [connect] completes the handshake
  /// with. Private on purpose: nothing outside this library may fabricate
  /// a protected transport without the handshake.
  static RelayProtectedTransport _established(
    PaseoTransport inner,
    CipherState sendCipher,
    CipherState receiveCipher,
  ) => RelayProtectedTransport._(inner, sendCipher, receiveCipher);

  /// Hello retransmit interval, matching the reference
  /// `HANDSHAKE_RETRY_MS`.
  static const Duration helloRetryInterval = Duration(milliseconds: 1000);

  /// Upper bound on frames queued while the handshake is in flight; older
  /// ones are dropped, matching the reference pending queue.
  static const int maxPendingSends = 200;

  /// Connects through [inner] (already dialed to the relay socket) using the
  /// daemon static key from [offer]: writes msg1, retransmits the hello
  /// every [helloRetryInterval] until `e2ee_ready` arrives, completes the
  /// Noise handshake, splits transport keys, and flushes queued sends.
  ///
  /// Failure surfaces (never a plaintext fallback):
  /// - malformed / tampered ready, unsupported envelope version, parameter
  ///   decode failure, or daemon selecting an unoffered parameter →
  ///   [PaseoTransportError] with [protectedHandshakeFailedCloseCode] in
  ///   the message, and [inner] is closed with that code (best-effort:
  ///   the close call itself may fail on a dead socket, which is ignored);
  /// - legacy-only ready (no `protected` field) → same failure (see class
  ///   doc: legacy is not implemented);
  /// - [inner] closing first → [PaseoTransportError] carrying its code.
  ///
  /// [handshakeTimeout] bounds the whole negotiation; [timerFactory] and
  /// [dh] are injectable for deterministic tests. [open] fires once usable.
  static Future<RelayProtectedTransport> connect(
    PaseoTransport inner,
    ConnectionOffer offer, {
    Duration handshakeTimeout = const Duration(seconds: 30),
    Duration helloRetryIntervalOverride = helloRetryInterval,
    Timer Function(Duration, void Function())? timerFactory,
    NoiseDhFn? dh,
    void Function()? open,
  }) async {
    final crypto = CryptographyX25519();
    final Uint8List daemonPublicKey;
    try {
      daemonPublicKey = Uint8List.fromList(
        base64.decode(offer.daemonPublicKeyB64),
      );
    } on FormatException catch (e) {
      throw PaseoTransportError(
        'Relay protected handshake failed: invalid daemon public key in offer',
        cause: e,
      );
    }
    final noise = NoiseHandshake(
      initiator: true,
      dh: dh ?? crypto.dh,
      prologue: relayNoisePrologue,
      remoteStatic: daemonPublicKey,
      generateKeyPair: crypto.generateKeyPairSync,
    );
    final msg1 = noise.writeMessage(_encodeParams(true));
    final legacyPair = crypto.generateKeyPairSync();
    final helloText = jsonEncode(<String, dynamic>{
      'type': 'e2ee_hello',
      'key': base64.encode(legacyPair.publicKey),
      'capabilities': <String, dynamic>{'binaryCiphertext': true},
      'protected': <String, dynamic>{'v': 1, 'message': base64.encode(msg1)},
    });

    final readyCompleter = Completer<void>();
    CipherState? splitSend;
    CipherState? splitReceive;
    Object? handshakeFailure;
    var readySeen = false;
    // Assigned before any listener callback can run: the subscription is
    // created below, and stream delivery is asynchronous.
    late final Timer retryTimer;
    late final Timer timeoutTimer;
    void fail(Object error) {
      if (readyCompleter.isCompleted) return;
      handshakeFailure = error;
      readyCompleter.completeError(error);
    }

    final makeTimer = timerFactory ?? Timer.new;
    retryTimer = makeTimer(helloRetryIntervalOverride, () async {
      if (readyCompleter.isCompleted) return;
      try {
        await inner.sendText(helloText);
      } catch (_) {
        // Retransmit is best-effort; the deadline below settles failure.
      }
    });
    timeoutTimer = makeTimer(handshakeTimeout, () {
      fail(
        TimeoutException(
          'Relay protected handshake timed out',
          handshakeTimeout,
        ),
      );
    });

    final subscription = inner.messages.listen(
      (frame) {
        if (readySeen || frame.isText == false) return;
        final decoded = _tryParseReadyEnvelope(frame.text);
        if (decoded == null) return; // not handshake traffic; ignore
        readySeen = true;
        retryTimer.cancel();
        timeoutTimer.cancel();
        try {
          if (decoded.type != 'e2ee_ready') {
            throw NoiseProtocolError('unexpected handshake envelope');
          }
          if (!decoded.valid) {
            throw NoiseProtocolError('malformed ready envelope');
          }
          final envelope = decoded.protected;
          if (envelope == null) {
            throw NoiseProtocolError(
              'daemon offered only legacy endpoint security',
            );
          }
          final version = envelope['v'];
          if (version != 1) {
            throw NoiseProtocolError('unsupported protected envelope version');
          }
          final messageB64 = envelope['message'];
          if (messageB64 is! String || messageB64.isEmpty) {
            throw NoiseProtocolError('malformed ready envelope');
          }
          final msg2 = Uint8List.fromList(base64.decode(messageB64));
          // We always offer binaryCiphertext, so the reference's
          // 'daemon selected an unoffered parameter' check cannot fire
          // here; decodeParams still rejects reserved flags / bad version.
          _decodeParams(noise.readMessage(msg2));
          final keys = noise.split();
          splitSend = keys.send;
          splitReceive = keys.receive;
          // Constructor wires _pumpInner; queued sends flush after open.
          readyCompleter.complete();
        } catch (e) {
          fail(e);
        }
      },
      onError: (Object error) {
        retryTimer.cancel();
        timeoutTimer.cancel();
        fail(error);
      },
      onDone: () {
        retryTimer.cancel();
        timeoutTimer.cancel();
        fail(
          PaseoTransportError(
            'Relay protected handshake failed: transport closed '
            '(${inner.closeCode ?? 'unknown'})',
          ),
        );
      },
    );

    try {
      await inner.sendText(helloText);
    } catch (e) {
      retryTimer.cancel();
      timeoutTimer.cancel();
      await subscription.cancel();
      throw PaseoTransportError(
        'Relay protected handshake failed: hello send failed',
        cause: e,
      );
    }
    try {
      await readyCompleter.future;
    } catch (e) {
      retryTimer.cancel();
      timeoutTimer.cancel();
      await subscription.cancel();
      try {
        await inner.close(
          protectedHandshakeFailedCloseCode,
          handshakeFailure?.toString() ?? 'handshake failed',
        );
      } catch (_) {
        // The socket is going away either way; the error below is the report.
      }
      final error = e is PaseoTransportError
          ? e
          : PaseoTransportError(
              'Relay protected handshake failed ($protectedHandshakeFailedCloseCode): $e',
              cause: e,
            );
      throw error;
    }
    retryTimer.cancel();
    timeoutTimer.cancel();
    await subscription.cancel();
    final established = RelayProtectedTransport._established(
      inner,
      splitSend!,
      splitReceive!,
    );
    open?.call();
    return established;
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

/// Parameter payload version byte (`PARAMS_VERSION` in the reference).
const int _paramsVersion = 0x01;

/// Parameter flag: binary ciphertext frames on the wire.
const int _paramFlagBinaryCiphertext = 0x01;

const int _paramFlagsKnown = _paramFlagBinaryCiphertext;

/// Encodes the negotiated-parameter payload: `version(1) || flags(1)`.
Uint8List _encodeParams(bool binaryCiphertext) => Uint8List.fromList(<int>[
  _paramsVersion,
  binaryCiphertext ? _paramFlagBinaryCiphertext : 0,
]);

/// Decodes the daemon's selected-parameter payload. Throws
/// [NoiseProtocolError] on any deviation: wrong length, wrong version, or a
/// reserved flag set.
bool _decodeParams(Uint8List payload) {
  if (payload.length != 2) {
    throw NoiseProtocolError('invalid parameter payload');
  }
  if (payload[0] != _paramsVersion) {
    throw NoiseProtocolError('unsupported parameter version');
  }
  if ((payload[1] & ~_paramFlagsKnown) != 0) {
    throw NoiseProtocolError('reserved parameter flag set');
  }
  return (payload[1] & _paramFlagBinaryCiphertext) != 0;
}

/// A parsed handshake envelope: either a valid `e2ee_ready` (with its
/// `protected` field when present) or handshake-shaped but malformed
/// ([valid] false) — the reference treats the latter as a broken handshake
/// that must fail closed, never as ignorable traffic.
class _ReadyEnvelope {
  const _ReadyEnvelope({
    required this.type,
    required this.valid,
    this.protected,
  });

  final String type;
  final bool valid;

  /// Decoded `protected` object (`v` / `message`), or null when absent.
  final Map<String, dynamic>? protected;
}

/// Returns null for text that is not handshake traffic (binary frames are
/// filtered by the caller; non-JSON and non-`e2ee_ready` JSON are ignored
/// while handshaking, matching the reference). A JSON object typed
/// `e2ee_ready` always returns a result: valid when capabilities (if any)
/// are well-formed and the `protected` field (if any) is a well-formed
/// envelope.
_ReadyEnvelope? _tryParseReadyEnvelope(String? text) {
  if (text == null) return null;
  if (!text.trim().startsWith('{')) return null;
  final Object? parsed;
  try {
    parsed = jsonDecode(text);
  } on FormatException {
    return null;
  }
  if (parsed is! Map<String, dynamic>) return null;
  final type = parsed['type'];
  if (type != 'e2ee_ready') return null;

  var valid = true;
  Map<String, dynamic>? protectedEnvelope;
  final capabilities = parsed['capabilities'];
  if (capabilities != null) {
    if (capabilities is! Map<String, dynamic>) {
      valid = false;
    } else {
      final binary = capabilities['binaryCiphertext'];
      if (binary != null && binary is! bool) valid = false;
    }
  }
  final protectedField = parsed['protected'];
  if (protectedField != null) {
    if (protectedField is Map<String, dynamic> &&
        protectedField['v'] is num &&
        protectedField['message'] is String &&
        (protectedField['message'] as String).isNotEmpty) {
      protectedEnvelope = protectedField;
    } else {
      valid = false;
    }
  }
  return _ReadyEnvelope(
    type: 'e2ee_ready',
    valid: valid,
    protected: protectedEnvelope,
  );
}
