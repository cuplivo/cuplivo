import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'noise_nk.dart';

/// Production X25519 backing for [NoiseDhFn], built on the `cryptography`
/// package's pure-Dart backend ([DartX25519]).
///
/// pointycastle 4.0.0 ships Weierstrass ECC curves only — there is no X25519
/// in the locked dependency set before this change — so the curve operation
/// must come from elsewhere (see docs/design/cupaseo/p0-spike.md). The
/// `cryptography` package supplies X25519 on all five Cuplivo targets with no
/// platform channel, and its `sharedSecretSync` keeps the Noise handshake
/// synchronous exactly like the TypeScript reference implementation.
///
/// This file is the single place that knows that mapping; the Noise state
/// machine in `noise_nk.dart` only sees the [NoiseDhFn] signature.
class CryptographyX25519 {
  CryptographyX25519();

  final DartX25519 _algorithm = const DartX25519();

  /// The synchronous [NoiseDhFn] used by the handshake.
  ///
  /// Throws [NoiseProtocolError] for malformed or low-order peer keys (the
  /// backend returns the all-zero secret for a low-order point; Noise
  /// requires rejecting it rather than mixing a guessable key).
  ///
  /// The seed is clamped inside [DartX25519.sharedSecretSync] via
  /// `modifiedPrivateKeyBytes`, matching RFC 7748 scalar clamping, so a raw
  /// 32-byte seed may be passed directly.
  NoiseDhFn get dh => (secretKey, publicKey) {
    final pair = SimpleKeyPairData(
      List<int>.from(secretKey),
      publicKey: SimplePublicKey(
        List<int>.from(publicKeyForSecretBytes(secretKey)),
        type: KeyPairType.x25519,
      ),
      type: KeyPairType.x25519,
    );
    final remote = SimplePublicKey(
      List<int>.from(publicKey),
      type: KeyPairType.x25519,
    );
    final SecretKey shared;
    try {
      shared = _algorithm.sharedSecretSync(
        keyPairData: pair,
        remotePublicKey: remote,
      );
    } on ArgumentError catch (e) {
      throw NoiseProtocolError('invalid DH public key: $e');
    }
    final bytes = Uint8List.fromList((shared as SecretKeyData).bytes);
    if (bytes.length != dhBytes || bytes.every((b) => b == 0)) {
      throw NoiseProtocolError('invalid DH public key');
    }
    return bytes;
  };

  /// Derives the public key for a raw 32-byte secret. The public key is
  /// X25519(secret, basepoint 9); routing through the shared-secret path
  /// keeps one derivation site in this file.
  Uint8List publicKeyForSecret(Uint8List secretKey) =>
      Uint8List.fromList(publicKeyForSecretBytes(secretKey));

  /// Byte-list form used to build the [SimpleKeyPairData] the DH path needs
  /// its local public key for. Same derivation as [publicKeyForSecret].
  List<int> publicKeyForSecretBytes(List<int> secretKey) {
    final pair = SimpleKeyPairData(
      secretKey,
      publicKey: SimplePublicKey(<int>[], type: KeyPairType.x25519),
      type: KeyPairType.x25519,
    );
    final shared = _algorithm.sharedSecretSync(
      keyPairData: pair,
      remotePublicKey: SimplePublicKey(
        Uint8List(32)..[0] = 9,
        type: KeyPairType.x25519,
      ),
    );
    return (shared as SecretKeyData).bytes;
  }

  /// Builds a key pair from a raw secret, deriving the public key.
  NoiseKeyPair keyPairFromSecret(Uint8List secretKey) =>
      (publicKey: publicKeyForSecret(secretKey), secretKey: secretKey);

  /// Generates a fresh ephemeral key pair synchronously from a
  /// secure-random seed. The Noise handshake writes its ephemeral message
  /// synchronously (as does the TypeScript reference), so the relay wrapper
  /// needs this without an await; the seed is clamped inside X25519 exactly
  /// as in the DH path above.
  NoiseKeyPair generateKeyPairSync() {
    final seed = Uint8List(32);
    final random = Random.secure();
    for (var i = 0; i < seed.length; i++) {
      seed[i] = random.nextInt(256);
    }
    // One derivation site: clamp locally, then derive the public key.
    seed[0] = (seed[0] & 248) | 0;
    seed[31] = (seed[31] & 127) | 64;
    return (publicKey: publicKeyForSecret(seed), secretKey: seed);
  }

  /// Generates a fresh ephemeral key pair (secure-random seed).
  Future<NoiseKeyPair> generateKeyPair() async {
    final pair = await _algorithm.newKeyPair();
    final publicKey = await pair.extractPublicKey();
    final secret = await pair.extract();
    return (
      publicKey: Uint8List.fromList(publicKey.bytes),
      secretKey: Uint8List.fromList(secret.bytes),
    );
  }
}
