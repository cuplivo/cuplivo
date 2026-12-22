import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/sync/sync_file_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_file_root_sources.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// The conversation-outputs root's own half of the story (#1160): which roots a
/// device may advertise, how a root id becomes a directory, and what the shared
/// file plane does with a peer's table for one.
///
/// The wire-level behaviour — two real devices, real HTTP, the ledger after a
/// settling round — lives in `sync_engine_integration_test.dart`.
void main() {
  late Directory root;
  late Set<String> owned;
  late SyncFilePlane plane;

  SessionOutputFileRootSource source() => SessionOutputFileRootSource(
    owners: () async => {...owned},
    owns: (id) async => owned.contains(id),
    sessionsRoot: () async => Directory('${root.path}/sessions'),
    sessionRoot: (id) async {
      final session = Directory('${root.path}/sessions/$id');
      await session.create(recursive: true);
      await Directory('${session.path}/outputs').create(recursive: true);
      return session;
    },
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('session-outputs-');
    owned = {};
    plane = SyncFilePlane(
      source: source(),
      store: SyncStore(Directory('${root.path}/sync')),
    );
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // A file the OS still holds open is not what these tests are about.
    }
  });

  Future<File> putOutput(
    String fileSessionId,
    String relPath,
    String content, {
    int? mtimeMs,
  }) async {
    final file = File('${root.path}/sessions/$fileSessionId/outputs/$relPath');
    await file.parent.create(recursive: true);
    await file.writeAsString(content, flush: true);
    if (mtimeMs != null) {
      await file.setLastModified(DateTime.fromMillisecondsSinceEpoch(mtimeMs));
    }
    return file;
  }

  File outputOf(String fileSessionId, String relPath) =>
      File('${root.path}/sessions/$fileSessionId/outputs/$relPath');

  group('roots', () {
    test(
      'only a root that holds something, or the ledger remembers, rides',
      () async {
        owned.addAll(['conv-1', 'conv-2', 'conv-3']);
        await putOutput('conv-1', 'x.txt', 'x');
        await Directory(
          '${root.path}/sessions/conv-2/outputs',
        ).create(recursive: true);

        final idle = await plane.snapshots();
        expect(idle.map((snapshot) => snapshot.id), [
          'conv-1',
        ], reason: 'an empty root with nothing agreed is not a statement');

        // The ledger keeps advertising a root the user has just emptied, so the
        // peer's copy is deleted rather than read as "no opinion".
        final remembered = await plane.snapshots(includeRoots: {'conv-2'});
        expect(remembered.map((snapshot) => snapshot.id), ['conv-1', 'conv-2']);
        expect(remembered.last.index.files, isEmpty);
        expect(remembered.last.shared, isTrue);
        expect(plane.tablesOf(remembered).tables['conv-2'], isEmpty);
      },
    );

    test('a file session the device does not own is never a root', () async {
      await putOutput('conv-1', 'x.txt', 'x');
      // The directory exists, but no local conversation resolves to it: an id
      // cannot become a root on the strength of a folder alone.
      owned.clear();

      expect(await plane.snapshots(), isEmpty);
    });

    test('a subagent and its parent produce one root', () async {
      // `Conversation.fileSessionId` maps a sharing subagent to its parent, so
      // the owner set this source is handed already has one id for them. This
      // is the source's contract for that dedupe: two conversations, one root,
      // one table — not two transfers of one file.
      owned.addAll(['parent-1']);
      await putOutput('parent-1', 'x.txt', 'x');

      final snapshots = await plane.snapshots();

      expect(snapshots, hasLength(1));
      expect(snapshots.single.id, 'parent-1');
      expect(plane.tablesOf(snapshots).tables.keys, ['parent-1']);
    });

    test('an unsafe id is skipped, and creates no directory', () async {
      owned.addAll([
        '../escape',
        '/absolute',
        'nul',
        'con',
        'a\u0000b',
        'ok-1',
      ]);
      await putOutput('ok-1', 'x.txt', 'x');
      // None of the unsafe ids names a directory this process may create, and
      // the point is that it never tries: they are dropped before any path is
      // built from one.

      final snapshots = await plane.snapshots();

      expect(snapshots.map((snapshot) => snapshot.id), ['ok-1']);
      expect(
        Directory('${root.path}/escape').existsSync(),
        isFalse,
        reason: 'nothing may be created outside the sessions tree',
      );
    });

    test('a root id that is not one safe segment never resolves', () async {
      for (final id in ['../x', '/abs', 'a\u0000b', 'CON', '']) {
        await expectLater(
          source().resolveRoot(id),
          throwsA(anything),
          reason: id,
        );
      }
      expect(Directory('${root.path}/x').existsSync(), isFalse);
    });

    test('a root id with no local conversation never resolves', () async {
      await expectLater(source().resolveRoot('conv-gone'), throwsStateError);
      expect(
        Directory('${root.path}/sessions/conv-gone').existsSync(),
        isFalse,
        reason: 'a peer naming a root must not make a directory here',
      );
    });
  });

  group('applyIncoming', () {
    const stamp = WorkspaceFileStamp(size: 1, mtimeMs: 1000000);

    test('a peer that deleted a file removes this device\'s copy', () async {
      owned.add('conv-1');
      await putOutput('conv-1', 'x.txt', 'x', mtimeMs: 1000000);

      final outcome = await plane.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await plane.snapshots(includeRoots: {'conv-1'}),
        // The root is present and empty: the peer shares it and holds nothing.
        peerTables: const {'conv-1': <String, WorkspaceFileStamp>{}},
        ledger: {
          'conv-1': {'x.txt': SyncAgreedFile(stamp, stamp)},
        },
        allowDeletes: true,
      );

      expect(outcome.filesRemoved, 1);
      expect(outputOf('conv-1', 'x.txt').existsSync(), isFalse);
      expect(outcome.ledger['conv-1'], isNull, reason: 'the entry is settled');
    });

    test('an absent root deletes nothing', () async {
      owned.add('conv-1');
      await putOutput('conv-1', 'x.txt', 'x', mtimeMs: 1000000);

      final outcome = await plane.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await plane.snapshots(),
        // No entry for the root at all: the peer has no opinion about it.
        peerTables: const {},
        ledger: {
          'conv-1': {'x.txt': SyncAgreedFile(stamp, stamp)},
        },
        allowDeletes: true,
      );

      expect(outcome.filesRemoved, 0);
      expect(outputOf('conv-1', 'x.txt').existsSync(), isTrue);
    });

    test('a root over the file cap is counted, and named', () async {
      // The third kind had no omission counter at all: a conversation whose
      // `outputs/` exceeds the cap advertises nothing, so it plans nothing and
      // moves nothing — and the card said "Up to date" while it synced nothing.
      // `sessionFilesMissing` cannot stand in: an unadvertised root is not a
      // file this device wanted and failed to apply.
      owned.add('conv-1');
      await putOutput('conv-1', 'a.txt', 'a', mtimeMs: 1000000);
      await putOutput('conv-1', 'b.txt', 'b', mtimeMs: 1000000);
      final capped = SyncFilePlane(
        source: plane.source,
        store: SyncStore(Directory('${root.path}/sync-capped')),
        maxFiles: 1,
      );

      final outcome = await capped.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await capped.snapshots(includeRoots: {'conv-1'}),
        peerTables: const {},
        ledger: const {},
        allowDeletes: true,
      );

      expect(
        outcome.rootsOverCap,
        1,
        reason: 'the walk stopped at the cap, so the table may not be shared',
      );
      expect(outcome.rootsOmitted, 1, reason: 'one root, one entry');
      expect(
        outcome.rootsSwitchedOff,
        0,
        reason: 'this kind has no per-root switch to turn off',
      );
      expect(
        outcome.rootsUnreadable,
        0,
        reason: 'the folder reads fine; it is only too big to advertise',
      );
      expect(
        omittedRootsSummary(
          kind: SyncFileRootKind.sessionOutputs.wire,
          switchedOff: outcome.rootsSwitchedOff,
          overCap: outcome.rootsOverCap,
          unreadable: outcome.rootsUnreadable,
          droppedByTableCap: 0,
        ),
        'session-outputs roots not syncing 1 (over the file cap: 1)',
      );
    });

    test('a relPath that leaves the root is refused', () async {
      owned.add('conv-1');
      await putOutput('conv-1', 'x.txt', 'x');

      final outcome = await plane.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await plane.snapshots(),
        peerTables: const {
          'conv-1': {'../../evil.txt': WorkspaceFileStamp(size: 4, mtimeMs: 1)},
        },
        ledger: const {},
        allowDeletes: true,
        fetch: (rootId, relPath, destination) async {
          await destination.writeAsString('evil', flush: true);
          return 4;
        },
      );

      expect(outcome.filesLanded, 0);
      expect(outcome.filesMissing, 1);
      expect(File('${root.path}/evil.txt').existsSync(), isFalse);
      expect(
        File('${root.path}/sessions/conv-1/evil.txt').existsSync(),
        isFalse,
      );
    });

    test('a file a fresh device holds is fetched into its outputs', () async {
      owned.add('conv-1');
      await Directory(
        '${root.path}/sessions/conv-1/outputs',
      ).create(recursive: true);

      final outcome = await plane.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await plane.snapshots(includeRoots: {'conv-1'}),
        peerTables: const {
          'conv-1': {'report.md': WorkspaceFileStamp(size: 5, mtimeMs: 9)},
        },
        ledger: const {},
        allowDeletes: true,
        fetch: (rootId, relPath, destination) async {
          expect(rootId, 'conv-1');
          expect(relPath, 'report.md');
          await destination.writeAsString('hello', flush: true);
          return 5;
        },
      );

      expect(outcome.filesLanded, 1);
      expect(await outputOf('conv-1', 'report.md').readAsString(), 'hello');
      expect(outcome.ledger['conv-1']?['report.md'], isNotNull);
    });
  });

  test('the kind is part of the served key', () {
    // Two kinds can spell the same root id and path — an impossible workspace id
    // is still a legal file session — and a shared key would serve one root's
    // file to the other root's request.
    expect(plane.kind, SyncFileRootKind.sessionOutputs);
    expect(plane.serveKey('w1', 'a.txt'), startsWith('session-outputs\u0000'));
    expect(
      plane.serveKey('w1', 'a.txt'),
      isNot('workspace\u0000w1\u0000a.txt'),
    );
  });

  /// The bin this kind's losses are staged into: a conversation output keyed by
  /// its file session, restored into that session's `outputs/` — not a workspace
  /// entry, which would restore into a folder the output never lived in.
  group('with the recycle bin attached', () {
    late AppDatabase database;
    late RecycleService recycle;
    late SyncFilePlane withBin;

    setUp(() async {
      database = AppDatabase(NativeDatabase.memory());
      // The conversation row is what owns the outputs folder; a restore asks it
      // before anything is created, the same way a workspace restore asks for its
      // row.
      await database.customStatement(
        'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
        'VALUES (?, ?, 0, 0);',
        ['conv-1', 'conv-1'],
      );
      recycle = RecycleService(
        database,
        store: RecycleStore(
          directory: () async => Directory('${root.path}/bin'),
        ),
        sessionOutputsRoot: (sessionId) async =>
            Directory('${root.path}/sessions/$sessionId/outputs'),
      );
      withBin = SyncFilePlane(
        source: source(),
        store: SyncStore(Directory('${root.path}/sync')),
        recycle: recycle,
      );
    });

    tearDown(() async => database.close());

    test('a file the peer deleted is staged as a conversation output', () async {
      owned.add('conv-1');
      await putOutput('conv-1', 'x.txt', 'old bytes', mtimeMs: 1000000);
      final snapshots = await withBin.snapshots(includeRoots: {'conv-1'});
      final mine = snapshots.single.index.files['x.txt']!;

      final outcome = await withBin.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: snapshots,
        // The root is present and empty: the peer shares it and holds nothing.
        peerTables: const {'conv-1': <String, WorkspaceFileStamp>{}},
        ledger: {
          'conv-1': {'x.txt': SyncAgreedFile(mine, mine)},
        },
        allowDeletes: true,
      );

      expect(outcome.filesRemoved, 1);
      await recycle.settle();
      final entry = (await recycle.list()).single;
      expect(entry.type, RecycleEntryType.sessionOutput);
      expect(entry.sessionId, 'conv-1');
      expect(entry.workspaceId, isNull);
      expect(entry.relPath, 'x.txt');
      expect(entry.key, 'conv-1\u0000x.txt');
      expect(entry.origin, RecycleOrigin.remote);
      expect(entry.reason, RecycleReason.deleted);
      expect(
        await (await recycle.bodyFile(entry))!.readAsString(),
        'old bytes',
        reason: 'the bytes the peer removed are the ones the bin keeps',
      );

      // And the way back: the old bytes return to the session that owned them.
      expect(await recycle.restore(entry), RecycleRestoreOutcome.restored);
      expect(await outputOf('conv-1', 'x.txt').readAsString(), 'old bytes');
    });

    test('a peer version that wins a conflict stages the losing output', () async {
      owned.add('conv-1');
      await putOutput('conv-1', 'x.txt', 'mine', mtimeMs: 1000);
      final walked = await withBin.snapshots();
      final agreedMine = walked.single.index.files['x.txt']!;
      // Written after the walk, so the re-read at the point of the write finds a
      // conflict the plan did not: the peer's version wins, and the local edit is
      // the one this round replaces.
      await putOutput('conv-1', 'x.txt', 'mine, edited', mtimeMs: 3000);

      final outcome = await withBin.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: walked,
        peerTables: const {
          'conv-1': {'x.txt': WorkspaceFileStamp(size: 6, mtimeMs: 4000)},
        },
        ledger: {
          'conv-1': {
            'x.txt': SyncAgreedFile(
              agreedMine,
              const WorkspaceFileStamp(size: 5, mtimeMs: 1500),
            ),
          },
        },
        allowDeletes: true,
        fetch: (rootId, relPath, destination) async {
          await destination.writeAsString('theirs', flush: true);
          return 6;
        },
      );

      expect(await outputOf('conv-1', 'x.txt').readAsString(), 'theirs');
      expect(outcome.filesReplaced, 1);
      await recycle.settle();
      final entry = (await recycle.list()).single;
      expect(entry.type, RecycleEntryType.sessionOutput);
      expect(entry.sessionId, 'conv-1');
      expect(entry.relPath, 'x.txt');
      expect(entry.reason, RecycleReason.overwritten);
      expect(
        await (await recycle.bodyFile(entry))!.readAsString(),
        'mine, edited',
        reason:
            'the version the peer replaced is the one kept, not the new one',
      );

      // Restoring the loser puts it back over the winner, and bins the winner in
      // turn — the rule that makes the restore undoable.
      expect(await recycle.restore(entry), RecycleRestoreOutcome.restored);
      expect(await outputOf('conv-1', 'x.txt').readAsString(), 'mine, edited');
      final displaced = (await recycle.list()).single;
      expect(displaced.type, RecycleEntryType.sessionOutput);
      expect(displaced.sessionId, 'conv-1');
      expect(
        await (await recycle.bodyFile(displaced))!.readAsString(),
        'theirs',
      );
    });
  });
}
