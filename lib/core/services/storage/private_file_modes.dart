import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// The one implementation of "this path is private to its owner".
///
/// Sync keeps secrets on disk under the app's `sync/` directory: the per-peer
/// bearer secret in `peers/<deviceId>.json`, the tailcat private key and
/// pre-shared key in `tailcat-identity.json`, the checkpoints, and the device
/// id in `identity.json`. Written with `dart:io` alone they inherit the process
/// umask like any other file — 0644 files in a 0755 directory (0664/0775 under
/// umask 002) — so on a shared POSIX host any local user can read a key that
/// names a device's address and a bearer secret that authenticates every
/// `/sync/*` request to its peer. The exposure is the mode, and there is only
/// one way to fix a mode: `chmod`.
///
/// This class is that one way. Everything that writes a sync secret goes
/// through [ensurePrivateDirectory] and [writeAtomic] / [restrictFile], so the
/// rule ("0700 directory, 0600 file, verified after the write") is stated once.
/// It is also where the restore path's own `restrictFile`/`restrictDirectory`
/// primitives live: they were the same chmod in a backup-specific class, and a
/// second copy is a second thing that can drift.
///
/// **Windows has no mode bits.** A path under the app's Application Support
/// directory already inherits the user's ACL — the boundary exists, it is just
/// not expressed as bits — so every operation here is a documented no-op that
/// still verifies the path is what the caller says it is. The no-op is the
/// accepted answer, not an unimplemented branch: there is nothing to set.
///
/// The mode is a boundary against *other accounts* on the same machine. It is
/// not a boundary against the user's own account, and it is not a substitute
/// for encrypting a secret at rest (ADR-0022 records why the sync keys stay in
/// this file rather than moving to the platform key store).
abstract final class PrivateFileModes {
  /// 0700: owner read/write/traverse, nothing for group or other.
  static const int directoryMode = 0x1c0;

  /// 0600: owner read/write, nothing for group or other.
  static const int fileMode = 0x180;

  static final _ModeImplementation _implementation = Platform.isWindows
      ? const _WindowsModes()
      : _PosixModes();

  /// Creates [path] and every missing parent, then makes it 0700.
  ///
  /// The creation and the mode are one call because a directory created first
  /// and restricted second is a directory that exists at the default mode for
  /// however long the caller takes to remember.
  static Future<void> ensurePrivateDirectory(String path) async {
    final directory = Directory(path);
    await directory.create(recursive: true);
    await restrictDirectory(directory);
  }

  /// Makes [directory] 0700. Throws [PathNotFoundException] if it is gone and a
  /// [FileSystemException] if the mode does not hold afterwards.
  static Future<void> restrictDirectory(Directory directory) =>
      _implementation.restrict(directory, _PathKind.directory);

  /// Makes [file] 0600, on the same terms as [restrictDirectory].
  static Future<void> restrictFile(File file) =>
      _implementation.restrict(file, _PathKind.file);

  /// [restrictDirectory], as a repair: a path that cannot be restricted (an
  /// unsupported filesystem, a read-only mount, a volume with no POSIX modes)
  /// is reported at debug and does not fail the caller.
  ///
  /// Returns whether the mode now holds, which is what a test can assert
  /// without turning an unsupported filesystem into a failed sync.
  static Future<bool> tryRestrictDirectory(Directory directory) =>
      _tryRestrict(directory, _PathKind.directory);

  /// [restrictFile] as a repair, on the same terms as
  /// [tryRestrictDirectory].
  static Future<bool> tryRestrictFile(File file) =>
      _tryRestrict(file, _PathKind.file);

  /// Writes [contents] to [file] so the final name never exists at a default
  /// mode.
  ///
  /// The order is the guarantee: the sibling temporary is written, made 0600,
  /// and only then renamed over the target. A chmod after the rename would
  /// leave the secret at 0644 for the width of the two calls, and nothing can
  /// want that.
  ///
  /// The rename retries once after removing an existing target, because Windows
  /// refuses to rename onto a file that is already there; that fallback is the
  /// reason this primitive, not the callers, owns the dance.
  static Future<void> writeAtomic(File file, List<int> contents) async {
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsBytes(contents, flush: true);
    await restrictFile(temporary);
    try {
      await temporary.rename(file.path);
    } on FileSystemException {
      if (await file.exists()) await file.delete();
      await temporary.rename(file.path);
    }
  }
}

