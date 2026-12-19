import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/storage/private_file_modes.dart';
import 'package:Cuplivo/core/services/sync/tailcat_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/private_modes.dart';

/// The file whose two keys *are* the device's address.
///
/// `tailcat-identity.json` holds the WireGuard private key and the pre-shared
/// key; the address every peer record names is derived from them. Written with
/// `dart:io` alone it was a 0644 file, so any local account could read the key
/// to a device's capability. The fixture mints keys instead of calling the
/// native library, which is what makes the file's shape and its mode testable
/// without a tunnel.
void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'cuplivo_tailcat_identity_',
    );
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  File identityFile() =>
      File('${directory.path}${Platform.pathSeparator}tailcat-identity.json');

  Future<Map<String, dynamic>> readJson() async =>
      jsonDecode(await identityFile().readAsString()) as Map<String, dynamic>;

  TailcatIdentityStore store() => TailcatIdentityStore(
    directory,
    mintKeys: () =>
        (privateKey: 'minted-private-key', presharedKey: 'minted-psk'),
  );

  test(
    'a first run mints the keys into a 0600 file in a 0700 directory',
    () async {
      // What the directory looked like before: created by the app, default mode.
      await enforceMode(directory, '0755');

      final identity = await store().loadOrCreate();

      // The trigger first: the file exists and parses into the minted keys, so an
      // absent writer cannot pass the mode assertions below.
      expect(await identityFile().exists(), isTrue);
      expect(await readJson(), {
        'privateKey': 'minted-private-key',
        'presharedKey': 'minted-psk',
      });
      expect(identity.privateKey, 'minted-private-key');
      expect(identity.presharedKey, 'minted-psk');

      await expectPrivateMode(identityFile(), PrivateFileModes.fileMode);
      await expectPrivateMode(directory, PrivateFileModes.directoryMode);
    },
  );

  test('a reload is the same keys and does not rewrite the file', () async {
    final first = await store().loadOrCreate();
    final firstBytes = await identityFile().readAsBytes();

    final second = await store().loadOrCreate();

    expect(second.privateKey, first.privateKey);
    expect(second.presharedKey, first.presharedKey);
    expect(
      await identityFile().readAsBytes(),
      firstBytes,
      reason:
          'the address is stable across restarts, so the file is not rewritten',
    );
  });

  test('an existing file at the default mode is repaired on load', () async {
    // Exactly what the pre-fix build wrote: valid contents, 0644.
    await identityFile().writeAsString(
      jsonEncode({'privateKey': 'stored-key', 'presharedKey': 'stored-psk'}),
    );
    await enforceMode(identityFile(), '0644');

    final identity = await store().loadOrCreate();

    expect(identity.privateKey, 'stored-key');
    expect(identity.presharedKey, 'stored-psk');
    await expectPrivateMode(identityFile(), PrivateFileModes.fileMode);
  });

  test(
    'a malformed file fails closed instead of minting a new address',
    () async {
      // Minting here would rotate the device silently while every peer record
      // still names the old address: the user would see pairings that can never
      // be reached. Reset key is the path that rotates, and it also unpairs.
      for (final text in [
        '',
        '{not json',
        '[]',
        '{"privateKey":"k"}',
        '{"presharedKey":"p"}',
      ]) {
        await identityFile().writeAsString(text);
        await expectLater(
          store().loadOrCreate(),
          throwsA(isA<StateError>()),
          reason: text,
        );
        expect(
          await identityFile().readAsString(),
          text,
          reason: 'a corrupt identity is never replaced here: $text',
        );
      }
    },
  );

  test('a missing file is the only case that mints', () async {
    expect(await store().exists(), isFalse);
    await store().loadOrCreate();
    expect(await store().exists(), isTrue);
  });

  test('a volume that refuses chmod still gets its keys', () async {
    // A missing key file is a new address and every pairing dies with it, so a
    // refused mode change narrows the exposure and does not fail the write.
    late TailcatIdentity identity;
    await PrivateFileModes.runWithRefusedModes(() async {
      identity = await store().loadOrCreate();
    });

    expect(await identityFile().exists(), isTrue);
    expect(await readJson(), containsPair('privateKey', identity.privateKey));
    expect(
      await readJson(),
      containsPair('presharedKey', identity.presharedKey),
    );
  });
}
