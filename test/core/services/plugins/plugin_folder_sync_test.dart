import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/services/sync/sync_file_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_file_root_sources.dart';
import 'package:Cuplivo/core/services/sync/sync_merge.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// A plugin folder on the sync file plane (protocol 16).
///
/// The zip carriage is gone, so what used to be "one blob per folder" is now a
/// third file root kind: the same walk, plan, ledger, caps and deletion rule the
/// workspace and the session outputs use. These are unit tests of that root kind
/// and of the one thing a file plane needs that a row plane does not — a content
/// merge for a `union` path.
///
/// The wire-level behaviour (two real devices, real HTTP, the row and the folder
/// in one session) lives in `sync_engine_integration_test.dart`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  final sides = <_Side>[];

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('plugin-folder-sync-');
  });

  tearDown(() async {
    for (final side in sides) {
      await side.dispose();
    }
    sides.clear();
    try {
      await temp.delete(recursive: true);
    } catch (_) {
      // A file the OS still holds open is not what these tests are about.
    }
  });

  Future<_Side> side(String label) async {
    final created = _Side(label, Directory('${temp.path}/$label'));
    await created.start();
    sides.add(created);
    return created;
  }

  /// One plugin manifest. [mergeRules] declares what `data/` may merge.
  String manifest(
    String id, {
    List<Map<String, Object?>> mergeRules = const [],
  }) => jsonEncode(<String, Object?>{
    'schema': 1,
    'id': id,
    'name': {'zh': '账本', 'en': 'Ledger'},
    'description': {'zh': '记一笔', 'en': 'Keep a record'},
    'version': '0.1.0',
    'api': 1,
    'runtime': 'js',
    'entry': 'main.js',
    'capabilities': ['storage'],
    // The rules live under `sync.merge` (`PluginManifest.fromJson`), not under
    // the plugin's own `data/`.
    if (mergeRules.isNotEmpty) 'sync': {'merge': mergeRules},
  });

  const ledgerRule = <String, Object?>{
    'path': 'data/ledger/**',
    'mode': 'union',
    'recordKey': ['at', 'conversation'],
    'recordClock': 'at',
  };

  group('the plugin folder table', () {
    test('an installed plugin advertises its riding files only', () async {
      final a = await side('a');
      await a.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'main.js': 'return {}',
        'data/ledger/2026-12-21.json': '[{"at":1}]',
      });
      // Everything below is this device's own bookkeeping and never rides:
      // the install baseline, the retired carrier's stash, and the plane's own
      // scratch (the last two by different rules — one name set, one prefix).
      await a.put('cpl-ledger', '.install.json', '{"hash":"x"}');
      await a.put('cpl-ledger', '.superseded/1/main.js', 'old');
      await a.put('cpl-ledger', '.sync-cache/cpl-ledger.zip', 'zip');
      await a.put('cpl-ledger', '.sync-new-cpl-ledger/main.js', 'staging');

      final snapshots = await a.plane.snapshots();

      expect(snapshots.map((snapshot) => snapshot.id), ['cpl-ledger']);
      final table = a.plane.tablesOf(snapshots).tables['cpl-ledger']!;
      expect(table.keys.toSet(), {
        'plugin.json',
        'main.js',
        'data/ledger/2026-12-21.json',
      });
    });

    test('a folder with no plugin row is not a root', () async {
      final a = await side('a');
      // An uninstall keeps `data/` (and a bin restore can leave code behind
      // for a moment): a folder alone is never an installed plugin, so nothing
      // is advertised for it.
      await a.put('cpl-gone', 'data/notes.json', '["kept"]');
      await a.put('cpl-gone', 'main.js', 'return {}');

      expect(await a.plane.snapshots(), isEmpty);
    });

    test('a plugin held local-only advertises no root', () async {
      final a = await side('a');
      await a.install('cpl-local', {'plugin.json': manifest('cpl-local')});
      await a.store.mutateLocalOnlyKeys(
        (keys) => keys.add(syncBusinessKey('plugin', 'cpl-local')),
      );

      expect(await a.plane.snapshots(), isEmpty);
    });

    test('an absent root deletes nothing, an empty one does', () async {
      final a = await side('a');
      await a.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'main.js': 'return {}',
      });
      final snapshots = await a.plane.snapshots();
      final stamp = snapshots.single.index.files['main.js']!;
      final ledger = <String, Map<String, SyncAgreedFile>>{
        'cpl-ledger': {'main.js': SyncAgreedFile(stamp, stamp)},
      };

      // The peer has no opinion about this root (not installed there, held
      // local-only, or not walked yet): nothing here may be removed, and the
      // ledger entry stays where it was.
      final absent = await a.plane.applyIncoming(
        myDeviceId: 'device-b',
        peerDeviceId: 'device-a',
        mine: snapshots,
        peerTables: const {},
        ledger: ledger,
        allowDeletes: true,
      );
      expect(absent.filesRemoved, 0);
      expect(await a.read('cpl-ledger', 'main.js'), 'return {}');
      expect(absent.ledger['cpl-ledger']?['main.js'], isNotNull);

      // Guard proof: the *same* two sides with the root present and empty is
      // the statement "I hold none of these" — and that deletes. The absence
      // test above can only fail if this one passes.
      final present = await a.plane.applyIncoming(
        myDeviceId: 'device-b',
        peerDeviceId: 'device-a',
        mine: snapshots,
        peerTables: const {'cpl-ledger': <String, WorkspaceFileStamp>{}},
        ledger: ledger,
        allowDeletes: true,
      );
      expect(present.filesRemoved, 1);
      expect(await a.read('cpl-ledger', 'main.js'), isNull);
    });
  });

  group('deletion', () {
    test('a data file deleted here is deleted on the peer next session', () async {
      // The real-device bug this pins: one device deletes a file inside a
      // plugin's `data/`, and the peer never removes its copy — so the file came
      // back on the next write. On the file plane the absence is the deletion,
      // and the ledger is what proves the file was the agreed version.
      final a = await side('a');
      final b = await side('b');
      await a.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'data/ledger/2026-12-21.json': '[{"at":1}]',
        'data/ledger/2026-12-22.json': '[{"at":2}]',
      });
      await b.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'data/ledger/2026-12-21.json': '[{"at":1}]',
        'data/ledger/2026-12-22.json': '[{"at":2}]',
      });
      await a.stampTree('cpl-ledger', 1_700_000_000_000);
      await b.stampTree('cpl-ledger', 1_700_000_000_000);

      // Session one: every file is already identical, so the plan is `none` and
      // the ledger records what both sides hold — the agreement the deletion
      // below is read against.
      final agreed = await b.applyAgainst(a);
      expect(agreed.filesRemoved, 0);
      expect(agreed.ledger['cpl-ledger']?.keys, {
        'plugin.json',
        'data/ledger/2026-12-21.json',
        'data/ledger/2026-12-22.json',
      });

      // The user deletes one of them here.
      await a.remove('cpl-ledger', 'data/ledger/2026-12-22.json');

      // Session two, the peer's next walk: the file is missing from this
      // device's table, and it *was* the agreed version — so the peer deletes.
      final removed = await b.applyAgainst(a, ledger: agreed.ledger);
      expect(removed.filesRemoved, 1);
      expect(await b.read('cpl-ledger', 'data/ledger/2026-12-22.json'), isNull);
      expect(
        await b.read('cpl-ledger', 'data/ledger/2026-12-21.json'),
        isNotNull,
        reason: 'the file nobody touched is not collateral',
      );
      expect(removed.ledger['cpl-ledger']?.keys, {
        'plugin.json',
        'data/ledger/2026-12-21.json',
      });
    });

    test('an edit here is not a deletion there', () async {
      // The other half of the rule: a file written here since the agreement is
      // an edit, and an edit beats a delete — the peer keeps its copy and the
      // deletion stays owed.
      final a = await side('a');
      final b = await side('b');
      await a.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'data/config.json': '{"theme":"dark"}',
      });
      await b.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'data/config.json': '{"theme":"dark"}',
      });
      await a.stampTree('cpl-ledger', 1_700_000_000_000);
      await b.stampTree('cpl-ledger', 1_700_000_000_000);
      final agreed = await b.applyAgainst(a);

      // Deleted here, but the peer edited its own copy since the agreement.
      await a.remove('cpl-ledger', 'data/config.json');
      await b.put('cpl-ledger', 'data/config.json', '{"theme":"light"}');

      final outcome = await b.applyAgainst(a, ledger: agreed.ledger);

      expect(
        await b.read('cpl-ledger', 'data/config.json'),
        '{"theme":"light"}',
      );
      expect(outcome.ledger['cpl-ledger']?['data/config.json'], isNotNull);
    });
  });

  group('content merge', () {
    const ledgerPath = 'data/ledger/l.json';

    /// One session, both directions: each side plans against the other's table
    /// as it stands at its own turn, which is what the engine's two beats give
    /// it (the responder merges inside the push beat, the initiator in the fetch
    /// beat that answers it).
    Future<({SyncFileOutcome mine, SyncFileOutcome theirs})> session(
      _Side a,
      _Side b, {
      Map<String, Map<String, SyncAgreedFile>> aLedger = const {},
      Map<String, Map<String, SyncAgreedFile>> bLedger = const {},
    }) async {
      final theirs = await b.applyAgainst(a, ledger: bLedger);
      final mine = await a.applyAgainst(b, ledger: aLedger);
      return (mine: mine, theirs: theirs);
    }

    /// The verdict [side] reaches for [path] against [peer], with the root's own
    /// rule available exactly as the plane supplies it.
    Future<WorkspaceFileAction> actionFor(
      _Side side,
      _Side peer,
      String path,
      Map<String, SyncAgreedFile> ledger, {
      required bool mergeable,
    }) async {
      final local = (await side.plane.snapshots()).single.index;
      final remote = (await peer.plane.snapshots()).single.index;
      return planWorkspaceContent(
        mine: local.files,
        localSpellings: local.paths,
        peers: remote.files,
        peerSpellings: remote.paths,
        baseline: ledger,
        mergeable: mergeable ? (_) => true : null,
        myDeviceId: side.label,
        peerDeviceId: peer.label,
      ).firstWhere((item) => item.path == path).action;
    }

    Future<_Side> device(int caseIndex, String id) async {
      final created = _Side(id, Directory('${temp.path}/case$caseIndex-$id'));
      await created.start();
      sides.add(created);
      return created;
    }

    // Both sides changed the same `union` path. No side may be chosen (that
    // drops the other's records) and neither may wait: the plan exchanges both
    // versions, each side merges what arrived, and the normalised mtime makes
    // the two files one stamp — so ONE round reaches `none`, whatever the mtime
    // order and whichever id sorts higher.
    //
    // These four are the table the previous shape failed on: one side merged and
    // the other expected to be fetched from, which converged only when the mtime
    // loser also won the device-id tie.
    const orderings = [
      (aId: 'device-zz', aWroteLast: true),
      (aId: 'device-zz', aWroteLast: false),
      (aId: 'device-aa', aWroteLast: true),
      (aId: 'device-aa', aWroteLast: false),
    ];
    const base = 1_700_000_000_000;
    for (final ordering in orderings) {
      test('both-send merge converges in one round (${ordering.aId}, '
          '${ordering.aWroteLast ? 'a' : 'b'} wrote last)', () async {
        final a = await device(orderings.indexOf(ordering), ordering.aId);
        final b = await device(
          orderings.indexOf(ordering),
          ordering.aId == 'device-zz' ? 'device-aa' : 'device-zz',
        );
        final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
        await a.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': jsonEncode([
            {'at': 2, 'conversation': 'b', 'input': 20},
          ]),
        });
        await b.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': jsonEncode([
            {'at': 1, 'conversation': 'a', 'input': 10},
          ]),
        });
        // Only the ledger path differs; the manifest is the same bytes on
        // both sides with the same clock, so it plans `none` and cannot
        // inflate a transfer count.
        final aMtime = base + (ordering.aWroteLast ? 200 : 100);
        final bMtime = base + (ordering.aWroteLast ? 100 : 200);
        await a.stampFile('cpl-ledger', 'plugin.json', base);
        await b.stampFile('cpl-ledger', 'plugin.json', base);
        await a.stampFile('cpl-ledger', ledgerPath, aMtime);
        await b.stampFile('cpl-ledger', ledgerPath, bMtime);

        final round = await session(a, b);
        final label =
            '${ordering.aId}/${b.label}, a wrote '
            '${ordering.aWroteLast ? 'last' : 'first'}';

        // Both sides exchanged and merged: two transfers, two merges.
        expect(
          round.mine.filesMerged + round.theirs.filesMerged,
          2,
          reason:
              '$label: both sides must merge what the other sent, not one '
              'side merge and the other wait',
        );
        final aBytes = await a.read('cpl-ledger', ledgerPath);
        final bBytes = await b.read('cpl-ledger', ledgerPath);
        expect(bBytes, aBytes, reason: '$label: one document on both sides');
        expect(
          (jsonDecode(aBytes!) as List<Object?>)
              .cast<Map<String, Object?>>()
              .map((record) => record['conversation'])
              .toSet(),
          {'a', 'b'},
          reason: '$label: neither device lost its own records',
        );
        final expectedMtime = aMtime > bMtime ? aMtime : bMtime;
        expect(
          await a.mtimeOf('cpl-ledger', ledgerPath),
          expectedMtime,
          reason: '$label: the mtime stays truthful (max, never nudged)',
        );
        expect(
          await b.mtimeOf('cpl-ledger', ledgerPath),
          expectedMtime,
          reason: '$label: both sides compute the same normalised stamp',
        );

        // The point of the round: `none`, not another conflict.
        expect(
          await actionFor(
            a,
            b,
            ledgerPath,
            round.mine.ledger['cpl-ledger'] ?? const {},
            mergeable: true,
          ),
          WorkspaceFileAction.none,
          reason: '$label: A has nothing left to do',
        );
        expect(
          await actionFor(
            b,
            a,
            ledgerPath,
            round.theirs.ledger['cpl-ledger'] ?? const {},
            mergeable: true,
          ),
          WorkspaceFileAction.none,
          reason: '$label: B has nothing left to do',
        );
      });
    }

    // The same shape with the rule removed: no `mergeBoth`, no second
    // transfer, no merge — the newer version replaces and both sides end on it
    // in one round. "One copy moved" is the assertion that keeps the both-send
    // verdict from creeping onto paths nobody declared.
    for (final ordering in orderings) {
      test(
        'a path with no rule resolves by last-write-wins '
        '(${ordering.aId}, ${ordering.aWroteLast ? 'a' : 'b'} wrote last)',
        () async {
          final a = await device(orderings.indexOf(ordering), ordering.aId);
          final b = await device(
            orderings.indexOf(ordering),
            ordering.aId == 'device-zz' ? 'device-aa' : 'device-zz',
          );
          // No `sync.merge` at all: every path in this plugin is plain LWW.
          final m = manifest('cpl-ledger');
          await a.install('cpl-ledger', {
            'plugin.json': m,
            'data/config.json': '{"theme":"from-a"}',
          });
          await b.install('cpl-ledger', {
            'plugin.json': m,
            'data/config.json': '{"theme":"from-b"}',
          });
          final aMtime = base + (ordering.aWroteLast ? 200 : 100);
          final bMtime = base + (ordering.aWroteLast ? 100 : 200);
          await a.stampFile('cpl-ledger', 'plugin.json', base);
          await b.stampFile('cpl-ledger', 'plugin.json', base);
          await a.stampFile('cpl-ledger', 'data/config.json', aMtime);
          await b.stampFile('cpl-ledger', 'data/config.json', bMtime);

          final round = await session(a, b);
          final label =
              '${ordering.aId}/${b.label}, a wrote '
              '${ordering.aWroteLast ? 'last' : 'first'}';

          expect(
            round.mine.filesMerged + round.theirs.filesMerged,
            0,
            reason: '$label: nothing here is mergeable',
          );
          expect(
            round.mine.filesLanded + round.theirs.filesLanded,
            1,
            reason: '$label: LWW moves one copy, not both',
          );
          // The newer mtime wins; the mtimes differ in every case here, so the
          // device-id tie never decides.
          final winner = ordering.aWroteLast
              ? '{"theme":"from-a"}'
              : '{"theme":"from-b"}';
          expect(await a.read('cpl-ledger', 'data/config.json'), winner);
          expect(await b.read('cpl-ledger', 'data/config.json'), winner);
          expect(
            await actionFor(
              a,
              b,
              'data/config.json',
              const {},
              mergeable: false,
            ),
            WorkspaceFileAction.none,
            reason: '$label: identical stamps end it',
          );
        },
      );
    }

    test('a merge records the merged stamp for both sides', () async {
      // `advanceWorkspaceBaseline`'s merged arm: an entry that named
      // `(merged, peer)` would describe two files and the next session would
      // re-decide a conflict both sides had settled.
      final a = await side('device-a');
      final b = await side('device-z');
      final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
      await a.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': jsonEncode([
          {'at': 2, 'conversation': 'b'},
        ]),
      });
      await b.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': jsonEncode([
          {'at': 1, 'conversation': 'a'},
        ]),
      });
      await a.stampTree('cpl-ledger', 2_000);
      await b.stampTree('cpl-ledger', 1_000);

      final outcome = await b.applyAgainst(a);

      expect(
        outcome.filesMerged,
        1,
        reason: 'a merge is not a replacement and not a plain landing',
      );
      final entry = outcome.ledger['cpl-ledger']?['data/ledger/l.json'];
      expect(entry, isNotNull);
      expect(
        entry!.mine,
        entry.peer,
        reason: 'a merge is the one landing both sides compute one stamp for',
      );
      final landed = b.file('cpl-ledger', 'data/ledger/l.json');
      final stat = await landed.stat();
      expect(entry.mine.size, stat.size);
      expect(entry.mine.mtimeMs, stat.modified.millisecondsSinceEpoch);
    });

    test(
      'a merge that changes nothing keeps the bytes and the clock',
      () async {
        // Idempotence: the side that already holds the union merges again (the
        // peer's copy is a subset) and must not rewrite the file, must not move
        // the mtime, and must still record the agreement.
        final a = await side('device-a');
        final b = await side('device-z');
        final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
        final union = jsonEncode([
          {'at': 1, 'conversation': 'a'},
          {'at': 2, 'conversation': 'b'},
        ]);
        await a.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': jsonEncode([
            {'at': 2, 'conversation': 'b'},
          ]),
        });
        await b.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': union,
        });
        // Equal mtimes: the state after a merge, before the peer has merged.
        await a.stampTree('cpl-ledger', 5_000);
        await b.stampTree('cpl-ledger', 5_000);

        final before = b.file('cpl-ledger', 'data/ledger/l.json');
        final beforeStat = await before.stat();
        final outcome = await b.applyAgainst(a);

        expect(await b.read('cpl-ledger', 'data/ledger/l.json'), union);
        expect(outcome.filesMerged, 1);
        final afterStat = await before.stat();
        expect(
          afterStat.modified.millisecondsSinceEpoch,
          beforeStat.modified.millisecondsSinceEpoch,
          reason: 'a no-op merge is not a write',
        );
        expect(afterStat.size, beforeStat.size);
      },
    );

    test('an unparseable union file falls back to the peer copy', () async {
      // Union merges JSON arrays; a file that is not one cannot be merged by
      // record, and inventing a shape would be worse than the replace.
      final a = await side('device-a');
      final b = await side('device-z');
      final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
      await a.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': 'not json',
      });
      await b.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': '{"also":"not an array"}',
      });
      await a.stampTree('cpl-ledger', 2_000);
      await b.stampTree('cpl-ledger', 1_000);

      await b.applyAgainst(a);

      expect(await b.read('cpl-ledger', 'data/ledger/l.json'), 'not json');
    });
  });

  group('caps', () {
    test(
      'a root over the table cap is dropped whole, never truncated',
      () async {
        final a = await side('a');
        final capped = SyncFilePlane(
          source: a.source,
          store: a.store,
          maxLedgerEntries: 2,
        );
        await a.install('cpl-ledger', {
          'plugin.json': manifest('cpl-ledger'),
          'main.js': 'return {}',
          'data/a.json': '[]',
          'data/b.json': '[]',
        });

        final snapshots = await capped.snapshots();
        final advertised = capped.tablesOf(snapshots);

        expect(advertised.tables, isEmpty);
        expect(advertised.droppedRoots, 1);
      },
    );

    test('the ledger cap costs a re-transfer, never a delete', () async {
      final a = await side('a');
      final b = await side('b');
      final capped = SyncFilePlane(
        source: b.source,
        store: b.store,
        maxLedgerEntries: 1,
      );
      await a.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'main.js': 'return {}',
      });
      await b.install('cpl-ledger', {
        'plugin.json': manifest('cpl-ledger'),
        'main.js': 'return {}',
      });
      await a.stampTree('cpl-ledger', 1_000);
      await b.stampTree('cpl-ledger', 1_000);

      final aTables = a.plane.tablesOf(await a.plane.snapshots()).tables;
      final outcome = await capped.applyIncoming(
        myDeviceId: 'device-b',
        peerDeviceId: 'device-a',
        mine: await capped.snapshots(),
        peerTables: aTables,
        ledger: const {},
        allowDeletes: true,
        fetch: (rootId, relPath, destination) =>
            a.copyTo(rootId, relPath, destination),
      );

      expect(
        outcome.ledger['cpl-ledger'],
        isNull,
        reason: 'over the cap the root loses its ledger entry entirely',
      );
      expect(await b.read('cpl-ledger', 'main.js'), 'return {}');
      expect(
        outcome.filesRemoved,
        0,
        reason: 'a dropped ledger entry is conservative in both directions',
      );
    });
  });
}

