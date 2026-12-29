import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../skills/skill_archive.dart' show safeZipEntryName;
import 'plugin_catalog.dart';
import 'plugin_manifest.dart';

/// The two size caps a plugin archive is read under: the compressed bytes it may
/// weigh, and the bytes it may expand to.
///
/// They live with the import that enforces them — an archive the *user* chose,
/// not a transfer — and every reader of a plugin zip goes through
/// [readPluginImportZipBytes], which is where both are checked before anything
/// is decompressed.
const int kPluginImportMaxZipBytes = 64 * 1024 * 1024;
const int kPluginImportMaxExtractedBytes = 128 * 1024 * 1024;

/// Why a folder or archive the user picked cannot be installed.
enum PluginImportFailure {
  /// There is no `plugin.json` at the folder's root.
  noManifest,

  /// There is a `plugin.json`, but it does not pass the manifest rules.
  invalidManifest,

  /// The manifest names an entry file the folder does not contain.
  noEntry,

  /// The archive has no `plugin.json` at its root, once a single enclosing
  /// folder is stripped.
  archiveNoManifest,

  /// The archive wraps the plugin in more than one folder. Authors who zip a
  /// project folder produce this constantly, so it gets its own sentence
  /// instead of the generic "no manifest".
  archiveNested,

  /// Compressed or extracted size is over the plugin import cap.
  archiveTooLarge,

  /// An entry would land outside the staging folder (zip-slip).
  archiveUnsafePath,

  /// The bytes are not a readable zip.
  archiveUnreadable,
}

/// A picked folder or archive that is not an installable plugin.
///
/// Raised before anything is written: the UI turns [reason] into a sentence in
/// the user's language, and keeps [detail] for the second line rather than
/// hiding what the validator actually said.
class PluginImportException implements Exception {
  const PluginImportException(this.reason, {this.detail, this.entry});

  final PluginImportFailure reason;

  /// The manifest validator's own message, when there is one.
  final String? detail;

  /// The entry file the manifest named, for [PluginImportFailure.noEntry].
  final String? entry;
}

/// Reads and validates a plugin folder without writing anything.
///
/// [PluginCatalog.install] performs the same checks again before touching the
/// plugins directory. This read exists because the consent card has to be built
/// from a valid manifest, and because a failure should be explained before the
/// user is asked to grant anything.
Future<PluginManifest> readPluginImport(Directory folder) async {
  final manifestFile = File(p.join(folder.path, PluginCatalog.manifestName));
  if (!await manifestFile.exists()) {
    throw const PluginImportException(PluginImportFailure.noManifest);
  }
  Object? decoded;
  try {
    decoded = jsonDecode(await manifestFile.readAsString());
  } on FormatException catch (error) {
    throw PluginImportException(
      PluginImportFailure.invalidManifest,
      detail: error.message,
    );
  }
  if (decoded is! Map) {
    throw const PluginImportException(
      PluginImportFailure.invalidManifest,
      detail: 'plugin.json must be an object',
    );
  }
  final PluginManifest manifest;
  try {
    manifest = PluginManifest.fromJson(decoded.cast<String, dynamic>());
  } on FormatException catch (error) {
    throw PluginImportException(
      PluginImportFailure.invalidManifest,
      detail: error.message,
    );
  }
  if (!await File(p.join(folder.path, manifest.entry)).exists()) {
    throw PluginImportException(
      PluginImportFailure.noEntry,
      entry: manifest.entry,
    );
  }
  return manifest;
}

/// Unpacks [archive] into [staging] and reads the plugin it contains.
///
/// An import has to discover both the plugin id and its folder from the archive:
/// it unpacks into staging, reads the manifest, and the catalog moves it into
/// place. What matters is [safeZipEntryName] (zip-slip), the
/// [kPluginImportMaxZipBytes] / [kPluginImportMaxExtractedBytes] caps, and the
/// canonical path check before anything is written.
///
/// A zip built by "compress this folder" puts the plugin one directory down, so
/// one enclosing folder is stripped. Deeper nesting is refused with its own
/// failure rather than "no plugin.json": the author asked where the manifest
/// goes, and that is the question to answer.
Future<PluginManifest> readPluginImportZip(
  File archive,
  Directory staging,
) async {
  if (await archive.length() > kPluginImportMaxZipBytes) {
    throw const PluginImportException(PluginImportFailure.archiveTooLarge);
  }
  return readPluginImportZipBytes(await archive.readAsBytes(), staging);
}

