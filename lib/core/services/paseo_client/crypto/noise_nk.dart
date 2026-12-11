import 'dart:typed_data';

import 'package:pointycastle/api.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/macs/hmac.dart';
import 'package:pointycastle/macs/poly1305.dart';
import 'package:pointycastle/stream/chacha20poly1305.dart';
import 'package:pointycastle/stream/chacha7539.dart';

/// Noise_NK_25519_ChaChaPoly_SHA256 (Noise Protocol Framework rev 34), as used
/// by the Paseo relay protected mode. Pure Dart (no Flutter import) so the
/// whole protocol layer stays unit-testable without a widget binding.
///
/// The pattern is fixed to NK — we are always the initiator, and the daemon's
/// static key is the responder's `s`, trusted out of band from pairing:
///
///     <- s
///     ...
///     -> e, es
///     <- e, ee
///
/// The AEAD is ChaCha20-Poly1305 via pointycastle (already a locked
/// dependency). X25519 is the one primitive pointycastle 4.0.0 does not ship
/// (its ECC curve table has Weierstrass curves only), so this file injects the
/// DH function: production passes an implementation backed by the
/// `cryptography` package (see ../../../../docs/design/cupaseo/p0-spike.md).
/// Hand-rolled curve arithmetic is never shipped here.

/// A Noise key pair (X25519 public/secret keys, 32 bytes each).
typedef NoiseKeyPair = ({Uint8List publicKey, Uint8List secretKey});

/// Computes the X25519 shared secret. Throws [NoiseProtocolError] on a
/// low-order (all-zero result) public key.
typedef NoiseDhFn =
    Uint8List Function(Uint8List secretKey, Uint8List publicKey);

class NoiseProtocolError extends Error {
  NoiseProtocolError(this.message);
  final String message;
  @override
  String toString() => 'NoiseProtocolError: $message';
}

const int dhBytes = 32;
const int noiseTagBytes = 16;
const int noiseMaxMessageBytes = 65535;

/// The protocol name; its length (<= 32) seeds the initial hash per spec §5.2.
const String noiseNkProtocolName = 'Noise_NK_25519_ChaChaPoly_SHA256';

final BigInt _maxNonce = (BigInt.one << 64) - BigInt.one;

/// Noise §5.1 CipherState with the ChaChaPoly nonce layout:
/// 4 zero bytes followed by the 64-bit little-endian counter.
class CipherState {
  Uint8List? _key;
  BigInt _n = BigInt.zero;

  void initializeKey(Uint8List? key, [BigInt? nonce]) {
    _key = key;
    _n = nonce ?? BigInt.zero;
  }

  bool hasKey() => _key != null;

  BigInt nonce() => _n;

  Uint8List encryptWithAd(Uint8List ad, Uint8List plaintext) {
    final key = _key;
    if (key == null) return plaintext;
    if (_n == _maxNonce) throw NoiseProtocolError('nonce exhausted');
    final nonce = encodeNonce(_n);
    _n += BigInt.one;
    return _aead(
      key: key,
      nonce: nonce,
      ad: ad,
      data: plaintext,
      encrypt: true,
    );
  }

  Uint8List decryptWithAd(Uint8List ad, Uint8List ciphertext) {
    final key = _key;
    if (key == null) return ciphertext;
    if (_n == _maxNonce) throw NoiseProtocolError('nonce exhausted');
    Uint8List plaintext;
    try {
      plaintext = _aead(
        key: key,
        nonce: encodeNonce(_n),
        ad: ad,
        data: ciphertext,
        encrypt: false,
      );
    } catch (e) {
      // A failed authentication must not advance the counter: a forged or
      // replayed record never consumes a nonce.
      throw NoiseProtocolError('authentication failed: $e');
    }
    _n += BigInt.one;
    return plaintext;
  }

  void clear() {
    final key = _key;
    if (key != null) key.fillRange(0, key.length, 0);
    _key = null;
    _n = _maxNonce;
  }
}

Uint8List encodeNonce(BigInt n) {
  final out = Uint8List(12);
  var value = n;
  for (var i = 4; i < 12; i++) {
    out[i] = (value & BigInt.from(0xff)).toInt();
    value >>= 8;
  }
  return out;
}

