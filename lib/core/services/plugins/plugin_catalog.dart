import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'plugin_manifest.dart';
import 'package:flutter/foundation.dart';
import 'plugin_drafts.dart';
import 'plugin_install_record.dart';

/// One directory under `<appData>/plugins`, whether or not it is a valid plugin.
///
/// A broken manifest stays visible: the list shows what is wrong instead of the
/// plugin silently disappearing (see U5's "清单有误" row).
class PluginEntry {
  const PluginEntry({required this.id, this.manifest, this.error});

  final String id;
  final PluginManifest? manifest;

  /// The first problem found while reading `plugin.json`, if any.
  final String? error;

  bool get isInstalled => manifest != null;
}

/// `<appData>/plugins` — the whole install face of the plugin system.
///
/// Layout per plugin:
/// ```
/// <id>/plugin.json      the manifest (validated on every read)
/// <id>/main.js          the entry (path from the manifest)
/// <id>/ui/*.html        optional workspace surface
/// <id>/data/**          the plugin's own storage (PluginDataStore)
/// <id>/.disabled      marker: present means "installed but not running"
/// ```
/// The marker is dot-prefixed so it is not part of the code hash or a
/// Kelivo-compatible export; the old unprefixed name is read once and renamed.
class PluginCatalog {
  PluginCatalog({
    required this.directory,
    Future<ByteData> Function(String key)? assets,
  }) : assets = assets ?? rootBundle.load;

  final Directory directory;

  /// Where the bundled samples are read from. Injected so a test can serve the
  /// same bytes `installBuiltin` and the update check compare — a check that
  /// read the real bundle while the installer read a fixture would compare two
  /// different worlds.
  final Future<ByteData> Function(String key) assets;

  static const String manifestName = 'plugin.json';
  static const String disabledMarker = '.disabled';

  /// The marker shipped before the dot rename. Read once, migrated in place;
  /// never written again.
  static const String legacyDisabledMarker = 'disabled';
  static const String dataDirName = 'data';

