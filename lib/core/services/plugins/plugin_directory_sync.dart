import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;

import '../skills/skill_archive.dart' show safeZipEntryName;
import 'plugin_data_merge.dart';
import 'plugin_folder_policy.dart';
import 'plugin_manifest.dart';

/// Plugin directory carriage for LAN sync (U-Sync).
///
/// Shaped like `SkillDirectorySync` on purpose: a plugin travels as a zip keyed
/// by a content hash over the sorted `relpath\0digest` lines, lands in staging,
/// and is swapped in. Unpacking reuses `extractSkillArchive`, so zip-slip and
/// size caps are the same code the import flow trusts.
///
/// The one thing it does that the skill plane does not: a file matched by a
/// `union` rule is **merged** with the local copy instead of replaced, so two
/// devices writing the same day's ledger keep both sets of records.
class PluginDirectorySync {
  PluginDirectorySync(this.root, {this.scratchRoot});

  /// The plugins root (`<appData>/plugins`).
  final Directory root;

  /// Where staging lives; defaults to the root itself with a dot prefix, so a
  /// leftover is visible in a directory listing rather than hidden elsewhere.
  final Directory? scratchRoot;

  static const String _scratchPrefix = '.sync-new-';

  Directory _scratch(String pluginId) {
    final base = scratchRoot ?? root;
    return Directory(p.join(base.path, '$_scratchPrefix$pluginId'));
  }

  /// The whole plugin folder as one zip, plus the hash that names its content.
  ///
  /// `.sync-*` scratch never travels: it is this plane's own bookkeeping.
  Future<({String hash, List<int> bytes})> exportZip(String pluginId) async {
    final folder = _pluginDir(pluginId);
    if (!await folder.exists()) {
      throw FormatException('no plugin "$pluginId"');
    }
    final archive = Archive();
    final digests = <String>[];
    final stamps = <String, int>{};
    await for (final entity in folder.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.posix.joinAll(
        p.split(p.relative(entity.path, from: folder.path)),
      );
      if (!_travels(relative)) continue;
      final bytes = await entity.readAsBytes();
      final stat = await entity.stat();
      // The clock travels in a manifest rather than in the zip's date field:
      // that field is a DOS timestamp, and it does not survive a round trip
      // across timezones (measured here: it decoded eight hours off, which
      // made every peer copy look older and froze LWW on the local side).
      stamps[relative] = stat.modified.millisecondsSinceEpoch;
      archive.addFile(ArchiveFile.bytes(relative, bytes));
      digests.add('$relative\u0000${sha256.convert(bytes)}');
    }
    digests.sort();
    final hash = sha256.convert(utf8.encode(digests.join('\n'))).toString();
    // Not a plugin file: `_travels` keeps the same name out of `hashOf`, and
    // `_extract` never writes it to disk. It only carries the clocks.
    archive.addFile(
      ArchiveFile.bytes(stampsName, utf8.encode(jsonEncode(stamps))),
    );
    return (hash: hash, bytes: ZipEncoder().encodeBytes(archive));
  }