Uint8List _aead({
  required Uint8List key,
  required Uint8List nonce,
  required Uint8List ad,
  required Uint8List data,
  required bool encrypt,
}) {
  final params = AEADParameters(KeyParameter(key), 128, nonce, ad);
  final engine = ChaCha20Poly1305(ChaCha7539Engine(), Poly1305())
    ..init(encrypt, params);
  final out = Uint8List(engine.getOutputSize(data.length));
  var len = engine.processBytes(data, 0, data.length, out, 0);
  len += engine.doFinal(out, len);
  return Uint8List.sublistView(out, 0, len);
}

/// Noise §5.2 SymmetricState for SHA256 (HASHLEN 32).
class SymmetricState {
  SymmetricState(String protocolName)
    : _h = _initialHash(protocolName),
      _ck = Uint8List(32) {
    _ck.setAll(0, _h);
    cipher.initializeKey(null);
  }

  final CipherState cipher = CipherState();
  Uint8List _ck;
  Uint8List _h;

  static Uint8List _initialHash(String protocolName) {
    final name = Uint8List.fromList(protocolName.codeUnits);
    if (name.length <= 32) {
      final out = Uint8List(32);
      out.setAll(0, name);
      return out;
    }
    return sha256Digest(name);
  }

  void mixKey(Uint8List inputKeyMaterial) {
    final (ck, tempK) = hkdf2(_ck, inputKeyMaterial);
    _ck = ck;
    cipher.initializeKey(tempK);
  }

  void mixHash(Uint8List data) {
    _h = sha256Digest(concatBytes([_h, data]));
  }

  Uint8List handshakeHash() => Uint8List.fromList(_h);

  Uint8List encryptAndHash(Uint8List plaintext) {
    final ciphertext = cipher.encryptWithAd(_h, plaintext);
    mixHash(ciphertext);
    return ciphertext;
  }

  Uint8List decryptAndHash(Uint8List ciphertext) {
    final plaintext = cipher.decryptWithAd(_h, ciphertext);
    mixHash(ciphertext);
    return plaintext;
  }

  (CipherState, CipherState) split() {
    final (k1, k2) = hkdf2(_ck, Uint8List(0));
    final c1 = CipherState()..initializeKey(k1);
    final c2 = CipherState()..initializeKey(k2);
    _ck.fillRange(0, _ck.length, 0);
    cipher.clear();
    return (c1, c2);
  }
}

/// Noise §4.3 HKDF with two outputs (0x01 / 0x02 info bytes), HMAC-SHA256.
(Uint8List, Uint8List) hkdf2(Uint8List chainingKey, Uint8List ikm) {
  final tempKey = hmacSha256(chainingKey, ikm);
  final output1 = hmacSha256(tempKey, Uint8List.fromList([0x01]));
  final output2 = hmacSha256(
    tempKey,
    concatBytes([
      output1,
      Uint8List.fromList([0x02]),
    ]),
  );
  tempKey.fillRange(0, tempKey.length, 0);
  return (output1, output2);
}

Uint8List sha256Digest(Uint8List data) {
  final digest = SHA256Digest();
  digest.update(data, 0, data.length);
  final out = Uint8List(32);
  digest.doFinal(out, 0);
  return out;
}

Uint8List hmacSha256(Uint8List key, Uint8List data) {
  final mac = HMac(SHA256Digest(), 64);
  mac.init(KeyParameter(key));
  mac.update(data, 0, data.length);
  final out = Uint8List(32);
  mac.doFinal(out, 0);
  return out;
}

Uint8List concatBytes(List<List<int>> parts) {
  final total = parts.fold<int>(0, (sum, p) => sum + p.length);
  final out = Uint8List(total);
  var offset = 0;
  for (final part in parts) {
    out.setAll(offset, part);
    offset += part.length;
  }
  return out;
}

/// The Noise handshake state machine for the fixed NK pattern.
class NoiseHandshake {
  NoiseHandshake({
    required this.initiator,
    required this.dh,
    required Uint8List prologue,
    Uint8List? remoteStatic,
    NoiseKeyPair? localStatic,
    NoiseKeyPair? ephemeral,
    required NoiseKeyPair Function() generateKeyPair,
  }) : _generateKeyPair = generateKeyPair,
       _symmetric = SymmetricState(noiseNkProtocolName),
       _s = localStatic,
       _rs = remoteStatic,
       _e = ephemeral {
    _symmetric.mixHash(prologue);
    // Pre-message "<- s": the responder's static public key.
    final preMessageStatic = initiator ? remoteStatic : localStatic?.publicKey;
    if (preMessageStatic == null || preMessageStatic.length != dhBytes) {
      throw NoiseProtocolError('missing or malformed responder static key');
    }
    _symmetric.mixHash(preMessageStatic);
  }

