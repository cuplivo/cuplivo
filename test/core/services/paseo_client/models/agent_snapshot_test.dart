import 'package:Cuplivo/core/services/paseo_client/models/agent_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> snapshotWire({Map<String, Object?> extra = const {}}) => {
  'id': 'a1',
  'provider': 'claude',
  'cwd': '/work',
  'workspaceId': 'w1',
  'model': 'sonnet',
  'createdAt': '2026-01-01T00:00:00Z',
  'updatedAt': '2026-01-02T00:00:00Z',
  'lastUserMessageAt': null,
  'status': 'running',
  'capabilities': {'supportsStreaming': true},
  'currentModeId': 'default',
  'availableModes': [
    {'id': 'default', 'label': 'Default'},
  ],
  'pendingPermissions': [],
  'persistence': null,
  'title': 'Hello',
  'labels': {'k': 'v'},
  'requiresAttention': true,
  'attentionReason': 'finished',
  'attentionTimestamp': '2026-01-02T01:00:00Z',
  'archivedAt': null,
  ...extra,
};

void main() {
  group('AgentSnapshot key fields', () {
    test('parses id/provider/status/title/labels/attention trio', () {
      final s = AgentSnapshot.fromWire(snapshotWire());
      expect(s.id, 'a1');
      expect(s.provider, 'claude');
      expect(s.status, 'running');
      expect(s.isKnownStatus, isTrue);
      expect(s.title, 'Hello');
      expect(s.labels, {'k': 'v'});
      expect(s.requiresAttention, isTrue);
      expect(s.attentionReason, 'finished');
      expect(s.attentionTimestamp, '2026-01-02T01:00:00Z');
      expect(s.isArchived, isFalse);
      expect(s.availableModes.single.id, 'default');
    });

    test('all five lifecycle statuses are known', () {
      for (final st in ['initializing', 'idle', 'running', 'error', 'closed']) {
        final s = AgentSnapshot.fromWire(snapshotWire(extra: {'status': st}));
        expect(s.isKnownStatus, isTrue, reason: st);
        expect(s.status, st);
      }
    });

    test('unknown status kept raw, flagged unknown', () {
      final s = AgentSnapshot.fromWire(
        snapshotWire(extra: {'status': 'paused'}),
      );
      expect(s.status, 'paused');
      expect(s.isKnownStatus, isFalse);
    });

    test('archivedAt non-null means archived', () {
      final s = AgentSnapshot.fromWire(
        snapshotWire(extra: {'archivedAt': '2026-02-01T00:00:00Z'}),
      );
      expect(s.isArchived, isTrue);
    });

    test('missing fields default neutrally, never throws', () {
      final s = AgentSnapshot.fromWire({'id': 'x'});
      expect(s.id, 'x');
      expect(s.provider, '');
      expect(s.labels, isEmpty);
      expect(s.title, isNull);
      expect(s.attentionReason, isNull);
    });

    test('unknown attention reason drops to null (no guessing)', () {
      final s = AgentSnapshot.fromWire(
        snapshotWire(extra: {'attentionReason': 'mystery'}),
      );
      expect(s.attentionReason, isNull);
    });
  });

  group('DirectorySyncMetadata + pageInfo', () {
    test('parses generation/headSeq/mode/reason/removals', () {
      final m = DirectorySyncMetadata.fromWire({
        'generation': 'g7',
        'headSeq': 42,
        'mode': 'changes',
        'reason': 'cursor_expired',
        'removals': [
          {'id': 'a9', 'seq': 40},
        ],
      });
      expect(m.generation, 'g7');
      expect(m.headSeq, 42);
      expect(m.mode, 'changes');
      expect(m.isSnapshot, isFalse);
      expect(m.reason, 'cursor_expired');
      expect(m.removals.single.id, 'a9');
      expect(m.removals.single.seq, 40);
      expect(m.nextRequestCursor, (generation: 'g7', afterSeq: 42));
    });

    test('snapshot mode flag', () {
      final m = DirectorySyncMetadata.fromWire({
        'generation': 'g1',
        'headSeq': 0,
        'mode': 'snapshot',
        'removals': <Object?>[],
      });
      expect(m.isSnapshot, isTrue);
      expect(m.reason, isNull);
    });

    test('pageInfo parses cursors/hasMore/totalCount', () {
      final p = DirectoryPageInfo.fromWire({
        'nextCursor': 'n2',
        'prevCursor': null,
        'hasMore': true,
        'totalCount': 7,
      });
      expect(p.nextCursor, 'n2');
      expect(p.prevCursor, isNull);
      expect(p.hasMore, isTrue);
      expect(p.totalCount, 7);
    });
  });
}
