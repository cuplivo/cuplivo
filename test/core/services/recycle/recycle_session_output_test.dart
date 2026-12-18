import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Restoring a conversation output out of the bin.
///
/// The workspace file is the model (`recycle_workspace_file_test.dart`); what is
/// different here is the owner. An output is keyed by its *file session* — a
/// conversation id, or the parent's id for a subagent that shares its parent's
/// files — so a restore resolves `<appData>/sessions/<id>/outputs` and asks the
/// conversation row for permission first: a directory no row names is one the
/// app never lists, and the deletion that removed the conversation would only
/// remove the file again.
void main() {
  late Directory root;
  late AppDatabase database;
  late RecycleService recycle;

  /// The row that owns an outputs directory. Only the columns a fresh row needs:
  /// a restore asks whether the conversation exists, not what it says.
  Future<void> putConversation(String id) => database.customStatement(
    'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
    'VALUES (?, ?, 0, 0);',
    [id, id],
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kelivo_recycle_output_');
    database = AppDatabase(NativeDatabase.memory());
    recycle = RecycleService(
      database,
      store: RecycleStore(directory: () async => Directory('${root.path}/bin')),
      sessionOutputsRoot: (sessionId) async {
        final dir = Directory('${root.path}/sessions/$sessionId/outputs');
        await dir.create(recursive: true);
        return dir;
      },
    );
    await putConversation('conv-1');
  });

  tearDown(() async {
    await database.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Directory outputsOf(String sessionId) =>
      Directory('${root.path}/sessions/$sessionId/outputs');

  /// A file with a *known old* modification time, so "the restore stamped it as
  /// a fresh local write" is a comparison rather than a guess about the clock.
  Future<File> putOutput(String sessionId, String relPath, String data) async {
    final file = File('${outputsOf(sessionId).path}/$relPath');
    await file.parent.create(recursive: true);
    await file.writeAsString(data, flush: true);
    await file.setLastModified(DateTime.utc(2001, 2, 3, 4, 5, 6));
    return file;
  }

  File outputOf(String sessionId, String relPath) =>
      File('${outputsOf(sessionId).path}/$relPath');

  Future<RecycleEntry?> stage(
    File source, {
    String sessionId = 'conv-1',
    String relPath = 'notes/a.md',
    RecycleReason reason = RecycleReason.deleted,
    RecycleService? service,
  }) => (service ?? recycle).stageSessionOutput(
    sessionId: sessionId,
    relPath: relPath,
    source: source,
    origin: RecycleOrigin.remote,
    reason: reason,
  );

  test('a staged output records its session, path and key', () async {
    final entry = (await stage(
      await putOutput('conv-1', 'notes/a.md', 'the text'),
    ))!;

    expect(
      outputOf('conv-1', 'notes/a.md').existsSync(),
      isFalse,
      reason: 'staging moves the file out of the outputs folder',
    );
    expect(entry.type, RecycleEntryType.sessionOutput);
    expect(entry.bodyKind, RecycleBodyKind.byteFile);
    expect(entry.sessionId, 'conv-1');
    expect(entry.workspaceId, isNull, reason: 'an output has no workspace');
    expect(entry.relPath, 'notes/a.md');
    expect(entry.key, 'conv-1\u0000notes/a.md');
    expect(entry.origin, RecycleOrigin.remote);
    expect(entry.reason, RecycleReason.deleted);
    // Re-read from `entry.json`: the owner field has to survive the envelope, or
    // a restore after a restart has nowhere to look.
    final listed = (await recycle.list()).single;
    expect(listed.sessionId, 'conv-1');
    expect(listed.relPath, 'notes/a.md');
    expect(
      await (await recycle.bodyFile(listed))!.readAsString(),
      'the text',
      reason: 'the bytes that left the folder are the ones the bin keeps',
    );
  });

  test('a staged output goes back into its session, stamped as new', () async {
    final entry = (await stage(
      await putOutput('conv-1', 'notes/a.md', 'the text'),
    ))!;
    // A restore must put the folder back only where a row names it, and it is
    // the same folder the sync plane's root resolves.
    await outputsOf('conv-1').delete(recursive: true);

    expect(await recycle.restore(entry), RecycleRestoreOutcome.restored);

    final restored = outputOf('conv-1', 'notes/a.md');
    expect(restored.existsSync(), isTrue);
    expect(await restored.readAsString(), 'the text');
    expect(
      restored.statSync().modified.millisecondsSinceEpoch,
      greaterThan(DateTime.utc(2001, 2, 3, 4, 5, 6).millisecondsSinceEpoch),
      reason:
          'a restore is a fresh local write: keeping the staged stamp would hand '
          'the file back to the comparison that removed it',
    );
    expect(
      await recycle.list(),
      isEmpty,
      reason: 'the entry is retired once the file is back',
    );
  });

  test(
    'an output whose conversation is gone is refused, not recreated',
    () async {
      final entry = (await stage(
        await putOutput('conv-1', 'notes/a.md', 'x'),
      ))!;
      // Staging moves the file out and leaves the folder behind, so the folder has
      // to go too for this to be the state a deleted conversation is in.
      await Directory('${root.path}/sessions/conv-1').delete(recursive: true);
      await database.customStatement(
        'DELETE FROM conversation_rows WHERE id = ?;',
        ['conv-1'],
      );

      expect(
        await recycle.restore(entry),
        RecycleRestoreOutcome.conversationGone,
        reason:
            'the row that owns the folder is the condition for writing in it',
      );
      expect(
        Directory('${root.path}/sessions/conv-1').existsSync(),
        isFalse,
        reason: 'nothing is recreated for a conversation that no longer exists',
      );
    },
  );

  test('an output that is there again is not overwritten', () async {
    final entry = (await stage(
      await putOutput('conv-1', 'notes/a.md', 'old'),
    ))!;
    await outputOf('conv-1', 'notes/a.md').writeAsString('written since');

    expect(await recycle.restore(entry), RecycleRestoreOutcome.skippedExisting);

    expect(
      await outputOf('conv-1', 'notes/a.md').readAsString(),
      'written since',
    );
  });

  // The case the feature exists for: a merge that replaces an output stages the
  // version it replaced and then re-occupies the path, so a restore that refused
  // an occupied path could never bring anything back.
  test(
    'an output a losing comparison replaced goes back over the live copy',
    () async {
      final entry = (await stage(
        await putOutput('conv-1', 'notes/a.md', 'the old bytes'),
        reason: RecycleReason.overwritten,
      ))!;
      expect(
        outputOf('conv-1', 'notes/a.md').existsSync(),
        isFalse,
        reason:
            'staging moves the loser out, and the landing puts the winner in',
      );
      // What the landing does next: the peer's newer version takes the path.
      await outputOf('conv-1', 'notes/a.md').writeAsString('the newer bytes');
      await outputOf(
        'conv-1',
        'notes/a.md',
      ).setLastModified(DateTime.utc(2002, 3, 4, 5, 6, 7));

      expect(await recycle.restore(entry), RecycleRestoreOutcome.restored);

      final restored = outputOf('conv-1', 'notes/a.md');
      expect(await restored.readAsString(), 'the old bytes');
      expect(
        restored.statSync().modified.millisecondsSinceEpoch,
        greaterThan(DateTime.utc(2002, 3, 4, 5, 6, 7).millisecondsSinceEpoch),
        reason:
            'a restore is a fresh local write, so it beats the version it lost to',
      );

      final displaced = (await recycle.list()).single;
      expect(
        displaced.id,
        isNot(entry.id),
        reason: 'the entry that was restored is retired',
      );
      expect(displaced.type, RecycleEntryType.sessionOutput);
      expect(displaced.sessionId, 'conv-1');
      expect(displaced.relPath, 'notes/a.md');
      expect(displaced.reason, RecycleReason.overwritten);
      expect(displaced.origin, RecycleOrigin.local);
      expect(
        await (await recycle.bodyFile(displaced))!.readAsString(),
        'the newer bytes',
        reason:
            'the live version goes into the bin, which is what makes it undoable',
      );
    },
  );

  test(
    'a replaced output whose live copy cannot be staged is not written over',
    () async {
      final entry = (await stage(
        await putOutput('conv-1', 'notes/a.md', 'the old bytes'),
        reason: RecycleReason.overwritten,
      ))!;
      await outputOf('conv-1', 'notes/a.md').writeAsString('the newer bytes');

      // The same forced-id seam the workspace test uses: the bin cannot publish an
      // entry, so the move cannot take the live file.
      final binRoot = Directory('${root.path}/bin');
      await binRoot.create(recursive: true);
      await File(
        '${binRoot.path}/forced',
      ).writeAsString('in the way', flush: true);
      final blocked = RecycleService(
        database,
        store: RecycleStore(
          directory: () async => binRoot,
          entryId: (deletedAt) => 'forced',
        ),
        sessionOutputsRoot: (sessionId) async => outputsOf(sessionId),
      );

      expect(await blocked.restore(entry), RecycleRestoreOutcome.failed);

      expect(
        await outputOf('conv-1', 'notes/a.md').readAsString(),
        'the newer bytes',
        reason: 'a bin that cannot take the live copy must not be written over',
      );
      expect(
        (await recycle.list()).single.id,
        entry.id,
        reason: 'nothing was restored, so nothing was retired',
      );
    },
  );

  test('a session id that is not a path segment is refused', () async {
    final source = await putOutput('conv-1', 'notes/a.md', 'payload');
    final entry = (await stage(source, sessionId: '..'))!;

    expect(await recycle.restore(entry), RecycleRestoreOutcome.unsupported);
    expect(
      Directory('${root.path}/outputs').existsSync(),
      isFalse,
      reason: 'an id from the wire must never name a directory',
    );
  });

  test('a path that leaves the outputs folder is refused', () async {
    final entry = (await stage(
      await putOutput('conv-1', 'notes/a.md', 'payload'),
      relPath: '../escape.md',
    ))!;

    expect(await recycle.restore(entry), RecycleRestoreOutcome.unsupported);
    expect(
      File('${root.path}/sessions/conv-1/escape.md').existsSync(),
      isFalse,
      reason: 'the same relative-path gate a sync landing goes through',
    );
  });
}