  Future<List<PluginEntry>> scan() async {
    if (!await directory.exists()) return const <PluginEntry>[];
    await _recoverAll();
    final entries = <String, PluginEntry>{};
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final id = p.basename(entity.path);
      if (!isInstalledFolderName(id)) continue;
      final manifestFile = File(p.join(entity.path, manifestName));
      if (!await manifestFile.exists()) continue;
      try {
        final decoded = jsonDecode(await manifestFile.readAsString());
        if (decoded is! Map) {
          throw const FormatException('plugin.json must be an object');
        }
        final manifest = PluginManifest.fromJson(
          decoded.cast<String, dynamic>(),
        );
        if (manifest.id != id) {
          throw FormatException(
            'plugin.json id "${manifest.id}" does not match its folder "$id"',
          );
        }
        entries[id] = PluginEntry(id: id, manifest: manifest);
      } on FormatException catch (error) {
        entries[id] = PluginEntry(id: id, error: error.message);
      } catch (error) {
        entries[id] = PluginEntry(id: id, error: '$error');
      }
    }
    final list = entries.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    return list;
  }

  Future<PluginEntry?> read(String id) async {
    final dir = _dir(id);
    final manifestFile = File(p.join(dir.path, manifestName));
    if (!await manifestFile.exists()) return null;
    try {
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map) {
        throw const FormatException('plugin.json must be an object');
      }
      final manifest = PluginManifest.fromJson(decoded.cast<String, dynamic>());
      if (manifest.id != id) {
        throw FormatException(
          'plugin.json id "${manifest.id}" does not match its folder "$id"',
        );
      }
      return PluginEntry(id: id, manifest: manifest);
    } on FormatException catch (error) {
      return PluginEntry(id: id, error: error.message);
    }
  }

  /// The entry script exactly as the plugin shipped it.
  ///
  /// Nothing is prepended: the table→GenUI serializer is compiled into
  /// `lua.wasm` (round 2d), so `cuplivo.genui` already exists in the sandbox.
  Future<String> readScript(String id) async {
    final entry = await read(id);
    final manifest = entry?.manifest;
    if (manifest == null) {
      throw StateError('plugin $id is not installed');
    }
    final file = File(p.join(_dir(id).path, manifest.entry));
    if (!await file.exists()) {
      throw StateError('plugin $id has no ${manifest.entry}');
    }
    return file.readAsString();
  }

  Future<bool> isEnabled(String id) async =>
      await _disabledMarkerFor(id) == null;

  Future<void> setEnabled(String id, bool enabled) async {
    final marker = File(p.join(_dir(id).path, disabledMarker));
    await _disabledMarkerFor(id);
    if (enabled) {
      if (await marker.exists()) await marker.delete();
      return;
    }
    await marker.parent.create(recursive: true);
    await marker.writeAsString('');
  }

  /// The disabled marker for [id], preferring the dot name and migrating the
  /// old unprefixed one once, in place.
  Future<File?> _disabledMarkerFor(String id) async {
    final dir = _dir(id);
    final current = File(p.join(dir.path, disabledMarker));
    final legacy = File(p.join(dir.path, legacyDisabledMarker));
    if (await current.exists()) {
      // A half-migrated folder must not keep the old marker as a second gate.
      if (await legacy.exists()) await legacy.delete();
      return current;
    }
    if (!await legacy.exists()) return null;
    await legacy.rename(current.path);
    return current;
  }

  /// Copies a plugin folder in, replacing any previous install of the same id.
  ///
  /// Validation happens before anything is written, so a bad manifest leaves the
  /// previous install untouched. A replacement is all-or-nothing (U-Versioning
  /// B): the old code is either moved to `.trash` (when the user edited it) or
  /// dropped, never half-replaced file by file, and `data/` never moves. [source]
  /// is what `.install.json` records — `folder` for a picked directory, `zip`
  /// for an unpacked archive.
  Future<PluginManifest> install(
    Directory folder, {
    required String source,
  }) async {
    final manifestFile = File(p.join(folder.path, manifestName));
    if (!await manifestFile.exists()) {
      throw const FormatException('the folder has no plugin.json');
    }
    final decoded = jsonDecode(await manifestFile.readAsString());
    if (decoded is! Map) {
      throw const FormatException('plugin.json must be an object');
    }
    final manifest = PluginManifest.fromJson(decoded.cast<String, dynamic>());
    if (!await File(p.join(folder.path, manifest.entry)).exists()) {
      throw FormatException('the folder has no ${manifest.entry}');
    }

    await directory.create(recursive: true);

    // Built beside the target and swapped in with one rename: until the swap,
    // the installed copy is untouched, and a kill mid-copy leaves a complete
    // `.new` that `_recover()` promotes on the next launch.
    final staging = _staging(manifest.id);
    if (await staging.exists()) await staging.delete(recursive: true);
    await staging.create(recursive: true);
    await for (final entity in folder.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: folder.path);
      // The draft's ownership record is not plugin code. A draft is now a
      // real folder under `.drafts`, so it would otherwise be copied into the
      // installed tree and then travel to peers.
      if (p.split(relative).length == 1 &&
          p.basename(relative) == PluginDrafts.metaName) {
        continue;
      }
      final destination = File(p.join(staging.path, relative));
      await destination.parent.create(recursive: true);
      await entity.copy(destination.path);
    }
    await _commitInstall(manifest, staging, source: source);
    return manifest;
  }

  /// Loads one of the samples shipped in `assets/plugins/builtin/`.
  ///
  /// The asset bundle cannot enumerate a folder, so `builtin/index.json` lists
  /// each sample's files. Writing goes through the same validation as a
  /// downloaded plugin: a sample that stopped being valid does not install.
  Future<PluginManifest> installBuiltin(
    String id, {
    String indexAsset = builtinIndexAsset,
    Future<ByteData> Function(String key)? load,
  }) async {
    final installed = await _installBuiltin(
      id,
      indexAsset: indexAsset,
      load: load,
    );
    return installed.manifest;
  }

  /// The same install, reporting where a replaced copy went.
  Future<({PluginManifest manifest, Directory? staged})> _installBuiltin(
    String id, {
    String indexAsset = builtinIndexAsset,
    Future<ByteData> Function(String key)? load,
  }) async {
    final files = await _builtinFiles(id, load: load, indexAsset: indexAsset);
    final manifestBytes = files[manifestName];
    if (manifestBytes == null) {
      throw FormatException('builtin "$id" ships no $manifestName');
    }
    final decoded = jsonDecode(utf8.decode(manifestBytes));
    if (decoded is! Map) {
      throw const FormatException('plugin.json must be an object');
    }
    final manifest = PluginManifest.fromJson(decoded.cast<String, dynamic>());
    if (manifest.id != id) {
      throw FormatException('builtin "$id" declares id "${manifest.id}"');
    }

    await directory.create(recursive: true);
    final staging = _staging(id);
    if (await staging.exists()) await staging.delete(recursive: true);
    await staging.create(recursive: true);
    for (final entry in files.entries) {
      final destination = File(p.join(staging.path, entry.key));
      await destination.parent.create(recursive: true);
      await destination.writeAsBytes(entry.value);
    }
    final staged = await _commitInstall(
      manifest,
      staging,
      source: 'builtin',
      bundledCodeHash: PluginInstallRecord.hashTree(files),
    );
    return (manifest: manifest, staged: staged);
  }

  /// The files a bundled sample ships, read from the asset bundle: name → bytes.
  ///
  /// One reader for the installer and for the update check, so "what the package
  /// has" means the same set of files on both sides.
  Future<Map<String, List<int>>> _builtinFiles(
    String id, {
    Future<ByteData> Function(String key)? load,
    String indexAsset = builtinIndexAsset,
  }) async {
    final read = load ?? assets;
    final indexRaw = await read(indexAsset);
    final index = jsonDecode(utf8.decode(_bytesOf(indexRaw)));
    if (index is! Map || index['plugins'] is! List) {
      throw const FormatException('builtin/index.json is malformed');
    }
    Map<String, dynamic>? entry;
    for (final raw in index['plugins'] as List) {
      if (raw is Map && raw['id'] == id) {
        entry = raw.cast<String, dynamic>();
        break;
      }
    }
    if (entry == null) {
      throw FormatException('no builtin plugin named "$id"');
    }
    final listed = entry['files'];
    if (listed is! List || listed.isEmpty) {
      throw FormatException('builtin plugin "$id" lists no files');
    }
    final base = '$builtinRoot$id/';
    final files = <String, List<int>>{};
    for (final file in listed) {
      final name = '$file';
      if (name.contains('..')) {
        throw FormatException('builtin "$id" lists an unsafe file: $name');
      }
      files[name] = _bytesOf(await read('$base$name'));
    }
    return files;
  }

  /// The hash of the files the package ships for [id] right now, or null when
  /// the sample is not bundled or its assets cannot be read.
  ///
  /// A sample's handful of files is cheap next to the scan `refresh` already
  /// does, and this is what makes "the author edited the sample and forgot the
  /// version" visible instead of invisible.
  Future<String?> builtinCodeHash(
    String id, {
    Future<ByteData> Function(String key)? load,
    String indexAsset = builtinIndexAsset,
  }) async {
    try {
      return PluginInstallRecord.hashTree(
        await _builtinFiles(id, load: load, indexAsset: indexAsset),
      );
    } catch (_) {
      return null;
    }
  }

  /// The hash of the code on disk for [id].
  Future<String?> installedCodeHash(String id) =>
      PluginInstallRecord.codeHashOf(_dir(id));

  /// Replaces the code of [manifest]'s id with [staging] and records its origin.
  ///
  /// This is the one place the all-or-nothing rule lives (U-Versioning B): a
  /// folder install and a bundled install both go through it, so neither can
  /// leave a file the new version dropped, and neither can take `data/` with it.
  /// The user's own edits are moved to `.trash` rather than deleted.
  ///
  /// Returns the `.trash` folder the previous copy was moved to, or null when
  /// nothing had to be kept. The ownership decision is made here and nowhere
  /// else, and the caller reports what it did.
  Future<Directory?> _commitInstall(
    PluginManifest manifest,
    Directory staging, {
    required String source,
    String? bundledCodeHash,
  }) async {
    final id = manifest.id;
    final target = _dir(id);
    Directory? staged;
    if (await target.exists()) {
      // "Ours to delete" is a fact about the *previous* install, not about the
      // one being written: a copy the user imported from a folder records
      // itself as its own baseline, so hashing says "unmodified" and deleting
      // it would be silent data loss. Only a copy the package wrote, untouched
      // since, can be replaced this way; everything else is staged into
      // `.trash` first.
      final previous = await PluginInstallRecord.read(target);
      final packageOwnsCopy = previous != null && previous.source == 'builtin';
      if (!packageOwnsCopy || await isModified(id)) {
        staged = await _stageForUpdate(id);
      } else {
        await _deleteCodeFiles(target);
      }
    }
    await _swapIn(id, staging, target);
    await _recordInstall(
      id,
      source: source,
      version: manifest.version,
      bundledCodeHash: bundledCodeHash,
    );
    return staged;
  }

  /// Removes a plugin's code, keeping its own `data/` and the sync stash.
  Future<void> _deleteCodeFiles(Directory target) async {
    await for (final entity in target.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == dataDirName || name == supersededDirName) continue;
      await entity.delete(recursive: true);
    }
  }

  /// The exact bytes of a bundled asset.
  ///
  /// A desktop asset bundle hands back a view into a larger buffer;
  /// `buffer.asUint8List()` would include that leading region.
  static Uint8List _bytesOf(ByteData data) =>
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);

  static const String builtinRoot = 'assets/plugins/builtin/';
  static const String builtinIndexAsset = '${builtinRoot}index.json';

  static const List<String> _workingSuffixes = ['.new', '.old', '.data-stash'];

  static bool _suffixed(String name) =>
      _workingSuffixes.any((suffix) => name.endsWith(suffix));

  /// Whether [name] is a folder `scan()` treats as an installed plugin, rather
  /// than a dot directory or one of the installer's own working names.
  ///
  /// The creator's `plugin_new(from:)` uses this before reading a folder: a
  /// plugin id such as `daily-tokens.new` is a valid id *and* a staging
  /// leftover, and seeding from one would copy a tree `_recoverAll` deletes.
  static bool isInstalledFolderName(String name) =>
      name.isNotEmpty && !name.startsWith('.') && !_suffixed(name);

  /// Repairs every id that an interrupted install left a working folder for.
  Future<void> _recoverAll() async {
    final bases = <String>{};
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      for (final suffix in _workingSuffixes) {
        if (name.endsWith(suffix) && name.length > suffix.length) {
          bases.add(name.substring(0, name.length - suffix.length));
        }
      }
    }
    for (final base in bases) {
      try {
        await _recover(base);
      } catch (error) {
        debugPrint('plugin catalog: recovery for "$base" failed: $error');
      }
    }
  }

  Directory _staging(String id) => Directory('${_dir(id).path}.new');
  Directory _previous(String id) => Directory('${_dir(id).path}.old');

  /// Copies [staging] over the installed folder, **never touching `data/`**.
  ///
  /// The earlier design moved `data/` into the staging folder and renamed the
  /// staged tree in. That is atomic, but it puts the user's data inside a folder
  /// the recovery path deletes when the target still exists — so an interrupted
  /// *reinstall* silently destroyed data the uninstall dialog had promised to
  /// keep. Here the code files are replaced file by file and `data/` simply
  /// never moves: an interruption leaves a half-updated file set (the next
  /// install fixes it) and the data intact.
  Future<void> _swapIn(String id, Directory staging, Directory target) async {
    await target.create(recursive: true);
    await for (final entity in staging.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: staging.path);
      if (p.split(relative).first == dataDirName) continue;
      final destination = File(p.join(target.path, relative));
      await destination.parent.create(recursive: true);
      await entity.copy(destination.path);
    }
    await staging.delete(recursive: true);
  }

  /// Repairs whatever an interrupted install left behind.
  ///
  /// Only one case is recoverable and only one is safe to delete:
  /// a complete staged tree with no target is a first install to promote; a
  /// staged tree beside an existing target is leftover code (it never holds
  /// `data/`), so it goes.
  Future<void> _recover(String id) async {
    final target = _dir(id);
    final staging = _staging(id);
    final previous = _previous(id);
    if (!await target.exists() && await staging.exists()) {
      await staging.rename(target.path);
    } else if (await staging.exists()) {
      await staging.delete(recursive: true);
    }
    if (await previous.exists()) await previous.delete(recursive: true);
    // Legacy suffix from the pre-atomic installer.
    final legacy = Directory('${target.path}.data-stash');
    if (await legacy.exists()) {
      final data = Directory(p.join(target.path, dataDirName));
      if (!await data.exists() && await target.exists()) {
        await legacy.rename(data.path);
      } else {
        await legacy.delete(recursive: true);
      }
    }
  }

  /// Removes the plugin. `keepData` leaves `<id>/data` behind for a reinstall.
  /// Writes the `.install.json` baseline: the version this device now has, and
  /// the hash its code files had the moment they landed.
  Future<void> _recordInstall(
    String id, {
    required String source,
    required String version,
    String? bundledCodeHash,
  }) async {
    final dir = _dir(id);
    final hash = await PluginInstallRecord.codeHashOf(dir);
    if (hash == null) return;
    await PluginInstallRecord.write(
      dir,
      PluginInstallRecord(
        source: source,
        version: version,
        installedAt: DateTime.now().toUtc(),
        codeHash: hash,
        bundledCodeHash: bundledCodeHash,
      ),
    );
  }

  /// The version this device installed, without reading the whole manifest.
  Future<String?> installedVersion(String id) async {
    final dir = _dir(id);
    if (!await dir.exists()) return null;
    final record = await PluginInstallRecord.read(dir);
    if (record != null) return record.version;
    final entry = await read(id);
    return entry?.manifest?.version;
  }

  /// True when the folder no longer matches what was installed — the user
  /// edited it. A plugin with no record counts as unmodified: there is nothing
  /// to compare against, and refusing to update forever would be worse.
  Future<bool> isModified(String id) async {
    final dir = _dir(id);
    if (!await dir.exists()) return false;
    // Migrate before hashing: a legacy `disabled` file must not count as a
    // user edit, and after this line it is a dot-entry either way.
    await _disabledMarkerFor(id);
    final record = await PluginInstallRecord.read(dir);
    if (record == null) return false;
    final current = await PluginInstallRecord.codeHashOf(dir);
    return current != null && current != record.codeHash;
  }

  /// The install record beside [id], or null when it has none.
  Future<PluginInstallRecord?> installRecord(String id) =>
      PluginInstallRecord.read(_dir(id));

  /// Where a replaced folder goes: `<plugins>/.trash/<id>-<stamp>/`.
  ///
  /// Not the recycle bin service: that one stages typed bodies (a skill body, a
  /// conversation) and a plugin folder is not one of its kinds yet. A folder the
  /// user can rename back is the honest minimum, and it is visible in a listing
  /// rather than buried.
  /// The stash the sync plane keeps beside a plugin's own files.
  static const String supersededDirName = '.superseded';

  /// How many replaced folders are kept per plugin. Each one is the whole
  /// previous code tree, so this is a recovery window, not an archive.
  static const int maxTrashRuns = 5;

  Future<Directory?> _stageForUpdate(String id) async {
    final dir = _dir(id);
    if (!await dir.exists()) return null;
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final trash = Directory(p.join(directory.path, '.trash', '$id-$stamp'));
    await trash.create(recursive: true);
    // Code only: `data/` is the user's, and an update keeps it where it is. The
    // sync stash is code-adjacent but is the only way back to a file a peer
    // overwrote, so an update must not take it either.
    await for (final entity in dir.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == dataDirName || name == supersededDirName) continue;
      await entity.rename(p.join(trash.path, name));
    }
    await _pruneTrash(id);
    return trash;
  }

  /// Keeps the newest [maxTrashRuns] folders this file staged for [id].
  ///
  /// Every install over a copy the package did not write lands here, so without
  /// a bound a folder imported twice a day keeps every tree it ever replaced.
  /// It is a recovery window, not an archive — the same rule the sync stash
  /// follows. Only entries named `<id>-<stamp>` are candidates: another plugin's
  /// stash, and anything else a user put in `.trash/`, are not this method's.
  Future<void> _pruneTrash(String id) async {
    final root = Directory(p.join(directory.path, '.trash'));
    if (!await root.exists()) return;
    final runs = <Directory>[];
    for (final entity in await root.list(followLinks: false).toList()) {
      if (entity is! Directory) continue;
      if (!p.basename(entity.path).startsWith('$id-')) continue;
      runs.add(entity);
    }
    if (runs.length <= maxTrashRuns) return;
    // By the filesystem's own clock: the name's fractional digits are 3 or 6
    // depending on whether the microsecond happened to be zero, so two runs in
    // one millisecond do not sort by name.
    runs.sort((a, b) {
      final at = a.statSync().modified;
      final bt = b.statSync().modified;
      final byTime = at.compareTo(bt);
      return byTime != 0
          ? byTime
          : p.basename(a.path).compareTo(p.basename(b.path));
    });
    for (final run in runs.take(runs.length - maxTrashRuns)) {
      try {
        await run.delete(recursive: true);
      } catch (error) {
        debugPrint('plugin update: could not prune ${run.path}: $error');
      }
    }
  }

  /// Installs [id], replacing whatever is there and keeping `data/`.
  ///
  /// Returns the folder the previous copy was moved to, or null when that copy
  /// was the package's own and untouched (nothing had to be kept). An update
  /// never merges: a new version's files are the whole program, and half of one
  /// is not a program (U-Versioning B).
  Future<Directory?> updateBuiltin(String id) async {
    // `installBuiltin` replaces the code through the same all-or-nothing path a
    // folder import uses; a file the old version left behind cannot survive.
    // Whether the previous copy may be deleted is decided there, once — this
    // reports what it kept rather than asking a second opinion here.
    final installed = await _installBuiltin(id);
    return installed.staged;
  }

  Future<void> remove(String id, {bool keepData = true}) async {
    final dir = _dir(id);
    if (!await dir.exists()) return;
    if (!keepData) {
      await dir.delete(recursive: true);
      return;
    }
    await for (final entity in dir.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == dataDirName) continue;
      await entity.delete(recursive: true);
    }
  }

  /// True when the plugin left data behind after being removed.
  Future<bool> hasKeptData(String id) async {
    final dir = _dir(id);
    if (!await dir.exists()) return false;
    final data = Directory(p.join(dir.path, dataDirName));
    if (!await data.exists()) return false;
    await for (final _ in data.list(recursive: true)) {
      return true;
    }
    return false;
  }

  /// The folder an installed plugin lives in. Public because the
  /// runtime needs a base URL that resolves a page's relative assets
  /// (`file://<dir>/`), and rebuilding that path elsewhere would
  /// duplicate the safety check inside [_dir].
  String dirOf(String id) => _dir(id).path;

  Directory _dir(String id) {
    if (id.isEmpty || id.contains('..') || p.basename(id) != id) {
      throw FormatException('unsafe plugin id: $id');
    }
    return Directory(p.join(directory.path, id));
  }
}