/// Reads an archive the app already has in memory, such as a GitHub download.
///
/// [subdir] selects a folder below the archive root, for a link that points at a
/// plugin inside a repository (`.../tree/main/plugins/flashcards`). The folder
/// is taken after the enclosing folder strip, so it stays relative to the
/// repository root in both shapes.
Future<PluginManifest> readPluginImportZipBytes(
  List<int> bytes,
  Directory staging, {
  String? subdir,
}) async {
  if (bytes.length > kPluginImportMaxZipBytes) {
    throw const PluginImportException(PluginImportFailure.archiveTooLarge);
  }
  // `ZipDecoder` accepts bytes that are not a zip and hands back an empty
  // archive, which would read as "no plugin.json" for any renamed text file.
  // Every zip starts with "PK"; anything else is a file that cannot be read.
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
    throw const PluginImportException(PluginImportFailure.archiveUnreadable);
  }
  final Archive decoded;
  try {
    decoded = ZipDecoder().decodeBytes(bytes);
  } catch (error) {
    throw PluginImportException(
      PluginImportFailure.archiveUnreadable,
      detail: '$error',
    );
  }

  final entries = <String, ArchiveFile>{};
  for (final file in decoded) {
    if (!file.isFile || file.isSymbolicLink) continue;
    final String? name;
    try {
      name = safeZipEntryName(file.name);
    } on FormatException {
      throw const PluginImportException(PluginImportFailure.archiveUnsafePath);
    }
    if (name == null) continue;
    entries[name] = file;
  }
  if (entries.isEmpty) {
    throw const PluginImportException(PluginImportFailure.archiveNoManifest);
  }
  // Checked before decompressing: `content` expands the entry into memory, so
  // the declared sizes are the bound that keeps a zip bomb from doing it first.
  final declared = entries.values.fold<int>(0, (sum, file) => sum + file.size);
  if (declared > kPluginImportMaxExtractedBytes) {
    throw const PluginImportException(PluginImportFailure.archiveTooLarge);
  }

  final roots = {for (final name in entries.keys) name.split('/').first};
  final everyEntryIsNested = entries.keys.every((name) => name.contains('/'));
  if (roots.length == 1 && everyEntryIsNested) {
    final prefix = '${roots.single}/';
    final stripped = <String, ArchiveFile>{
      for (final entry in entries.entries)
        entry.key.substring(prefix.length): entry.value,
    };
    entries
      ..clear()
      ..addAll(stripped);
  }

  final folder = _subdirPrefix(subdir);
  if (folder != null) {
    final prefix = '$folder/';
    final under = <String, ArchiveFile>{};
    for (final entry in entries.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      under[entry.key.substring(prefix.length)] = entry.value;
    }
    if (under.isEmpty) {
      throw const PluginImportException(PluginImportFailure.archiveNoManifest);
    }
    entries
      ..clear()
      ..addAll(under);
  }

  if (!entries.containsKey(PluginCatalog.manifestName)) {
    final hasDeeperManifest = entries.keys.any(
      (name) => name.endsWith('/${PluginCatalog.manifestName}'),
    );
    throw PluginImportException(
      hasDeeperManifest
          ? PluginImportFailure.archiveNested
          : PluginImportFailure.archiveNoManifest,
    );
  }

  await staging.create(recursive: true);
  final root = p.canonicalize(staging.path);
  for (final entry in entries.entries) {
    final destination = File(p.join(staging.path, entry.key));
    // `safeZipEntryName` rejects `..` and leading `/`, but `C:/x` is an
    // absolute path on Windows: joining it would leave the staging folder.
    if (!p.isWithin(root, p.canonicalize(destination.path))) {
      throw const PluginImportException(PluginImportFailure.archiveUnsafePath);
    }
    await destination.parent.create(recursive: true);
    await destination.writeAsBytes(entry.value.content as List<int>);
  }
  return readPluginImport(staging);
}

/// A safe relative folder inside an archive, or null when the whole archive is
/// the plugin.
String? _subdirPrefix(String? raw) {
  if (raw == null) return null;
  var value = raw.replaceAll('\\', '/');
  while (value.startsWith('/')) {
    value = value.substring(1);
  }
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  if (value.isEmpty || value == '.') return null;
  final normalized = p.posix.normalize(value);
  if (normalized.isEmpty ||
      normalized == '.' ||
      normalized.startsWith('/') ||
      normalized.split('/').contains('..')) {
    throw const PluginImportException(PluginImportFailure.archiveUnsafePath);
  }
  return normalized;
}