  /// Applies a peer's zip. Returns the files it merged rather than replaced.
  ///
  /// A plain file is decided by its own mtime against the local one (see
  /// [_peerFileWins]); [remoteIsNewer] is only the union merge's fallback for
  /// a record that carries no clock of its own.
  Future<List<String>> applyZip(
    String pluginId,
    List<int> bytes, {
    required bool remoteIsNewer,
    List<PluginMergeRule> rules = const <PluginMergeRule>[],
  }) async {
    final target = _pluginDir(pluginId);
    // One stamp per apply, created the first time a file is actually replaced:
    // a folder-wide copy per landing grew without bound and copied `data/` on
    // every session, most of which replace nothing.
    int? runStamp;
    final staging = _scratch(pluginId);
    if (await staging.exists()) await staging.delete(recursive: true);
    await staging.create(recursive: true);

    // The unpacker hands back each entry's own clock: the staging file it
    // writes carries a fresh mtime, and the zip's date field is the only
    // record of when the sender last touched it.
    final stamps = await _extract(bytes, staging);

    final merged = <String>[];
    final written = <String>[];
    await for (final entity in staging.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.posix.joinAll(
        p.split(p.relative(entity.path, from: staging.path)),
      );
      final local = File(p.join(target.path, relative));
      final rule = _ruleFor(rules, relative);
      final isUnion = rule != null && rule.mode == PluginMergeMode.union;

      // LWW is decided per file, not per folder, and the clock is the file's
      // own mtime (ADR 0003's file family: "a file is what its size and mtime
      // say it is"). `remoteIsNewer` is the caller's whole-folder guess and is
      // only used as the union merge's fallback now.
      if (!isUnion && await local.exists()) {
        final localStat = await local.stat();
        final localHash = sha256.convert(await local.readAsBytes()).toString();
        final peerHash = sha256.convert(await entity.readAsBytes()).toString();
        if (!_peerFileWins(
          peerMtimeMs: stamps[relative] ?? 0,
          peerHash: peerHash,
          localMtimeMs: localStat.modified.millisecondsSinceEpoch,
          localHash: localHash,
        )) {
          continue;
        }
        runStamp ??= DateTime.now().millisecondsSinceEpoch;
        await _stageSuperseded(target, relative, local, runStamp);
      }

      await local.parent.create(recursive: true);
      if (isUnion && await local.exists()) {
        try {
          final mergedText = PluginDataMerge.merge(
            rule: rule,
            local: await local.readAsString(),
            remote: await entity.readAsString(),
            remoteIsNewer: remoteIsNewer,
          );
          if (mergedText is String) {
            await local.writeAsString(mergedText);
            merged.add(relative);
            written.add(relative);
            continue;
          }
        } catch (error) {
          // Unreadable or unparseable: fall through to the peer's copy, the
          // same outcome as LWW. One bad file must not block the rest.
          debugPrint(
            'plugin sync: merge of $pluginId/$relative failed: $error',
          );
        }
      }
      await entity.copy(local.path);
      written.add(relative);
    }

    await staging.delete(recursive: true);
    return merged;
  }

  /// Removes a plugin's folder after its record has left this device.
  ///
  /// A peer's row deletion is an uninstall here, and a folder that outlived its
  /// row is one the next `refresh` publishes again — the plugin would come back
  /// from a folder the bin was never asked to keep. A folder that is already
  /// gone is the state this call wants, so it is not an error.
  Future<void> deleteFolder(String pluginId) async {
    final folder = _pluginDir(pluginId);
    try {
      if (await folder.exists()) await folder.delete(recursive: true);
    } on PathNotFoundException {
      // Gone between the check and the delete: already the end state.
    } catch (error) {
      debugPrint('plugin sync: could not delete ${folder.path}: $error');
    }
  }

  /// Which of two versions of the same file wins.
  ///
  /// The newer mtime wins. An exact tie — two writes inside the same second,
  /// which is all a zip can express — falls to the larger content hash, so both
  /// devices reach the same verdict from the same two values and the folder
  /// still converges. (`peerWorkspaceFileWins` breaks its tie by device id, but
  /// that decision sits where both ids are in scope; this one is reached from
  /// four call sites that do not carry them, and symmetry is what matters.)
  static bool _peerFileWins({
    required int peerMtimeMs,
    required String peerHash,
    required int localMtimeMs,
    required String localHash,
  }) {
    if (peerMtimeMs != localMtimeMs) return peerMtimeMs > localMtimeMs;
    return peerHash.compareTo(localHash) > 0;
  }

  /// Keeps the copy the merge is about to replace.
  ///
  /// Outside `data/` and outside the plugin's own sight: `_travels` keeps it
  /// out of the next export, and `sweep` does not touch it — it is the user's
  /// only way back to a file a peer overwrote.
  Future<void> _stageSuperseded(
    Directory target,
    String relative,
    File local,
    int stamp,
  ) async {
    final copy = File(
      p.join(
        target.path,
        supersededDirName,
        '$stamp',
        p.joinAll(relative.split('/')),
      ),
    );
    await copy.parent.create(recursive: true);
    await local.copy(copy.path);
    await _pruneSuperseded(target);
  }

