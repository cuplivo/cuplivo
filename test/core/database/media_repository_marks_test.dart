import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/media_repository.dart';
import 'package:Cuplivo/core/models/media_creation.dart';

/// The semantics of the device-local `creation_received_batch_v1:<id>` mark
/// through `importFrom`, which serves three callers: the restore that preserves
/// a live Creation library, an archive merge, and a creations-only rebuild that
/// becomes an archive.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase liveDatabase;
  late AppDatabase sourceDatabase;
  late MediaRepository live;
  late MediaRepository source;

  Future<void> putBatch(MediaRepository media, String id) => media.enqueue(
    GenerationBatchRowsCompanion.insert(
      id: id,
      providerId: 'p',
      modelId: 'm',
      mode: MediaMode.image,
      prompt: id,
      paramsJson: '{}',
      referencesJson: '[]',
      status: GenerationStatus.partial,
      source: GenerationSource.workbench,
      createdAt: DateTime.utc(2026),
      finishedAt: Value(DateTime.utc(2026)),
    ),
  );

  setUp(() {
    liveDatabase = AppDatabase(NativeDatabase.memory());
    sourceDatabase = AppDatabase(NativeDatabase.memory());
    live = MediaRepository(liveDatabase);
    source = MediaRepository(sourceDatabase);
  });

  tearDown(() async {
    await liveDatabase.close();
    await sourceDatabase.close();
  });

  test('a merge copies no marks by default', () async {
    await putBatch(live, 'own-batch');
    await putBatch(source, 'own-batch');
    await source.markBatchReceived('own-batch', originDeviceId: 'peer');
    await putBatch(source, 'new-batch');
    await source.markBatchReceived('new-batch', originDeviceId: 'peer');

    await live.importFrom(source, overwrite: false);

    expect(await live.batch('own-batch'), isNotNull);
    expect(
      await live.isBatchReceived('own-batch'),
      isFalse,
      reason: 'a batch this device already held is its own, not received',
    );
    expect(
      await live.isBatchReceived('new-batch'),
      isFalse,
      reason: 'an archive import never carries device-local provenance',
    );
  });

  test('carried marks follow only the rows the import inserts', () async {
    await putBatch(live, 'own-batch');
    await putBatch(source, 'own-batch');
    await source.markBatchReceived('own-batch', originDeviceId: 'peer');
    await putBatch(source, 'new-batch');
    await source.markBatchReceived('new-batch', originDeviceId: 'peer');

    await live.importFrom(source, overwrite: false, carryReceivedMarks: true);

    expect(
      await live.isBatchReceived('own-batch'),
      isFalse,
      reason: 'insertOrIgnore kept the destination row; its provenance stays',
    );
    expect(
      await live.isBatchReceived('new-batch'),
      isTrue,
      reason: 'a row that did arrive from the peer keeps its mark',
    );
  });

  test('a direct restore keeps the destination\'s own marks', () async {
    await putBatch(live, 'own-batch');
    await live.markBatchReceived('own-batch', originDeviceId: 'peer');
    await putBatch(source, 'own-batch');
    await putBatch(source, 'new-batch');

    await live.importFrom(source, overwrite: true);

    expect(
      await live.isBatchReceived('own-batch'),
      isTrue,
      reason:
          'the device really did receive that batch; replacing the row with '
          'the archive copy does not change who ran it',
    );
    expect(
      await live.isBatchReceived('new-batch'),
      isFalse,
      reason: 'a batch this device never had arrives unmarked',
    );
  });
}
