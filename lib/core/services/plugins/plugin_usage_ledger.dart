import 'package:flutter/foundation.dart';

import 'plugin_data_store.dart';
import 'plugin_events.dart';

/// The plugin-side ledger, written by the host on every finished generation.
///
/// Why the host writes it: the Lua kernel dispatches a fixed set of ops, and
/// adding an event op would mean rebuilding `lua.wasm`. Appending to the
/// plugin's own data directory gets the same outcome — an incremental record
/// that outlives the message — without touching the kernel or the ABI.
///
/// The plugin reads it through the ordinary `store` host call, so the ledger is
/// still the plugin's data: it is backed up, synced and deleted with it.
class PluginUsageLedger {
  PluginUsageLedger({required this.store});

  final PluginDataStore store;

  static const String directory = 'ledger';

  /// One file per local day, so a range query is a directory listing.
  static String keyFor(DateTime at) {
    final local = at.toLocal();
    final day =
        '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
    return '$directory/$day.json';
  }

  /// The running totals for one day, kept beside the records.
  ///
  /// A day file grows without bound, and a plugin reading it through a host call
  /// hits the kernel's 64 KiB reply buffer somewhere around 400 records. The
  /// summary stays a few dozen bytes, so a footer that only needs totals never
  /// has to read the whole ledger.
  static String summaryKeyFor(DateTime at) =>
      keyFor(at).replaceFirst(RegExp(r'\.json$'), '.sum.json');

  /// Appends [event]; keeps the file sorted by time so readers stay cheap.
  Future<void> append(PluginUsageEvent event) async {
    final key = keyFor(event.at);
    final existing = await store.read(key);
    final records = <Map<String, Object?>>[
      if (existing is List)
        for (final entry in existing)
          if (entry is Map) entry.cast<String, Object?>(),
      _record(event),
    ];
    await store.write(key, records);
    await store.write(summaryKeyFor(event.at), _sum(records));
  }

  Map<String, Object?> _sum(List<Map<String, Object?>> records) {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0, total = 0;
    for (final record in records) {
      input += (record['input'] as int?) ?? 0;
      output += (record['output'] as int?) ?? 0;
      cacheRead += (record['cacheRead'] as int?) ?? 0;
      cacheWrite += (record['cacheWrite'] as int?) ?? 0;
      total += (record['total'] as int?) ?? 0;
    }
    return <String, Object?>{
      'count': records.length,
      'input': input,
      'output': output,
      'cacheRead': cacheRead,
      'cacheWrite': cacheWrite,
      'total': total,
    };
  }

  Map<String, Object?> _record(PluginUsageEvent event) => <String, Object?>{
    // The record's identity is (at, provider, model, conversation); its clock
    // is when the row was written. A record is appended once and never
    // rewritten, so the two agree — and a merge that sees the same identity
    // twice keeps one, which is the point of declaring the key.
    'at': event.at.millisecondsSinceEpoch,
    'updatedAt': DateTime.now().millisecondsSinceEpoch,
    'provider': event.providerId,
    'model': event.modelId,
    'assistant': event.assistantId,
    'conversation': event.conversationId,
    'input': event.inputTokens,
    'output': event.outputTokens,
    'cacheRead': event.cacheReadTokens,
    'cacheWrite': event.cacheWriteTokens,
    'total': event.totalTokens,
  };

  /// Drops day files older than [keepDays]. Best effort: a failure to delete one
  /// file must not block a new append.
  Future<void> prune({int keepDays = 90, DateTime? now}) async {
    final cutoff = (now ?? DateTime.now()).toLocal().subtract(
      Duration(days: keepDays),
    );
    try {
      final names = await store.list();
      for (final name in names) {
        if (!name.startsWith('$directory/')) continue;
        final stem = name
            .substring(directory.length + 1)
            .replaceAll('.json', '');
        final day = DateTime.tryParse(stem);
        if (day == null) continue;
        if (day.isBefore(DateTime(cutoff.year, cutoff.month, cutoff.day))) {
          await store.delete(name);
        }
      }
    } catch (error) {
      debugPrint('plugin ledger: prune failed: $error');
    }
  }
}
