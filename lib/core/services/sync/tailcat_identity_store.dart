import 'dart:convert';
import 'dart:io';

import 'package:libtailcat/libtailcat.dart';

import '../storage/private_file_modes.dart';

/// The fixed tailcat keys, in the shape sync stores them and hands them to the
/// tunnel.
typedef TailcatIdentity = ({String privateKey, String presharedKey});

/// The one reader and writer of `tailcat-identity.json`.
///
/// The two keys in this file *are* the device's address: the private node key
/// and the WireGuard pre-shared key derive it, and every peer record names that
/// address. Losing the file is a new address, which invalidates every pairing —
/// so it is never replaced on a parse failure, and Reset key is the only path
/// that removes it.
///
/// The file lives beside the device identity, and both are device-local secrets
/// that must not leave through a backup. It is 0600 in the 0700 sync directory,
/// and written so the final name never exists at the default 0644; see
/// [PrivateFileModes] for the rule and the Windows no-op. The mode is best
/// effort: a volume that refuses `chmod` still gets the keys written, because a
/// key file that is missing is a new address and every pairing dies with it.
class TailcatIdentityStore {
  /// [mintKeys] is the seam a test uses to create the file without the native
  /// library; production mints from libtailcat. Nothing else about the file is
  /// configurable on purpose — there is one address and one way to make it.
  TailcatIdentityStore(this.directory, {TailcatIdentity Function()? mintKeys})
    : _mintKeys = mintKeys ?? _mintTailcatKeys;

  /// The sync directory the key file lives in.
  final Directory directory;

  final TailcatIdentity Function() _mintKeys;

  File get file =>
      File('${directory.path}${Platform.pathSeparator}tailcat-identity.json');

  Future<bool> exists() => file.exists();

  /// Loads the fixed keys, or mints them on a first run.
  ///
  /// A malformed file is not replaced: minting a new key is a new address, and
  /// every peer record still names the old one. Reset key is the explicit path,
  /// and it also unpairs; this path fails closed so a corrupt file cannot
  /// silently orphan every pairing.
  Future<TailcatIdentity> loadOrCreate() async {
    final keyFile = file;
    if (await keyFile.exists()) {
      try {
        final decoded = jsonDecode(await keyFile.readAsString());
        if (decoded is Map) {
          final privateKey = decoded['privateKey'];
          final presharedKey = decoded['presharedKey'];
          if (privateKey is String &&
              privateKey.isNotEmpty &&
              presharedKey is String &&
              presharedKey.isNotEmpty) {
            // Repair, not fail: a file written before the mode was enforced is
            // 0644 with valid contents, and a filesystem that cannot report a
            // mode (or refuses chmod) is not a reason to refuse to start.
            await PrivateFileModes.tryRestrictFile(keyFile);
            return (privateKey: privateKey, presharedKey: presharedKey);
          }
        }
      } catch (_) {
        // Deliberately not the exception: a `FormatException` from
        // `jsonDecode` carries the file text — the private key — as its source,
        // and this log is not the place for it.
      }
      throw StateError(
        'the tailcat identity is unreadable; use Reset key to pair again',
      );
    }
    final identity = _mintKeys();
    await PrivateFileModes.tryEnsurePrivateDirectory(directory.path);
    await PrivateFileModes.writeAtomic(
      keyFile,
      utf8.encode(
        jsonEncode({
          'privateKey': identity.privateKey,
          'presharedKey': identity.presharedKey,
        }),
      ),
    );
    return identity;
  }
}

TailcatIdentity _mintTailcatKeys() {
  final keys = TailcatKeys.generate();
  return (
    privateKey: keys.privateKey.reveal(),
    presharedKey: keys.presharedKey.reveal(),
  );
}