/// One device's plugins tree, its rows and its file plane.
class _Side {
  _Side(this.label, this.root);

  final String label;
  final Directory root;

  late final Directory plugins = Directory('${root.path}/plugins');
  late final AppDatabase database = AppDatabase(NativeDatabase.memory());
  late final BusinessRepository business = BusinessRepository(database);
  late final SyncStore store = SyncStore(Directory('${root.path}/sync'));
  late final PluginFolderRootSource source = PluginFolderRootSource(
    businessRepository: business,
    store: store,
    rootOf: (id) async {
      final folder = Directory('${plugins.path}/$id');
      await folder.create(recursive: true);
      return folder;
    },
  );
  late final SyncFilePlane plane = SyncFilePlane(source: source, store: store);

  Future<void> start() async {
    await plugins.create(recursive: true);
    await store.ensureDirectories();
  }

  Future<void> dispose() async {
    await database.close();
  }

  Future<void> install(String id, Map<String, String> files) async {
    for (final entry in files.entries) {
      await put(id, entry.key, entry.value);
    }
    await business.syncApplyBusinessRows(
      entities: {
        BusinessEntityKind.plugin.wireName: [
          {
            'kind': 'plugin',
            'id': id,
            'sort_order': 0,
            'owner_id': null,
            'payload': jsonEncode({
              'id': id,
              'version': '0.1.0',
              'api': '1',
              'enabled': true,
              'installedAt': '2026-01-01T00:00:00.000Z',
              'updatedAt': '2026-01-01T00:00:00.000Z',
            }),
            'updated_at': 1000000,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'seed',
      peerDeviceId: 'seed',
    );
  }

  File file(String id, String rel) => File('${plugins.path}/$id/$rel');

  Future<void> put(String id, String rel, String text) async {
    final target = file(id, rel);
    await target.parent.create(recursive: true);
    await target.writeAsString(text, flush: true);
  }

  Future<String?> read(String id, String rel) async {
    final target = file(id, rel);
    return await target.exists() ? target.readAsString() : null;
  }

  Future<void> remove(String id, String rel) async {
    final target = file(id, rel);
    if (await target.exists()) await target.delete();
  }

  /// Gives every riding file the same mtime, so two devices holding the same
  /// bytes hold the same stamp — which is what a settled pair looks like.
  Future<void> stampTree(String id, int mtimeMs) async {
    await for (final entity in Directory(
      '${plugins.path}/$id',
    ).list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      await entity.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(mtimeMs),
      );
    }
  }

  /// Stamps one file, so a test can move the file under discussion without
  /// turning its plugin manifest into a second conflict.
  Future<void> stampFile(String id, String rel, int mtimeMs) async {
    await file(
      id,
      rel,
    ).setLastModified(DateTime.fromMillisecondsSinceEpoch(mtimeMs));
  }

  Future<int> mtimeOf(String id, String rel) async =>
      (await file(id, rel).stat()).modified.millisecondsSinceEpoch;

  /// This device applying this side's table for one plugin root — the fetch half
  /// of a session, with the peer's bytes read straight off its disk.
  Future<SyncFileOutcome> applyAgainst(
    _Side peer, {
    Map<String, Map<String, SyncAgreedFile>> ledger = const {},
  }) async {
    final mine = await plane.snapshots();
    final peerTables = peer.plane.tablesOf(await peer.plane.snapshots()).tables;
    return plane.applyIncoming(
      myDeviceId: label,
      peerDeviceId: peer.label,
      mine: mine,
      peerTables: peerTables,
      ledger: ledger,
      allowDeletes: true,
      fetch: (rootId, relPath, destination) =>
          peer.copyTo(rootId, relPath, destination),
    );
  }

  Future<int> copyTo(String rootId, String relPath, File destination) async {
    final source = file(rootId, relPath);
    await destination.parent.create(recursive: true);
    await source.copy(destination.path);
    return destination.length();
  }
}
