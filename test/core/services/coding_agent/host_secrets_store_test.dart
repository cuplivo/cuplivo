import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:Cuplivo/core/services/coding_agent/host_secrets_store.dart';

late Directory _support;

File _secretsFile() =>
    File(p.join(_support.path, 'coding_agent', 'host-secrets.json'));

CodingAgentHostSecretsStore _store() =>
    FileCodingAgentHostSecretsStore(supportDirectory: () async => _support);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    _support = await Directory.systemTemp.createTemp('host_secrets_test_');
    addTearDown(() async {
      if (await _support.exists()) await _support.delete(recursive: true);
    });
  });

  group('FileCodingAgentHostSecretsStore', () {
    test('a round-trip stores, reads and replaces passwords', () async {
      final store = _store();

      expect(await store.passwordFor('a'), isNull);
      await store.storePassword('a', 'one');
      await store.storePassword('b', 'two');
      expect(await store.passwordFor('a'), 'one');
      expect(await store.passwordFor('b'), 'two');

      await store.storePassword('a', 'rotated');
      expect(await store.passwordFor('a'), 'rotated');
      expect(await store.passwordFor('b'), 'two');
    });

    test('entries survive a fresh store over the same directory', () async {
      await _store().storePassword('a', 'persisted');

      expect(await _store().passwordFor('a'), 'persisted');
    });

    test('forget drops exactly one entry', () async {
      final store = _store();
      await store.storePassword('a', 'one');
      await store.storePassword('b', 'two');

      await store.forget('a');

      expect(await store.passwordFor('a'), isNull);
      expect(await store.passwordFor('b'), 'two');
    });

    test('forgetting an absent id is a no-op that writes nothing', () async {
      final store = _store();

      await store.forget('never-stored');

      expect(await store.passwordFor('never-stored'), isNull);
      expect(await _secretsFile().exists(), isFalse);
    });

    test('a malformed file reads as empty and is rewritten clean', () async {
      final file = _secretsFile();
      await file.parent.create(recursive: true);
      await file.writeAsString('this is not json');

      final store = _store();
      expect(await store.passwordFor('a'), isNull);

      await store.storePassword('a', 'fresh');
      expect(await store.passwordFor('a'), 'fresh');
    });

    test('a wrong-version file reads as empty', () async {
      final file = _secretsFile();
      await file.parent.create(recursive: true);
      await file.writeAsString('{"version":99,"passwords":{"a":"old"}}');

      expect(await _store().passwordFor('a'), isNull);
    });
  });
}
