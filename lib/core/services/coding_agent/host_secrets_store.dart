import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Device-local daemon credentials for coding-agent hosts (ADR-0023 D2).
///
/// The daemon password is an owner credential: it lives only here, in
/// `<support>/coding_agent/host-secrets.json` (`0600` on POSIX), indexed by
/// assistant id. It never enters the assistant payload, never syncs and is
/// never backed up — mirroring the [FileHarnessTailcatIdentityStore]
/// precedent of keeping capability secrets in the app support directory.
///
/// The stored shape is `{"version":1,"passwords":{<assistantId>:<password>}}`.
/// A malformed or absent file reads as "no passwords" (a fresh device that
/// received a synced host assistant prompts once), never an error.
abstract interface class CodingAgentHostSecretsStore {
  /// The stored password for [assistantId], or `null` when this device has
  /// none (never entered here, or the file is unreadable).
  Future<String?> passwordFor(String assistantId);

  /// Stores (or replaces) the password for [assistantId] on this device.
  Future<void> storePassword(String assistantId, String password);

  /// Drops [assistantId]'s entry — on delete, and after a recycle restore
  /// (the password is never restored with the row, D2).
  Future<void> forget(String assistantId);
}

/// The production store: a JSON file in the app support directory.
final class FileCodingAgentHostSecretsStore
    implements CodingAgentHostSecretsStore {
  FileCodingAgentHostSecretsStore({
    Future<Directory> Function()? supportDirectory,
  }) : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  static const String _directoryName = 'coding_agent';
  static const String _fileName = 'host-secrets.json';
  static const int _version = 1;

  final Future<Directory> Function() _supportDirectory;

  /// Serializes read-modify-write cycles so overlapping stores cannot lose
  /// an entry (pairing two hosts back to back, a delete racing a probe).
  Future<void> _chain = Future<void>.value();

  Future<File> _file() async {
    final support = await _supportDirectory();
    return File(p.join(support.path, _directoryName, _fileName));
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final next = _chain.then((_) => action());
    _chain = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  @override
  Future<String?> passwordFor(String assistantId) {
    return _serialized(() async {
      final passwords = await _readPasswords();
      return passwords[assistantId];
    });
  }

  @override
  Future<void> storePassword(String assistantId, String password) {
    return _serialized(() async {
      final passwords = await _readPasswords();
      passwords[assistantId] = password;
      await _writePasswords(passwords);
    });
  }

  @override
  Future<void> forget(String assistantId) {
    return _serialized(() async {
      final passwords = await _readPasswords();
      if (passwords.remove(assistantId) == null) return;
      await _writePasswords(passwords);
    });
  }

  Future<Map<String, String>> _readPasswords() async {
    try {
      final file = await _file();
      if (!await file.exists()) return <String, String>{};
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return <String, String>{};
      if (decoded['version'] != _version) return <String, String>{};
      final raw = decoded['passwords'];
      if (raw is! Map) return <String, String>{};
      return <String, String>{
        for (final entry in raw.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    } catch (_) {
      // A damaged file is "no passwords yet": the next store rewrites it.
      return <String, String>{};
    }
  }

  Future<void> _writePasswords(Map<String, String> passwords) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    // Written inside the app support directory, which is private to this
    // account on every supported platform (the same posture as
    // FileHarnessTailcatIdentityStore's private key).
    await file.writeAsString(
      jsonEncode(<String, Object?>{
        'version': _version,
        'passwords': passwords,
      }),
      flush: true,
      mode: Platform.isWindows ? FileMode.write : FileMode.writeOnly,
    );
  }
}
