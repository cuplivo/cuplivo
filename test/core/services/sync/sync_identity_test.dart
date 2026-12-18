import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/storage/private_file_modes.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/private_modes.dart';

/// The device identity after the tailcat takeover: a stable deviceId and a
/// name, and nothing else.
///
/// The deviceId is what every peer record, checkpoint, manifest and merge
/// tie-break keys on, so a reload must reproduce it exactly. The certificate
/// material that used to live here was the LAN transport's identity and went
/// with it (ADR-0022); an `identity.json` written by that era must still keep
/// its deviceId and lose the key bytes.
void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('cuplivo_sync_identity_');
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  File identityFile() =>
      File('${directory.path}${Platform.pathSeparator}identity.json');

  Future<Map<String, dynamic>> readJson() async =>
      jsonDecode(await identityFile().readAsString()) as Map<String, dynamic>;

  test(
    'a first load mints a 64-lowercase-hex id and the fallback name',
    () async {
      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'device-a',
      );

      expect(identity.deviceId, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(identity.name, 'device-a');
      expect(await identityFile().exists(), isTrue);
    },
  );

  test(
    'the persisted file carries deviceId, name and createdAtMs only',
    () async {
      await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'device-a',
      );

      final json = await readJson();
      expect(json.keys.toSet(), {'deviceId', 'name', 'createdAtMs'});
      expect(json['deviceId'], matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(json['name'], 'device-a');
      expect(json['createdAtMs'], isA<int>());
    },
  );

  test(
    'a reload is the same identity and never overwrites the stored name',
    () async {
      final first = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'device-a',
      );
      final firstBytes = await identityFile().readAsString();
      final second = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'device-b',
      );

      expect(second.deviceId, first.deviceId);
      expect(second.name, 'device-a');
      expect(
        await identityFile().readAsString(),
        firstBytes,
        reason: 'a current identity is not rewritten on every launch',
      );
    },
  );

  test(
    'a legacy certificate-era file is upgraded and keeps its deviceId',
    () async {
      // A file this repository wrote before the tailcat takeover: the deviceId
      // was the certificate's SHA-256 and the key material sat beside it.
      final storedId = '0123456789abcdef' * 4;
      await identityFile().writeAsString(
        jsonEncode({
          'deviceId': storedId,
          'name': 'laptop',
          'createdAtMs': 1700000000000,
          'certPem':
              '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n',
          'keyPem':
              '-----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n',
          'p12Base64': 'cDEy',
        }),
      );

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'fallback',
      );

      expect(identity.deviceId, storedId);
      expect(identity.name, 'laptop');

      // The rewrite is what retires the key bytes from disk, not a conditional
      // migration: the new file has the current shape exactly.
      final json = await readJson();
      expect(json.keys.toSet(), {'deviceId', 'name', 'createdAtMs'});
      expect(json.containsKey('certPem'), isFalse);
      expect(json.containsKey('keyPem'), isFalse);
      expect(json.containsKey('p12Base64'), isFalse);
      expect(json['deviceId'], storedId);
    },
  );

  test('a legacy file without a name takes the fallback', () async {
    await identityFile().writeAsString(
      jsonEncode({'deviceId': 'a' * 64, 'certPem': 'pem', 'keyPem': 'key'}),
    );

    final identity = await SyncDeviceIdentity.loadOrCreate(
      directory,
      fallbackName: 'fallback-name',
    );
    expect(identity.deviceId, 'a' * 64);
    expect(identity.name, 'fallback-name');
  });

  test('a malformed id is replaced, never repaired', () async {
    // The id is a device's name in every checkpoint; one this file cannot
    // prove is one the peer records cannot either.
    for (final badId in ['not-a-real-id', 'a' * 63, 'g' * 64, 'A' * 64]) {
      await identityFile().writeAsString(
        jsonEncode({'deviceId': badId, 'name': 'stale'}),
      );

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'fresh',
      );

      expect(
        identity.deviceId,
        matches(RegExp(r'^[0-9a-f]{64}$')),
        reason: 'a $badId id had to be replaced',
      );
      expect(identity.deviceId, isNot(badId));
      final json = await readJson();
      expect(json['deviceId'], identity.deviceId);
      expect(json['name'], 'stale', reason: 'the name is still readable');
    }
  });

  test('a file that is not a JSON object is replaced', () async {
    for (final text in ['', '{not json', '[]', '"a string"']) {
      await identityFile().writeAsString(text);

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'fresh',
      );

      expect(identity.deviceId, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(identity.name, 'fresh');
      expect(await readJson(), containsPair('deviceId', identity.deviceId));
    }
  });

  test('a blank fallback name still names the device', () async {
    for (final fallback in ['', '   ', '\n']) {
      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: fallback,
      );
      expect(identity.name, 'Cuplivo');
    }
  });

  test(
    'a stored blank name is replaced by the fallback and trimmed names win',
    () async {
      await identityFile().writeAsString(
        jsonEncode({'deviceId': 'b' * 64, 'name': '   '}),
      );
      final blank = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'fallback',
      );
      expect(blank.name, 'fallback');

      await identityFile().writeAsString(
        jsonEncode({'deviceId': 'b' * 64, 'name': '  laptop  '}),
      );
      final named = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'fallback',
      );
      expect(named.name, 'laptop');
    },
  );

  test('persist writes the renamed identity in the current shape', () async {
    final identity = await SyncDeviceIdentity.loadOrCreate(
      directory,
      fallbackName: 'device-a',
    );
    identity.name = 'renamed';
    await identity.persist(identityFile());

    final json = await readJson();
    expect(json.keys.toSet(), {'deviceId', 'name', 'createdAtMs'});
    expect(json['deviceId'], identity.deviceId);
    expect(json['name'], 'renamed');
  });

  test('a first load writes the identity 0600 in a 0700 directory', () async {
    // The directory as an earlier build left it: created by the app, default
    // mode. The id is not a secret on its own, but it names the device in every
    // peer record, and it lives beside the tailcat key and the peer secrets —
    // the directory is the boundary that keeps the whole set together.
    await enforceMode(directory, '0755');

    final identity = await SyncDeviceIdentity.loadOrCreate(
      directory,
      fallbackName: 'device-a',
    );

    // The trigger first: the file exists and parses into the identity, so an
    // absent writer cannot pass the mode assertions below.
    expect(await identityFile().exists(), isTrue);
    expect(await readJson(), containsPair('deviceId', identity.deviceId));

    await expectPrivateMode(identityFile(), PrivateFileModes.fileMode);
    await expectPrivateMode(directory, PrivateFileModes.directoryMode);
  });

  test('an identity written at the default mode is repaired on load', () async {
    // What a build without the private-mode primitive left on disk. The
    // contents are current, so nothing is rewritten — the mode is the whole
    // repair, which is why it has to happen on the load path and not only on
    // the write path.
    final storedId = 'd' * 64;
    await identityFile().writeAsString(
      jsonEncode({'deviceId': storedId, 'name': 'laptop'}),
    );
    await enforceMode(identityFile(), '0644');

    final identity = await SyncDeviceIdentity.loadOrCreate(
      directory,
      fallbackName: 'fallback',
    );

    expect(identity.deviceId, storedId);
    expect(identity.name, 'laptop');
    await expectPrivateMode(identityFile(), PrivateFileModes.fileMode);
  });

  test('a volume that refuses chmod still gets its identity', () async {
    // The device id is not a secret: losing it to a failed mode change would
    // lose every peer record and checkpoint keyed to it, which is the worse
    // failure by far. The mode is best effort, the file is not.
    late SyncDeviceIdentity identity;
    await PrivateFileModes.runWithRefusedModes(() async {
      identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'device-a',
      );
    });

    expect(await identityFile().exists(), isTrue);
    expect(await readJson(), containsPair('deviceId', identity.deviceId));
  });
}
