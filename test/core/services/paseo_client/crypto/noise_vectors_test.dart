import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/crypto/noise_nk.dart';
import 'package:Cuplivo/core/services/paseo_client/crypto/protected_records.dart';
import 'package:Cuplivo/core/services/paseo_client/crypto/x25519_dh.dart';
import 'package:flutter_test/flutter_test.dart';

/// Loads the vendored Noise fixture. CI has no `ref/` checkout, so the copy
/// under `test/fixtures/` (byte-identical to upstream's) is authoritative;
/// the `ref/` path is only a local fallback.
Map<String, dynamic> loadNoiseFixture() {
  const candidates = [
    'test/fixtures/paseo/nk-25519-chachapoly-sha256.json',
    'ref/paseo/packages/relay/src/noise/fixtures/nk-25519-chachapoly-sha256.json',
  ];
  for (final path in candidates) {
    final file = File(path);
    if (file.existsSync()) {
      return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    }
  }
  throw StateError('Noise fixture not found in any of $candidates');
}

Uint8List fromHex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String toHex(List<int> b) =>
    b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final x25519 = CryptographyX25519();

  // Loaded synchronously at declaration time: the vector loop below runs
  // while the test tree is being built, before any setUpAll could fire.
  final doc = loadNoiseFixture();

  group('Noise_NK_25519_ChaChaPoly_SHA256 official vectors', () {
    for (final (index, vector) in (doc['vectors'] as List).indexed) {
      test('vector $index (${vector['source']})', () {
        final v = vector as Map<String, dynamic>;
        expect(v['name'], noiseNkProtocolName);

        final responderStatic = x25519.keyPairFromSecret(
          fromHex(v['resp_static'] as String),
        );
        expect(
          toHex(responderStatic.publicKey),
          v['init_remote_static'],
          reason: 'responder public derives from resp_static',
        );

        NoiseHandshake make({
          required bool initiator,
          required Uint8List prologue,
          required NoiseKeyPair ephemeral,
          Uint8List? remoteStatic,
          NoiseKeyPair? localStatic,
        }) {
          return NoiseHandshake(
            initiator: initiator,
            dh: x25519.dh,
            prologue: prologue,
            remoteStatic: remoteStatic,
            localStatic: localStatic,
            ephemeral: ephemeral,
            generateKeyPair: () =>
                throw StateError('vector supplies ephemerals'),
          );
        }

        final initiator = make(
          initiator: true,
          prologue: fromHex(v['init_prologue'] as String),
          remoteStatic: fromHex(v['init_remote_static'] as String),
          ephemeral: x25519.keyPairFromSecret(
            fromHex(v['init_ephemeral'] as String),
          ),
        );
        final responder = make(
          initiator: false,
          prologue: fromHex(v['resp_prologue'] as String),
          localStatic: responderStatic,
          ephemeral: x25519.keyPairFromSecret(
            fromHex(v['resp_ephemeral'] as String),
          ),
        );

        final messages = v['messages'] as List;
        final m1 = messages[0] as Map<String, dynamic>;
        final msg1 = initiator.writeMessage(fromHex(m1['payload'] as String));
        expect(toHex(msg1), m1['ciphertext']);
        expect(toHex(responder.readMessage(msg1)), m1['payload']);

        final m2 = messages[1] as Map<String, dynamic>;
        final msg2 = responder.writeMessage(fromHex(m2['payload'] as String));
        expect(toHex(msg2), m2['ciphertext']);
        expect(toHex(initiator.readMessage(msg2)), m2['payload']);

        expect(initiator.isComplete(), isTrue);
        expect(responder.isComplete(), isTrue);

        final hh = v['handshake_hash'];
        if (hh != null) {
          expect(toHex(initiator.handshakeHash()), hh);
          expect(toHex(responder.handshakeHash()), hh);
        }

        final ik = initiator.split();
        final rk = responder.split();
        final empty = Uint8List(0);
        for (var i = 2; i < messages.length; i++) {
          final m = messages[i] as Map<String, dynamic>;
          final fromInitiator = (i - 2) % 2 == 0;
          final sender = fromInitiator ? ik.send : rk.send;
          final receiver = fromInitiator ? rk.receive : ik.receive;
          final ct = sender.encryptWithAd(
            empty,
            fromHex(m['payload'] as String),
          );
          expect(toHex(ct), m['ciphertext'], reason: 'transport[$i]');
          expect(toHex(receiver.decryptWithAd(empty, ct)), m['payload']);
        }
      });
    }
  });

  group('X25519 low-order rejection', () {
    test('all-zero peer key is rejected', () {
      expect(
        () => x25519.dh(
          x25519
              .keyPairFromSecret(Uint8List.fromList(List.filled(32, 1)))
              .secretKey,
          Uint8List(32),
        ),
        throwsA(isA<NoiseProtocolError>()),
      );
    });
  });

  group('protected records', () {
    (CipherState, CipherState) makePair() {
      final daemon = x25519.keyPairFromSecret(
        Uint8List.fromList(List.generate(32, (i) => 7 + i)),
      );
      final prologue = Uint8List.fromList('paseo-relay-e2ee/1'.codeUnits);
      final initiator = NoiseHandshake(
        initiator: true,
        dh: x25519.dh,
        prologue: prologue,
        remoteStatic: daemon.publicKey,
        ephemeral: x25519.keyPairFromSecret(
          Uint8List.fromList(List.generate(32, (i) => 40 + i)),
        ),
        generateKeyPair: () => x25519.keyPairFromSecret(
          Uint8List.fromList(List.generate(32, (i) => 90 + i)),
        ),
      );
      final responder = NoiseHandshake(
        initiator: false,
        dh: x25519.dh,
        prologue: prologue,
        localStatic: daemon,
        ephemeral: x25519.keyPairFromSecret(
          Uint8List.fromList(List.generate(32, (i) => 130 + i)),
        ),
        generateKeyPair: () => x25519.keyPairFromSecret(
          Uint8List.fromList(List.generate(32, (i) => 170 + i)),
        ),
      );
      responder.readMessage(
        initiator.writeMessage(Uint8List.fromList([0x01, 0x01])),
      );
      initiator.readMessage(
        responder.writeMessage(Uint8List.fromList([0x01, 0x01])),
      );
      return (initiator.split().send, responder.split().receive);
    }

    for (final size in [0, 1, 65513, 65514, 200000]) {
      test('round-trip $size bytes', () {
        final (send, receive) = makePair();
        final frame = Uint8List.fromList(
          List.generate(size, (i) => (i * 31 + 7) & 0xff),
        );
        final wire = encodeProtectedRecord(FrameKind.text, frame, send);
        expect(wire.length, protectedRecordByteLength(size));
        final decoded = decodeProtectedRecord(wire, receive);
        expect(decoded.kind, FrameKind.text);
        expect(decoded.data, frame);
      });
    }

    test('binary kind round-trips', () {
      final (send, receive) = makePair();
      final frame = Uint8List.fromList([0, 1, 2, 250, 251]);
      final decoded = decodeProtectedRecord(
        encodeProtectedRecord(FrameKind.binary, frame, send),
        receive,
      );
      expect(decoded.kind, FrameKind.binary);
      expect(decoded.data, frame);
    });

    test('tampered record is rejected and consumes no nonce', () {
      final (send, receive) = makePair();
      final frame = Uint8List.fromList(utf8.encode('hello paseo'));
      final wire = encodeProtectedRecord(FrameKind.text, frame, send);
      final tampered = Uint8List.fromList(wire);
      tampered[tampered.length - 1] ^= 0xff;
      expect(
        () => decodeProtectedRecord(tampered, receive),
        throwsA(isA<NoiseProtocolError>()),
      );
      // The genuine record still decrypts: a failed authentication must not
      // have advanced the receive counter.
      final decoded = decodeProtectedRecord(wire, receive);
      expect(decoded.data, frame);
    });
  });
}
