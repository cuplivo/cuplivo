import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/crypto/noise_nk.dart';
import 'package:Cuplivo/core/services/paseo_client/crypto/protected_records.dart';
import 'package:Cuplivo/core/services/paseo_client/crypto/x25519_dh.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/daemon_endpoints.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/paseo_transport.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/relay_protected_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pins the relay wrapper's contract:
///
/// - the negotiation decision is final and covered here;
/// - the protected-record codec the wrapper rides is exercised through
///   the real crypto primitives (in-memory CipherStates);
/// - `connect` runs the full Noise_NK handshake against an in-memory
///   responder and then carries frames as protected records; every failure
///   shape (legacy-only ready, tampered ready, malformed envelope,
///   transport close, timeout, invalid offer key) fails closed with a
///   [PaseoTransportError] — never a plaintext fallback.
void main() {
  group('negotiateRelaySecurityMode', () {
    ConnectionOffer offer({String? minimumSecurityMode}) => ConnectionOffer(
      serverId: 'srv-1',
      daemonPublicKeyB64: 'AAAA',
      relayEndpoint: 'relay.example.com:443',
      relayUseTls: true,
      minimumSecurityMode: minimumSecurityMode,
    );

    test('offer pinning protected selects protected mode', () {
      expect(
        negotiateRelaySecurityMode(offer(minimumSecurityMode: 'protected')),
        RelaySecurityMode.protectedMode,
      );
    });

    test('unpinned offer selects plaintext (negotiable)', () {
      expect(negotiateRelaySecurityMode(offer()), RelaySecurityMode.plaintext);
    });

    test('close codes match the reference secure-channel constants', () {
      expect(protectedModeRequiredCloseCode, 1008);
      expect(protectedHandshakeFailedCloseCode, 4002);
      expect(protectedRecordFailedCloseCode, 4003);
      expect(
        relayNoisePrologue,
        Uint8List.fromList('paseo-relay-e2ee/1'.codeUnits),
      );
    });
  });

  group('protected-record codec (the wrapper rides this)', () {
    test('text frame round-trips through paired cipher states', () {
      final send = CipherState()
        ..initializeKey(Uint8List.fromList(List<int>.generate(32, (i) => i)));
      final receive = CipherState()
        ..initializeKey(Uint8List.fromList(List<int>.generate(32, (i) => i)));

      final record = encodeProtectedRecord(
        FrameKind.text,
        Uint8List.fromList('hello protected world'.codeUnits),
        send,
      );
      final decoded = decodeProtectedRecord(record, receive);
      expect(decoded.kind, FrameKind.text);
      expect(String.fromCharCodes(decoded.data), 'hello protected world');
    });

    test('tampered record is rejected, nothing partial surfaces', () {
      final send = CipherState()
        ..initializeKey(Uint8List.fromList(List<int>.generate(32, (i) => 7)));
      final receive = CipherState()
        ..initializeKey(Uint8List.fromList(List<int>.generate(32, (i) => 7)));

      final record = encodeProtectedRecord(
        FrameKind.binary,
        Uint8List.fromList(<int>[1, 2, 3, 4]),
        send,
      );
      record[record.length - 1] ^= 0xFF;
      expect(
        () => decodeProtectedRecord(record, receive),
        throwsA(isA<NoiseProtocolError>()),
      );
    });
  });

  group('RelayProtectedTransport.connect (Noise_NK handshake)', () {
    final x25519 = CryptographyX25519();
    final daemonStatic = x25519.keyPairFromSecret(
      Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
    );
    final offer = ConnectionOffer(
      serverId: 'srv-1',
      daemonPublicKeyB64: base64.encode(daemonStatic.publicKey),
      relayEndpoint: 'relay.example.com:443',
      minimumSecurityMode: 'protected',
    );

    NoiseHandshake makeResponder() => NoiseHandshake(
      initiator: false,
      dh: x25519.dh,
      prologue: relayNoisePrologue,
      localStatic: daemonStatic,
      generateKeyPair: x25519.generateKeyPairSync,
    );

    // Drives the daemon side of the envelope exchange and returns the
    // responder's split keys, so the test can speak protected records.
    ({NoiseHandshake noise, CipherState send, CipherState receive}) answerHello(
      _FakeTransport inner, {
      bool Function(Map<String, dynamic> hello)? accept,
    }) {
      final hello = inner.sentText.single;
      final parsed = jsonDecode(hello) as Map<String, dynamic>;
      if (accept != null && !accept(parsed)) {
        throw StateError('test refused the hello envelope');
      }
      final envelope = parsed['protected'] as Map<String, dynamic>;
      final noise = makeResponder();
      noise.readMessage(
        Uint8List.fromList(base64.decode(envelope['message'] as String)),
      );
      final msg2 = noise.writeMessage(Uint8List.fromList(<int>[0x01, 0x01]));
      inner.injectText(
        jsonEncode(<String, dynamic>{
          'type': 'e2ee_ready',
          'protected': <String, dynamic>{
            'v': 1,
            'message': base64.encode(msg2),
          },
        }),
      );
      final keys = noise.split();
      return (noise: noise, send: keys.send, receive: keys.receive);
    }

    test('handshake completes; records flow both ways', () async {
      final inner = _FakeTransport();
      var opened = false;
      final pending = RelayProtectedTransport.connect(
        inner,
        offer,
        open: () => opened = true,
      );
      await pumpRelay();
      expect(inner.sentText, hasLength(1));
      final keys = answerHello(inner);
      final transport = await pending;
      expect(opened, isTrue);

      // Client -> daemon: protected record the responder can decode.
      await transport.sendText('hello daemon');
      final clientRecord = inner.sentBinary.single;
      final decoded = decodeProtectedRecord(
        Uint8List.fromList(clientRecord),
        keys.receive,
      );
      expect(decoded.kind, FrameKind.text);
      expect(String.fromCharCodes(decoded.data), 'hello daemon');

      // Daemon -> client: delivered as a plain frame.
      final frames = StreamIterator<PaseoFrame>(transport.messages);
      inner.sendRecord(keys.send, 'hello client', FrameKind.text);
      expect(await frames.moveNext(), isTrue);
      expect(frames.current.text, 'hello client');

      await transport.close();
      expect(inner.closed, isTrue);
    });

    test('hello carries the protected envelope and capabilities', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(inner, offer);
      await pumpRelay();
      answerHello(
        inner,
        accept: (hello) {
          expect(hello['type'], 'e2ee_hello');
          expect(hello['key'], isA<String>());
          expect(
            (hello['capabilities'] as Map<String, dynamic>)['binaryCiphertext'],
            isTrue,
          );
          final envelope = hello['protected'] as Map<String, dynamic>;
          expect(envelope['v'], 1);
          final msg1 = base64.decode(envelope['message'] as String);
          // e(32) || encrypted payload(2 + tag 16) = 50 bytes.
          expect(msg1.length, 50);
          return true;
        },
      );
      await pending;
    });

    test('legacy-only ready fails closed (4002), never plaintext', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(inner, offer);
      final assertion = expectLater(
        pending,
        throwsA(
          isA<PaseoTransportError>().having(
            (e) => e.message,
            'message',
            contains('legacy'),
          ),
        ),
      );
      await pumpRelay();
      inner.injectText(jsonEncode(<String, dynamic>{'type': 'e2ee_ready'}));
      await assertion;
      expect(inner.closed, isTrue);
      expect(inner.closeCodeUsed, protectedHandshakeFailedCloseCode);
    });

    test('tampered ready fails closed (4002)', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(inner, offer);
      final assertion = expectLater(
        pending,
        throwsA(isA<PaseoTransportError>()),
      );
      await pumpRelay();
      // A structurally valid envelope whose msg2 will not authenticate.
      inner.injectText(
        jsonEncode(<String, dynamic>{
          'type': 'e2ee_ready',
          'protected': <String, dynamic>{
            'v': 1,
            'message': base64.encode(Uint8List(50)),
          },
        }),
      );
      await assertion;
      expect(inner.closed, isTrue);
      expect(inner.closeCodeUsed, protectedHandshakeFailedCloseCode);
    });

    test('malformed ready envelope fails closed (4002)', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(inner, offer);
      final assertion = expectLater(
        pending,
        throwsA(
          isA<PaseoTransportError>().having(
            (e) => e.message,
            'message',
            contains('malformed'),
          ),
        ),
      );
      await pumpRelay();
      inner.injectText(
        jsonEncode(<String, dynamic>{
          'type': 'e2ee_ready',
          'capabilities': <String, dynamic>{'binaryCiphertext': 'yes'},
        }),
      );
      await assertion;
      expect(inner.closed, isTrue);
    });

    test('inner closing first surfaces its close code', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(inner, offer);
      final assertion = expectLater(
        pending,
        throwsA(
          isA<PaseoTransportError>().having(
            (e) => e.message,
            'message',
            contains('1006'),
          ),
        ),
      );
      await pumpRelay();
      await inner.peerClose(1006);
      await assertion;
    });

    test('handshake timeout fails closed', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(
        inner,
        offer,
        handshakeTimeout: Duration.zero,
      );
      await expectLater(pending, throwsA(isA<PaseoTransportError>()));
      expect(inner.closed, isTrue);
    });

    test('invalid daemon key in offer fails before dialing', () async {
      final inner = _FakeTransport();
      await expectLater(
        RelayProtectedTransport.connect(
          inner,
          const ConnectionOffer(
            serverId: 'srv-1',
            daemonPublicKeyB64: '!!!not-base64!!!',
            relayEndpoint: 'relay.example.com:443',
          ),
        ),
        throwsA(isA<PaseoTransportError>()),
      );
      expect(inner.closed, isFalse);
      expect(inner.sentText, isEmpty);
    });

    test('record failure after open closes with 4003', () async {
      final inner = _FakeTransport();
      final pending = RelayProtectedTransport.connect(inner, offer);
      await pumpRelay();
      answerHello(inner);
      await pending;
      inner.sentBinary.clear();

      // Garbage binary on the wire: not an authenticated record.
      inner.injectBinary(Uint8List.fromList(<int>[0, 4, 1, 2, 3, 4]));
      await pumpRelay();
      expect(inner.closed, isTrue);
      expect(inner.closeCodeUsed, protectedRecordFailedCloseCode);
    });
  });
}

