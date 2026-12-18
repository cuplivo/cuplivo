import 'dart:convert';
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

  /// The file for shard [shard] of one day: `2026-11-30.json`, then
  /// `2026-11-30-2.json`, …
  static String _shardKey(DateTime at, int shard) => shard == 1
      ? keyFor(at)
      : keyFor(at).replaceFirst(RegExp(r'\.json$'), '-$shard.json');

  /// Appends [event]; keeps the file sorted by time so readers stay cheap.
  ///
  /// A day is written in shards, `ledger/<day>.json`, `ledger/<day>-2.json`, …
  /// because the store refuses a value past 60 KiB (the kernel's reply buffer is
  /// 64 KiB) and a busy day reaches that in a few hundred messages. Before
  /// sharding, the write threw and the ledger simply stopped recording for the
  /// rest of the day — a silent truncation, which is the worst shape a limit can
  /// take. The day's totals stay in `.sum.json` across every shard, so a footer
  /// never has to read them all.
  Future<void> append(PluginUsageEvent event) async {
    final record = _record(event);
    final shard = await _shardFor(event.at, record);
    final key = _shardKey(event.at, shard);
    final existing = await store.read(key);
    final records = <Map<String, Object?>>[
      if (existing is List)
        for (final entry in existing)
          if (entry is Map) entry.cast<String, Object?>(),
      record,
    ];
    await store.write(key, records);

    // The day's totals are folded forward rather than recomputed: recomputing
    // meant re-reading every shard on every message, which is quadratic and
    // showed up as a test that took longer than the suite's own timeout.
    final summaryKey = summaryKeyFor(event.at);
    final previous = await store.read(summaryKey);
    await store.write(
      summaryKey,
      _add(previous is Map ? previous.cast<String, Object?>() : null, record),
    );
  }

  /// The shard to write into: the last one that still has room.
  ///
  /// Remembers where the previous append landed, so a long day costs one read
  /// per message rather than a walk from the first shard.
  Future<int> _shardFor(DateTime at, Map<String, Object?> record) async {
    final day = keyFor(at);
    var shard = _shardOfDay[day] ?? 1;
    while (true) {
      final existing = await store.read(_shardKey(at, shard));
      if (existing is! List) {
        _shardOfDay[day] = shard;
        return shard;
      }
      final bytes = utf8.encode(jsonEncode([...existing, record])).length;
      if (bytes <= PluginDataStore.maxBytes) {
        _shardOfDay[day] = shard;
        return shard;
      }
      shard++;
    }
  }

  /// Where the current append for a day file lands. Cheap memo, not state: a
  /// stale entry only costs one extra read.
  final Map<String, int> _shardOfDay = <String, int>{};

  /// Folds one record into a day's running totals.
  Map<String, Object?> _add(
    Map<String, Object?>? previous,
    Map<String, Object?> record,
  ) {
    int field(String key) =>
        ((previous?[key] as int?) ?? 0) + ((record[key] as int?) ?? 0);
    return <String, Object?>{
      'count': ((previous?['count'] as int?) ?? 0) + 1,
      'input': field('input'),
      'output': field('output'),
      'cacheRead': field('cacheRead'),
      'cacheWrite': field('cacheWrite'),
      'total': field('total'),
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
    // The ids are the record's identity; the names are what a person reads.
    // Both travel: a peer that lacks the provider still shows the same label.
    'providerName': event.providerName,
    'model': event.modelId,
    'modelName': event.modelName,
    'assistant': event.assistantId,
    'assistantName': event.assistantName,
    'conversation': event.conversationId,
    'conversationTitle': event.conversationTitle,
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
        // The day file is `2026-11-30.json`, its summary is
        // `2026-11-30.sum.json`, and a shard is `2026-11-30-2.json`. All three
        // belong to the same day and all three have to age out together —
        // stripping only `.json` leaves `2026-11-30.sum`, which reads as an
        // unknown file and is therefore kept forever.
        final stem = name
            .substring(directory.length + 1)
            .replaceFirst(RegExp(r'\.json$'), '')
            .replaceFirst(RegExp(r'\.sum$'), '');
        // `2026-11-30` or a shard `2026-11-30-2`; the day itself already
        // ends in `-DD`, so a bare `-\d+$` strip would eat it.
        final match = RegExp(
          r'^(\d{4}-\d{2}-\d{2})(?:-\d+)?$',
        ).firstMatch(stem);
        if (match == null) continue;
        final day = DateTime.tryParse(match.group(1)!);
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
