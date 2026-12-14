import '../models/agent_snapshot.dart';

/// Directory replica: keeps one collection of entities (agents, workspaces,
/// projects) in sync with the daemon's directory-sync protocol
/// (`DirectorySyncMetadataSchema`, messages.ts:1562; app reference
/// `packages/app/src/runtime/directory-sync/index.ts`).
///
/// Semantics:
/// * `mode == snapshot` (or no cursor was sent): full replacement of the
///   replica with the page's entries.
/// * `mode == changes`: removals first, then upserts; the request cursor
///   advances to `{generation, headSeq}`.
/// * Live upserts carry `{generation, seq}`; the cursor only moves forward
///   within a generation (never backwards, never across generations
///   without the new generation's head).
/// * Entries removed by id stay removed even if a later page lists them
///   with an older `syncSeq` (stale-page guard).
class DirectorySync<T> {
  DirectorySync({required this.idOf, this.seqOf});

  /// Extracts the entity id.
  final String Function(T entity) idOf;

  /// Extracts the entity's `syncSeq` (positive int) when present.
  final int? Function(T entity)? seqOf;

  final Map<String, T> _entities = {};
  final Map<String, int> _seqById = {};
  final Set<String> _removedIds = {};

  String? generation;
  int afterSeq = 0;

  Map<String, T> get entities => Map.unmodifiable(_entities);
  T? operator [](String id) => _entities[id];
  bool contains(String id) => _entities.containsKey(id);
  int get length => _entities.length;
  bool get isEmpty => _entities.isEmpty;

  /// The request cursor to send with the next fetch, or null when no sync
  /// metadata has been seen yet (cold start → daemon answers `snapshot`).
  ({String generation, int afterSeq})? get requestCursor =>
      generation == null ? null : (generation: generation!, afterSeq: afterSeq);

  /// Applies one fetch response page. [firstPage] distinguishes the first
  /// page of a paged snapshot (which clears) from continuation pages.
  void applyPage({
    required List<T> entries,
    DirectorySyncMetadata? sync,
    required bool firstPage,
  }) {
    if (sync == null) {
      // Legacy daemon without directory sync: snapshot semantics on the
      // first page, upserts after.
      if (firstPage) _clear();
      for (final e in entries) {
        _upsert(e, null);
      }
      return;
    }

    if (sync.isSnapshot) {
      if (firstPage) _clear();
      for (final e in entries) {
        _upsert(e, sync);
      }
      // Snapshot removals describe ids absent from the snapshot; apply
      // them after upserts so a re-listed id with a newer seq survives.
      for (final r in sync.removals) {
        _remove(r.id, r.seq);
      }
    } else {
      // changes: removals first, then upserts.
      for (final r in sync.removals) {
        _remove(r.id, r.seq);
      }
      for (final e in entries) {
        _upsert(e, sync);
      }
    }
    _advanceCursor(sync.generation, sync.headSeq);
  }

  /// Applies a live upsert (`agent_update`/`workspace_update` with
  /// `{generation, seq}`).
  void applyLiveUpsert(T entity, {String? liveGeneration, int? liveSeq}) {
    _upsert(entity, null);
    if (liveGeneration != null && liveSeq != null) {
      _advanceCursor(liveGeneration, liveSeq);
    }
  }

  /// Applies a live removal.
  void applyLiveRemoval(String id, {int? seq}) => _remove(id, seq ?? 0);

  void _clear() {
    _entities.clear();
    _seqById.clear();
    _removedIds.clear();
  }

  void _upsert(T entity, DirectorySyncMetadata? sync) {
    final id = idOf(entity);
    final seq = seqOf?.call(entity);
    final knownSeq = _seqById[id];
    if (knownSeq != null && seq != null && seq < knownSeq) {
      return; // stale projection; keep the newer one
    }
    if (_entities.containsKey(id)) _removedIds.remove(id);
    _entities[id] = entity;
    if (seq != null) _seqById[id] = seq;
  }

  void _remove(String id, int seq) {
    final knownSeq = _seqById[id];
    if (knownSeq != null && seq != 0 && seq < knownSeq) {
      return; // removal predates the current projection
    }
    _entities.remove(id);
    _seqById.remove(id);
    _removedIds.add(id);
  }

  void _advanceCursor(String gen, int seq) {
    if (generation == gen && afterSeq >= seq) return; // never backwards
    generation = gen;
    afterSeq = seq;
  }
}

/// Convenience instantiation for agent snapshots (id keyed).
typedef AgentDirectorySync = DirectorySync<AgentSnapshot>;

AgentDirectorySync agentDirectorySync() =>
    AgentDirectorySync(idOf: (a) => a.id);
