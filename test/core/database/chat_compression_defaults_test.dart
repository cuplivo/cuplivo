import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';

/// #1152: `compression_defaults_v1` is a read-time default now, so the snapshot
/// merge — which used to see the value a first launch materialised — has to
/// derive the same config from the legacy keys. These are the two readers'
/// agreement, pinned at the repository seam.
void main() {
  late AppDatabase database;
  late ChatDatabaseRepository repository;

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
  });

  tearDown(() => database.close());

  Future<void> put(String key, Object? value) => database.customStatement(
    'INSERT INTO preference_rows (key, value, updated_at) VALUES (?, ?, ?);',
    <Object?>[key, jsonEncode(value), 1],
  );

  test('an absent defaults row is derived from the legacy keys', () async {
    // A device that never saved the defaults: the legacy keys are all there is.
    await put('compress_prompt_v1', 'Custom prompt');
    await put('compress_keep_user_messages_v1', 3);
    await put('compress_model_v1', 'openai::gpt-4o');

    final settings = await repository.compressionSettingsFrom('main', 'conv-1');

    expect(settings['templateId'], 'original');
    expect(settings, isNot(contains('keepRecentUserTurns')));
    expect(settings['providerId'], 'openai');
    expect(settings['modelId'], 'gpt-4o');
  });

  test('no legacy keys at all is the general template', () async {
    final settings = await repository.compressionSettingsFrom('main', 'conv-1');

    expect(settings['templateId'], 'general');
    expect(settings, isNot(contains('keepRecentUserTurns')));
    expect(settings['providerId'], isNull);
    expect(settings['modelId'], isNull);
  });

  test('a stored defaults row still wins over the legacy keys', () async {
    await put('compress_prompt_v1', 'Custom prompt');
    await put(
      'compression_defaults_v1',
      jsonEncode(<String, Object?>{
        'templateId': 'general',
        'keepRecentUserTurns': 9,
      }),
    );

    final settings = await repository.compressionSettingsFrom('main', 'conv-1');

    expect(settings['templateId'], 'general');
    expect(settings, isNot(contains('keepRecentUserTurns')));
  });
}
