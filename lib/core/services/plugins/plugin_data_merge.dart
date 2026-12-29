import 'dart:convert';

import 'plugin_manifest.dart';

/// Reconciliation for one plugin data file (U-Sync, U-Record-Key).
///
/// Two modes, both decided by the manifest's per-path rule:
///
/// - [PluginMergeMode.lww]: one side replaces the other wholesale. The caller
///   says which side is newer; that decision belongs to the sync plane, which
///   already stamps agreed files.
/// - [PluginMergeMode.union]: two JSON arrays are merged **by record**. A record
///   is identified by the rule's `recordKey` fields, and two versions of one
///   record are decided by its `recordClock` field — newer wins, and a tie falls
///   to the higher device id, the same rule business rows use. This is what
///   keeps an append-only ledger from losing the other device's entries *and*
///   keeps one logical record from becoming two.
///
/// A file that is not a JSON array on both sides cannot be merged by record, so
/// union degrades to taking the newer side rather than inventing a shape.
class PluginDataMerge {
  const PluginDataMerge._();

  /// Whether these two documents can be merged **by record** — both JSON
  /// arrays, which is the only shape [merge] merges.
  ///
  /// The sync plane's contract for a content rule is "a merger returns null
  /// when it cannot merge" so the ordinary last-write-wins path can run; this is
  /// the question that contract asks, one place, for the caller that has the
  /// texts but not yet the decision.
  static bool mergeable(String local, String remote) =>
      _records(local) != null && _records(remote) != null;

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

    // Local first, so a tie that neither clock nor device id can settle keeps
    // this device's copy rather than flipping with the merge order.
    final winners = <String, Object?>{};
    for (final record in [...localRecords, ...remoteRecords]) {
      final key = _identity(rule, record);
      final existing = winners[key];
      if (existing == null) {
        winners[key] = record;
        continue;
      }
      winners[key] = _newer(rule, existing, record);
    }

    // Canonical order matters as much as the set: two devices that hold the
    // same records in a different order produce different bytes, different
    // hashes, and therefore sync forever. Sorting by the canonical form makes
    // the output a pure function of the record set.
    final byCanonical = <String, Object?>{
      for (final record in winners.values) _canonical(record): record,
    };
    final keys = byCanonical.keys.toList()..sort();
    return '[${keys.join(',')}]';
  }

  /// One record's identity: the `recordKey` fields, or the whole record when the
  /// rule names none (which validation refuses for union, so this only serves a
  /// hand-built rule in a test).
  static String _identity(PluginMergeRule rule, Object? record) {
    if (rule.recordKey.isEmpty || record is! Map) return _canonical(record);
    return _canonical([
      for (final field in rule.recordKey)
        record.containsKey(field) ? record[field] : null,
    ]);
  }

  /// Picks between two versions of one record.
  ///
  /// The clock field decides; a record without it loses to one that has it (it
  /// cannot claim to be newer than a stamped record). Equal clocks, or two
  /// unstamped records, fall to the larger canonical form — arbitrary but
  /// *symmetric*: both devices reach the same winner, which is the one property
  /// a merge cannot do without. "Keep mine" would leave two different files,
  /// two different hashes, and two devices syncing forever.
  static Object? _newer(
    PluginMergeRule rule,
    Object? current,
    Object? incoming,
  ) {
    final mine = _clock(rule, current);
    final theirs = _clock(rule, incoming);
    if (mine != null && theirs != null) {
      final order = mine.compareTo(theirs);
      if (order != 0) return order > 0 ? current : incoming;
    } else if (mine != null) {
      return current;
    } else if (theirs != null) {
      return incoming;
    }
    return _canonical(current).compareTo(_canonical(incoming)) >= 0
        ? current
        : incoming;
  }

  /// A record's clock, comparable across devices: an ISO-8601 string, an epoch
  /// number, or null when the record does not carry one.
  static Comparable<Object>? _clock(PluginMergeRule rule, Object? record) {
    if (record is! Map) return null;
    final value = record[rule.recordClock];
    if (value is num) return value;
    if (value is String) {
      final parsed = DateTime.tryParse(value);
      if (parsed != null) return parsed.toUtc().microsecondsSinceEpoch;
      final asNumber = num.tryParse(value);
      if (asNumber != null) return asNumber;
    }
    return null;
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

  /// One record's canonical form: every field, key order free.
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
