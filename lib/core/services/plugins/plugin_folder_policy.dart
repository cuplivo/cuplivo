import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../utils/app_directories.dart';
import 'plugin_manifest.dart';

/// The names and the one path rule every layer that handles a plugin folder
/// shares.
///
/// A plugin's folder is touched by three systems — the catalog (install,
/// update, uninstall), the sync plane (the folder blob), and the recycle bin (the
/// staged copy) — and they must agree on which entries are code, which are the
/// user's, and where an id may point. Restating those names per file is how an
/// update stages `data/` one release and not the next.

/// The manifest, and the marker of what a folder is.
const String pluginManifestName = 'plugin.json';

/// The plugin's own storage. Never code, never synced as code, never staged.
const String pluginDataDirName = 'data';

/// The sync plane's stash of the files a peer replaced, beside the live tree.
const String pluginSupersededDirName = '.superseded';

/// This device's record of what it installed, and of the hash that record
/// compares against. Device-local bookkeeping — a copy in the bin would travel
/// back as a second install baseline.
const String pluginInstallRecordName = '.install.json';

/// The top-level entries that stay where they are when a plugin's code is
/// staged into the recycle bin.
///
/// Everything else moves: a folder put back without its `data/` was never the
/// folder that left, and a restore that carried a stale install baseline would
/// describe the installation that no longer exists.
const Set<String> pluginFolderKeepsInPlace = <String>{
  pluginDataDirName,
  pluginSupersededDirName,
  pluginInstallRecordName,
};

/// The folder of [id] under [root], or null when [id] is not a single safe path
/// segment inside it.
///
/// Plugin ids arrive from the wire (a peer's manifest names them) and from a bin
/// entry, so every path built from one goes through here — the same rule
/// `skillBodyDirectory` applies to a skill, so a restore cannot put a folder
/// where an install could not.
Directory? pluginFolderIn(Directory root, String id) {
  if (!isSafePathSegment(id)) return null;
  final rootCanonical = p.canonicalize(root.path);
  final dest = p.canonicalize(p.join(rootCanonical, id));
  if (!p.isWithin(rootCanonical, dest)) return null;
  return Directory(dest);
}

/// The manifest inside [folder], or null when there is none or it does not
/// parse.
///
/// For a folder that is not necessarily installed: a bin entry's body, or a run
/// the retired `<plugins>/.trash/` still holds. The folder *name* is never the
/// authority on which plugin this is — the manifest is, which is why adopting a
/// trash run reads it instead of parsing `<id>-<stamp>`.
Future<PluginManifest?> readPluginManifest(Directory folder) async {
  final file = File(p.join(folder.path, pluginManifestName));
  if (!await file.exists()) return null;
  try {
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) return null;
    return PluginManifest.fromJson(decoded.cast<String, dynamic>());
  } catch (_) {
    // A manifest this build cannot read is not a plugin it can install; the
    // caller decides what an unreadable copy means for the operation.
    return null;
  }
}

/// Whether [folder] still holds plugin code — anything the bin would move when
/// it stages the folder.
///
/// A folder left with only `data/` (an uninstall that kept it, or a peer's row
/// deletion that kept it the same way) has nothing to preserve: replacing it is
/// not replacing the user's code.
Future<bool> pluginFolderHasCode(Directory folder) async {
  if (!await folder.exists()) return false;
  await for (final entity in folder.list(followLinks: false)) {
    if (!pluginFolderKeepsInPlace.contains(p.basename(entity.path))) {
      return true;
    }
  }
  return false;
}

/// Removes a plugin's code from [folder], leaving the plugin's own `data/`
/// where it is — and the folder itself only when there is data left to keep.
///
/// The one rule for both endings an uninstall has: the user's choice with
/// `keepData`, and a peer's row deletion, which has no user to ask and so keeps
/// the data exactly as the default uninstall does. The install record and the
/// sync stash go with the code: they describe an installation and a file set
/// that no longer exist here.
Future<void> deletePluginCode(Directory folder) async {
  if (!await folder.exists()) return;
  for (final entity in await folder.list(followLinks: false).toList()) {
    if (p.basename(entity.path) == pluginDataDirName) continue;
    await entity.delete(recursive: true);
  }
  // A data-less plugin leaves nothing behind; a folder with data stays, so the
  // plugin's data survives until a reinstall finds it.
  if ((await folder.list(followLinks: false).toList()).isEmpty) {
    await folder.delete(recursive: true);
  }
}
