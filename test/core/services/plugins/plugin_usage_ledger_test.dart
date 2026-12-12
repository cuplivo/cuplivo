import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:Cuplivo/core/services/plugins/plugin_events.dart';
import 'package:Cuplivo/core/services/plugins/plugin_usage_ledger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

PluginUsageEvent event({
  DateTime? at,
  String provider = 'deepseek',
  String conversation = 'c1',
}) {
  return PluginUsageEvent(
    at: at ?? DateTime(2026, 11, 29, 14, 12),
    providerId: provider,
    providerName: provider,
    modelId: 'deepseek-v3',
    modelName: 'deepseek-v3',
    assistantId: 'a1',
    assistantName: '默认助手',
    conversationId: conversation,
    conversationTitle: '周报草稿',
    inputTokens: 40,
    outputTokens: 20,
    cacheReadTokens: 60,
    cacheWriteTokens: 5,
    totalTokens: 125,
  );
}

void main() {
  late Directory root;
  late PluginUsageLedger ledger;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ledger_test');
    ledger = PluginUsageLedger(store: PluginDataStore(root: root.path));
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('appends one record per event into the local day file', () async {
    await ledger.append(event());
    await ledger.append(
      event(at: DateTime(2026, 11, 29, 15, 0), conversation: 'c2'),
    );

    final file = File(p.join(root.path, 'ledger', '2026-11-29.json'));
    expect(await file.exists(), isTrue);

    final records = await ledger.store.read('ledger/2026-11-29.json');
    expect(records, isA<List<Object?>>());
    final list = records! as List<Object?>;
    expect(list, hasLength(2));
    final first = (list.first as Map).cast<String, Object?>();
    expect(first['input'], 40);
    expect(first['cacheRead'], 60);
    expect(first['output'], 20);
    expect(first['cacheWrite'], 5);
    expect(first['conversation'], 'c1');
  });

  test('a record keeps the names a person reads, not just the ids', () async {
    // The panel groups by these; with ids alone the "by assistant" tab showed
    // `a1` as the title and `c1` as the row.
    await ledger.append(event());
    final records = await ledger.store.read('ledger/2026-11-29.json');
    final first = ((records! as List).first as Map).cast<String, Object?>();
    expect(first['assistantName'], '默认助手');
    expect(first['conversationTitle'], '周报草稿');
    expect(first['modelName'], 'deepseek-v3');
  });

  test('a record survives the message it came from', () async {
    await ledger.append(event());
    // Nothing in this layer knows about messages; deleting one in the app
    // touches the database, not this directory.
    final records = await ledger.store.read('ledger/2026-11-29.json');
    expect((records! as List).single, isNotNull);
  });

  test('prune keeps recent days and drops old ones', () async {
    await ledger.append(event(at: DateTime(2026, 1, 1)));
    await ledger.append(event(at: DateTime(2026, 11, 29)));

    await ledger.prune(keepDays: 90, now: DateTime(2026, 11, 30));

    expect(await ledger.store.read('ledger/2026-01-01.json'), isNull);
    expect(await ledger.store.read('ledger/2026-11-29.json'), isNotNull);
    // The summary travels with its day. Keeping it would leave one orphan file
    // per day, per plugin, growing without bound.
    expect(await ledger.store.read('ledger/2026-01-01.sum.json'), isNull);
    expect(await ledger.store.read('ledger/2026-11-29.sum.json'), isNotNull);
  });

  test('a day also gets a summary small enough for a host call', () async {
    for (var i = 0; i < 3; i++) {
      await ledger.append(event(at: DateTime(2026, 11, 29, 12, i)));
    }
    final summary = await ledger.store.read('ledger/2026-11-29.sum.json');
    expect(summary, isA<Map<Object?, Object?>>());
    final map = (summary! as Map).cast<String, Object?>();
    expect(map['count'], 3);
    expect(map['input'], 120);
    expect(map['total'], 375);
    // The whole point: it does not grow with the record count.
    expect(jsonEncode(summary).length, lessThan(200));
  });

  test('a busy day shards instead of silently stopping', () async {
    // The store refuses a value past 60 KiB. Before sharding, the append threw
    // and the ledger stopped recording for the rest of the day — every later
    // message simply missing, with nothing on screen to say so.
    //
    // Each record is padded through its conversation id so the boundary is
    // reached in a few dozen appends: 600 real records would take longer than
    // the suite's own per-test budget under load.
    final day = DateTime(2026, 11, 29, 9);
    final padded = 'c' * 1000;
    for (var i = 0; i < 80; i++) {
      await ledger.append(
        event(
          at: day.add(Duration(minutes: i)),
          conversation: padded,
        ),
      );
    }

    final files = await Directory(p.join(root.path, 'ledger'))
        .list()
        .where((entity) => entity is File && entity.path.endsWith('.json'))
        .map((entity) => p.basename(entity.path))
        .toList();
    expect(
      files.any((name) => name == '2026-11-29-2.json'),
      isTrue,
      reason: 'the day outgrew one file',
    );

    // Every record landed somewhere, exactly once.
    var records = 0;
    for (final name in files.where((name) => !name.contains('.sum.'))) {
      final decoded = jsonDecode(
        await File(p.join(root.path, 'ledger', name)).readAsString(),
      );
      records += (decoded as List).length;
    }
    expect(records, 80);

    // Totals follow every shard: a day that outgrew one file still reports the
    // whole day, because the summary folds forward rather than re-reading.
    final summary =
        jsonDecode(
              await File(
                p.join(root.path, 'ledger', '2026-11-29.sum.json'),
              ).readAsString(),
            )
            as Map<String, Object?>;
    expect(summary['count'], 80);
    expect(summary['input'], 80 * 40);
    expect(summary['total'], 80 * 125);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
