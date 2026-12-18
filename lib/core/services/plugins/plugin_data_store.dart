import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// File-backed JSON documents for one installed plugin.
///
/// This is the global counterpart of the browser's `WorkspaceAppStorage`: the
/// plugin owns a data directory under its install folder, not a conversation
/// workspace. Only JSON/text-like files are accepted, writes are staged and
/// renamed, and all operations for one store are serialized so two bridge calls
/// cannot interleave a read-modify-write.
class PluginDataStore {
  PluginDataStore({required this.root, this.maxFiles = 512});

  final String root;

  /// Large enough for a day of records, small enough that a `store.get`
  /// round trip fits the kernel's host-call reply buffer (64 KiB in
  /// `bridge.c`); the JSON escaping is why the value cap sits below that.
  static const int maxBytes = 60 * 1024;
  final int maxFiles;

  /// The kernel's reply buffer. A value above this cannot come back through
  /// a host call at all, so the store refuses it first and says why.
  static const int kernelReplyBytes = 64 * 1024;
  static const Set<String> _extensions = {'.json', '.txt', '.md', '.csv'};
  static final RegExp _deviceName = RegExp(
    r'^(con|prn|aux|nul|conin\$|conout\$|com[1-9¹²³]|lpt[1-9¹²³])(?:[ .]|$)',
    caseSensitive: false,
  );

  Future<void> _tail = Future<void>.value();

  String _relative(String name) {
    var normalized = name.replaceAll(r'\', '/');
    // The documented API takes bare keys (`cuplivo.store('get', 'words')`);
    // the extension whitelist only decides which file the key lands in.
    if (p.posix.extension(normalized).isEmpty) normalized = '$normalized.json';
    final parts = normalized.split('/');
    if (normalized.length > 512 ||
        parts.isEmpty ||
        parts.length > 8 ||
        parts.any(
          (part) =>
              part.isEmpty ||
              part == '.' ||
              part == '..' ||
              part != part.trim() ||
              part.endsWith('.') ||
              part.contains(RegExp(r'[\\:\x00-\x1f]')) ||
              _deviceName.hasMatch(part),
        ) ||
        !_extensions.contains(p.posix.extension(normalized).toLowerCase())) {
      throw const FormatException('invalid plugin data path');
    }
    return parts.join('/');
  }

  File _file(String relative) => File(p.join(root, relative));

  Future<int> _countFiles() async {
    final dir = Directory(root);
    if (!await dir.exists()) return 0;
    var count = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File && p.posix.extension(entity.path) != '.tmp') count++;
    }
    return count;
  }

  Future<T> _locked<T>(Future<T> Function() body) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await body());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  Future<Object?> read(String name) {
    return _locked(() async {
      final relative = _relative(name);
      final file = _file(relative);
      File source = file;
      if (!await source.exists()) {
        // A write died between the backup and the rename: the previous
        // document is still in <name>.bak, so the plugin never sees it vanish.
        final backup = File('${file.path}.bak');
        if (!await backup.exists()) return null;
        source = backup;
      }
      final text = await source.readAsString();
      if (utf8.encode(text).length > maxBytes) {
        throw const FormatException(
          'value_too_large: a plugin data file must stay under 60 KiB '
          '(the host-call reply limit is 64 KiB)',
        );
      }
      return jsonDecode(text);
    });
  }

  Future<void> write(String name, Object? value) {
    return _locked(() async {
      final relative = _relative(name);
      final encoded = jsonEncode(value);
      if (utf8.encode(encoded).length > maxBytes) {
        throw const FormatException(
          'value_too_large: a plugin data value must stay under 60 KiB '
          '(the host-call reply limit is 64 KiB)',
        );
      }
      final file = _file(relative);
      await file.parent.create(recursive: true);
      // The cap is enforced where files are created, not only where they
      // are listed: otherwise it is advice, not a limit.
      if (!await file.exists() && await _countFiles() >= maxFiles) {
        throw const FormatException('quota_exceeded: too many files');
      }
      final temp = File('${file.path}.tmp');
      final backup = File('${file.path}.bak');
      await temp.writeAsString(encoded, flush: true);
      // Publish without a window where neither copy exists: move the old
      // document aside, rename the staged one in, then drop the backup. A
      // failure at either step leaves the previous document readable.
      if (await file.exists()) {
        if (await backup.exists()) await backup.delete();
        await file.rename(backup.path);
      }
      try {
        await temp.rename(file.path);
      } catch (_) {
        if (await backup.exists() && !await file.exists()) {
          await backup.rename(file.path);
        }
        rethrow;
      }
      if (await backup.exists()) await backup.delete();
    });
  }

  Future<void> delete(String name) {
    return _locked(() async {
      final relative = _relative(name);
      final file = _file(relative);
      if (await file.exists()) await file.delete();
      final backup = File('${file.path}.bak');
      if (await backup.exists()) await backup.delete();
    });
  }

  Future<List<String>> list() {
    return _locked(() async {
      final dir = Directory(root);
      if (!await dir.exists()) return const [];
      final files = <String>[];
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = p.relative(entity.path, from: root);
        if (relative.endsWith('.tmp')) continue;
        try {
          _relative(relative);
        } on FormatException {
          continue;
        }
        files.add(relative.replaceAll(r'\', '/'));
        if (files.length >= maxFiles) break;
      }
      files.sort();
      return files;
    });
  }
}
