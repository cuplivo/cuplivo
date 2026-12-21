import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'plugin_folder_policy.dart';

/// What this device installed, and what it looked like right afterwards.
///
/// The one question an update has to answer is "did the user change anything?",
/// and a folder hash taken at install time answers it: a code folder that still
/// hashes to [codeHash] was never touched, so replacing it silently loses
/// nothing. When it differs, the update asks first and the old copy goes to the
/// recycle bin — the all-or-nothing rule (U-Versioning B): a small system does
/// not need per-file three-way merges, and a user who edited a plugin is rare.
///
/// The record is **device-local**: it describes this installation, not the
/// plugin, so it never syncs and never enters an archive. `data/` is excluded
/// from [codeHash] for the same reason — the user's own data changing every day
/// must not read as "they edited the plugin".
class PluginInstallRecord {
  const PluginInstallRecord({
    required this.source,
    required this.version,
    required this.installedAt,
    required this.codeHash,
    this.bundledCodeHash,
  });

  /// Where the bytes came from: `builtin`, `folder`, `zip`, `github` or
  /// `restored` (the code came back from the recycle bin). (`creator` is
  /// reserved for the creator-mode tools, which do not exist yet.) Only
  /// `builtin` marks a copy the package wrote and may therefore delete in
  /// place; every other value means "the user's or the bin's, stage it first".
  final String source;
  final String version;
  final DateTime installedAt;

  /// Hash of the code files as written — the baseline an update compares to.
  final String codeHash;

  /// For a bundled sample: the hash of the files the **package** shipped when
  /// this install happened.
  ///
  /// [codeHash] answers "did the user edit this copy"; this one answers "has the
  /// package changed since". They differ only for a sample whose author edited
  /// it without bumping the version — the case that left a device running the
  /// old `main.js` forever because both sides read `0.3.0`. Null for a plugin
  /// that did not come from the package (a folder, a zip, a GitHub import), and
  /// null on a record written before this field existed.
  final String? bundledCodeHash;

  static const String fileName = pluginInstallRecordName;

  Map<String, Object?> toJson() => {
    'source': source,
    'version': version,
    'installedAt': installedAt.toUtc().toIso8601String(),
    'codeHash': codeHash,
    if (bundledCodeHash != null) 'bundledCodeHash': bundledCodeHash,
  };

  static PluginInstallRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final source = raw['source'];
    final version = raw['version'];
    final installedAt = raw['installedAt'];
    final codeHash = raw['codeHash'];
    if (source is! String || version is! String || codeHash is! String) {
      return null;
    }
    final bundledCodeHash = raw['bundledCodeHash'];
    return PluginInstallRecord(
      source: source,
      version: version,
      installedAt:
          DateTime.tryParse(installedAt is String ? installedAt : '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      codeHash: codeHash,
      bundledCodeHash: bundledCodeHash is String && bundledCodeHash.isNotEmpty
          ? bundledCodeHash
          : null,
    );
  }

  /// The record beside one plugin, or null when it has none (installed before
  /// this existed, or dropped in by hand).
  static Future<PluginInstallRecord?> read(Directory pluginDir) async {
    final file = File(p.join(pluginDir.path, fileName));
    if (!await file.exists()) return null;
    try {
      return fromJson(jsonDecode(await file.readAsString()));
    } on FormatException {
      return null;
    }
  }

  static Future<void> write(Directory pluginDir, PluginInstallRecord record) =>
      File(
        p.join(pluginDir.path, fileName),
      ).writeAsString(jsonEncode(record.toJson()));

  /// The hash of a plugin's code: every file except `data/` and dot-entries.
  ///
  /// Sorted `relpath\0digest` lines, as `PluginDirectorySync` hashes a folder —
  /// the same shape so a person reading two hashes sees the same rule.
  static Future<String?> codeHashOf(Directory pluginDir) async {
    if (!await pluginDir.exists()) return null;
    final files = <String, List<int>>{};
    await for (final entity in pluginDir.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p.posix.joinAll(
        p.split(p.relative(entity.path, from: pluginDir.path)),
      );
      if (!isCodeFile(relative)) continue;
      files[relative] = await entity.readAsBytes();
    }
    return hashTree(files);
  }

  /// Whether [relative] is plugin code: every file except the plugin's own
  /// `data/` and the host's bookkeeping beside the code (`.install.json`,
  /// `.trash`, `.superseded`, `.disabled`, any dot-entry).
  ///
  /// One rule for [codeHashOf] and for a draft seeded from an installed copy:
  /// two answers would make a seed-and-install round trip change a hash that
  /// nothing in the code changed.
  static bool isCodeFile(String relative) => !_isUserData(relative);

  /// The same hash over files this device never wrote: a bundled sample's assets,
  /// before they are installed.
  ///
  /// One rule for both sides is what makes the two numbers comparable — a
  /// package hash computed differently from an installed-folder hash would
  /// report an update on every untouched plugin.
  static String? hashTree(Map<String, List<int>> files) {
    if (files.isEmpty) return null;
    final digests = <String>[
      for (final entry in files.entries)
        '${entry.key}\u0000${sha256.convert(entry.value)}',
    ];
    if (digests.isEmpty) return null;
    digests.sort();
    return sha256.convert(utf8.encode(digests.join('\n'))).toString();
  }

  /// True for a path the code hash must ignore: the plugin's own data, and
  /// anything this device keeps beside it (`.install.json`, `.sync-*` scratch).
  static bool _isUserData(String relative) {
    final segments = relative.split('/');
    if (segments.isEmpty) return true;
    if (segments.first == 'data') return true;
    // `disabled` is the old enable marker; `.disabled` is the current one.
    // Neither is code, and hashing either made "disable this plugin" look like
    // a user edit of it.
    if (segments.first == 'disabled' || segments.first == '.disabled') {
      return true;
    }
    return segments.any((segment) => segment.startsWith('.'));
  }
}
