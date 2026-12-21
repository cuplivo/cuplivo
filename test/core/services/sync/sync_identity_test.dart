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
    'a stored localhost is healed to the derived name and keeps its id',
    () async {
      // What every identity created before the derivation held on Android:
      // the hostname is the literal `localhost`. This file is the half that can
      // be repaired locally; the copies peers took at pairing time follow from
      // the hello on the next session (`sync_engine_integration_test.dart`),
      // and the name field already travelled, so neither half is a protocol
      // change.
      final storedId = 'e' * 64;
      await identityFile().writeAsString(
        jsonEncode({'deviceId': storedId, 'name': 'localhost'}),
      );

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'Jason phone',
      );

      expect(identity.name, 'Jason phone');
      expect(identity.deviceId, storedId, reason: 'the id names every peer');
      final json = await readJson();
      expect(json['name'], 'Jason phone');
      expect(json['deviceId'], storedId);

      // Healed once: the next launch with a different derivation keeps the
      // stored name instead of rewriting it again.
      final healedBytes = await identityFile().readAsString();
      final reloaded = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'Something else',
      );
      expect(reloaded.name, 'Jason phone');
      expect(await identityFile().readAsString(), healedBytes);
    },
  );

  test('a stored brand placeholder is healed too', () async {
    await identityFile().writeAsString(
      jsonEncode({'deviceId': 'f' * 64, 'name': 'Cuplivo'}),
    );

    final identity = await SyncDeviceIdentity.loadOrCreate(
      directory,
      fallbackName: 'Jason phone',
    );

    expect(identity.name, 'Jason phone');
    expect(await readJson(), containsPair('name', 'Jason phone'));
  });

  test('the placeholder match ignores case and surrounding blanks', () async {
    for (final placeholder in ['LocalHost', ' localhost ', 'CUPLIVO']) {
      await identityFile().writeAsString(
        jsonEncode({'deviceId': 'a' * 64, 'name': placeholder}),
      );

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'Jason phone',
      );

      expect(identity.name, 'Jason phone', reason: 'stored "$placeholder"');
      expect(await readJson(), containsPair('name', 'Jason phone'));
    }
  });

  test('a stored real name is never rewritten', () async {
    // On a desktop the stored name is a real computer name; it must survive
    // even when the freshly derived one differs.
    await identityFile().writeAsString(
      jsonEncode({'deviceId': 'c' * 64, 'name': 'laptop'}),
    );
    final storedBytes = await identityFile().readAsString();

    final identity = await SyncDeviceIdentity.loadOrCreate(
      directory,
      fallbackName: 'Something else',
    );

    expect(identity.name, 'laptop');
    expect(await identityFile().readAsString(), storedBytes);
  });

  test(
    'a placeholder that already equals the derivation is not rewritten',
    () async {
      // The brand is also the last resort of the derivation: a device that still
      // has nothing to say must not rewrite its identity on every launch.
      await identityFile().writeAsString(
        jsonEncode({'deviceId': 'b' * 64, 'name': 'Cuplivo'}),
      );
      final storedBytes = await identityFile().readAsString();

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'Cuplivo',
      );

      expect(identity.name, 'Cuplivo');
      expect(await identityFile().readAsString(), storedBytes);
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

  test(
    'a legacy key-material file with a placeholder heals in one rewrite',
    () async {
      // The file needs both repairs — key material retired and name healed —
      // and it is written once, in the current shape.
      final storedId = 'ab' * 32;
      await identityFile().writeAsString(
        jsonEncode({
          'deviceId': storedId,
          'name': 'localhost',
          'createdAtMs': 1700000000000,
          'certPem':
              '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n',
          'keyPem':
              '-----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n',
        }),
      );

      final identity = await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: 'Jason phone',
      );

      expect(identity.deviceId, storedId);
      expect(identity.name, 'Jason phone');
      final json = await readJson();
      expect(json.keys.toSet(), {'deviceId', 'name', 'createdAtMs'});
      expect(json['deviceId'], storedId);
      expect(json['name'], 'Jason phone');
    },
  );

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
