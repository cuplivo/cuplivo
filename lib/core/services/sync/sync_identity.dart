import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
class SyncDeviceIdentity {
  final String deviceId;
  String name;

  SyncDeviceIdentity._({required this.deviceId, required this.name});

  /// A deviceId is 64 lowercase hex characters — the shape this file has always
  /// written, so an id minted by the certificate era stays valid and keeps every
  /// checkpoint keyed to it.
  static final RegExp _deviceIdPattern = RegExp(r'^[0-9a-f]{64}$');

  /// Loads the identity from `directory/identity.json`, creating it on first
  /// use. [fallbackName] seeds the human-readable device name.
  ///
  /// An existing identity written before the tailcat takeover still carries
  /// `certPem`/`keyPem`/`p12Base64`. Its `deviceId` is kept — it is a random
  /// value derived once from the certificate, and it names this device in every
  /// peer record and checkpoint — while the key material is dropped: the file is
  /// rewritten in the current shape, which is what makes the old certificate
  /// bytes disappear from disk.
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
      final storedId = map?['deviceId'];
      if (storedId is String && _deviceIdPattern.hasMatch(storedId)) {
        final identity = SyncDeviceIdentity._(
          deviceId: storedId,
          name: _readName(map, fallbackName),
        );
        // Rewriting is not conditional on the old fields: it is what retires
        // them from disk. The write is idempotent for a current file.
        await directory.create(recursive: true);
        await identity.persist(file);
        return identity;
      }
      // An unreadable or shapeless identity is replaced, never repaired from
      // guesses: a deviceId this file cannot prove is a deviceId the peer
      // records cannot either. The name is not a guess — it is the human tag
      // the user chose — so a readable one survives the replacement.
    }

    final identity = SyncDeviceIdentity._(
      deviceId: _newDeviceId(),
      name: _readName(map, fallbackName),
    );
    await directory.create(recursive: true);
    await identity.persist(file);
    return identity;
  }

  static String _readName(Map<String, dynamic>? map, String fallback) {
    final stored = map?['name'];
    if (stored is! String) return _sanitizeName(fallback);
    final trimmed = stored.trim();
    return trimmed.isEmpty ? _sanitizeName(fallback) : trimmed;
  }

  static String _sanitizeName(String raw) {
    final trimmed = raw.trim();
    return trimmed.isEmpty ? 'Cuplivo' : trimmed;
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

  Future<void> persist(File file) => file.writeAsString(jsonEncode(_toJson()));
}

class SyncIdentityException implements Exception {
  final String message;
  const SyncIdentityException(this.message);

  @override
  String toString() => 'SyncIdentityException: $message';
}
