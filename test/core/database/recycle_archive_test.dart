import 'dart:io';

import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/business_preferences_test_harness.dart';
import '../../support/recovery_snapshot_fixture.dart';

/// The archive and the recycle bin share the conversation delete path.
///
/// Deleting an archived conversation — by hand or through the retention timer —
/// is still a deletion the user may want back, and a restored conversation must
/// not come back hidden behind the archive stamp it was deleted with.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpRecoverySnapshotPaths();

  late Directory directory;
  late BusinessPreferencesTestHarness harness;
  late BusinessPreferencesTestSession session;
  late ChatService chat;
  late RecycleService recycle;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('kelivo_recycle_arch_');
    final bin = Directory('${directory.path}/bin');
    Future<Directory> binDirectory() async {
      if (!await bin.exists()) await bin.create(recursive: true);
      return bin;
    }

    harness = await BusinessPreferencesTestHarness.create();
    session = await harness.open(
      recycle: (database) => RecycleService(
        database,
        store: RecycleStore(directory: binDirectory),
      ),
    );
    recycle = session.recycle!;
    chat = ChatService(
      existingRepository: ChatDatabaseRepository(
        session.database,
        recycle: recycle,
      ),
    );
    await chat.init();
  });

  tearDown(() async {
    await recycle.settle();
    await chat.close();
    await harness.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  Future<List<RecycleEntry>> binEntries() async {
    await recycle.settle();
    return recycle.list();
  }

  Future<void> waitForDeletion(String id) async {
    if (chat.getConversation(id) == null) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    for (var attempt = 0; attempt < 200; attempt++) {
      if (chat.getConversation(id) == null) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    fail('conversation $id was never removed by the archive cleanup');
  }

  test(
    'deleting an archived conversation stages it, and its restore clears the '
    'archive stamp',
    () async {
      final c = await chat.createConversation(title: 'Archived notes');
      await chat.addMessage(
        conversationId: c.id,
        role: 'user',
        content: 'remember me',
      );
      expect(await chat.archiveConversations([c.id]), 1);
      final archived = chat.getArchivedConversations().single;

      expect(await chat.deleteArchivedConversation(archived), isTrue);

      final entry = (await binEntries()).single;
      expect(entry.key, c.id);
      expect(entry.title, 'Archived notes');
      expect(await recycle.restore(entry), RecycleRestoreOutcome.restored);
      final restored = await chat.chatRepositoryOrNull!.getConversation(c.id);
      expect(restored, isNotNull);
      expect(
        restored!.archivedAtMillis,
        isNull,
        reason: 'a restored conversation must be listed and must not expire',
      );
      await chat.reloadAfterExternalChange(touchedConversations: {c.id});
      expect(chat.getListedConversation(c.id), isNotNull);
      expect(chat.getArchivedConversations(), isEmpty);
      expect((await chat.loadMessages(c.id)).single.content, 'remember me');
    },
  );

  test('retention cleanup stages the expired conversation instead of '
      'discarding it', () async {
    final c = await chat.createConversation(title: 'Expired notes');
    await chat.addMessage(
      conversationId: c.id,
      role: 'user',
      content: 'still here',
    );
    await chat.chatRepositoryOrNull!.setConversationArchive(
      {c.id},
      DateTime.now().subtract(const Duration(days: 91)).millisecondsSinceEpoch,
    );
    await chat.reloadAfterExternalChange();
    expect(chat.getArchivedConversations().single.id, c.id);

    await chat.setArchiveRetentionDays(7);
    await waitForDeletion(c.id);
    await chat.setArchiveRetentionDays(0);

    final entry = (await binEntries()).single;
    expect(entry.key, c.id);
    expect(entry.title, 'Expired notes');
    expect(entry.reason, RecycleReason.deleted);
    expect(await recycle.restore(entry), RecycleRestoreOutcome.restored);
    final restored = await chat.chatRepositoryOrNull!.getConversation(c.id);
    expect(restored!.archivedAtMillis, isNull);
    await chat.reloadAfterExternalChange(touchedConversations: {c.id});
    expect((await chat.loadMessages(c.id)).single.content, 'still here');
  });
}
