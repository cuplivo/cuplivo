import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late PluginDataStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin-data-test-');
    store = PluginDataStore(root: root.path);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('writes, reads, lists and deletes JSON documents', () async {
    expect(await store.read('days/2026-11-26.json'), isNull);
    await store.write('days/2026-11-26.json', {
      'date': '2026-11-26',
      'washes': 2,
    });
    await store.write('state.json', {'ok': true});
    expect(await store.read('days/2026-11-26.json'), {
      'date': '2026-11-26',
      'washes': 2,
    });
    expect(await store.list(), ['days/2026-11-26.json', 'state.json']);
    await store.delete('days/2026-11-26.json');
    expect(await store.read('days/2026-11-26.json'), isNull);
    expect(await store.list(), ['state.json']);
  });

  test('rejects traversal, unsafe names and non-data extensions', () async {
    for (final path in [
      '../secret.json',
      '/etc/passwd.json',
      'a//b.json',
      'a/../../b.json',
      'file.exe',
      'con.json',
    ]) {
      await expectLater(
        store.write(path, {'x': 1}),
        throwsA(isA<FormatException>()),
        reason: path,
      );
    }
  });

  test('rejects values above the size cap', () async {
    final big = 'x' * (PluginDataStore.maxBytes + 1);
    await expectLater(
      store.write('big.json', {'value': big}),
      throwsA(isA<FormatException>()),
    );
    expect(await store.read('big.json'), isNull);
  });

  test('a bare key lands in <key>.json', () async {
    await store.write('words', ['hello']);
    expect(await store.read('words'), ['hello']);
    final file = File(p.join(root.path, 'words.json'));
    expect(await file.exists(), isTrue);
  });

  test('a write that died before the rename keeps the old document', () async {
    await store.write('words', ['kept']);
    final file = File(p.join(root.path, 'words.json'));
    await file.rename('${file.path}.bak');
    expect(await store.read('words'), ['kept']);
  });

  test('the file cap is enforced when a new file is created', () async {
    final small = PluginDataStore(root: root.path, maxFiles: 1);
    await small.write('one', 1);
    await expectLater(
      small.write('two', 2),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('quota_exceeded'),
        ),
      ),
    );
    // Overwriting an existing key is not a new file.
    await small.write('one', 3);
    expect(await small.read('one'), 3);
  });
}
