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

    test('a plugin ships its code but not a version-control store', () async {
      // The walk's shared prune rules are split, not lifted. A plugin is *code*:
      // `dist/main.js` may be the entry and `node_modules/` may be what it runs,
      // so build output and dependency trees ride. A version-control store is a
      // different thing — its history is not a file tree, and a `.git/` alone
      // can take the root past the file cap, which makes the index truncated,
      // which makes the root unshared, which syncs *nothing*.
      final a = await side('a');
      final b = await side('b');
      await a.install('cpl-built', {
        'plugin.json': manifest('cpl-built'),
        '.git/config': '[core]',
        '.DS_Store': 'junk',
        'dist/main.js': 'return {}',
        'node_modules/pkg/index.js': 'module.exports = {}',
      });
      await b.install('cpl-built', {'plugin.json': manifest('cpl-built')});

      final table = a.plane.tablesOf(await a.plane.snapshots()).tables;
      expect(table['cpl-built']?.keys.toSet(), {
        'plugin.json',
        'dist/main.js',
        'node_modules/pkg/index.js',
      }, reason: 'code rides; the VCS store and the OS dropping do not');

      final outcome = await b.applyAgainst(a);
      expect(outcome.filesLanded, 2);
      expect(await b.read('cpl-built', 'dist/main.js'), 'return {}');
      expect(
        await b.read('cpl-built', 'node_modules/pkg/index.js'),
        'module.exports = {}',
      );
      expect(await b.read('cpl-built', '.git/config'), isNull);
    });

    test('a root that is not shared is named in the report, with why', () async {
      // A truncated or unreadable root advertises nothing, so it plans nothing
      // and moves nothing — and "nothing moved" reads exactly like "up to date".
      // The plane counts the reason; the summary line names the kind.
      final a = await side('a');
      await a.install('cpl-built', {
        'plugin.json': manifest('cpl-built'),
        'dist/main.js': 'return {}',
      });
      final capped = SyncFilePlane(
        source: a.source,
        store: a.store,
        maxFiles: 1,
      );
      final outcome = await capped.applyIncoming(
        myDeviceId: 'device-a',
        peerDeviceId: 'device-z',
        mine: await capped.snapshots(),
        peerTables: const {},
        ledger: const {},
        allowDeletes: false,
      );
      expect(outcome.rootsOverCap, 1);
      expect(outcome.rootsOmitted, 1);
      expect(
        omittedRootsSummary(
          kind: SyncFileRootKind.pluginFolder.wire,
          switchedOff: outcome.rootsSwitchedOff,
          overCap: outcome.rootsOverCap,
          unreadable: outcome.rootsUnreadable,
          droppedByTableCap: 0,
        ),
        'plugin-folder roots not syncing 1 (over the file cap: 1)',
      );
      expect(
        omittedRootsSummary(
          kind: SyncFileRootKind.pluginFolder.wire,
          switchedOff: 0,
          overCap: 0,
          unreadable: 0,
          droppedByTableCap: 0,
        ),
        isNull,
        reason: 'every root shared: nothing to say',
      );
    });

    test('a plugin held local-only advertises no root', () async {
      final a = await side('a');
      await a.install('cpl-local', {'plugin.json': manifest('cpl-local')});
      await a.store.mutateLocalOnlyKeys(
        (keys) => keys.add(syncBusinessKey('plugin', 'cpl-local')),
      );

      expect(await a.plane.snapshots(), isEmpty);
    });

    test(
      'an absent root deletes nothing, and an empty one does not either',
      () async {
        // Two different silences, and for this kind neither is a deletion:
        //
        // * *absent* — the peer has no opinion about the root (not installed
        //   there, held local-only, not walked yet);
        // * *present and empty* — the peer holds the row and no files, which for
        //   a plugin folder is a state its own bookkeeping creates (the folder is
        //   made by resolving the root), so it proves nothing. Reading it as "I
        //   hold none of these" asked the peer to delete the only copy of
        //   `plugin.json` and `data/`, into no bin.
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

        final empty = await a.plane.applyIncoming(
          myDeviceId: 'device-b',
          peerDeviceId: 'device-a',
          mine: snapshots,
          peerTables: const {'cpl-ledger': <String, WorkspaceFileStamp>{}},
          ledger: ledger,
          allowDeletes: true,
        );
        expect(empty.filesRemoved, 0);
        expect(await a.read('cpl-ledger', 'main.js'), 'return {}');
        expect(
          empty.ledger['cpl-ledger']?['main.js'],
          isNotNull,
          reason: 'a silent root must not cost the entry a later delete needs',
        );

        // And the rule is about the *root* being silent, not about absence:
        // inside a non-empty root a missing path is still a deletion. This is
        // the `focus.json` case the whole file face exists for.
        final perPath = await a.plane.applyIncoming(
          myDeviceId: 'device-b',
          peerDeviceId: 'device-a',
          mine: snapshots,
          peerTables: const {
            'cpl-ledger': {
              'plugin.json': WorkspaceFileStamp(size: 10, mtimeMs: 1),
            },
          },
          ledger: ledger,
          allowDeletes: true,
        );
        expect(perPath.filesRemoved, 1);
        expect(await a.read('cpl-ledger', 'main.js'), isNull);
      },
    );

    test(
      'an installed row with no folder deletes nothing there and refills it',
      () async {
        // The state a restored database, a row that arrived before its files, or
        // an OS cleaner leaves: the row is here, the folder is empty. This
        // device advertises an empty table, and the peer must neither delete what
        // it holds (the empty table is not a statement) nor be left with a stale
        // copy — it must offer, and this device must fetch.
        final a = await side('device-a');
        final b = await side('device-b');
        for (final s in [a, b]) {
          await s.install('cpl-ledger', {
            'plugin.json': manifest('cpl-ledger'),
            'main.js': 'return {}',
            'data/words.json': '[{"text":"serendipity"}]',
          });
          await s.stampTree('cpl-ledger', 1_700_000_000_000);
        }
        // Session one: identical files, so both ledgers learn the agreement.
        final first = await session(a, b);
        expect(first.mine.filesRemoved, 0);
        expect(first.theirs.filesRemoved, 0);
        expect(first.mine.ledger['cpl-ledger'], hasLength(3));

        // B loses every file but keeps the row — the empty-root state.
        await b.wipeFiles('cpl-ledger');
        expect(await b.read('cpl-ledger', 'plugin.json'), isNull);
        expect(await b.hasRow('cpl-ledger'), isTrue);

        final second = await session(
          a,
          b,
          aLedger: first.mine.ledger,
          bLedger: first.theirs.ledger,
        );

        // A read B's empty table and deleted nothing of its own.
        expect(
          second.mine.filesRemoved,
          0,
          reason: 'an empty table from this kind is silence, not "I hold none"',
        );
        expect(await a.read('cpl-ledger', 'main.js'), 'return {}');
        expect(await a.read('cpl-ledger', 'plugin.json'), isNotNull);
        expect(
          second.mine.ledger['cpl-ledger'],
          hasLength(3),
          reason: 'the entries a later deletion is judged against are kept',
        );

        // B fetched the whole folder back.
        expect(second.theirs.filesLanded, 3);
        expect(await b.read('cpl-ledger', 'plugin.json'), isNotNull);
        expect(await b.read('cpl-ledger', 'main.js'), 'return {}');
        expect(
          await b.read('cpl-ledger', 'data/words.json'),
          contains('serendipity'),
        );
      },
    );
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
        // `max + 1`, not the plain max: the max is a stamp an *input* already
        // had, so a peer whose landing failed would hold its old bytes at exactly
        // that stamp and the next plan would read `mine == peers` and never
        // retry. Both sides that merge compute the same value.
        final expectedMtime = (aMtime > bMtime ? aMtime : bMtime) + 1;
        expect(
          await a.mtimeOf('cpl-ledger', ledgerPath),
          expectedMtime,
          reason: '$label: the merged bytes carry a stamp no input had',
        );
        expect(
          await b.mtimeOf('cpl-ledger', ledgerPath),
          expectedMtime,
          reason: '$label: both sides compute the same merged stamp',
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

    test('a merge landing advances no ledger entry', () async {
      // A merge this device performed is a local fact, not an agreement: the peer
      // has not been seen holding the union, and its own landing may still fail.
      // The old arm claimed `(merged, merged)` here, and a peer that then deleted
      // the file made this side delete the union only it held (the "edit beats a
      // delete" case read as "the peer deleted it"). The prior entry stands, and
      // the next session's `none` arm writes the agreement from evidence.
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
      expect(
        outcome.ledger['cpl-ledger']?['data/ledger/l.json'],
        isNull,
        reason: 'no prior entry, and a merge landing claims none',
      );

      // With a prior entry, that entry is kept unchanged — never rewritten as an
      // equal pair the peer has not reached.
      final prior = SyncAgreedFile(
        const WorkspaceFileStamp(size: 1, mtimeMs: 500),
        const WorkspaceFileStamp(size: 1, mtimeMs: 500),
      );
      final again = await b.applyAgainst(
        a,
        ledger: {
          'cpl-ledger': {'data/ledger/l.json': prior},
        },
      );
      expect(
        again.ledger['cpl-ledger']?['data/ledger/l.json'],
        prior,
        reason: 'the merge leaves the ledger exactly where the send arms do',
      );

      // The other side now adopts the union at its stamp, and only then does the
      // agreement exist for the `none` arm to write.
      await a.applyAgainst(b);
      final bNow = (await b.plane.snapshots()).single;
      final aNow = (await a.plane.snapshots()).single;
      expect(aNow.index.files['data/ledger/l.json']!.mtimeMs, 2001);
      expect(bNow.index.files['data/ledger/l.json']!.mtimeMs, 2001);
      final settled = advanceWorkspaceBaseline(
        mine: bNow.index.files,
        peers: aNow.index.files,
        baseline: again.ledger['cpl-ledger'] ?? const {},
        plan: planWorkspaceContent(
          mine: bNow.index.files,
          peers: aNow.index.files,
          baseline: again.ledger['cpl-ledger'] ?? const {},
          myDeviceId: 'device-z',
          peerDeviceId: 'device-a',
        ),
        landed: const {},
        deleted: const {},
      );
      final entry = settled['data/ledger/l.json'];
      expect(entry, isNotNull, reason: 'both tables now hold one stamp');
      expect(entry!.mine, entry.peer);
      expect(
        entry.mine.mtimeMs,
        (await b.mtimeOf('cpl-ledger', 'data/ledger/l.json')),
      );
    });

    test('a merge that changes nothing keeps the bytes and the clock', () async {
      // Idempotence: the side that already holds the union merges again (the
      // peer's copy is a subset) and must not rewrite the file and must not
      // move the mtime — nor may it *claim* anything. The claim was the defect:
      // normalising the clock to the peer's stamp while holding bytes the peer
      // does not have made the next plan read `mine == peers` and never
      // exchange again, stranding the union here. A no-op merge is a judgement
      // with nothing owed.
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
      expect(
        outcome.filesMerged,
        0,
        reason: 'nothing was merged into these bytes; they already are it',
      );
      expect(outcome.filesLanded, 0);
      final afterStat = await before.stat();
      expect(
        afterStat.modified.millisecondsSinceEpoch,
        beforeStat.modified.millisecondsSinceEpoch,
        reason: 'a no-op merge is not a write',
      );
      expect(afterStat.size, beforeStat.size);
    });

    test(
      'a union rule over documents that are not records falls back to LWW',
      () async {
        // The rule names the path, but these two documents are objects — not
        // JSON arrays — so they cannot be merged by record. The merge answers
        // null ("cannot merge") and the plane's ordinary verdict decides: the
        // newer side's bytes win everywhere, the loser counts a replacement, and
        // no `(merged, merged)` entry is written for a write that dropped one
        // side.
        final a = await side('device-a');
        final b = await side('device-z');
        final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
        await a.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': '{"written":"by a"}',
        });
        await b.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': '{"written":"by b"}',
        });
        await a.stampFile('cpl-ledger', 'plugin.json', 1_000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1_000);
        await a.stampFile('cpl-ledger', 'data/ledger/l.json', 2_000);
        await b.stampFile('cpl-ledger', 'data/ledger/l.json', 1_000);

        final round = await session(a, b);

        expect(round.mine.filesMerged + round.theirs.filesMerged, 0);
        // The loser (b) replaced its copy; the winner (a) kept its own bytes.
        expect(round.theirs.filesReplaced, 1);
        expect(round.mine.filesReplaced, 0);
        expect(
          await a.read('cpl-ledger', 'data/ledger/l.json'),
          '{"written":"by a"}',
        );
        expect(
          await b.read('cpl-ledger', 'data/ledger/l.json'),
          '{"written":"by a"}',
        );
        expect(
          await a.mtimeOf('cpl-ledger', 'data/ledger/l.json'),
          2_000,
          reason: 'the winner wrote nothing, so its clock is untouched',
        );
        final entry = round.theirs.ledger['cpl-ledger']?['data/ledger/l.json'];
        expect(entry, isNotNull);
        final landed = b.file('cpl-ledger', 'data/ledger/l.json');
        final stat = await landed.stat();
        expect(entry!.mine.size, stat.size);
        expect(entry.mine.mtimeMs, stat.modified.millisecondsSinceEpoch);
      },
    );

    test(
      'a rule written with capital letters merges the file it names',
      () async {
        // The plan and the ledger are keyed by the case-folded identity, but a
        // rule is the plugin's own words about a real path. Matching the rule
        // against that identity silently ignored `data/Ledger/**`.
        final a = await side('device-a');
        final b = await side('device-z');
        final m = manifest(
          'cpl-ledger',
          mergeRules: [
            {
              'path': 'data/Ledger/**',
              'mode': 'union',
              'recordKey': ['at', 'conversation'],
              'recordClock': 'at',
            },
          ],
        );
        await a.install('cpl-ledger', {
          'plugin.json': m,
          'data/Ledger/l.json': jsonEncode([
            {'at': 2, 'conversation': 'b'},
          ]),
        });
        await b.install('cpl-ledger', {
          'plugin.json': m,
          'data/Ledger/l.json': jsonEncode([
            {'at': 1, 'conversation': 'a'},
          ]),
        });
        await a.stampFile('cpl-ledger', 'plugin.json', 1_000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1_000);
        await a.stampFile('cpl-ledger', 'data/Ledger/l.json', 2_000);
        await b.stampFile('cpl-ledger', 'data/Ledger/l.json', 1_000);

        final round = await session(a, b);

        expect(
          round.mine.filesMerged + round.theirs.filesMerged,
          2,
          reason: 'the rule matched the path the two disks actually hold',
        );
        expect(
          await a.read('cpl-ledger', 'data/Ledger/l.json'),
          await b.read('cpl-ledger', 'data/Ledger/l.json'),
        );
      },
    );

    test('a push that writes nothing is not an arrival', () async {
      // A push is answered by the landing, and the landing can decide *not* to
      // write: a rule-matched pair whose documents cannot be merged, where this
      // device's own version wins the ordinary verdict. The outcome must say so —
      // `kept` — because the caller records a checkpoint entry, a byte count and
      // a repaired push for anything that reports a stamp.
      final a = await side('device-a');
      final b = await side('device-z');
      final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
      await a.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': '{"written":"older"}',
      });
      await b.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': '{"written":"newer"}',
      });
      await a.stampFile('cpl-ledger', 'plugin.json', 1_000);
      await b.stampFile('cpl-ledger', 'plugin.json', 1_000);
      await a.stampFile('cpl-ledger', 'data/ledger/l.json', 1_000);
      await b.stampFile('cpl-ledger', 'data/ledger/l.json', 2_000);

      final source = a.file('cpl-ledger', 'data/ledger/l.json');
      final staged = await b.store.newBlobTempFile();
      await source.copy(staged.path);
      final outcome = await b.plane.acceptPushed(
        rootId: 'cpl-ledger',
        relPath: 'data/ledger/l.json',
        staged: staged,
        advertised: WorkspaceFileStamp(
          size: await source.length(),
          mtimeMs: 1_000,
        ),
        agreed: null,
        myDeviceId: 'device-z',
        peerDeviceId: 'device-a',
      );
      await staged.delete();

      expect(outcome, isNotNull);
      expect(
        outcome!.kept,
        isTrue,
        reason: 'nothing was written, so nothing may be recorded as arrived',
      );
      expect(
        await b.read('cpl-ledger', 'data/ledger/l.json'),
        '{"written":"newer"}',
      );
      expect(
        await b.mtimeOf('cpl-ledger', 'data/ledger/l.json'),
        2_000,
        reason: 'the kept file was not touched at all',
      );
    });

    test('a pushed merge settles to an equal pair on the next session', () async {
      // The push path writes `(landed, advertised)`, because the pusher has not
      // computed the union yet when it pushes. The session after it has — both
      // sides hold the union at one stamp — and the plan's `mine == peers` arm
      // is what rewrites the entry.
      final a = await side('device-a');
      final b = await side('device-z');
      final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
      final union = jsonEncode([
        {'at': 1, 'conversation': 'a'},
        {'at': 2, 'conversation': 'b'},
      ]);
      await a.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': union,
      });
      await b.install('cpl-ledger', {
        'plugin.json': m,
        'data/ledger/l.json': jsonEncode([
          {'at': 1, 'conversation': 'a'},
        ]),
      });
      await a.stampFile('cpl-ledger', 'plugin.json', 1_000);
      await b.stampFile('cpl-ledger', 'plugin.json', 1_000);
      await a.stampFile('cpl-ledger', 'data/ledger/l.json', 3_000);
      await b.stampFile('cpl-ledger', 'data/ledger/l.json', 3_000);

      final source = a.file('cpl-ledger', 'data/ledger/l.json');
      final advertised = WorkspaceFileStamp(
        size: await source.length(),
        mtimeMs: await a.mtimeOf('cpl-ledger', 'data/ledger/l.json'),
      );
      final staged = await b.store.newBlobTempFile();
      await source.copy(staged.path);
      final landed = await b.plane.acceptPushed(
        rootId: 'cpl-ledger',
        relPath: 'data/ledger/l.json',
        staged: staged,
        advertised: advertised,
        agreed: null,
        myDeviceId: 'device-z',
        peerDeviceId: 'device-a',
      );
      await staged.delete();
      expect(landed, isNotNull);
      expect(await b.read('cpl-ledger', 'data/ledger/l.json'), union);

      // What the engine records for a pushed file.
      final pushed = <String, Map<String, SyncAgreedFile>>{
        'cpl-ledger': {
          'data/ledger/l.json': SyncAgreedFile(landed!.stamp, advertised),
        },
      };
      final next = await b.applyAgainst(a, ledger: pushed);
      final entry = next.ledger['cpl-ledger']?['data/ledger/l.json'];
      expect(entry, isNotNull);
      expect(
        entry!.mine,
        entry.peer,
        reason: 'both sides now hold the union at one stamp',
      );
    });

    test('a one-sided change that cannot be merged converges in one session', () async {
      // The livelock this exists against: a rule-matched path whose documents
      // are not records, changed on the side the ledger calls *unchanged*, and
      // changed to an **older** stamp (restored from a backup). The ledger arms
      // planned `peerSends`/`iSend`, the landing refused the older arrival, the
      // entry never advanced — and the same byte-identical fetch repeated every
      // session, forever, with the update never arriving.
      //
      // A rule-matched path does not consult the ledger: both sides exchange
      // what differs, each landing decides by content (no merge → the ordinary
      // verdict), and the next plan is `none`.
      final a = await side('device-a');
      final b = await side('device-z');
      final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
      const agreed = '{"written":"agreed"}';
      for (final s in [a, b]) {
        await s.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': agreed,
        });
        await s.stampFile('cpl-ledger', 'plugin.json', 1_000);
        await s.stampFile('cpl-ledger', 'data/ledger/l.json', 2_000);
      }
      final first = await session(a, b);
      expect(first.mine.filesMerged + first.theirs.filesMerged, 0);

      // B restores an older backup copy: content differs from the agreement,
      // and its stamp is older than everything else on the pair.
      await b.put('cpl-ledger', 'data/ledger/l.json', '{"written":"stale"}');
      await b.stampFile('cpl-ledger', 'data/ledger/l.json', 1_000);

      final second = await session(
        a,
        b,
        aLedger: first.mine.ledger,
        bLedger: first.theirs.ledger,
      );

      // The newer side kept its bytes; the older side adopted them.
      expect(await a.read('cpl-ledger', 'data/ledger/l.json'), agreed);
      expect(
        await b.read('cpl-ledger', 'data/ledger/l.json'),
        agreed,
        reason: 'the update must arrive, not be refused forever',
      );
      expect(second.theirs.filesReplaced, 1);
      expect(
        await b.mtimeOf('cpl-ledger', 'data/ledger/l.json'),
        2_000,
        reason: "the adopted copy carries the winner's stamp",
      );

      // One exchange, then silence: the next plan is `none` on both sides and
      // the session moves nothing.
      for (final entry in <String, WorkspaceFileAction>{
        'a': await actionFor(
          a,
          b,
          'data/ledger/l.json',
          second.mine.ledger['cpl-ledger'] ?? const {},
          mergeable: true,
        ),
        'b': await actionFor(
          b,
          a,
          'data/ledger/l.json',
          second.theirs.ledger['cpl-ledger'] ?? const {},
          mergeable: true,
        ),
      }.entries) {
        expect(
          entry.value,
          WorkspaceFileAction.none,
          reason: '${entry.key}: a settled pair plans nothing',
        );
      }
      final third = await session(
        a,
        b,
        aLedger: second.mine.ledger,
        bLedger: second.theirs.ledger,
      );
      expect(
        third.mine.filesLanded + third.theirs.filesLanded,
        0,
        reason: 'the livelock was one fetch per session; there is none now',
      );
    });

    test(
      'bytes that are not text cannot be merged, and the newer copy wins',
      () async {
        // A `union` rule over a path holding binary or corrupt bytes. Decoding used
        // to throw, the throw was swallowed as `null` — "take the ordinary replace"
        // — and that path skipped the verdict the landing had already computed. The
        // older copy then overwrote the newer one on both devices.
        Future<_Side> device(String id) => side(id);
        final a = await device('device-a');
        final b = await device('device-z');
        final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
        await a.install('cpl-ledger', {'plugin.json': m});
        await b.install('cpl-ledger', {'plugin.json': m});
        final aFile = a.file('cpl-ledger', 'data/ledger/l.json');
        final bFile = b.file('cpl-ledger', 'data/ledger/l.json');
        await aFile.parent.create(recursive: true);
        await bFile.parent.create(recursive: true);
        // Same length, invalid UTF-8, one byte apart.
        await aFile.writeAsBytes([0xff, 0xfe, 0x41], flush: true);
        await bFile.writeAsBytes([0xff, 0xfe, 0x42], flush: true);
        await a.stampFile('cpl-ledger', 'plugin.json', 1000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1000);
        // A is the older copy; B's is newer.
        await a.stampFile('cpl-ledger', 'data/ledger/l.json', 1000);
        await b.stampFile('cpl-ledger', 'data/ledger/l.json', 2000);

        final first = await session(a, b);

        expect(await aFile.readAsBytes(), [
          0xff,
          0xfe,
          0x42,
        ], reason: 'the older side adopts the newer copy');
        expect(await bFile.readAsBytes(), [
          0xff,
          0xfe,
          0x42,
        ], reason: 'the newer side keeps its copy');
        expect(first.theirs.filesReplaced, 0, reason: 'B wrote nothing');
        expect(
          await a.mtimeOf('cpl-ledger', 'data/ledger/l.json'),
          2000,
          reason: 'the adopted copy carries the newer stamp',
        );
      },
    );

    test(
      'bytes that are not text stay put when this side holds the newer copy',
      () async {
        // The same pair with the roles swapped: now the *newer* side is the one
        // that lands the older arrival, and it must keep its bytes.
        final a = await side('device-a');
        final b = await side('device-z');
        final m = manifest('cpl-ledger', mergeRules: [ledgerRule]);
        await a.install('cpl-ledger', {'plugin.json': m});
        await b.install('cpl-ledger', {'plugin.json': m});
        final aFile = a.file('cpl-ledger', 'data/ledger/l.json');
        final bFile = b.file('cpl-ledger', 'data/ledger/l.json');
        await aFile.parent.create(recursive: true);
        await bFile.parent.create(recursive: true);
        await aFile.writeAsBytes([0xff, 0xfe, 0x41], flush: true);
        await bFile.writeAsBytes([0xff, 0xfe, 0x42], flush: true);
        await a.stampFile('cpl-ledger', 'plugin.json', 1000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1000);
        await a.stampFile('cpl-ledger', 'data/ledger/l.json', 2000);
        await b.stampFile('cpl-ledger', 'data/ledger/l.json', 1000);

        await session(a, b);

        expect(await aFile.readAsBytes(), [
          0xff,
          0xfe,
          0x41,
        ], reason: 'the newer side never adopts the older bytes');
        expect(await bFile.readAsBytes(), [
          0xff,
          0xfe,
          0x41,
        ], reason: 'the older side adopts the newer bytes');
      },
    );

    test(
      'a no-op merge claims nothing, and the union still reaches the other side',
      () async {
        // B holds the complete union at the *older* stamp; A holds a subset at the
        // newer one, with the same byte length. B's merge of A's document is a
        // no-op (B already has the union) — re-stamping there would hand B's own
        // bytes A's stamp, and the next plan would read `mine == peers` and never
        // exchange again.
        final a = await side('device-a');
        final b = await side('device-z');
        final m = manifest(
          'cpl-ledger',
          mergeRules: [
            {
              'path': 'data/ledger/**',
              'mode': 'union',
              'recordKey': ['k'],
              'recordClock': 't',
            },
          ],
        );
        final union = jsonEncode([
          {'k': 'a', 't': 2, 'v': 'x'},
          {'k': 'b', 't': 1, 'v': 'y'},
        ]);
        final subset = jsonEncode([
          {'k': 'a', 't': 1, 'v': 'A' * 25},
        ]);
        expect(subset.length, union.length, reason: 'the same-size trap');
        await a.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': subset,
        });
        await b.install('cpl-ledger', {
          'plugin.json': m,
          'data/ledger/l.json': union,
        });
        await a.stampFile('cpl-ledger', 'plugin.json', 1000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1000);
        await a.stampFile('cpl-ledger', 'data/ledger/l.json', 2000);
        await b.stampFile('cpl-ledger', 'data/ledger/l.json', 1000);

        final first = await session(a, b);

        expect(
          await b.read('cpl-ledger', 'data/ledger/l.json'),
          union,
          reason: 'B keeps the union it already had',
        );
        expect(
          await b.mtimeOf('cpl-ledger', 'data/ledger/l.json'),
          1000,
          reason: 'a no-op merge writes nothing and re-stamps nothing',
        );
        expect(first.theirs.filesMerged, 0);
        expect(first.theirs.filesLanded, 0);
        expect(
          await a.read('cpl-ledger', 'data/ledger/l.json'),
          union,
          reason: 'A receives the union in the same session',
        );

        // A adopted B's copy, so it adopted B's stamp too: the bytes it now holds
        // are the bytes B holds, which is the one case where a landing may claim
        // without adding a tick to the clock.
        final aMtime = await a.mtimeOf('cpl-ledger', 'data/ledger/l.json');
        final bMtime = await b.mtimeOf('cpl-ledger', 'data/ledger/l.json');
        expect(
          aMtime,
          bMtime,
          reason: 'both sides hold the union at one stamp',
        );
        expect(aMtime, 1000, reason: "the union's own stamp, not a new one");

        // And the pair is settled: nothing left to exchange.
        final second = await session(
          a,
          b,
          aLedger: first.mine.ledger,
          bLedger: first.theirs.ledger,
        );
        expect(second.mine.filesLanded + second.theirs.filesLanded, 0);
        for (final (side, ledger) in [
          (a, second.mine.ledger),
          (b, second.theirs.ledger),
        ]) {
          expect(
            await actionFor(
              side,
              side == a ? b : a,
              'data/ledger/l.json',
              ledger['cpl-ledger'] ?? const {},
              mergeable: true,
            ),
            WorkspaceFileAction.none,
            reason: '${side.label}: settled, not owed',
          );
        }
      },
    );

    test(
      'a merge the peer could not land is retried, not hidden by the stamp',
      () async {
        // The residual state from the full-PR gate: B's fetch from A fails (B
        // keeps its old bytes at its own stamp), while A fetches B, merges and
        // writes the union. If the merged result were stamped `max`, it would be
        // exactly B's stamp — and with equal byte lengths the next plan would read
        // `mine == peers` and never deliver A's records to B.
        //
        // The merged stamp is `max + 1`, a value no input had, so the failed side
        // cannot be mistaken for a merged one: the next plan sees the stamps
        // differ, the retry lands, and both sides settle on one stamp.
        final a = await side('device-a');
        final b = await side('device-b');
        final m = manifest(
          'cpl-ledger',
          mergeRules: [
            {
              'path': 'data/ledger/**',
              'mode': 'union',
              'recordKey': ['k'],
              'recordClock': 't',
            },
          ],
        );
        const path = 'data/ledger/l.json';
        final a0 = jsonEncode([
          {'k': 'a', 't': 2, 'v': 'N'},
          {'k': 'c', 't': 1, 'v': 'C'},
        ]);
        final b0 = jsonEncode([
          {'k': 'a', 't': 1, 'v': 'O' * 25},
          {'k': 'b', 't': 1, 'v': 'b'},
        ]);
        final union = jsonEncode([
          {'k': 'a', 't': 2, 'v': 'N'},
          {'k': 'b', 't': 1, 'v': 'b'},
          {'k': 'c', 't': 1, 'v': 'C'},
        ]);
        expect(
          b0.length,
          union.length,
          reason: 'the coincidence the plain max could not survive',
        );
        await a.install('cpl-ledger', {'plugin.json': m, path: a0});
        await b.install('cpl-ledger', {'plugin.json': m, path: b0});
        await a.stampFile('cpl-ledger', 'plugin.json', 1000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1000);
        await a.stampFile('cpl-ledger', path, 1000);
        await b.stampFile('cpl-ledger', path, 2000);

        // B cannot fetch A: its landing fails, so it keeps its bytes and clock.
        final bFirst = await b.plane.applyIncoming(
          myDeviceId: b.label,
          peerDeviceId: a.label,
          mine: await b.plane.snapshots(),
          peerTables: a.plane.tablesOf(await a.plane.snapshots()).tables,
          ledger: const {},
          allowDeletes: true,
          fetch: (rootId, relPath, destination) async {
            throw StateError('one-way fetch failure');
          },
        );
        expect(bFirst.filesMissing, 1);
        expect(await b.read('cpl-ledger', path), b0);

        // A can fetch B, merges, and writes the union.
        final aFirst = await a.plane.applyIncoming(
          myDeviceId: a.label,
          peerDeviceId: b.label,
          mine: await a.plane.snapshots(),
          peerTables: b.plane.tablesOf(await b.plane.snapshots()).tables,
          ledger: const {},
          allowDeletes: true,
          fetch: (rootId, relPath, destination) =>
              b.copyTo(rootId, relPath, destination),
        );
        expect(aFirst.filesMerged, 1);
        expect(await a.read('cpl-ledger', path), union);
        final aMtime = await a.mtimeOf('cpl-ledger', path);
        final bMtime = await b.mtimeOf('cpl-ledger', path);
        expect(aMtime, 2001, reason: 'max(1000, 2000) + 1');
        expect(bMtime, 2000, reason: 'the failed landing wrote nothing');
        expect(
          aMtime,
          isNot(bMtime),
          reason: 'a merged stamp is one no input had — B cannot look merged',
        );

        // The retry: B fetches the union and adopts it, and the pair settles on
        // one stamp with nothing left to plan.
        final second = await session(
          a,
          b,
          aLedger: aFirst.ledger,
          bLedger: bFirst.ledger,
        );
        expect(
          await b.read('cpl-ledger', path),
          union,
          reason: 'the union reaches the side whose landing failed',
        );
        expect(await a.read('cpl-ledger', path), union);
        expect(
          await a.mtimeOf('cpl-ledger', path),
          await b.mtimeOf('cpl-ledger', path),
          reason: 'both sides settle on one stamp once both hold the union',
        );
        for (final (side, ledger) in [
          (a, second.mine.ledger),
          (b, second.theirs.ledger),
        ]) {
          expect(
            await actionFor(
              side,
              side == a ? b : a,
              path,
              ledger['cpl-ledger'] ?? const {},
              mergeable: true,
            ),
            WorkspaceFileAction.none,
            reason: '${side.label}: settled, both plans are none',
          );
        }
      },
    );

    test(
      'a peer that deletes the file before the retry cannot make us delete the union',
      () async {
        // The failed-landing family, in the ledger this time. A merges and writes
        // the union; B's fetch failed, so B never reached that stamp. If A claimed
        // `(merged, merged)` there, B deleting `data/ledger/l.json` (a plugin
        // clearing or rotating its data) would make A read `mine == agreed.mine`
        // and delete the union it alone holds. An edit beats a delete: A must
        // offer, and the union must survive on both devices.
        final a = await side('device-a');
        final b = await side('device-b');
        final m = manifest(
          'cpl-ledger',
          mergeRules: [
            {
              'path': 'data/ledger/**',
              'mode': 'union',
              'recordKey': ['k'],
              'recordClock': 't',
            },
          ],
        );
        const path = 'data/ledger/l.json';
        final a0 = jsonEncode([
          {'k': 'a', 't': 2, 'v': 'N'},
          {'k': 'c', 't': 1, 'v': 'C'},
        ]);
        final b0 = jsonEncode([
          {'k': 'a', 't': 1, 'v': 'O' * 25},
          {'k': 'b', 't': 1, 'v': 'b'},
        ]);
        final union = jsonEncode([
          {'k': 'a', 't': 2, 'v': 'N'},
          {'k': 'b', 't': 1, 'v': 'b'},
          {'k': 'c', 't': 1, 'v': 'C'},
        ]);
        await a.install('cpl-ledger', {'plugin.json': m, path: a0});
        await b.install('cpl-ledger', {'plugin.json': m, path: b0});
        await a.stampFile('cpl-ledger', 'plugin.json', 1000);
        await b.stampFile('cpl-ledger', 'plugin.json', 1000);
        await a.stampFile('cpl-ledger', path, 1000);
        await b.stampFile('cpl-ledger', path, 2000);

        // B's landing fails; A merges and holds the union.
        final bFirst = await b.plane.applyIncoming(
          myDeviceId: b.label,
          peerDeviceId: a.label,
          mine: await b.plane.snapshots(),
          peerTables: a.plane.tablesOf(await a.plane.snapshots()).tables,
          ledger: const {},
          allowDeletes: true,
          fetch: (rootId, relPath, destination) async {
            throw StateError('one-way fetch failure');
          },
        );
        expect(bFirst.filesMissing, 1);
        final aFirst = await a.plane.applyIncoming(
          myDeviceId: a.label,
          peerDeviceId: b.label,
          mine: await a.plane.snapshots(),
          peerTables: b.plane.tablesOf(await b.plane.snapshots()).tables,
          ledger: const {},
          allowDeletes: true,
          fetch: (rootId, relPath, destination) =>
              b.copyTo(rootId, relPath, destination),
        );
        expect(aFirst.filesMerged, 1);
        expect(await a.read('cpl-ledger', path), union);

        // Before the retry, B's plugin clears its data. Its root still exists
        // (plugin.json is there), so this is a real deletion from B's side.
        await b.remove('cpl-ledger', path);
        expect(await b.read('cpl-ledger', path), isNull);

        // Next session: A must offer the union, not delete it.
        final aNext = await a.applyAgainst(b, ledger: aFirst.ledger);
        expect(
          aNext.filesRemoved,
          0,
          reason: 'an edit beats a delete — A holds a version B never had',
        );
        expect(await a.read('cpl-ledger', path), union);

        final bNext = await b.applyAgainst(a, ledger: bFirst.ledger);
        expect(
          bNext.filesLanded,
          1,
          reason: 'the union comes back to the side that deleted it',
        );
        expect(await b.read('cpl-ledger', path), union);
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

  /// Empties a plugin's folder but keeps the folder itself — the "row with no
  /// files" state a restored database, a row that arrived before its files, or
  /// an OS cleaner leaves.
  Future<void> wipeFiles(String id) async {
    final folder = Directory('${plugins.path}/$id');
    if (!await folder.exists()) return;
    await for (final entity in folder.list(followLinks: false)) {
      await entity.delete(recursive: true);
    }
  }

  Future<bool> hasRow(String id) async =>
      (await business.syncEntityIds(PluginFolderRootSource.wire)).contains(id);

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
