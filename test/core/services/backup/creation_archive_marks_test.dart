// Folded from `probes/creation_archive_marks_probe_test.dart`: a chats-excluded
// archive is rebuilt from the Creation library only, and it must not carry the
// device-local `creation_received_batch_v1:<id>` marks — an archive is a
// different device's possession, not a provenance record.
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/business_restore_service.dart';
import 'package:Cuplivo/core/database/media_repository.dart';
import 'package:Cuplivo/core/models/backup.dart';
import 'package:Cuplivo/core/models/media_creation.dart';
import 'package:Cuplivo/core/services/backup/data_sync.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';

import 'package:drift/drift.dart' show Value, Variable;

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

void main() {
  test('a chats-excluded archive carries no received-batch marks', () async {
    final root = await Directory.systemTemp.createTemp('archive_marks_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
    PackageInfo.setMockInitialValues(
      appName: 'Kelivo',
      packageName: 'Kelivo',
      version: '1.0.0-test',
      buildNumber: '1',
      buildSignature: 'test',
    );
    SharedPreferences.setMockInitialValues({});

    final businessDatabase = AppDatabase.open(
      file: File('${root.path}/business_test.sqlite'),
    );
    addTearDown(businessDatabase.close);
    final businessRepository = BusinessRepository(businessDatabase);
    await BusinessRestoreService(
      businessRepository,
    ).overwrite({'backup_test_key': 'value'});

    final chatService = ChatService();
    await chatService.init();
    addTearDown(chatService.close);
    final media = chatService.chatRepositoryOrNull!.mediaRepository;
    await media.enqueue(
      GenerationBatchRowsCompanion.insert(
        id: 'received-batch',
        providerId: 'p',
        modelId: 'm',
        mode: MediaMode.image,
        prompt: 'from the peer',
        paramsJson: '{}',
        referencesJson: '[]',
        status: GenerationStatus.partial,
        source: GenerationSource.workbench,
        createdAt: DateTime.now(),
        finishedAt: Value(DateTime.now()),
      ),
    );
    await media.markBatchReceived('received-batch', originDeviceId: 'peer');

    final archive =
        await DataSync(
          businessRepository: businessRepository,
          chatService: chatService,
        ).prepareBackupFile(
          const WebDavConfig(
            scope: BackupScope(
              excluded: {
                BackupCategory.chats,
                BackupCategory.files,
                BackupCategory.skills,
                BackupCategory.workspaces,
              },
            ),
          ),
        );
    addTearDown(() => DataSync.cleanupTemporaryBackupFile(archive));

    final input = InputFileStream(archive.path);
    Archive? decoded;
    try {
      decoded = ZipDecoder().decodeStream(input);
      final entry = decoded.findFile('database/kelivo.db');
      expect(
        entry,
        isNotNull,
        reason: 'chats-excluded archive keeps creations',
      );
      final dbFile = File('${root.path}/archive_db.sqlite');
      await dbFile.writeAsBytes(entry!.readBytes()!);
      final db = AppDatabase.open(file: dbFile);
      try {
        // The trigger first: the batch did travel, so an empty mark set means
        // the marks were not copied, not that the archive had no creations.
        final batches = await db
            .customSelect(
              'SELECT id FROM generation_batch_rows WHERE id = ?;',
              variables: [Variable.withString('received-batch')],
            )
            .get();
        expect(batches, hasLength(1));
        final marks = await db
            .customSelect(
              'SELECT key, value FROM chat_storage_meta_rows WHERE key LIKE ?;',
              variables: [
                Variable.withString('${MediaRepository.receivedBatchPrefix}%'),
              ],
            )
            .get();
        expect(
          marks,
          isEmpty,
          reason:
              'an archive must not carry device-local provenance, so a '
              'restored device owns its batches and may retry them',
        );
      } finally {
        await db.close();
      }
    } finally {
      decoded?.clearSync();
      input.closeSync();
    }
  });
}
