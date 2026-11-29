import 'dart:convert';

import 'package:Cuplivo/core/services/plugins/plugin_data_merge.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

const unionRule = PluginMergeRule(
  path: 'data/ledger/**',
  mode: PluginMergeMode.union,
  recordKey: ['at', 'conversation'],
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

  test('union compares whole records, not just the declared key', () {
    // Same key, different content: both survive. Losing one would be the silent
    // overwrite the key-based rule would cause.
    final merged =
        jsonDecode(
              PluginDataMerge.merge(
                    rule: unionRule,
                    local: ledger([
                      {'at': 1, 'conversation': 'a', 'input': 10},
                    ]),
                    remote: ledger([
                      {'at': 1, 'conversation': 'a', 'input': 99},
                    ]),
                    remoteIsNewer: true,
                  )!
                  as String,
            )
            as List<Object?>;

    expect(merged, hasLength(2));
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
