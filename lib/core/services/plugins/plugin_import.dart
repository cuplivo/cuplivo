import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'plugin_catalog.dart';
import 'plugin_manifest.dart';

/// Why a folder the user picked cannot be installed.
enum PluginImportFailure {
  /// There is no `plugin.json` at the folder's root.
  noManifest,

  /// There is a `plugin.json`, but it does not pass the manifest rules.
  invalidManifest,

  /// The manifest names an entry file the folder does not contain.
  noEntry,
}

/// A picked folder that is not an installable plugin.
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
