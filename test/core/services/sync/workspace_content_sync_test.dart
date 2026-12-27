import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/sync/sync_file_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_file_root_sources.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/workspace_content_index.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'sync_test_support.dart';

/// The workspace content plane's own half of the story: what it advertises,
/// what it serves, where a landed file may go, and what the ledger records.
/// The wire-level behaviour (two real devices, real HTTP) lives in
/// `sync_engine_integration_test.dart`.
void main() {
  late Directory root;
  late AppDatabase database;
  late BusinessRepository businessRepository;
  late ExtensionEntityStore store;
  late SyncFilePlane content;
  late RecycleService recycle;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ws-content-');
    database = AppDatabase(NativeDatabase.memory());
    businessRepository = BusinessRepository(database);
    store = ExtensionEntityStore(database);
    // Every test in this file runs with a bin attached: the hooks are on the
    // landing and deletion paths themselves, so "with a bin" is the shape
    // production has, and a test that wants the fallback builds its own.
    recycle = RecycleService(
      database,
      store: RecycleStore(directory: () async => Directory('${root.path}/bin')),
    );
    content = SyncFilePlane(
      source: WorkspaceFileRootSource(
        businessRepository: businessRepository,
        store: SyncStore(Directory('${root.path}/sync')),
        rootOf: (id) async {
          final dir = Directory('${root.path}/workspaces/$id/files');
          await dir.create(recursive: true);
          return dir;
        },
      ),
      store: SyncStore(Directory('${root.path}/sync')),
      recycle: recycle,
    );
  });

  tearDown(() async {
    await database.close();
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // A file still locked by the OS is not what these tests are about.
    }
  });

  Future<void> putWorkspace(
    String id, {
    String kind = 'managed',
    String? name,
    String? hostPath,
  }) => store.upsert('workspace', id, {
    'id': id,
    'name': name ?? id,
    'kind': kind,
    'hostPath': hostPath,
    'shellNeedsApproval': false,
    'defaultCwd': '',
    'disabledTools': const <String>[],
    'createdAt': '2026-01-01T00:00:00.000Z',
    'updatedAt': '2026-01-01T00:00:00.000Z',
    'lastUsedAt': null,
  });

  Future<File> putFile(
    String workspaceId,
    String relPath,
    String data, {
    int? mtimeMs,
  }) async {
    final file = File('${root.path}/workspaces/$workspaceId/files/$relPath');
    await file.parent.create(recursive: true);
    await file.writeAsString(data, flush: true);
    if (mtimeMs != null) {
      await file.setLastModified(DateTime.fromMillisecondsSinceEpoch(mtimeMs));
    }
    return file;
  }

  File workspaceFile(String workspaceId, String relPath) =>
      File('${root.path}/workspaces/$workspaceId/files/$relPath');

  /// A fetch that writes [data] into the destination and reports its length —
  /// the shape `SyncClientSession.fetchWorkspaceFile` has.
  SyncFileFetcher fetcher(String data) =>
      (workspaceId, relPath, destination) async {
        await destination.writeAsString(data, flush: true);
        return data.length;
      };

  /// The bin's contents, after the staging write it was handed has finished.
  Future<List<RecycleEntry>> binEntries() async {
    await recycle.settle();
    return recycle.list();
  }

  group('snapshots', () {
    test(
      'indexes managed workspaces and leaves linked folders alone',
      () async {
        await putWorkspace('w1', name: 'Notes');
        await putWorkspace(
          'w2',
          kind: 'linked',
          hostPath: '${root.path}/elsewhere',
        );
        await putFile('w1', 'a.txt', 'aa');

        final snapshots = await content.snapshots();

        expect(snapshots.length, 1);
        expect(snapshots.single.id, 'w1');
        expect(snapshots.single.name, 'Notes');
        expect(snapshots.single.index.files.keys, ['a.txt']);
        expect(snapshots.single.index.totalBytes, 2);
        expect(snapshots.single.enabled, isTrue);
        expect(snapshots.single.shared, isTrue);
      },
    );

    test('a workspace past the caps is indexed but not shared', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'a');
      await putFile('w1', 'b.txt', 'b');
      await putFile('w1', 'c.txt', 'c');
      final strict = SyncFilePlane(
        source: content.source,
        store: SyncStore(Directory('${root.path}/sync')),
        maxFiles: 2,
      );

      final snapshot = (await strict.snapshots()).single;

      expect(snapshot.index.truncated, isTrue);
      expect(snapshot.enabled, isTrue, reason: 'the switch is still on');
      expect(
        snapshot.shared,
        isFalse,
        reason: 'over the cap means nothing rides, switch or not',
      );
      expect(strict.tablesOf([snapshot]).tables, isEmpty);
    });

    test('a workspace the table cap drops comes back as a count', () async {
      // Past the cap a shared workspace is dropped from the advertisement, and
      // the peer reads its absence as "no opinion": it plans nothing, nothing
      // transfers, and no transfer failure names it. The drop is deterministic
      // by id, so without this count that workspace would never sync again and
      // the user would never be told why.
      await putWorkspace('w1');
      await putWorkspace('w2');
      await putFile('w1', 'a.txt', 'a');
      await putFile('w2', 'b.txt', 'b');
      final capped = SyncFilePlane(
        source: content.source,
        store: SyncStore(Directory('${root.path}/sync')),
        maxLedgerEntries: 1,
      );

      final advertised = capped.tablesOf(await capped.snapshots());

      expect(advertised.tables.keys, [
        'w1',
      ], reason: 'sorted by id, the first one fits');
      expect(
        advertised.droppedRoots,
        1,
        reason:
            'what the peer will read as "not shared" is named to the report',
      );
    });

    test('an index that could not be read is not shared at all', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'x');
      final walked = (await content.snapshots()).single;

      // The same workspace as the walk saw it, minus a file it could not read.
      final partial = SyncFileRootSnapshot(
        kind: walked.kind,
        id: walked.id,
        name: walked.name,
        root: walked.root,
        enabled: true,
        index: const WorkspaceContentIndex({}, totalBytes: 0, incomplete: true),
      );

      expect(partial.shared, isFalse);
      expect(
        content.tablesOf([partial]).tables,
        isEmpty,
        reason:
            'a table missing a file would tell the peer to delete that file',
      );

      // And it deletes nothing here either: the ledger says both sides agreed
      // on a file this index cannot see, which is exactly the reading that
      // would remove it.
      final mine = walked.index.files['a.txt']!;
      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: [partial],
        peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
        ledger: {
          'w1': {'a.txt': SyncAgreedFile(mine, mine)},
        },
        allowDeletes: true,
        fetch: null,
      );

      expect(outcome.filesRemoved, 0);
      expect(workspaceFile('w1', 'a.txt').existsSync(), isTrue);
    });

    test('a root that cannot be resolved is reported, not dropped', () async {
      // The panel has to be able to say "this one is not syncing": a root that
      // could not even be resolved (an unwritable app data directory, a full
      // disk) still produces a row — one that shares nothing, and says so.
      await putWorkspace('w1', name: 'Notes');
      final broken = SyncFilePlane(
        source: WorkspaceFileRootSource(
          businessRepository: businessRepository,
          store: SyncStore(Directory('${root.path}/sync')),
          rootOf: (id) async => throw const FileSystemException('no room'),
        ),
        store: SyncStore(Directory('${root.path}/sync')),
      );

      final snapshot = (await broken.snapshots()).single;

      expect(snapshot.id, 'w1');
      expect(snapshot.name, 'Notes');
      expect(snapshot.root, isNull);
      expect(snapshot.index.incomplete, isTrue);
      expect(snapshot.index.hasReadError, isTrue);
      expect(snapshot.index.hasCaseCollision, isFalse);
      expect(snapshot.index.readErrorCount, 1);
      expect(snapshot.index.issues, hasLength(1));
      expect(
        snapshot.index.issues.single.kind,
        WorkspaceContentIssueKind.rootUnavailable,
      );
      expect(snapshot.index.issues.single.detail, contains('no room'));
      expect(snapshot.shared, isFalse);
      expect(broken.tablesOf([snapshot]).tables, isEmpty);

      // Nothing is served for it either, and the report counts it as a
      // workspace that is not syncing its files.
      broken.publish('peer', [snapshot]);
      expect(
        await broken.serve(
          peerDeviceId: 'peer',
          rootId: 'w1',
          relPath: 'a.txt',
        ),
        isNull,
      );
      final outcome = await broken.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: [snapshot],
        peerTables: const {},
        ledger: const {},
        allowDeletes: true,
        fetch: null,
      );
      expect(outcome.rootsOmitted, 1);
    });

    test(
      'the table advertises the spelling on disk, not the folded key',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'Bank/C001.md', 'x');

        final snapshot = (await content.snapshots()).single;

        expect(snapshot.index.files.keys, ['bank/c001.md']);
        expect(snapshot.index.paths['bank/c001.md'], 'Bank/C001.md');
        expect(
          content.tablesOf([snapshot]).tables['w1']!.keys,
          ['Bank/C001.md'],
          reason: 'the wire carries the real name; only the identity is folded',
        );
      },
    );

    test(
      'a tree holding both spellings of one file is not advertised',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'A.md', 'upper');
        if (File('${root.path}/workspaces/w1/files/a.md').existsSync()) {
          markTestSkipped(
            'this volume folds case, so A.md and a.md are one file',
          );
          return;
        }
        await putFile('w1', 'a.md', 'lower');

        final snapshot = (await content.snapshots()).single;

        expect(snapshot.index.incomplete, isTrue);
        expect(snapshot.index.hasCaseCollision, isTrue);
        expect(snapshot.index.hasReadError, isFalse);
        expect(snapshot.shared, isFalse);
        expect(
          content.tablesOf([snapshot]).tables,
          isEmpty,
          reason:
              'a table would name one spelling and tell the peer the other was '
              'deleted',
        );
      },
    );

    test('an id that is a path never reaches the resolver', () async {
      // Defence in depth on top of the row filter: even a row written straight
      // to the store (bypassing the wire's own guard) never gets a root
      // resolved, because the id set the content plane asks for is already
      // filtered.
      await putWorkspace('..');
      final asked = <String>[];
      final guarded = SyncFilePlane(
        source: WorkspaceFileRootSource(
          businessRepository: businessRepository,
          store: SyncStore(Directory('${root.path}/sync')),
          rootOf: (id) async {
            asked.add(id);
            throw StateError('the resolver must not be asked for $id');
          },
        ),
        store: SyncStore(Directory('${root.path}/sync')),
      );

      expect(await guarded.snapshots(), isEmpty);
      expect(asked, isEmpty);
    });
  });

  group('the switch', () {
    test(
      'is off-by-default-on, stored as the disabled set, written once',
      () async {
        await putWorkspace('w1');

        expect(await content.disabledRootIds(), isEmpty);
        expect((await content.snapshots()).single.enabled, isTrue);

        expect(await content.setEnabled('w1', false), isTrue);
        final settings = File('${root.path}/sync/workspaces.json');
        expect(await settings.exists(), isTrue);
        expect(await settings.readAsString(), contains('w1'));
        expect(await content.disabledRootIds(), {'w1'});
        expect((await content.snapshots()).single.enabled, isFalse);

        expect(
          await content.setEnabled('w1', false),
          isFalse,
          reason: 'nothing changed, so nothing is written',
        );
        expect(await content.setEnabled('w1', true), isTrue);
        expect(await content.disabledRootIds(), isEmpty);
        expect((await content.snapshots()).single.enabled, isTrue);
      },
    );

    test('two switches landing at once both survive', () async {
      // The set is one file holding every workspace's choice, so a read-edit-write
      // per caller is a lost update by construction: in a single isolate both
      // reads complete before either write, and the second writer's set is the
      // first one *minus* the other's id. Flipping two workspaces off in the same
      // turn — or a switch and a session's own read — must therefore go through
      // one serialized mutation, not two overlapping ones.
      await putWorkspace('w1');
      await putWorkspace('w2');

      await Future.wait([
        content.setEnabled('w1', false),
        content.setEnabled('w2', false),
      ]);

      expect(await content.disabledRootIds(), {
        'w1',
        'w2',
      }, reason: 'neither switch may erase the other');
    });

    test(
      'a switch flipped off drops what was advertised for the peer',
      () async {
        // The advertisement is a session's promise, so the one caller that can
        // invalidate it mid-session is the switch itself.
        await putWorkspace('w1');
        await putFile('w1', 'a.txt', 'x');
        content.publish('peer-1', await content.snapshots());
        expect(
          await content.serve(
            peerDeviceId: 'peer-1',
            rootId: 'w1',
            relPath: 'a.txt',
          ),
          isNotNull,
          reason: 'advertised while the switch was on',
        );

        await content.setEnabled('w1', false);

        expect(
          await content.serve(
            peerDeviceId: 'peer-1',
            rootId: 'w1',
            relPath: 'a.txt',
          ),
          isNull,
          reason: 'a promise the user just revoked is not still servable',
        );
      },
    );

    test('a session that ended serves nothing afterwards', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'x');
      content.publish('peer-1', await content.snapshots());
      content.clearServed('peer-1');

      expect(
        await content.serve(
          peerDeviceId: 'peer-1',
          rootId: 'w1',
          relPath: 'a.txt',
        ),
        isNull,
        reason: 'the table belonged to the session that published it',
      );
      expect(
        await content.serve(
          peerDeviceId: 'peer-2',
          rootId: 'w1',
          relPath: 'a.txt',
        ),
        isNull,
        reason: 'and clearing one peer says nothing about another',
      );
    });

    test('a workspace turned off mid-session moves nothing', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'mine', mtimeMs: 1000);
      final walked = await content.snapshots();
      expect(walked.single.shared, isTrue);

      // The switch flipped after the walk, while the session is still open. The
      // walk's `shared` is a photograph of the switch, not the switch.
      await content.setEnabled('w1', false);

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: walked,
        peerTables: const {
          'w1': {'a.txt': WorkspaceFileStamp(size: 6, mtimeMs: 2000)},
        },
        ledger: const {},
        allowDeletes: true,
        fetch: fetcher('theirs'),
      );

      expect(outcome.filesLanded, 0);
      expect(
        await workspaceFile('w1', 'a.txt').readAsString(),
        'mine',
        reason: 'a workspace the user just switched off is not written to',
      );
      expect(
        outcome.rootsOmitted,
        1,
        reason:
            'the workspace shared nothing this session, and that is counted',
      );
    });
  });

  test('a workspace switched off before the walk is counted once', () async {
    // The walk's own photograph of the switch (`enabled == false`) makes the
    // root `!shared`, and the total used to add that same root twice: once
    // through the reason counter and once through the `!shared` loop. One
    // workspace with content sync off read as "2 workspaces not syncing
    // files" in the card and the toast.
    await putWorkspace('w1', name: 'Notes');
    await putFile('w1', 'a.txt', 'mine');
    final real = (await content.snapshots()).single;
    final off = SyncFileRootSnapshot(
      kind: real.kind,
      id: real.id,
      name: real.name,
      root: real.root,
      enabled: false,
      index: real.index,
    );

    final outcome = await content.applyIncoming(
      myDeviceId: 'me',
      peerDeviceId: 'peer',
      mine: [off],
      peerTables: const {
        'w1': {'a.txt': WorkspaceFileStamp(size: 6, mtimeMs: 2000)},
      },
      ledger: const {},
      allowDeletes: true,
    );

    expect(
      outcome.rootsOmitted,
      1,
      reason: 'one root, one entry — the reasons do not add to the total',
    );
    expect(outcome.rootsSwitchedOff, 1);
    expect(outcome.rootsOverCap, 0);
    expect(outcome.rootsUnreadable, 0);
    expect(
      await workspaceFile('w1', 'a.txt').readAsString(),
      'mine',
      reason: 'a root that is not shared moves nothing in either direction',
    );
  });

  group('publish and serve', () {
    test(
      'serves an advertised file, and only while it is that version',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'a.txt', 'first');
        final snapshot = (await content.snapshots()).single;
        content.publish('peer-1', [snapshot]);

        final served = await content.serve(
          peerDeviceId: 'peer-1',
          rootId: 'w1',
          relPath: 'a.txt',
        );
        expect(served, isNotNull);
        expect(await served!.readAsString(), 'first');
        expect(
          await content.serve(
            peerDeviceId: 'peer-1',
            rootId: 'w1',
            relPath: 'b.txt',
          ),
          isNull,
          reason: 'never advertised',
        );
        expect(
          await content.serve(
            peerDeviceId: 'peer-2',
            rootId: 'w1',
            relPath: 'a.txt',
          ),
          isNull,
          reason: 'published to peer-1 only',
        );

        await putFile('w1', 'a.txt', 'second version, longer');
        expect(
          await content.serve(
            peerDeviceId: 'peer-1',
            rootId: 'w1',
            relPath: 'a.txt',
          ),
          isNull,
          reason: 'the bytes are no longer the version that was advertised',
        );
      },
    );

    test('a workspace that is not shared publishes nothing', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'x');
      await content.setEnabled('w1', false);

      content.publish('peer-1', await content.snapshots());

      expect(
        await content.serve(
          peerDeviceId: 'peer-1',
          rootId: 'w1',
          relPath: 'a.txt',
        ),
        isNull,
      );
    });

    test(
      'a file is served under the spelling it was advertised with',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'Bank/C001.md', 'x');
        content.publish('peer-1', await content.snapshots());

        final served = await content.serve(
          peerDeviceId: 'peer-1',
          rootId: 'w1',
          relPath: 'Bank/C001.md',
        );

        expect(served, isNotNull);
        expect(await served!.readAsString(), 'x');
        expect(
          await content.serve(
            peerDeviceId: 'peer-1',
            rootId: 'w1',
            relPath: 'bank/c001.md',
          ),
          isNull,
          reason: 'only the advertised spelling names a servable file',
        );
      },
    );
  });

  group('applyIncoming', () {
    test(
      'fetches, stamps the file with the peer mtime, records both',
      () async {
        await putWorkspace('w1');
        const advertised = WorkspaceFileStamp(size: 5, mtimeMs: 1700000000000);

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: await content.snapshots(),
          peerTables: const {
            'w1': {'a.txt': advertised},
          },
          ledger: const {},
          allowDeletes: true,
          fetch: fetcher('hello'),
        );

        expect(outcome.filesLanded, 1);
        expect(outcome.bytesLanded, 5);
        expect(outcome.filesMissing, 0);
        final file = workspaceFile('w1', 'a.txt');
        expect(await file.readAsString(), 'hello');
        expect(
          file.statSync().modified.millisecondsSinceEpoch,
          advertised.mtimeMs,
          reason: 'the landed file carries the peer\'s edit time',
        );
        final entry = outcome.ledger['w1']!['a.txt']!;
        expect(entry.peer, advertised);
        expect(entry.mine.size, 5);
      },
    );

    test(
      'the walk publishes a frame per file, before and after each landing',
      () async {
        // The long landing this face can produce is thousands of files, one
        // frame each. A total discovered mid-walk would grow under the user, so
        // every frame carries the whole walk's denominator from the first file.
        await putWorkspace('w1');
        const one = WorkspaceFileStamp(size: 2, mtimeMs: 1000);
        const two = WorkspaceFileStamp(size: 2, mtimeMs: 2000);
        final frames = <(int, int, int)>[];

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: await content.snapshots(),
          peerTables: const {
            'w1': {'a.txt': one, 'dir/b.txt': two},
          },
          ledger: const {},
          allowDeletes: true,
          fetch: fetcher('xx'),
          onProgress: (done, total, bytes) => frames.add((done, total, bytes)),
        );

        expect(outcome.filesLanded, 2);
        expect(
          frames,
          [(0, 2, 0), (0, 2, 0), (1, 2, 2), (2, 2, 4)],
          reason:
              'an attempt frame and a settled frame per file, with the planned '
              'total known from the start — and both attempts first, because '
              'the pool starts both transfers before either can land',
        );
      },
    );

    test('a root with no planned steps publishes no frame at all', () async {
      // The denominator is the work this walk owes; a walk that owes nothing
      // must not divide by zero, and must not pretend a step happened.
      await putWorkspace('w1');
      final frames = <(int, int, int)>[];

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await content.snapshots(),
        peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
        ledger: const {},
        allowDeletes: true,
        fetch: fetcher('unused'),
        onProgress: (done, total, bytes) => frames.add((done, total, bytes)),
      );

      expect(outcome.filesLanded, 0);
      expect(frames, isEmpty);
    });

    test('a crafted path never reaches the disk', () async {
      await putWorkspace('w1');
      const advertised = WorkspaceFileStamp(size: 4, mtimeMs: 1000);

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await content.snapshots(),
        peerTables: const {
          'w1': {
            '../escape.txt': advertised,
            'a/../../b.txt': advertised,
            'C:/absolute.txt': advertised,
            r'a\backslash.txt': advertised,
          },
        },
        ledger: const {},
        allowDeletes: true,
        fetch: fetcher('evil'),
      );

      expect(outcome.filesMissing, 4);
      expect(outcome.filesLanded, 0);
      expect(outcome.ledger, isEmpty);
      for (final path in [
        '${root.path}/workspaces/w1/escape.txt',
        '${root.path}/workspaces/escape.txt',
        '${root.path}/escape.txt',
        '${root.path}/workspaces/w1/files/b.txt',
      ]) {
        expect(File(path).existsSync(), isFalse, reason: path);
      }
    });

    test(
      'a landed size that disagrees with the advertisement is refused',
      () async {
        await putWorkspace('w1');

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: await content.snapshots(),
          peerTables: const {
            'w1': {'a.txt': WorkspaceFileStamp(size: 5, mtimeMs: 1000)},
          },
          ledger: const {},
          allowDeletes: true,
          fetch: fetcher('abc'),
        );

        expect(outcome.filesMissing, 1);
        expect(outcome.filesLanded, 0);
        expect(
          outcome.unlanded,
          const {
            'w1': {'a.txt': WorkspaceFileStamp(size: 5, mtimeMs: 1000)},
          },
          reason:
              'a miss a push can repair is named, with the version to ask for',
        );
        expect(
          workspaceFile('w1', 'a.txt').existsSync(),
          isFalse,
          reason: 'a mislabelled transfer is discarded, not kept',
        );
      },
    );

    test(
      'a file the peer deleted goes, with the directory it emptied',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'deep/a.txt', 'x', mtimeMs: 5000);
        final snapshots = await content.snapshots();
        final mine = snapshots.single.index.files['deep/a.txt']!;

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: snapshots,
          peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
          ledger: {
            'w1': {'deep/a.txt': SyncAgreedFile(mine, mine)},
          },
          allowDeletes: true,
          fetch: fetcher('unused'),
        );

        expect(outcome.filesRemoved, 1);
        expect(workspaceFile('w1', 'deep/a.txt').existsSync(), isFalse);
        expect(
          Directory('${root.path}/workspaces/w1/files/deep').existsSync(),
          isFalse,
          reason: 'a deletion that emptied a directory takes it too',
        );
        expect(outcome.ledger, isEmpty, reason: 'nothing is left to remember');
      },
    );

    test('a file the peer deleted is staged before it goes', () async {
      await putWorkspace('w1');
      await putFile('w1', 'deep/a.txt', 'x', mtimeMs: 5000);
      final snapshots = await content.snapshots();
      final mine = snapshots.single.index.files['deep/a.txt']!;

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: snapshots,
        peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
        ledger: {
          'w1': {'deep/a.txt': SyncAgreedFile(mine, mine)},
        },
        allowDeletes: true,
        fetch: fetcher('unused'),
      );

      expect(outcome.filesRemoved, 1);
      final entry = (await binEntries()).single;
      expect(entry.type, RecycleEntryType.workspaceFile);
      expect(entry.origin, RecycleOrigin.remote);
      expect(entry.reason, RecycleReason.deleted);
      expect(entry.workspaceId, 'w1');
      expect(entry.relPath, 'deep/a.txt');
      expect(
        await (await recycle.bodyFile(entry))!.readAsString(),
        'x',
        reason: 'the bytes the peer removed are the ones the bin keeps',
      );
    });

    test(
      'a workspace the peer does not share is left completely alone',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'a.txt', 'keep me', mtimeMs: 5000);
        final snapshots = await content.snapshots();
        final mine = snapshots.single.index.files['a.txt']!;

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: snapshots,
          // No entry at all: the peer is not sharing this workspace, which is not
          // the same statement as "it has no files".
          peerTables: const {},
          ledger: {
            'w1': {'a.txt': SyncAgreedFile(mine, mine)},
          },
          allowDeletes: true,
          fetch: fetcher('unused'),
        );

        expect(outcome.filesRemoved, 0);
        expect(outcome.filesLanded, 0);
        expect(workspaceFile('w1', 'a.txt').existsSync(), isTrue);
        expect(outcome.ledger['w1']!['a.txt']!.mine, mine);
      },
    );

    test(
      'the ledger entry survives a ledger the peer cannot confirm',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'a.txt', 'x', mtimeMs: 5000);
        final snapshots = await content.snapshots();
        final mine = snapshots.single.index.files['a.txt']!;

        // What a fetch that never made it back looks like: the peer shares the
        // workspace and needs the file, but nothing lands here.
        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: snapshots,
          peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
          ledger: {
            'w1': {'a.txt': SyncAgreedFile(mine, mine)},
          },
          allowDeletes: false,
          fetch: null,
        );

        expect(outcome.filesRemoved, 0);
        expect(
          workspaceFile('w1', 'a.txt').existsSync(),
          isTrue,
          reason: 'a peer that was bulk-replaced proves nothing by its silence',
        );
        expect(outcome.ledger['w1']!['a.txt']!.mine, mine);
      },
    );
  });

  // The file plane issues one request per file, and the relay's round trip is
  // what made a large workspace look slow: 212 files at 48 ms is ten seconds of
  // latency before any byte is counted. The fetches of one root therefore run
  // through a small pool (`kMaxFileTransfersInFlight`). These tests pin the
  // bound, and what a failed or interrupted transfer costs it.
  group('fetch concurrency', () {
    const advertised = WorkspaceFileStamp(size: 2, mtimeMs: 1000);
    const files = 6;

    Map<String, WorkspaceFileStamp> sixFiles() => {
      for (var i = 0; i < files; i++) 'f$i.txt': advertised,
    };

    test('fills the pool to the cap, then lands all six', () async {
      await putWorkspace('w1');
      final release = Completer<void>();
      var inFlight = 0;
      var maxInFlight = 0;
      var started = 0;

      final round = content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: await content.snapshots(),
        peerTables: {'w1': sixFiles()},
        ledger: const {},
        allowDeletes: true,
        // The first four transfers never come back until the test releases
        // them, so the pool is provably saturated when the cap is read: a
        // fifth start would show up as a fifth transfer in flight.
        fetch: (rootId, relPath, destination) async {
          started++;
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
          if (started <= kMaxFileTransfersInFlight) await release.future;
          try {
            await destination.writeAsString('xx', flush: true);
          } finally {
            inFlight--;
          }
          return 2;
        },
      );

      await waitUntil(
        () async => inFlight == kMaxFileTransfersInFlight,
        what: 'the fetch pool to reach its cap of $kMaxFileTransfersInFlight',
        timeout: const Duration(seconds: 10),
      );
      expect(
        started,
        kMaxFileTransfersInFlight,
        reason: 'a transfer beyond the cap would make the pool unbounded',
      );

      release.complete();
      final outcome = await round;

      expect(outcome.filesLanded, files);
      expect(outcome.filesMissing, 0);
      expect(
        maxInFlight,
        kMaxFileTransfersInFlight,
        reason: 'the walk never holds more than the cap at once',
      );
      for (var i = 0; i < files; i++) {
        expect(
          await workspaceFile('w1', 'f$i.txt').readAsString(),
          'xx',
          reason: 'file $i rode the pool like the rest',
        );
      }
      expect(
        outcome.ledger['w1']!.keys.toSet(),
        sixFiles().keys.toSet(),
        reason: 'every landed file advances its ledger entry',
      );
    });

    test(
      'a failed fetch is recorded unlanded and does not stop the pool',
      () async {
        await putWorkspace('w1');

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: await content.snapshots(),
          peerTables: {'w1': sixFiles()},
          ledger: const {},
          allowDeletes: true,
          fetch: (rootId, relPath, destination) async {
            if (relPath == 'f2.txt') {
              throw Exception('the relay dropped this one');
            }
            await destination.writeAsString('xx', flush: true);
            return 2;
          },
        );

        expect(outcome.filesLanded, files - 1);
        expect(outcome.filesMissing, 1);
        expect(
          outcome.unlanded,
          {
            'w1': {'f2.txt': advertised},
          },
          reason:
              'a fetch the peer can repair by pushing is named with its version',
        );
        expect(outcome.replacedUnlanded, isEmpty);
        expect(
          workspaceFile('w1', 'f2.txt').existsSync(),
          isFalse,
          reason: 'nothing landed for the one that failed',
        );
        for (var i = 0; i < files; i++) {
          if (i == 2) continue;
          expect(
            await workspaceFile('w1', 'f$i.txt').readAsString(),
            'xx',
            reason: 'one worker failing does not abort the others',
          );
        }
        expect(
          outcome.ledger['w1'],
          hasLength(files - 1),
          reason: 'the five that landed are agreements; the miss is not',
        );
      },
    );

    test(
      'a cancel stops new transfers and finishes the ones in flight',
      () async {
        await putWorkspace('w1');
        final release = Completer<void>();
        final frames = <(int, int, int)>[];
        var cancelled = false;
        var inFlight = 0;
        var started = 0;

        final round = content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: await content.snapshots(),
          peerTables: {'w1': sixFiles()},
          ledger: const {},
          allowDeletes: true,
          cancelled: () => cancelled,
          onProgress: (done, total, bytes) => frames.add((done, total, bytes)),
          fetch: (rootId, relPath, destination) async {
            started++;
            inFlight++;
            try {
              await release.future;
              await destination.writeAsString('xx', flush: true);
            } finally {
              inFlight--;
            }
            return 2;
          },
        );

        await waitUntil(
          () async => inFlight == kMaxFileTransfersInFlight,
          what: 'the four transfers in flight when the stop lands',
          timeout: const Duration(seconds: 10),
        );
        // The stop lands while all four are mid-transfer: a staged write is not
        // interruptible, so they finish — and the fifth and sixth never start.
        cancelled = true;
        release.complete();

        final outcome = await round.timeout(const Duration(seconds: 20));

        expect(
          started,
          kMaxFileTransfersInFlight,
          reason: 'the cancel is checked before each new item is scheduled',
        );
        expect(outcome.filesLanded, kMaxFileTransfersInFlight);
        expect(outcome.filesMissing, 0);
        expect(outcome.ledger['w1'], hasLength(kMaxFileTransfersInFlight));
        for (var i = 0; i < files; i++) {
          expect(
            workspaceFile('w1', 'f$i.txt').existsSync(),
            i < kMaxFileTransfersInFlight,
            reason: 'only the transfers that were already running landed',
          );
        }
        expect(
          frames.last.$1,
          kMaxFileTransfersInFlight,
          reason: 'done stops at what completed, not at the denominator',
        );
        expect(
          frames.last.$2,
          files,
          reason:
              'a stopped walk does not shrink the denominator under the user',
        );
        expect(frames.last.$3, kMaxFileTransfersInFlight * 2);
      },
    );
  });

  // One file, two spellings: the case fold is the identity the plan and the
  // ledger use, and the spelling is only ever a fact about one disk (#1161).
  group('one file, two spellings', () {
    test(
      'a fetch named by the peer spelling lands in the file already here',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'c001.md', 'mine', mtimeMs: 1000);
        final requested = <String>[];

        final outcome = await content.applyIncoming(
          myDeviceId: 'me',
          peerDeviceId: 'peer',
          mine: await content.snapshots(),
          peerTables: const {
            'w1': {'C001.md': WorkspaceFileStamp(size: 6, mtimeMs: 2000)},
          },
          ledger: const {},
          allowDeletes: true,
          fetch: (workspaceId, relPath, destination) async {
            requested.add(relPath);
            await destination.writeAsString('theirs', flush: true);
            return 6;
          },
        );

        expect(requested, [
          'C001.md',
        ], reason: 'the request names the peer\'s real file');
        expect(outcome.filesLanded, 1);
        expect(await workspaceFile('w1', 'c001.md').readAsString(), 'theirs');
        expect(
          Directory(
            '${root.path}/workspaces/w1/files',
          ).listSync().map((entity) => p.basename(entity.path)),
          ['c001.md'],
          reason: 'no case-only rename: the file that was here keeps its name',
        );
        expect(outcome.ledger['w1']!.keys, [
          'c001.md',
        ], reason: 'the ledger records the identity, not the spelling');
      },
    );

    test('a legacy ledger key still authorises the deletion', () async {
      await putWorkspace('w1');
      await putFile('w1', 'c001.md', 'x', mtimeMs: 5000);
      final snapshots = await content.snapshots();
      final mine = snapshots.single.index.files['c001.md']!;

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: snapshots,
        // The peer shares the workspace and holds no files: that emptiness is
        // what makes this walk's plan a deletion rather than "no opinion".
        peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
        // A checkpoint written before the identity existed, under the other
        // spelling. Folding it is what lets the delete be recognised at all.
        ledger: {
          'w1': {'C001.md': SyncAgreedFile(mine, mine)},
        },
        allowDeletes: true,
      );

      expect(outcome.filesRemoved, 1);
      expect(workspaceFile('w1', 'c001.md').existsSync(), isFalse);
    });

    test('a peer table with two spellings of one file is no opinion', () async {
      await putWorkspace('w1');
      await putFile('w1', 'c001.md', 'mine', mtimeMs: 1000);
      final snapshots = await content.snapshots();
      final mine = snapshots.single.index.files['c001.md']!;

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: snapshots,
        peerTables: const {
          'w1': {
            'c001.md': WorkspaceFileStamp(size: 6, mtimeMs: 2000),
            'C001.md': WorkspaceFileStamp(size: 6, mtimeMs: 3000),
          },
        },
        ledger: {
          'w1': {'c001.md': SyncAgreedFile(mine, mine)},
        },
        allowDeletes: true,
        fetch: fetcher('theirs'),
      );

      expect(
        outcome.filesLanded,
        0,
        reason: 'the two entries are never merged into a version to fetch',
      );
      expect(outcome.filesRemoved, 0);
      expect(await workspaceFile('w1', 'c001.md').readAsString(), 'mine');
      final carried = outcome.ledger['w1']!['c001.md']!;
      expect(carried.mine, mine);
      expect(
        carried.peer,
        mine,
        reason: 'no opinion carries the ledger forward unchanged',
      );
    });

    test('a colliding legacy ledger prefers the local spelling entry', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.md', 'local', mtimeMs: 1000);
      final snapshots = await content.snapshots();
      final mine = snapshots.single.index.files['a.md']!;
      const stale = WorkspaceFileStamp(size: 9, mtimeMs: 9000);

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: snapshots,
        peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
        // Both spellings in one checkpoint. The local one describes the file
        // on this disk and is unchanged, so the deletion stands; the uppercase
        // entry is a stale version that would read as an edit.
        ledger: {
          'w1': {
            'a.md': SyncAgreedFile(mine, mine),
            'A.md': SyncAgreedFile(stale, stale),
          },
        },
        allowDeletes: true,
      );

      expect(outcome.filesRemoved, 1);
      expect(workspaceFile('w1', 'a.md').existsSync(), isFalse);
    });
  });

  // The plan is computed from the walk, and the write happens later — after a
  // fetch, a push and an apply. These two cases are what that gap costs if
  // nothing re-reads the file: the walk saw the version both sides agreed on,
  // and the disk holds the user's edit.
  group('the premise, re-read at the write', () {
    test('a landing refuses a file written since the walk', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'mine', mtimeMs: 1000);
      final walked = await content.snapshots();
      final agreedMine = walked.single.index.files['a.txt']!;

      // The user writes into the file after the walk and before the landing.
      await putFile('w1', 'a.txt', 'mine, edited', mtimeMs: 3000);

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: walked,
        peerTables: const {
          'w1': {'a.txt': WorkspaceFileStamp(size: 6, mtimeMs: 2000)},
        },
        // The peer has moved since the two sides agreed, so the plan for this
        // file is `peerSends` — computed from a version that no longer exists
        // here.
        ledger: {
          'w1': {
            'a.txt': SyncAgreedFile(
              agreedMine,
              const WorkspaceFileStamp(size: 5, mtimeMs: 1500),
            ),
          },
        },
        allowDeletes: true,
        fetch: fetcher('theirs'),
      );

      expect(
        await workspaceFile('w1', 'a.txt').readAsString(),
        'mine, edited',
        reason:
            'the plan called the peer\'s version the winner of a file the '
            'user has since edited',
      );
      expect(
        outcome.filesMissing,
        1,
        reason: 'the peer\'s version stays owed and is re-planned next session',
      );
      expect(
        await binEntries(),
        isEmpty,
        reason: 'a refused landing replaces nothing, so nothing is binned',
      );
    });

    test('a deletion refuses a file written since the walk', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'mine', mtimeMs: 1000);
      final walked = await content.snapshots();
      final agreedMine = walked.single.index.files['a.txt']!;

      await putFile('w1', 'a.txt', 'mine, edited', mtimeMs: 3000);

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: walked,
        // The peer shares the workspace and holds no files: that emptiness is
        // what makes this walk's plan a deletion rather than "no opinion".
        peerTables: const {'w1': <String, WorkspaceFileStamp>{}},
        ledger: {
          'w1': {'a.txt': SyncAgreedFile(agreedMine, agreedMine)},
        },
        allowDeletes: true,
      );

      expect(
        workspaceFile('w1', 'a.txt').existsSync(),
        isTrue,
        reason:
            'an edit beats the deletion, and this one was made after the '
            'plan that still holds the agreed version',
      );
      expect(outcome.filesRemoved, 0);
      expect(outcome.filesMissing, 1);
      expect(await binEntries(), isEmpty);
    });

    test('a conflict found at the write is counted, though the walk said '
        'peerSends', () async {
      // `filesReplaced` used to be counted from the *walk's* action. When the
      // re-read discovers that the file was edited while the session ran, the
      // peer wins the mtime rule, the edit is staged into the bin and replaced —
      // and nothing reported it, against the "counted, never silent" promise
      // `peerWins` carries.
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'mine', mtimeMs: 1000);
      final walked = await content.snapshots();
      final agreedMine = walked.single.index.files['a.txt']!;
      await putFile('w1', 'a.txt', 'mine, edited', mtimeMs: 3000);

      final outcome = await content.applyIncoming(
        myDeviceId: 'me',
        peerDeviceId: 'peer',
        mine: walked,
        // The peer moved on since the agreement, so the walk planned `peerSends`.
        peerTables: const {
          'w1': {'a.txt': WorkspaceFileStamp(size: 6, mtimeMs: 4000)},
        },
        ledger: {
          'w1': {
            'a.txt': SyncAgreedFile(
              agreedMine,
              const WorkspaceFileStamp(size: 5, mtimeMs: 1500),
            ),
          },
        },
        allowDeletes: true,
        fetch: fetcher('theirs'),
      );

      expect(
        await workspaceFile('w1', 'a.txt').readAsString(),
        'theirs',
        reason: 'the peer won the conflict the re-read found',
      );
      expect(
        (await binEntries()).length,
        1,
        reason: 'the edit really was replaced, and really is recoverable',
      );
      expect(
        outcome.filesReplaced,
        1,
        reason: 'the class of write is what the re-read knows; count from it',
      );
    });
  });

  // A peer-driven workspace deletion takes the whole folder with
  // `delete(recursive: true)` — the one write on this face that destroys local
  // files in bulk, and none of them can be restored from the bin once the row is
  // gone. So the folder has to prove it holds nothing but the agreed versions
  // before it goes.
  group('holdsUnagreedContent', () {
    test(
      'a folder holding only the agreed versions is safe to remove',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'a.txt', 'aa', mtimeMs: 1000);
        final walked = (await content.snapshots()).single;
        final stamp = walked.index.files['a.txt']!;

        expect(
          await content.holdsUnagreedContent('w1', {
            'a.txt': SyncAgreedFile(stamp, stamp),
          }),
          isFalse,
        );
      },
    );

    test('a file written since the agreement is not', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'aa', mtimeMs: 1000);
      final walked = (await content.snapshots()).single;
      final stamp = walked.index.files['a.txt']!;
      await putFile('w1', 'a.txt', 'aa, edited', mtimeMs: 3000);

      expect(
        await content.holdsUnagreedContent('w1', {
          'a.txt': SyncAgreedFile(stamp, stamp),
        }),
        isTrue,
        reason:
            'an edit the peer never saw must not be removed with the folder',
      );
    });

    test('a file the agreement never named is not', () async {
      await putWorkspace('w1');
      await putFile('w1', 'new.txt', 'never synced', mtimeMs: 2000);

      expect(
        await content.holdsUnagreedContent('w1', const {}),
        isTrue,
        reason:
            'no ledger entry is "never agreed", which is not "safe to drop"',
      );
    });

    test('a legacy ledger spelling still reads as agreed', () async {
      await putWorkspace('w1');
      await putFile('w1', 'a.txt', 'aa', mtimeMs: 1000);
      final stamp = (await content.snapshots()).single.index.files['a.txt']!;

      expect(
        await content.holdsUnagreedContent('w1', {
          'A.txt': SyncAgreedFile(stamp, stamp),
        }),
        isFalse,
        reason:
            'the file is exactly the agreed version; how the ledger spelled it '
            'is not content',
      );
    });

    test('a version-control store is content nothing can reproduce', () async {
      // The guard used to walk the index, and the index prunes `.git`,
      // `node_modules`, `build` … because none of it rides. The delete it guards
      // is `delete(recursive: true)`, so a folder whose only unagreed content is
      // a version-control store read as "agreed" and lost it.
      await putWorkspace('w1');
      await putFile('w1', 'notes.txt', 'aa', mtimeMs: 1000);
      await putFile('w1', '.git/HEAD', 'ref: refs/heads/main\n', mtimeMs: 2000);
      final walked = (await content.snapshots()).single;
      expect(walked.index.files.keys, [
        'notes.txt',
      ], reason: 'the walking index prunes the store, as it must');
      final stamp = walked.index.files['notes.txt']!;

      expect(
        await content.holdsUnagreedContent('w1', {
          'notes.txt': SyncAgreedFile(stamp, stamp),
        }),
        isTrue,
        reason: 'the delete destroys .git, and .git cannot be reproduced',
      );
    });

    test('a regenerable pruned directory does not pin the folder', () async {
      // `node_modules`, `build`, `dist` … are pruned because the manifest can
      // rebuild them — the reasoning that waves the OS scratch files through.
      // Counting them as unagreed content pinned the folder for every code
      // workspace, which is the primary kind: the row was deleted anyway, and
      // `deleteContent` has one caller, so nothing ever retried the removal.
      await putWorkspace('w1');
      await putFile('w1', 'notes.txt', 'aa', mtimeMs: 1000);
      await putFile('w1', 'node_modules/pkg/index.js', 'dep', mtimeMs: 2000);
      await putFile('w1', 'build/app.exe', 'binary', mtimeMs: 2000);
      final walked = (await content.snapshots()).single;
      final stamp = walked.index.files['notes.txt']!;

      expect(
        await content.holdsUnagreedContent('w1', {
          'notes.txt': SyncAgreedFile(stamp, stamp),
        }),
        isFalse,
        reason: 'the folder goes with its record; the peer can rebuild both',
      );

      // The exception stays the exception: an edit the peer never saw still pins
      // the folder, wherever in the tree it sits.
      await putFile('w1', 'notes.txt', 'aa, edited', mtimeMs: 3000);
      expect(
        await content.holdsUnagreedContent('w1', {
          'notes.txt': SyncAgreedFile(stamp, stamp),
        }),
        isTrue,
      );
    });

    test('a link is content the index dropped and the walk sees', () async {
      await putWorkspace('w1');
      await putFile('w1', 'notes.txt', 'aa', mtimeMs: 1000);
      final walked = (await content.snapshots()).single;
      final stamp = walked.index.files['notes.txt']!;
      try {
        await Link(
          '${root.path}/workspaces/w1/files/alias',
        ).create('${root.path}/elsewhere');
      } on FileSystemException {
        markTestSkipped('this platform will not create a link here');
        return;
      }

      expect(
        await content.holdsUnagreedContent('w1', {
          'notes.txt': SyncAgreedFile(stamp, stamp),
        }),
        isTrue,
        reason: 'a link never rides, was never agreed, and points outside',
      );
    });
  });

  group('acceptPushed', () {
    test(
      'lands a requested version through the same gates as a fetch',
      () async {
        await putWorkspace('w1');
        final staged = File('${root.path}/staged.bin');
        await staged.writeAsString('hello', flush: true);
        const advertised = WorkspaceFileStamp(size: 5, mtimeMs: 1700000000000);

        final landed = await content.acceptPushed(
          rootId: 'w1',
          relPath: 'deep/a.txt',
          staged: staged,
          advertised: advertised,
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        );

        expect(landed, isNotNull);
        expect(landed!.stamp.size, 5);
        final file = workspaceFile('w1', 'deep/a.txt');
        expect(await file.readAsString(), 'hello');
        expect(
          file.statSync().modified.millisecondsSinceEpoch,
          advertised.mtimeMs,
          reason:
              'a pushed file carries the peer\'s edit time, like a fetched one',
        );
      },
    );

    test(
      'a push that replaces a file stages the version it replaced',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'a.txt', 'mine', mtimeMs: 1000);
        final staged = File('${root.path}/staged.bin');
        await staged.writeAsString('theirs', flush: true);

        final landed = await content.acceptPushed(
          rootId: 'w1',
          relPath: 'a.txt',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 6, mtimeMs: 2000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        );

        expect(landed, isNotNull);
        expect(await workspaceFile('w1', 'a.txt').readAsString(), 'theirs');
        final entry = (await binEntries()).single;
        expect(entry.type, RecycleEntryType.workspaceFile);
        expect(entry.origin, RecycleOrigin.remote);
        expect(entry.reason, RecycleReason.overwritten);
        expect(entry.workspaceId, 'w1');
        expect(entry.relPath, 'a.txt');
        expect(
          await (await recycle.bodyFile(entry))!.readAsString(),
          'mine',
          reason:
              'the version the peer replaced is the one kept, not the new one',
        );
      },
    );

    test('a workspace switched off mid-session refuses the push', () async {
      await putWorkspace('w1');
      await content.setEnabled('w1', false);
      final staged = File('${root.path}/staged.bin');
      await staged.writeAsString('aa', flush: true);

      expect(
        await content.acceptPushed(
          rootId: 'w1',
          relPath: 'a.txt',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 2, mtimeMs: 1000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        ),
        isNull,
        reason: 'the switch is re-read, not trusted from the push beat',
      );
      expect(workspaceFile('w1', 'a.txt').existsSync(), isFalse);
    });

    test('a path a push may not name is refused, as for a fetch', () async {
      await putWorkspace('w1');
      final staged = File('${root.path}/staged.bin');
      await staged.writeAsString('evil', flush: true);

      expect(
        await content.acceptPushed(
          rootId: 'w1',
          relPath: '../escape.txt',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 4, mtimeMs: 1000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        ),
        isNull,
      );
      expect(File('${root.path}/workspaces/escape.txt').existsSync(), isFalse);
    });

    test('a refused landing does not take the copy already there', () async {
      // The size is verified *before* the destination is touched: the file at
      // this path is, at that moment, the only copy this device has of it, so a
      // refusal that had already deleted it left the path empty — a file the
      // device never lost, gone until the next session re-fetched it.
      await putWorkspace('w1');
      // The premise this test must not be refused by: the local file is exactly
      // the version both sides agreed on and the peer now advertises a different
      // one, so adopting the peer's version is the right thing to attempt —
      // which leaves the size check as the only gate that can refuse it.
      await putFile('w1', 'a.txt', 'mine', mtimeMs: 1000);
      const agreed = SyncAgreedFile(
        WorkspaceFileStamp(size: 4, mtimeMs: 1000),
        WorkspaceFileStamp(size: 9, mtimeMs: 900),
      );
      final staged = File('${root.path}/staged.bin');
      await staged.writeAsString('other!', flush: true);

      expect(
        await content.acceptPushed(
          rootId: 'w1',
          relPath: 'a.txt',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 2, mtimeMs: 1000),
          agreed: agreed,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        ),
        isNull,
      );
      expect(
        workspaceFile('w1', 'a.txt').readAsStringSync(),
        'mine',
        reason: 'the refused transfer does not take the local copy with it',
      );
    });

    test('a push whose bytes are not the advertised size is refused', () async {
      await putWorkspace('w1');
      final staged = File('${root.path}/staged.bin');
      await staged.writeAsString('abc', flush: true);

      expect(
        await content.acceptPushed(
          rootId: 'w1',
          relPath: 'a.txt',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 5, mtimeMs: 1000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        ),
        isNull,
      );
      expect(
        workspaceFile('w1', 'a.txt').existsSync(),
        isFalse,
        reason: 'the same rule a truncated fetch gets',
      );
    });

    test('a push spelled differently lands in the file already here', () async {
      await putWorkspace('w1');
      await putFile('w1', 'c001.md', 'mine', mtimeMs: 1000);
      final staged = File('${root.path}/staged.bin');
      await staged.writeAsString('theirs', flush: true);

      final landed = await content.acceptPushed(
        rootId: 'w1',
        // The peer's spelling; this device already holds `c001.md`.
        relPath: 'C001.md',
        staged: staged,
        advertised: const WorkspaceFileStamp(size: 6, mtimeMs: 2000),
        agreed: null,
        myDeviceId: 'me',
        peerDeviceId: 'peer',
      );

      expect(landed, isNotNull);
      expect(await workspaceFile('w1', 'c001.md').readAsString(), 'theirs');
      expect(
        Directory(
          '${root.path}/workspaces/w1/files',
        ).listSync().map((entity) => p.basename(entity.path)),
        ['c001.md'],
        reason: 'a landing is never a case-only rename of an existing file',
      );
    });

    test(
      'a push searches case-variant sibling directories before creating a file',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'Bank/a.md', 'alpha', mtimeMs: 1000);
        // On a case-folding volume Bank/ and bank/ are one directory; this
        // regression exists only on case-sensitive disks (Linux, Android).
        if (File('${root.path}/workspaces/w1/files/bank/a.md').existsSync()) {
          markTestSkipped('this volume folds case for directory names');
          return;
        }
        await putFile('w1', 'bank/b.md', 'old', mtimeMs: 1000);
        final staged = File('${root.path}/staged-sibling.bin');
        await staged.writeAsString('updated', flush: true);

        final landed = await content.acceptPushed(
          rootId: 'w1',
          relPath: 'Bank/b.md',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 7, mtimeMs: 2000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        );

        expect(landed, isNotNull);
        expect(
          await workspaceFile('w1', 'bank/b.md').readAsString(),
          'updated',
        );
        expect(
          workspaceFile('w1', 'Bank/b.md').existsSync(),
          isFalse,
          reason:
              'creating Bank/b.md beside bank/b.md would freeze the workspace',
        );
        final after = (await content.snapshots()).single;
        expect(after.index.incomplete, isFalse);
      },
    );

    test(
      'a push creates the peer spelling when no case-variant directory holds the file',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'Bank/a.md', 'alpha', mtimeMs: 1000);
        if (File('${root.path}/workspaces/w1/files/bank/a.md').existsSync()) {
          markTestSkipped('this volume folds case for directory names');
          return;
        }
        await putFile('w1', 'bank/b.md', 'beta', mtimeMs: 1000);
        final staged = File('${root.path}/staged-new.bin');
        await staged.writeAsString('gamma', flush: true);

        final landed = await content.acceptPushed(
          rootId: 'w1',
          relPath: 'Bank/c.md',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 5, mtimeMs: 2000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        );

        expect(landed, isNotNull);
        expect(await workspaceFile('w1', 'Bank/c.md').readAsString(), 'gamma');
        expect((await content.snapshots()).single.index.incomplete, isFalse);
      },
    );

    test(
      'a push skips a non-directory sibling matching an intermediate segment',
      () async {
        await putWorkspace('w1');
        await putFile('w1', 'Bank', 'plain-file', mtimeMs: 1000);
        if (!Directory('${root.path}/workspaces/w1/files/bank').existsSync()) {
          try {
            await putFile('w1', 'bank/b.md', 'old', mtimeMs: 1000);
          } on FileSystemException {
            markTestSkipped('this volume cannot hold file Bank and dir bank/');
            return;
          }
        }
        final staged = File('${root.path}/staged-nondir.bin');
        await staged.writeAsString('updated', flush: true);

        final landed = await content.acceptPushed(
          rootId: 'w1',
          relPath: 'Bank/b.md',
          staged: staged,
          advertised: const WorkspaceFileStamp(size: 7, mtimeMs: 2000),
          agreed: null,
          myDeviceId: 'me',
          peerDeviceId: 'peer',
        );

        expect(landed, isNotNull);
        expect(
          await workspaceFile('w1', 'bank/b.md').readAsString(),
          'updated',
        );
      },
    );
  });

  group('ledgerWithPushed', () {
    test('names the bytes that landed and the version asked for', () {
      const asked = WorkspaceFileStamp(size: 2, mtimeMs: 1000);
      const landed = WorkspaceFileStamp(size: 2, mtimeMs: 2000);

      final ledger = content.ledgerWithPushed(const {}, const {
        'w1': {'a.txt': SyncAgreedFile(landed, asked)},
      });

      expect(ledger['w1']!['a.txt']!.mine, landed);
      expect(ledger['w1']!['a.txt']!.peer, asked);
    });

    test('keeps every entry it was given', () {
      const prior = SyncAgreedFile(
        WorkspaceFileStamp(size: 1, mtimeMs: 1),
        WorkspaceFileStamp(size: 1, mtimeMs: 1),
      );
      const landed = WorkspaceFileStamp(size: 2, mtimeMs: 2000);
      const asked = WorkspaceFileStamp(size: 2, mtimeMs: 1000);

      final ledger = content.ledgerWithPushed(
        const {
          'w1': {'kept.txt': prior},
        },
        const {
          'w1': {'a.txt': SyncAgreedFile(landed, asked)},
        },
      );

      expect(ledger['w1']!.keys.toSet(), {'kept.txt', 'a.txt'});
      expect(ledger['w1']!['kept.txt'], same(prior));
    });

    test('a session that pushed nothing returns the ledger it was given', () {
      const prior = SyncAgreedFile(
        WorkspaceFileStamp(size: 1, mtimeMs: 1),
        WorkspaceFileStamp(size: 1, mtimeMs: 1),
      );
      final ledger = {
        'w1': {'a.txt': prior},
      };

      expect(content.ledgerWithPushed(ledger, const {}), same(ledger));
    });

    test('a pushed entry is recorded under the canonical key', () {
      const old = WorkspaceFileStamp(size: 3, mtimeMs: 100);
      const asked = WorkspaceFileStamp(size: 6, mtimeMs: 2000);
      const landed = WorkspaceFileStamp(size: 6, mtimeMs: 2000);

      final ledger = content.ledgerWithPushed(
        const {
          'w1': {'c001.md': SyncAgreedFile(old, old)},
        },
        const {
          'w1': {'C001.md': SyncAgreedFile(landed, asked)},
        },
      );

      expect(ledger['w1']!.keys, [
        'c001.md',
      ], reason: 'one file, one ledger entry, whatever the push called it');
      expect(ledger['w1']!['c001.md']!.mine, landed);
      expect(ledger['w1']!['c001.md']!.peer, asked);
    });
  });

  test('deleteContent removes the workspace folder', () async {
    await putWorkspace('w1');
    await putFile('w1', 'a.txt', 'x');

    await content.deleteContent('w1');

    expect(Directory('${root.path}/workspaces/w1/files').existsSync(), isFalse);
    expect(Directory('${root.path}/workspaces/w1').existsSync(), isFalse);
  });

  test('a published table is replaced whole, never merged', () async {
    // What the read lane's concurrency rests on: a fetch resolves against the
    // table `publish` assigned, and the assignment is the only mutation — so a
    // reader sees one walk or the next, never a file from each. A merge in place
    // would make "the table the peer may fetch from" a set that never shrinks,
    // and a file the walk dropped would stay fetchable for the session.
    await putWorkspace('w1');
    await putFile('w1', 'a.txt', 'aa');
    await putFile('w1', 'b.txt', 'bb');
    content.publish('peer-a', await content.snapshots());
    expect(
      await content.serve(
        peerDeviceId: 'peer-a',
        rootId: 'w1',
        relPath: 'a.txt',
      ),
      isNotNull,
    );
    expect(
      await content.serve(
        peerDeviceId: 'peer-a',
        rootId: 'w1',
        relPath: 'b.txt',
      ),
      isNotNull,
    );

    // The next walk no longer sees b.txt.
    await workspaceFile('w1', 'b.txt').delete();
    content.publish('peer-a', await content.snapshots());

    expect(
      await content.serve(
        peerDeviceId: 'peer-a',
        rootId: 'w1',
        relPath: 'b.txt',
      ),
      isNull,
      reason: 'the previous walk is not still in the table',
    );
    expect(
      await content.serve(
        peerDeviceId: 'peer-a',
        rootId: 'w1',
        relPath: 'a.txt',
      ),
      isNotNull,
    );
  });
}
