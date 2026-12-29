import 'dart:convert';

import 'package:Cuplivo/core/services/plugins/plugin_data_merge.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

const unionRule = PluginMergeRule(
  path: 'data/ledger/**',
  mode: PluginMergeMode.union,
  recordKey: ['at', 'conversation'],
  recordClock: 'updatedAt',
);

String ledger(List<Map<String, Object?>> records) => jsonEncode(records);

void main() {
  test('union keeps both devices\' records: nothing is lost', () {
    final local = ledger([
      {'at': 1, 'conversation': 'a', 'input': 10},
      {'at': 2, 'conversation': 'a', 'input': 20},
    ]);
    final remote = ledger([
      {'at': 3, 'conversation': 'b', 'input': 30},
    ]);

    final merged =
        jsonDecode(
              PluginDataMerge.merge(
                    rule: unionRule,
                    local: local,
                    remote: remote,
                    remoteIsNewer: true,
                  )!
                  as String,
            )
            as List<Object?>;

    expect(merged, hasLength(3));
    expect(merged.map((record) => (record! as Map)['at']).toSet(), {1, 2, 3});
  });

  test('union removes a record both sides already have', () {
    final same = {'at': 1, 'conversation': 'a', 'input': 10};
    final merged =
        jsonDecode(
              PluginDataMerge.merge(
                    rule: unionRule,
                    local: ledger([same]),
                    remote: ledger([same]),
                    remoteIsNewer: false,
                  )!
                  as String,
            )
            as List<Object?>;

    expect(merged, hasLength(1));
  });

  test('one record, two versions: the newer clock wins, not both', () {
    // Same key, different content — the case that used to produce two records
    // and therefore two logical entries in the plugin's own list.
    final merged =
        jsonDecode(
              PluginDataMerge.merge(
                    rule: unionRule,
                    local: ledger([
                      {
                        'at': 1,
                        'conversation': 'a',
                        'input': 10,
                        'updatedAt': 100,
                      },
                    ]),
                    remote: ledger([
                      {
                        'at': 1,
                        'conversation': 'a',
                        'input': 99,
                        'updatedAt': 200,
                      },
                    ]),
                    remoteIsNewer: false,
                  )!
                  as String,
            )
            as List<Object?>;

    expect(merged, hasLength(1));
    expect((merged.single! as Map)['input'], 99, reason: 'the newer clock won');
  });

  test('the winner does not depend on which side is asked', () {
    // Symmetry is what a merge cannot do without: asymmetric "keep mine" leaves
    // two files, two hashes, and two devices syncing forever.
    String mergeAs({required bool localIsA}) {
      final a = jsonEncode([
        {'at': 1, 'conversation': 'a', 'input': 10, 'updatedAt': 100},
      ]);
      final b = jsonEncode([
        {'at': 1, 'conversation': 'a', 'input': 99, 'updatedAt': 200},
      ]);
      final result = PluginDataMerge.merge(
        rule: unionRule,
        local: localIsA ? a : b,
        remote: localIsA ? b : a,
        remoteIsNewer: true,
      );
      return result! as String;
    }

    expect(mergeAs(localIsA: true), mergeAs(localIsA: false));
  });

  test('an unstamped record loses to a stamped one', () {
    final merged =
        jsonDecode(
              PluginDataMerge.merge(
                    rule: unionRule,
                    local: ledger([
                      {'at': 1, 'conversation': 'a', 'input': 10},
                    ]),
                    remote: ledger([
                      {
                        'at': 1,
                        'conversation': 'a',
                        'input': 99,
                        'updatedAt': '2026-01-01T00:00:00.000Z',
                      },
                    ]),
                    remoteIsNewer: false,
                  )!
                  as String,
            )
            as List<Object?>;

    expect(merged, hasLength(1));
    expect(
      (merged.single! as Map)['input'],
      99,
      reason: 'a record with no clock cannot claim to be newer',
    );
  });

  test('the clock may be an ISO string or a number', () {
    String winnerOf(Object older, Object newer) {
      final result = PluginDataMerge.merge(
        rule: unionRule,
        local: ledger([
          {'at': 1, 'conversation': 'a', 'input': 10, 'updatedAt': older},
        ]),
        remote: ledger([
          {'at': 1, 'conversation': 'a', 'input': 99, 'updatedAt': newer},
        ]),
        remoteIsNewer: false,
      );
      final records = jsonDecode(result! as String) as List<Object?>;
      return '${(records.single! as Map)['input']}';
    }

    expect(winnerOf(100, 200), '99');
    expect(
      winnerOf('2026-01-01T00:00:00.000Z', '2026-02-01T00:00:00.000Z'),
      '99',
    );
  });

  test('key order does not defeat the duplicate check', () {
    final merged =
        jsonDecode(
              PluginDataMerge.merge(
                    rule: unionRule,
                    local: ledger([
                      {'at': 1, 'conversation': 'a'},
                    ]),
                    remote: ledger([
                      {'conversation': 'a', 'at': 1},
                    ]),
                    remoteIsNewer: false,
                  )!
                  as String,
            )
            as List<Object?>;

    expect(merged, hasLength(1));
  });

  test('an undeclared path is last-writer-wins', () {
    final merged = PluginDataMerge.merge(
      rule: null,
      local: 'local',
      remote: 'remote',
      remoteIsNewer: true,
    );
    expect(merged, 'remote');
    expect(
      PluginDataMerge.merge(
        rule: null,
        local: 'local',
        remote: 'remote',
        remoteIsNewer: false,
      ),
      'local',
    );
  });

  test('union falls back to the newer side when a file is not an array', () {
    final merged = PluginDataMerge.merge(
      rule: unionRule,
      local: '{"a":1}',
      remote: '{"a":2}',
      remoteIsNewer: true,
    );
    expect(merged, '{"a":2}');
  });
}