Future<bool> _tryRestrict(FileSystemEntity entity, _PathKind kind) async {
  try {
    await PrivateFileModes._implementation.restrict(entity, kind);
    return true;
  } on FileSystemException catch (error) {
    // Deliberately only the type: the message of a filesystem exception can
    // carry the path, and the path of the data directory can carry a user name.
    // Nothing here is worth a log line at more than debug.
    debugPrint(
      'sync: could not make a ${kind == _PathKind.directory ? 'directory' : 'file'} '
      'private: ${error.runtimeType}',
    );
    return false;
  }
}

enum _PathKind { file, directory }

abstract interface class _ModeImplementation {
  Future<void> restrict(FileSystemEntity entity, _PathKind kind);
}

/// A path that is gone is not a path to restrict, and every write path in sync
/// already treats "the file vanished under the write" as a dropped write rather
/// than a failure — the exception *type* is what carries that meaning
/// (`SyncStore._writeAtomic` catches exactly `PathNotFoundException`). So a
/// missing path answers with that type, and only a path that exists as the
/// wrong kind of entity is a plain mode failure.
Future<void> _requirePathType(String path, _PathKind kind) async {
  final expected = kind == _PathKind.directory
      ? FileSystemEntityType.directory
      : FileSystemEntityType.file;
  final actual = await FileSystemEntity.type(path, followLinks: false);
  if (actual == expected) return;
  if (actual == FileSystemEntityType.notFound) {
    throw PathNotFoundException(path, const OSError('private path is gone'));
  }
  throw FileSystemException('private_file_modes_path_type', path);
}

typedef _ChmodNative = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodDart = int Function(Pointer<Utf8>, int);
typedef _ErrnoNative = Pointer<Int32> Function();
typedef _ErrnoDart = Pointer<Int32> Function();

final class _PosixModes implements _ModeImplementation {
  _PosixModes() : _library = DynamicLibrary.process() {
    _chmod = _library.lookupFunction<_ChmodNative, _ChmodDart>('chmod');
    final errnoSymbol = Platform.isAndroid
        ? '__errno'
        : Platform.isMacOS || Platform.isIOS
        ? '__error'
        : '__errno_location';
    _errno = _library.lookupFunction<_ErrnoNative, _ErrnoDart>(errnoSymbol);
  }

  /// EINTR, the one errno a signal can turn into a spurious failure.
  static const _eintr = 4;

  final DynamicLibrary _library;
  late final _ChmodDart _chmod;
  late final _ErrnoDart _errno;

  @override
  Future<void> restrict(FileSystemEntity entity, _PathKind kind) async {
    final mode = kind == _PathKind.directory
        ? PrivateFileModes.directoryMode
        : PrivateFileModes.fileMode;
    await _requirePathType(entity.path, kind);
    final nativePath = entity.absolute.path.toNativeUtf8();
    try {
      while (true) {
        if (_chmod(nativePath, mode) == 0) break;
        final error = _errno().value;
        if (error != _eintr) {
          throw FileSystemException(
            'private_file_modes_chmod:$error',
            entity.path,
          );
        }
      }
    } finally {
      malloc.free(nativePath);
    }
    // Verified, not assumed: the mode the caller asked for is the mode on disk,
    // or the caller is told the secret is still readable by someone else.
    final actualMode = (await entity.stat()).mode & 0x1ff;
    if (actualMode != mode) {
      throw FileSystemException(
        'private_file_modes_mode:$actualMode',
        entity.path,
      );
    }
  }
}

final class _WindowsModes implements _ModeImplementation {
  const _WindowsModes();

  @override
  Future<void> restrict(FileSystemEntity entity, _PathKind kind) async {
    // The Application Support directory inherits the user's ACL, and there is no
    // chmod-style bit to set. The type check stays: a caller that mistook a
    // missing path for a restricted one is a caller with a bug on every
    // platform.
    await _requirePathType(entity.path, kind);
  }
}
