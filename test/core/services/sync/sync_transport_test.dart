import 'package:Cuplivo/core/services/sync/sync_transport.dart';
import 'package:Cuplivo/core/services/sync/tailcat_pair_qr.dart';
import 'package:flutter_test/flutter_test.dart';

/// The client-side seam over tailcat, and the string helpers the pairing UI
/// and the log paths use (ADR-0022).
///
/// The transport itself needs the native library and is exercised through the
/// loopback fake in the engine tests; what is pure here is the vocabulary
/// around it: what counts as an address, how a pasted one is cleaned, and how
/// the capability is kept out of logs.
void main() {
  group('the tunnel constants', () {
    test('every device listens on the same protocol port', () {
      // A tunnel is addressed by the device's tailcat address, not by a
      // listener port, so the port is a protocol constant rather than a
      // setting.
      expect(kSyncTunnelPort, 9527);
      expect(kSyncTunnelUrlHost, 'tailcat');
      expect(kSyncTunnelConnectTimeout, greaterThan(Duration.zero));
      expect(kSyncPathProbeTimeout, greaterThan(Duration.zero));
    });
  });

  group('normalizeTailcatAddress', () {
    test('strips whitespace a paste can carry', () {
      const address = 'AbCdEf0123456789AbCdEf';
      // Phone keyboards and chat clients insert newlines and spaces
      // mid-string; none of it is part of the encoding.
      expect(normalizeTailcatAddress('  $address  '), address);
      expect(normalizeTailcatAddress('\n$address\t'), address);
      expect(
        normalizeTailcatAddress('AbCd\nEf0123 456789\tAbCdEf'),
        address,
        reason: 'whitespace inside the string is a paste artefact too',
      );
    });

    test('leaves a clean address exactly as it was', () {
      const address = 'AbCdEf0123456789AbCdEf';
      expect(normalizeTailcatAddress(address), address);
    });
  });

  group('looksLikeTailcatAddress', () {
    const address = 'AbCdEf0123456789AbCdEf0123456789';

    test('accepts base64url-shaped address text', () {
      expect(looksLikeTailcatAddress(address), isTrue);
      // The whole URI-safe alphabet plus the extras the encoding uses.
      expect(looksLikeTailcatAddress('AbC_-+=.~0123456789abcdef'), isTrue);
      expect(looksLikeTailcatAddress('a' * 16), isTrue);
      expect(looksLikeTailcatAddress('a' * 2048), isTrue);
    });

    test('rejects values no encoding could produce', () {
      expect(looksLikeTailcatAddress(''), isFalse);
      expect(looksLikeTailcatAddress('   '), isFalse);
      expect(looksLikeTailcatAddress('short'), isFalse);
      expect(looksLikeTailcatAddress('a' * 15), isFalse);
      expect(looksLikeTailcatAddress('a' * 2049), isFalse);
      // A URL, an email, a percent-escape and the stored `tcat:` form are all
      // things a user can paste and none of them is the bare address.
      expect(looksLikeTailcatAddress('$address/any'), isFalse);
      expect(looksLikeTailcatAddress('$address@host'), isFalse);
      expect(looksLikeTailcatAddress('$address%20'), isFalse);
      expect(looksLikeTailcatAddress('tcat:$address'), isFalse);
      expect(looksLikeTailcatAddress('http://$address'), isFalse);
    });

    test('a pasted address is normalised before the shape check', () {
      expect(looksLikeTailcatAddress(' $address\n'), isTrue);
    });
  });

  group('redactSyncText', () {
    const address = 'AbCdEf0123456789AbCdEf0123456789';

    test('scrubs the pairing QR payload', () {
      // The payload's base64 body carries the address, so the whole code is
      // the capability and the whole code goes.
      final payload = TailcatPairQrPayload(
        deviceId: 'a' * 64,
        name: 'desktop',
        address: address,
        pin: '123456',
      ).toQrString();

      final text = 'pairing screen rendered $payload and a stale photo';
      final redacted = redactSyncText(text);

      expect(redacted, isNot(contains(address)));
      expect(redacted, isNot(contains('cuplivo-tailcat:v1:')));
      expect(redacted, contains('cuplivo-tailcat:<redacted>'));
      expect(redacted, contains('and a stale photo'));
    });

    test('scrubs the legacy tcat: stored endpoint form', () {
      final text = 'sync: dialling back tcat:$address:9527 failed';
      final redacted = redactSyncText(text);

      expect(redacted, isNot(contains(address)));
      expect(redacted, contains('tcat:<redacted>'));
    });

    test('leaves text that carries no capability unchanged', () {
      for (final text in [
        'sync: 192.168.1.5:41000 timed out after 5s',
        'HttpException: Connection closed before full header was received',
        'peer answered 403 invalid_pin',
        '',
      ]) {
        expect(redactSyncText(text), text, reason: text);
      }
    });

    test('is idempotent', () {
      final once = redactSyncText(
        'cuplivo-tailcat:v1:${'A' * 120} tcat:$address',
      );
      expect(redactSyncText(once), once);
      expect(once, isNot(contains(address)));
    });
  });

  group('SyncTunnelPath', () {
    test('a direct path has no relay region', () {
      const path = SyncTunnelPath(isDirect: true, latencyMs: 12);
      expect(path.isDirect, isTrue);
      expect(path.relayRegion, isNull);
      expect(path.latencyMs, 12);
      expect(path.toString(), 'SyncTunnelPath(direct, 12ms)');
    });

    test('a relayed path names its region and latency', () {
      const path = SyncTunnelPath(
        isDirect: false,
        relayRegion: 'nyc',
        latencyMs: 48,
      );
      expect(path.isDirect, isFalse);
      expect(path.relayRegion, 'nyc');
      expect(path.latencyMs, 48);
      expect(path.toString(), 'SyncTunnelPath(relay nyc, 48ms)');
    });

    test('a relayed path without a region still renders', () {
      const path = SyncTunnelPath(isDirect: false, latencyMs: 48);
      expect(path.toString(), 'SyncTunnelPath(relay ?, 48ms)');
    });
  });
}