/// In-memory [PaseoTransport]: records sends, injects frames and closes.
class _FakeTransport implements PaseoTransport {
  // sync delivery (same reason as FakePaseoTransport): pumpRelay's
  // zero-delay rounds must not race async broadcast delivery.
  final StreamController<PaseoFrame> _controller =
      StreamController<PaseoFrame>.broadcast(sync: true);
  final List<String> sentText = <String>[];
  final List<Uint8List> sentBinary = <Uint8List>[];
  bool closed = false;
  int? closeCodeUsed;
  int? _reportedCode;

  @override
  Stream<PaseoFrame> get messages => _controller.stream;

  @override
  bool get isClosed => closed;

  @override
  int? get closeCode => _reportedCode ?? (closed ? 1000 : null);

  @override
  String? get closeReason => null;

  @override
  Future<void> sendText(String text) async {
    sentText.add(text);
  }

  @override
  Future<void> sendBinary(Uint8List data) async {
    sentBinary.add(Uint8List.fromList(data));
  }

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    if (closed) return;
    closed = true;
    _reportedCode ??= code;
    closeCodeUsed = code;
    // sync controller: close may be re-entered from a listener.
    try {
      await _controller.close();
    } on StateError {
      // Already firing an event; done is on its way.
    }
  }

  void injectText(String text) {
    if (closed) return;
    try {
      _controller.add(PaseoFrame.text(text));
    } on StateError {
      // Listener closed us mid-delivery.
    }
  }

  void injectBinary(Uint8List data) {
    if (closed) return;
    try {
      _controller.add(PaseoFrame.binary(Uint8List.fromList(data)));
    } on StateError {
      // Listener closed us mid-delivery.
    }
  }

  /// Encodes [text] as a protected record on [sendCipher] and injects it
  /// as the daemon side of the wire.
  void sendRecord(CipherState sendCipher, String text, FrameKind kind) {
    injectBinary(
      encodeProtectedRecord(
        kind,
        Uint8List.fromList(text.codeUnits),
        sendCipher,
      ),
    );
  }

  /// Simulates the peer closing: reports [code] then ends the stream.
  Future<void> peerClose(int code) async {
    _reportedCode = code;
    closed = true;
    closeCodeUsed = code;
    try {
      await _controller.close();
    } on StateError {
      // Already firing an event; done is on its way.
    }
  }
}

/// Lets pending stream deliveries settle without any wall-clock sleep.
Future<void> pumpRelay([int rounds = 8]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
