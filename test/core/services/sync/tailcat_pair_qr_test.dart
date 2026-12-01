import 'dart:convert';

import 'package:Cuplivo/core/services/sync/sync_transport.dart';
import 'package:Cuplivo/core/services/sync/tailcat_pair_qr.dart';
import 'package:flutter_test/flutter_test.dart';

/// The one pairing code (ADR-0022): the scheme stays `cuplivo-tailcat:v1:` so a
/// LAN-era build answers "not a sync code" rather than misreading it, and the
/// body carries `{d, n, a, pin}` — the device identity, its name, the tailcat
/// address (a capability, hence only in the pairing flow) and the one-shot PIN.
///
/// There is no endpoint set in the payload: one peer is one address, and the
/// LAN-era candidate list is gone with the transport that learned it.
void main() {
  // SHA-256-sized lowercase hex, as identities produce.
  final deviceId = '0123456789abcdef' * 4;
  const address = '3a7f9c2e5b1d8046a4c6e8f0b2d4a6c8e0f2a4b6c8d0e2f4';
  const pin = '123456';

  TailcatPairQrPayload payload({
    String name = 'desktop',
    String qrAddress = address,
    String qrPin = pin,
  }) => TailcatPairQrPayload(
    deviceId: deviceId,
    name: name,
    address: qrAddress,
    pin: qrPin,
  );

  /// Builds a QR string straight from JSON so malformed variants stay
  /// hand-controlled (the real encoder cannot produce them).
  String rawQr(Map<String, dynamic> json) =>
      'cuplivo-tailcat:v1:'
      '${base64UrlEncode(utf8.encode(jsonEncode(json)))}';

  Matcher throwsQrCode(String code) => throwsA(
    isA<TailcatPairQrException>().having((e) => e.code, 'code', code),
  );

  String bodyOf(String raw) => raw.substring('cuplivo-tailcat:v1:'.length);

  group('wire format', () {
    test('the scheme is the documented stable prefix', () {
      expect(TailcatPairQrPayload.scheme, 'cuplivo-tailcat:');
      expect(
        payload().toQrString(),
        startsWith('cuplivo-tailcat:v1:'),
        reason: 'the version rides inside the scheme',
      );
    });

    test('the encoded body is the documented {d, n, a, pin} map', () {
      final raw = payload().toQrString();
      expect(jsonDecode(utf8.decode(base64Url.decode(bodyOf(raw)))), {
        'd': deviceId,
        'n': 'desktop',
        'a': address,
        'pin': pin,
      });
    });

    test('round-trips every field', () {
      final parsed = TailcatPairQrPayload.parse(payload().toQrString());
      expect(parsed.deviceId, deviceId);
      expect(parsed.name, 'desktop');
      expect(parsed.address, address);
      expect(parsed.pin, pin);
    });

    test('the address normalises like a pasted one', () {
      final padded = payload(qrAddress: ' $address\n').toQrString();
      expect(TailcatPairQrPayload.parse(padded).address, address);
    });
  });

  group('a foreign string is not a pairing code', () {
    test('a random string, an empty string and bare JSON are foreign', () {
      for (final raw in [
        '',
        'hello, this is not a pairing code',
        '192.168.1.7:9527',
        'cuplivo-lan:v1:eyJkIjoieCJ9',
        jsonEncode({'d': deviceId, 'a': address, 'pin': pin}),
      ]) {
        expect(
          () => TailcatPairQrPayload.parse(raw),
          throwsQrCode('not_tailcat_qr'),
          reason: raw,
        );
      }
    });
  });

  group('a future version is recognisable but refused', () {
    test('a v2 code is bad_version, not a foreign code', () {
      final v2 = payload().toQrString().replaceFirst('v1:', 'v2:');
      expect(() => TailcatPairQrPayload.parse(v2), throwsQrCode('bad_version'));
    });

    test('a bare scheme without a version is a version error', () {
      expect(
        () => TailcatPairQrPayload.parse('cuplivo-tailcat:'),
        throwsQrCode('bad_version'),
      );
    });
  });

  group('malformed codes are refused', () {
    void expectMalformed(String raw) => expect(
      () => TailcatPairQrPayload.parse(raw),
      throwsQrCode('malformed'),
      reason: raw,
    );

    test('a body that is not base64url JSON is malformed', () {
      expectMalformed('cuplivo-tailcat:v1:not base64!!');
      expectMalformed(
        'cuplivo-tailcat:v1:${base64UrlEncode(utf8.encode('not json'))}',
      );
      expectMalformed(
        'cuplivo-tailcat:v1:${base64UrlEncode(utf8.encode('[]'))}',
      );
    });

    test('a missing required field is malformed', () {
      // `d` (identity), `a` (address) and `pin` are required; `n` is not.
      expectMalformed(rawQr({'n': 'desktop', 'a': address, 'pin': pin}));
      expectMalformed(rawQr({'d': deviceId, 'n': 'desktop', 'pin': pin}));
      expectMalformed(rawQr({'d': deviceId, 'n': 'desktop', 'a': address}));
    });

    test('a deviceId that is not 64 hex is malformed', () {
      expectMalformed(rawQr({'d': 'a' * 63, 'a': address, 'pin': pin}));
      expectMalformed(rawQr({'d': 'g' * 64, 'a': address, 'pin': pin}));
      expectMalformed(rawQr({'d': 42, 'a': address, 'pin': pin}));
    });

    test('a pin that is not six digits is malformed', () {
      expectMalformed(rawQr({'d': deviceId, 'a': address, 'pin': '12345'}));
      expectMalformed(rawQr({'d': deviceId, 'a': address, 'pin': '12345a'}));
      expectMalformed(rawQr({'d': deviceId, 'a': address, 'pin': 123456}));
    });

    test('an address that cannot be a tailcat address is malformed', () {
      expectMalformed(rawQr({'d': deviceId, 'a': 42, 'pin': pin}));
      // Too short, characters no encoding uses, the stored `tcat:` form
      // instead of the bare text, and one past the cap.
      expectMalformed(rawQr({'d': deviceId, 'a': 'short', 'pin': pin}));
      expectMalformed(
        rawQr({'d': deviceId, 'a': 'contains/slash/$address', 'pin': pin}),
      );
      expectMalformed(rawQr({'d': deviceId, 'a': 'tcat:$address', 'pin': pin}));
      expectMalformed(rawQr({'d': deviceId, 'a': 'a' * 2049, 'pin': pin}));
    });

    test('a non-string name is malformed', () {
      expectMalformed(rawQr({'d': deviceId, 'a': address, 'pin': pin, 'n': 7}));
    });
  });

  group('normalisation', () {
    test('a missing name is the only optional field', () {
      final parsed = TailcatPairQrPayload.parse(
        rawQr({'d': deviceId, 'a': address, 'pin': pin}),
      );
      expect(parsed.name, '');
      expect(parsed.address, address);
    });

    test('an uppercase deviceId is stored lowercase', () {
      final parsed = TailcatPairQrPayload.parse(
        rawQr({'d': deviceId.toUpperCase(), 'a': address, 'pin': pin}),
      );
      expect(parsed.deviceId, deviceId);
    });
  });

  group('secrecy', () {
    test('toString never carries the address or the pin', () {
      final text = payload().toString();
      expect(
        text,
        isNot(contains('address: $address')),
        reason: 'the address is the capability to reach the device',
      );
      expect(text, isNot(contains('pin: $pin')), reason: 'the pin is one-shot');
      expect(text, contains('address: <redacted>'));
      expect(text, contains('pin: <redacted>'));
      expect(text, contains(deviceId), reason: 'the identity is not secret');
    });

    test('the exception carries a stable code and no payload', () {
      expect(
        const TailcatPairQrException('malformed').toString(),
        'TailcatPairQrException(malformed)',
      );
    });
  });
}
