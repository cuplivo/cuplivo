import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../storage/private_file_modes.dart';
import 'sync_device_name.dart';

/// Per-install sync identity.
///
/// The identity is deliberately thin now that tailcat owns the connection: the
/// transport identifies and authenticates a peer, so the only facts sync itself
/// needs are a stable [deviceId] (peer record keys, checkpoints, manifests and
/// the deterministic merge tie-break all key on it) and the human-readable
/// [name].
///
/// There is no key material here. It used to hold a self-signed certificate and
/// its private key, because that certificate *was* the transport's identity:
/// its SHA-256 was the deviceId and pairing pinned it. tailcat's tunnel
/// authenticates the peer instead, and the address-embedded node key is the
/// identity the transport checks, so the certificate was deleted with the rest
/// of the LAN connection layer (ADR-0022).
///
/// Stored under the app's `sync/` directory, which is outside the backup face:
/// a deviceId is device-local by definition.
///
/// The file is 0600 in a 0700 directory ([PrivateFileModes]): the id itself is
/// not a secret, but it sits beside the tailcat key and the per-peer secrets,
/// and a directory only one account can traverse is the boundary that keeps all
/// of them together.
class SyncDeviceIdentity {
  final String deviceId;
  String name;

  SyncDeviceIdentity._({required this.deviceId, required this.name});

  /// Loads the identity from `directory/identity.json`, creating it on first
  /// use. [fallbackName] seeds the human-readable device name.
  ///
  /// A stored name that is only a placeholder — the `localhost` hostname
  /// Android reports, or the brand fallback — was never a device name, so it is
  /// replaced by [fallbackName] and persisted once. Healing this file does not
  /// repair a pairing on its own: the name already travels in the hello, so the
  /// next session mirrors the new name to peers (`sync_engine.dart`), and that
  /// is the half that reaches the copies taken at pairing time. Any other
  /// stored name is preserved verbatim; on a desktop it is a real computer
  /// name.
  ///
  /// An existing identity written before the tailcat takeover still carries
  /// `certPem`/`keyPem`/`p12Base64`. Its `deviceId` is kept — it is a random
  /// value derived once from the certificate, and it names this device in every
  /// peer record and checkpoint — while the key material is dropped: a legacy
  /// file is rewritten once in the current shape, which is what makes the old
  /// certificate bytes disappear from disk. A file already in the current shape
  /// is left untouched; rewriting it on every launch serves no migration and
  /// only exposes the id to a torn write.
  static Future<SyncDeviceIdentity> loadOrCreate(
    Directory directory, {
    required String fallbackName,
  }) async {
    final file = File(
      '${directory.path}${Platform.pathSeparator}identity.json',
    );
    // Kept outside the branch: a file whose id is unusable but whose name is
    // readable still contributes that name to the replacement.
    Map<String, dynamic>? map;
    if (await file.exists()) {
      try {
        map = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      } on FormatException {
        map = null;
      } on TypeError {
        map = null;
      }
      final stored = map;
      if (stored != null) {
        final storedId = stored['deviceId'];
        if (storedId is String && isSyncDeviceId(storedId)) {
          final storedName = stored['name'];
          final identity = SyncDeviceIdentity._(
            deviceId: storedId,
            name: _readName(stored, fallbackName),
          );
          // Repair, not fail: a file an earlier build wrote is 0644 and its
          // contents are valid, and a filesystem that cannot report a mode is
          // not a reason to mint a new device id.
          await PrivateFileModes.tryRestrictFile(file);
          // Rewriting a legacy file is what retires its key material; a
          // current file needs no write at all.
          final legacyKeyMaterial =
              stored.containsKey('certPem') ||
              stored.containsKey('keyPem') ||
              stored.containsKey('p12Base64');
          // A placeholder is healed in the same single rewrite the legacy key
          // material needs, so a file that carries both is still written once.
          // A name that already equals what this build would derive is left
          // alone rather than rewritten on every launch.
          final healsName =
              storedName is String &&
              isSyncDeviceNamePlaceholder(storedName) &&
              identity.name != storedName.trim();
          if (legacyKeyMaterial || healsName) {
            // Best effort on the mode: a device id is not a secret on its own,
            // and a volume that refuses chmod must not turn a readable identity
            // into a lost one.
            await PrivateFileModes.tryEnsurePrivateDirectory(directory.path);
            await identity.persist(file);
          }
          return identity;
        }
      }
      // An unreadable or shapeless identity is replaced, never repaired from
      // guesses: a deviceId this file cannot prove is a deviceId the peer
      // records cannot either. The name is not a guess — it is the name the
      // device reported for itself — so a readable one survives the
      // replacement.
    }

    final identity = SyncDeviceIdentity._(
      deviceId: _newDeviceId(),
      name: _readName(map, fallbackName),
    );
    await PrivateFileModes.tryEnsurePrivateDirectory(directory.path);
    await identity.persist(file);
    return identity;
  }

  static String _readName(Map<String, dynamic>? map, String fallback) {
    final stored = map?['name'];
    final trimmed = stored is String ? stored.trim() : '';
    if (trimmed.isEmpty || isSyncDeviceNamePlaceholder(trimmed)) {
      return _sanitizeName(fallback);
    }
    return trimmed;
  }

  static String _sanitizeName(String raw) {
    // A derived name that is missing or still a placeholder is never stored:
    // the identity is the one answer every reader of "what is this device
    // called" trusts.
    return syncDeviceNameOrFallback(raw);
  }

  /// 32 random bytes as lowercase hex. A tie-break in the merge compares
  /// deviceIds lexicographically, so the id must be fixed-width and lowercase.
  static String _newDeviceId() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  Map<String, dynamic> _toJson() => {
    'deviceId': deviceId,
    'name': name,
    'createdAtMs': DateTime.now().millisecondsSinceEpoch,
  };

  /// Writes through a sibling temporary file, so a crash mid-write leaves the
  /// previous identity rather than a truncated one: the deviceId names every
  /// peer record and checkpoint, and losing it is losing every pairing.
  ///
  /// [PrivateFileModes.writeAtomic] owns the rename and its Windows fallback
  /// (this platform refuses to rename over an existing file), and makes the
  /// temporary 0600 *before* the rename *where the filesystem allows it*, so the
  /// identity does not sit at the 0644 a plain write would leave. A volume that
  /// refuses the mode still gets the identity written: losing the device id is
  /// losing every pairing, and that is the worse failure.
  Future<void> persist(File file) async {
    await PrivateFileModes.writeAtomic(
      file,
      utf8.encode(jsonEncode(_toJson())),
    );
  }
}

/// Whether [value] is the shape every sync record keys on: 64 lowercase hex
/// characters.
///
/// The identity has always written this shape, so an id minted by the
/// certificate era stays valid and keeps every checkpoint keyed to it. The
/// pairing client also checks a remote answer with this before the id can name
/// a record or a file.
bool isSyncDeviceId(String value) => _deviceIdPattern.hasMatch(value);

final RegExp _deviceIdPattern = RegExp(r'^[0-9a-f]{64}$');

class SyncIdentityException implements Exception {
  final String message;
  const SyncIdentityException(this.message);

  @override
  String toString() => 'SyncIdentityException: $message';
}
