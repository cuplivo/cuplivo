import 'dart:async';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/crypto/noise_nk.dart';
import 'package:Cuplivo/core/services/paseo_client/crypto/protected_records.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/daemon_endpoints.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/paseo_transport.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/relay_protected_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pins the relay skeleton's honest contract:
///
/// - the negotiation decision is final and covered here;
/// - the protected-record codec the wrapper will ride is exercised through
///   the real crypto primitives (in-memory CipherStates);
/// - `connect` must throw [UnsupportedError] — never silently fall back to
///   plaintext — until the synchronous handshake path exists.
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

  group('RelayProtectedTransport.connect (skeleton, honest failure)', () {
    test(
      'throws UnsupportedError instead of falling back to plaintext',
      () async {
        final inner = _FakeTransport();
        await expectLater(
          RelayProtectedTransport.connect(
            inner,
            const ConnectionOffer(
              serverId: 'srv-1',
              daemonPublicKeyB64: 'AAAA',
              relayEndpoint: 'relay.example.com:443',
              minimumSecurityMode: 'protected',
            ),
          ),
          throwsA(isA<UnsupportedError>()),
        );
        // The inner transport must be left exactly as found: connect owns
        // nothing until the handshake exists.
        expect(inner.closed, isFalse);
      },
    );
  });
}

/// A no-op [PaseoTransport] for the skeleton contract test.
class _FakeTransport implements PaseoTransport {
  final StreamController<PaseoFrame> _controller =
      StreamController<PaseoFrame>();
  bool closed = false;

  @override
  Stream<PaseoFrame> get messages => _controller.stream;

  @override
  bool get isClosed => closed;

  @override
  int? get closeCode => closed ? 1000 : null;

  @override
  String? get closeReason => null;

  @override
  Future<void> sendText(String text) async {}

  @override
  Future<void> sendBinary(Uint8List data) async {}

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    closed = true;
    await _controller.close();
  }
}
