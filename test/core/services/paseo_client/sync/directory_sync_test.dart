import 'package:Cuplivo/core/services/paseo_client/models/agent_snapshot.dart';
import 'package:Cuplivo/core/services/paseo_client/sync/directory_sync.dart';
import 'package:flutter_test/flutter_test.dart';

AgentSnapshot snap(String id, {String status = 'idle'}) =>
    AgentSnapshot.fromWire({
      'id': id,
      'provider': 'claude',
      'cwd': '/w/$id',
      'model': null,
      'createdAt': '2026-01-01T00:00:00Z',
      'updatedAt': '2026-01-01T00:00:00Z',
      'lastUserMessageAt': null,
      'status': status,
      'currentModeId': null,
      'availableModes': <Object?>[],
      'pendingPermissions': <Object?>[],
      'persistence': null,
      'title': id,
    });

DirectorySyncMetadata meta(
  String mode,
  int headSeq, {
  String generation = 'g1',
  List<DirectorySyncRemoval> removals = const [],
}) => DirectorySyncMetadata(
  generation: generation,
  headSeq: headSeq,
  mode: mode,
  removals: removals,
);

void main() {
  group('DirectorySync snapshot/changes semantics', () {
    test('snapshot first page fully replaces the replica', () {
      final d = agentDirectorySync();
      d.applyPage(
        entries: [snap('a'), snap('b')],
        sync: meta('snapshot', 5),
        firstPage: true,
      );
      expect(d.entities.keys, {'a', 'b'});
      expect(d.requestCursor, (generation: 'g1', afterSeq: 5));

      d.applyPage(
        entries: [snap('a')],
        sync: meta('snapshot', 9),
        firstPage: true,
      );
      expect(d.entities.keys, {'a'}); // b gone: full replacement
      expect(d.afterSeq, 9);
    });

    test(
      'changes: removals first, then upserts; cursor advances to headSeq',
      () {
        final d = agentDirectorySync();
        d.applyPage(
          entries: [snap('a'), snap('b')],
          sync: meta('snapshot', 5),
          firstPage: true,
        );
        d.applyPage(
          entries: [
            snap('c'),
            snap('a', status: 'running'),
          ],
          sync: meta(
            'changes',
            12,
            removals: [const DirectorySyncRemoval(id: 'b', seq: 11)],
          ),
          firstPage: false,
        );
        expect(d.entities.keys, {'a', 'c'});
        expect(d['a']!.status, 'running');
        expect(d.afterSeq, 12);
      },
    );

    test('snapshot continuation pages upsert without clearing', () {
      final d = agentDirectorySync();
      d.applyPage(
        entries: [snap('a')],
        sync: meta('snapshot', 3),
        firstPage: true,
      );
      d.applyPage(
        entries: [snap('b')],
        sync: meta('snapshot', 3),
        firstPage: false,
      );
      expect(d.entities.keys, {'a', 'b'});
    });

    test(
      'removal of an unknown id is harmless; cursor never moves backwards',
      () {
        final d = agentDirectorySync();
        d.applyPage(
          entries: [snap('a')],
          sync: meta('changes', 10),
          firstPage: true,
        );
        d.applyPage(
          entries: const [],
          sync: meta(
            'changes',
            4, // older head: must not rewind the cursor
            removals: [const DirectorySyncRemoval(id: 'ghost', seq: 9)],
          ),
          firstPage: false,
        );
        expect(d.afterSeq, 10);
        expect(d.contains('a'), isTrue);
      },
    );

    test('generation change adopts the new generation cursor', () {
      final d = agentDirectorySync();
      d.applyPage(
        entries: [snap('a')],
        sync: meta('snapshot', 5),
        firstPage: true,
      );
      d.applyPage(
        entries: [snap('a')],
        sync: meta('snapshot', 2, generation: 'g2'),
        firstPage: true,
      );
      expect(d.generation, 'g2');
      expect(d.afterSeq, 2);
    });

    test('no sync metadata: first page clears, then upserts (legacy)', () {
      final d = agentDirectorySync();
      d.applyPage(entries: [snap('a'), snap('b')], sync: null, firstPage: true);
      expect(d.entities.keys, {'a', 'b'});
      d.applyPage(entries: [snap('c')], sync: null, firstPage: true);
      expect(d.entities.keys, {'c'});
      expect(d.requestCursor, isNull); // cold: daemon answers snapshot
    });

    test('live upsert advances cursor only forward within a generation', () {
      final d = agentDirectorySync();
      d.applyPage(
        entries: [snap('a')],
        sync: meta('changes', 7),
        firstPage: true,
      );
      d.applyLiveUpsert(snap('b'), liveGeneration: 'g1', liveSeq: 3);
      expect(d.afterSeq, 7); // stale live seq ignored for cursor
      expect(d.contains('b'), isTrue);
      d.applyLiveUpsert(snap('c'), liveGeneration: 'g1', liveSeq: 15);
      expect(d.afterSeq, 15);
    });

    test('live removal drops the entity', () {
      final d = agentDirectorySync();
      d.applyPage(
        entries: [snap('a'), snap('b')],
        sync: meta('snapshot', 2),
        firstPage: true,
      );
      d.applyLiveRemoval('a');
      expect(d.entities.keys, {'b'});
    });
  });
}
