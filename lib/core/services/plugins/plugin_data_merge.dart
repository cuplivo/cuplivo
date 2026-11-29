import 'dart:convert';

import 'plugin_manifest.dart';

/// Reconciliation for one plugin data file (U-Sync).
///
/// Two modes, both decided by the manifest's per-path rule:
///
/// - [PluginMergeMode.lww]: one side replaces the other wholesale. The caller
///   says which side is newer; that decision belongs to the sync plane, which
///   already stamps agreed files.
/// - [PluginMergeMode.union]: two JSON arrays are merged **by record**, with
///   duplicates removed by deep equality over all fields. This is what keeps an
///   append-only ledger from losing the other device's entries.
///
/// A file that is not a JSON array on both sides cannot be merged by record, so
/// union degrades to taking the newer side rather than inventing a shape.
class PluginDataMerge {
  const PluginDataMerge._();

  static Object? merge({
    required PluginMergeRule? rule,
    required String local,
    required String remote,
    required bool remoteIsNewer,
  }) {
    if (rule == null || rule.mode == PluginMergeMode.lww) {
      return remoteIsNewer ? remote : local;
    }
    final localRecords = _records(local);
    final remoteRecords = _records(remote);
    if (localRecords == null || remoteRecords == null) {
      return remoteIsNewer ? remote : local;
    }
    // Canonical order matters as much as the set: two devices that hold the
    // same records in a different order produce different bytes, different
    // hashes, and therefore sync forever. Sorting by the canonical form makes
    // the output a pure function of the record set.
    final byKey = <String, Object?>{};
    for (final record in [...localRecords, ...remoteRecords]) {
      byKey.putIfAbsent(_canonical(record), () => record);
    }
    final keys = byKey.keys.toList()..sort();
    // Re-encode through the canonical form so the bytes depend on the record
    // set alone — not on which device's copy won a duplicate.
    return '[${keys.join(',')}]';
  }

  /// Parses a document that must be a JSON array; null otherwise.
  static List<Object?>? _records(String source) {
    try {
      final decoded = jsonDecode(source);
      return decoded is List ? decoded.cast<Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  /// One record's identity for de-duplication: every field, key order free.
  static String _canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => '$key').toList()..sort();
      return '{${keys.map((key) => '${jsonEncode(key)}:${_canonical(value[key])}').join(',')}}';
    }
    if (value is List) {
      return '[${value.map(_canonical).join(',')}]';
    }
    return jsonEncode(value);
  }
}