  /// Keeps the newest [maxSupersededRuns] runs and drops the rest: a stash that
  /// grows without bound is a leak wearing a recovery story.
  Future<void> _pruneSuperseded(Directory target) async {
    final stash = Directory(p.join(target.path, supersededDirName));
    if (!await stash.exists()) return;
    final runs = <Directory>[];
    await for (final entity in stash.list(followLinks: false)) {
      if (entity is Directory) runs.add(entity);
    }
    if (runs.length <= maxSupersededRuns) return;
    runs.sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final run in runs.take(runs.length - maxSupersededRuns)) {
      try {
        await run.delete(recursive: true);
      } catch (error) {
        debugPrint('plugin sync: could not prune ${run.path}: $error');
      }
    }
  }

  /// Local files that ride the wire as they are.
  ///
  /// `.install.json` is this device's record of what it installed and of the
  /// code hash `isModified` compares against; a peer's copy would rewrite the
  /// baseline and make a locally edited plugin look pristine.
  bool _travels(String relative) =>
      !_isScratch(relative) &&
      !relative.startsWith('$supersededDirName/') &&
      relative != installRecordName;

  static const String supersededDirName = pluginSupersededDirName;

  /// The install record's name, excluded from the wire.
  static const String installRecordName = pluginInstallRecordName;

  /// How many superseded runs are kept. Each one holds only the files that a
  /// peer actually replaced, so this is a recovery window, not an archive.
  static const int maxSupersededRuns = 8;

  /// Carried inside the archive, never written to the plugin folder: it is
  /// the file clocks, and it starts with `.sync-` so `_travels` and `sweep`
  /// both leave it alone even if one ever lands on disk.
  static const String stampsName = '.sync-stamps.json';

  static const int maxZipBytes = 64 * 1024 * 1024;
  static const int maxExtractedBytes = 128 * 1024 * 1024;

  /// A folder with 1000 files needs a few kilobytes of stamps; anything
  /// larger is not a stamp manifest.
  static const int maxStampsBytes = 1024 * 1024;

  /// Unpacks a peer's zip into [staging].
  ///
  /// The skill archive's unpacker cannot be reused verbatim: it narrows the tree
  /// to a skill root and insists on `SKILL.md`, which a plugin does not have.
  /// What is reused is the part that matters — `safeZipEntryName` refuses
  /// zip-slip — plus the same size discipline.
  Future<Map<String, int>> _extract(List<int> bytes, Directory staging) async {
    if (bytes.length > maxZipBytes) {
      throw const FormatException('plugin zip exceeds 64 MB');
    }
    final archive = ZipDecoder().decodeBytes(bytes);
    final entries = <String, ArchiveFile>{};
    final stamps = <String, int>{};
    for (final file in archive) {
      if (!file.isFile || file.isSymbolicLink) continue;
      final name = safeZipEntryName(file.name);
      if (name == null) continue;
      if (name == stampsName) {
        // The size discipline below only sees `entries`, so this branch has to
        // check its own: `content` decompresses the entry, and the number that
        // bounds it is the *sender's* declared size. Without this, the same
        // payload under this name expands in full (measured: 640 KB of zeros →
        // +423 MB resident) while the identical payload under any other name is
        // refused before anything is allocated.
        if (file.size > maxStampsBytes) {
          throw const FormatException('plugin stamp manifest exceeds 1 MB');
        }
        try {
          final decoded = jsonDecode(utf8.decode(file.content as List<int>));
          if (decoded is Map) {
            for (final e in decoded.entries) {
              final value = e.value;
              if (value is int) stamps[e.key as String] = value;
            }
          }
        } catch (error) {
          debugPrint('plugin sync: unreadable stamp manifest: $error');
        }
        continue;
      }
      entries[name] = file;
    }
    if (entries.isEmpty) {
      throw const FormatException('plugin zip contains no files');
    }
    final total = entries.values.fold<int>(0, (sum, file) => sum + file.size);
    if (total > maxExtractedBytes) {
      throw const FormatException('extracted plugin exceeds 128 MB');
    }
    final root = p.canonicalize(staging.path);
    for (final entry in entries.entries) {
      final destination = File(p.join(staging.path, entry.key));
      // `safeZipEntryName` rejects `..` and leading `/`, but `C:/x` is an
      // absolute path on Windows: joining it would leave the staging folder.
      if (!p.isWithin(root, p.canonicalize(destination.path))) {
        throw const FormatException('zip-slip');
      }
      await destination.parent.create(recursive: true);
      await destination.writeAsBytes(entry.value.content as List<int>);
    }
    return stamps;
  }

  /// Folder hashes for [ids] that exist on this device.
  Future<Map<String, String>> hashesOf(Set<String> ids) async {
    final out = <String, String>{};
    for (final id in ids) {
      final hash = await hashOf(id);
      if (hash != null) out[id] = hash;
    }
    return out;
  }

  /// The content hash of one installed plugin's folder, or null when it is not
  /// installed. Cheap to call per session: the hash is one directory walk.
  Future<String?> hashOf(String id) async {
    final folder = _pluginDir(id);
    if (!await folder.exists()) return null;
    final digests = <String>[];
    await for (final entity in folder.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.posix.joinAll(
        p.split(p.relative(entity.path, from: folder.path)),
      );
      if (!_travels(relative)) continue;
      digests.add(
        '$relative\u0000${sha256.convert(await entity.readAsBytes())}',
      );
    }
    if (digests.isEmpty) return null;
    digests.sort();
    return sha256.convert(utf8.encode(digests.join('\n'))).toString();
  }

  /// The folder an installed plugin lives in, or null when [pluginId] is not a
  /// safe path segment.
  ///
  /// The same resolver a restore uses ([pluginFolderIn]), so "where a plugin
  /// could be installed" is one rule for the plane and the bin.
  Directory? folderOf(String pluginId) => pluginFolderIn(root, pluginId);

  /// A zip for one plugin at [dirHash], cached beside the root so a retried
  /// push does not rebuild it. Null when the folder has moved on since.
  Future<File?> zipToCache({
    required String pluginId,
    required String dirHash,
  }) async {
    final current = await hashOf(pluginId);
    if (current == null || current != dirHash) return null;
    final cache = Directory(p.join((scratchRoot ?? root).path, '.sync-cache'));
    await cache.create(recursive: true);
    final file = File(p.join(cache.path, '$pluginId-$dirHash.zip'));
    if (await file.exists()) return file;
    final exported = await exportZip(pluginId);
    await file.writeAsBytes(exported.bytes);
    return file;
  }

  /// Clears scratch left by an interrupted apply. Safe to call every launch.
  Future<void> sweep() async {
    if (!await root.exists()) return;
    await for (final entity in root.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (!name.startsWith(_scratchPrefix) && name != '.sync-cache') {
        continue;
      }
      if (entity is! Directory) continue;
      try {
        await entity.delete(recursive: true);
      } catch (error) {
        debugPrint('plugin sync: sweep failed for ${entity.path}: $error');
      }
    }
  }

  PluginMergeRule? _ruleFor(List<PluginMergeRule> rules, String relative) {
    for (final rule in rules) {
      if (rule.matches(relative)) return rule;
    }
    return null;
  }

  bool _isScratch(String relative) {
    return relative.split('/').any((segment) => segment.startsWith('.sync-'));
  }

  Directory _pluginDir(String id) {
    if (id.isEmpty || id.contains('..') || p.basename(id) != id) {
      throw FormatException('unsafe plugin id: $id');
    }
    return Directory(p.join(root.path, id));
  }
}