  final bool initiator;
  final NoiseDhFn dh;
  final SymmetricState _symmetric;
  final NoiseKeyPair Function() _generateKeyPair;
  final NoiseKeyPair? _s;
  final Uint8List? _rs;
  NoiseKeyPair? _e;
  Uint8List? _re;
  int _messageIndex = 0;
  bool _finished = false;

  static const List<List<String>> _nkMessages = [
    ['e', 'es'],
    ['e', 'ee'],
  ];

  bool isComplete() => _messageIndex >= _nkMessages.length;

  Uint8List handshakeHash() => _symmetric.handshakeHash();

  List<String> _nextTokens(bool expectedWriterIsInitiator) {
    if (isComplete() || _finished) {
      throw NoiseProtocolError('handshake complete');
    }
    final writerIsInitiator = _messageIndex % 2 == 0;
    if (writerIsInitiator != expectedWriterIsInitiator) {
      throw NoiseProtocolError('handshake message out of turn');
    }
    return _nkMessages[_messageIndex];
  }

  void _mixDh(NoiseKeyPair? local, Uint8List? remote) {
    if (local == null || remote == null) {
      throw NoiseProtocolError('missing DH key');
    }
    Uint8List shared;
    try {
      shared = dh(local.secretKey, remote);
    } catch (e) {
      throw NoiseProtocolError('invalid DH public key: $e');
    }
    if (shared.length != dhBytes || shared.every((b) => b == 0)) {
      throw NoiseProtocolError('invalid DH public key');
    }
    _symmetric.mixKey(shared);
    shared.fillRange(0, shared.length, 0);
  }

  Uint8List writeMessage(Uint8List payload) {
    final tokens = _nextTokens(initiator);
    final parts = <List<int>>[];
    for (final token in tokens) {
      switch (token) {
        case 'e':
          _e ??= _generateKeyPair();
          parts.add(_e!.publicKey);
          _symmetric.mixHash(_e!.publicKey);
        case 'es':
          _mixDh(initiator ? _e : _s, initiator ? _rs : _re);
        case 'ee':
          _mixDh(_e, _re);
      }
    }
    parts.add(_symmetric.encryptAndHash(payload));
    final message = concatBytes(parts);
    if (message.length > noiseMaxMessageBytes) {
      throw NoiseProtocolError('handshake message too large');
    }
    _messageIndex++;
    return message;
  }

  Uint8List readMessage(Uint8List message) {
    if (message.length > noiseMaxMessageBytes) {
      throw NoiseProtocolError('handshake message too large');
    }
    final tokens = _nextTokens(!initiator);
    var offset = 0;
    for (final token in tokens) {
      switch (token) {
        case 'e':
          if (message.length < offset + dhBytes) {
            throw NoiseProtocolError('handshake message truncated');
          }
          _re = Uint8List.sublistView(message, offset, offset + dhBytes);
          offset += dhBytes;
          _symmetric.mixHash(_re!);
        case 'es':
          _mixDh(initiator ? _e : _s, initiator ? _rs : _re);
        case 'ee':
          _mixDh(_e, _re);
      }
    }
    final payload = _symmetric.decryptAndHash(
      Uint8List.sublistView(message, offset),
    );
    _messageIndex++;
    return payload;
  }

  /// Derives transport keys, oriented for this side (`send` is this side's
  /// sending key). Ends the handshake state.
  ({CipherState send, CipherState receive}) split() {
    if (!isComplete()) throw NoiseProtocolError('handshake incomplete');
    if (_finished) throw NoiseProtocolError('handshake already split');
    _finished = true;
    final (c1, c2) = _symmetric.split();
    final e = _e;
    if (e != null) e.secretKey.fillRange(0, e.secretKey.length, 0);
    _e = null;
    return initiator ? (send: c1, receive: c2) : (send: c2, receive: c1);
  }
}
