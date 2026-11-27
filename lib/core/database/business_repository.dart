import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show compute;

import '../../utils/app_directories.dart';
import '../models/memory_entry.dart';
import '../services/recycle/recycle_service.dart';
import '../services/sync/sync_merge.dart';
import '../services/sync/sync_models.dart';
import 'app_database.dart';
import 'business_data.dart';
import 'business_settings_router.dart';
import 'business_written_keys.dart';
import 'generation_sync.dart';
import 'media_repository.dart';
import 'message_favorite_sync.dart';
import 'schema_columns.dart';

final class BusinessRepository {
  BusinessRepository(this._database, {this.recycle});

  static const migrationReceiptKey = 'business_migration_complete_v1';

  final AppDatabase _database;

  late final MediaRepository mediaRepository = MediaRepository(_database);

  /// The device-local record of the covered rows a user has written; see
  /// [BusinessWrittenKeys]. One instance per repository, all backed by the same
  /// database, so every reader of the fact reads the same table.
  late final BusinessWrittenKeys _written = BusinessWrittenKeys(_database);

  /// The Create tables, which travel on the same business face but with a
  /// synthesized wire row (see [GenerationSyncStore]).
  late final GenerationSyncStore _generation = GenerationSyncStore(_database);

  /// The starred replies, hosted on the business face without adding them to
  /// [BusinessEntityKind] (see [MessageFavoriteSyncStore]).
  late final MessageFavoriteSyncStore _favoriteSync = MessageFavoriteSyncStore(
    _database,
  );

  /// The device-local recycle bin, when this repository was opened by the
  /// gateway. Null in tests and one-shot opens, where nothing stages.
  final RecycleService? recycle;

  /// Used by cross-domain coordinators to fail closed unless both
  /// repositories are backed by the exact same Drift database instance.
  bool sharesDatabaseIdentity(Object identity) =>
      identical(_database, identity);

  /// Compare on this live connection: total_changes covers our own writes
  /// and data_version also observes commits made by other connections in WAL.
  Future<(int, int)> readStorageChangeVersion() async {
    final row = await _database
        .customSelect(
          'SELECT total_changes() AS local_changes, data_version FROM pragma_data_version',
        )
        .getSingle();
    return (row.read<int>('local_changes'), row.read<int>('data_version'));
  }

  /// Drift announces managed writes. Raw SQL and other WAL connections only
  /// change SQLite's counters, so also sample them while the detail is open.
  Stream<void> get attachmentChanges {
    final ticks = Stream<void>.multi((controller) {
      void tick() {
        if (!controller.isPaused) controller.add(null);
      }

      tick();
      final updates = _database.tableUpdates().listen((_) => tick());
      final timer = Timer.periodic(const Duration(seconds: 1), (_) => tick());
      controller.onCancel = () {
        timer.cancel();
        return updates.cancel();
      };
    });
    return ticks
        .asyncMap((_) => readStorageChangeVersion())
        .distinct()
        .skip(1)
        .map((_) {});
  }

  Future<List<BusinessEntityValue>> readEntities(BusinessEntityKind kind) =>
      _readEntities(kind);

  Future<List<BusinessEntityValue>> readMemoriesForAssistant(
    String assistantId,
  ) async {
    final normalizedId = assistantId.trim();
    if (normalizedId.isEmpty) return const <BusinessEntityValue>[];
    return _readEntities(
      BusinessEntityKind.assistantMemory,
      assistantId: normalizedId,
    );
  }

  Future<void> replaceEntities(
    BusinessEntityKind kind,
    List<BusinessEntityValue> rows,
  ) async {
    _validateRows(kind, rows);
    await _database.transaction(() => _replaceEntities(kind, rows));
  }

  /// Writes one list-shaped kind: rows whose id is no longer in [rows] are
  /// deleted, the rest are upserted.
  ///
  /// [group] is stamped on the entries staged for the rows this write *removes*.
  /// It exists because a list write is how several deletions actually happen —
  /// deleting an assistant drops its row through here, not through
  /// [deleteEntity] — and a caller that is performing one deletion event passes
  /// the same group it gave the rest of that event, so the bin can show the act
  /// as one instead of an assistant standing next to its own cascade.
  Future<void> synchronizeEntities(
    BusinessEntityKind kind,
    List<BusinessEntityValue> rows, {
    RecycleGroup? group,
  }) async {
    if (kind == BusinessEntityKind.assistant &&
        needsBusinessJsonWorker(rows.map((row) => row.payload.length))) {
      await compute(_validateAssistantRows, rows);
    } else {
      _validateRows(kind, rows);
    }
    await _database.transaction(() async {
      final existing = await _readEntities(kind);
      final existingById = <String, BusinessEntityValue>{
        for (final row in existing) row.id: row,
      };
      final retainedIds = rows.map((row) => row.id).toSet();
      for (final row in existing) {
        if (!retainedIds.contains(row.id)) {
          _assertDecodablePayload(kind, row);
          await _deleteEntity(kind, row.id, group: group);
        }
      }
      final updatedAt = DateTime.now().toUtc().microsecondsSinceEpoch;
      for (final row in rows) {
        final previous = existingById[row.id];
        if (previous != null && _sameEntity(previous, row)) continue;
        await _upsertEntity(kind, row, updatedAt: updatedAt);
      }
    });
  }

  /// Commits related entities and bindings together, without replacing any
  /// unrelated tables or preferences.
  Future<void> writeBatch({
    required Map<BusinessEntityKind, List<BusinessEntityValue>> entities,
    required Map<String, Object> preferences,
    RecycleGroup? removalGroup,
  }) => _database.transaction(() async {
    for (final entry in entities.entries) {
      await synchronizeEntities(entry.key, entry.value, group: removalGroup);
    }
    for (final entry in preferences.entries) {
      await setPreference(entry.key, entry.value);
    }
  });

  Future<void> upsertEntity(
    BusinessEntityKind kind,
    BusinessEntityValue row,
  ) async {
    _validateRows(kind, <BusinessEntityValue>[row]);
    await _upsertEntity(
      kind,
      row,
      updatedAt: DateTime.now().toUtc().microsecondsSinceEpoch,
    );
  }

  /// Deletes one entity row, staging it into the recycle bin first.
  ///
  /// [group] lets a caller that is performing one deletion event — a group chat
  /// taking its row and its conversations with it — stage this row under the
  /// same group, so the bin shows one act instead of a stray row beside it.
  Future<void> deleteEntity(
    BusinessEntityKind kind,
    String id, {
    RecycleGroup? group,
  }) async {
    if (id.isEmpty) return;
    await _deleteEntity(kind, id, group: group);
  }

  Future<Object?> getPreference(String key) async {
    final row = await _database
        .customSelect(
          'SELECT value FROM preference_rows WHERE key = ?;',
          variables: <Variable<Object>>[Variable<String>(key)],
          readsFrom: {_database.preferenceRows},
        )
        .getSingleOrNull();
    if (row == null) return null;
    return _decodePreference(key, row.read<String>('value'));
  }

  Future<void> setPreference(String key, Object value) async {
    if (key.isEmpty) throw ArgumentError.value(key, 'key');
    final normalized = _normalizePreference(key, value);
    await _database.customStatement(
      'INSERT INTO preference_rows (key, value, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value, '
      'updated_at = excluded.updated_at;',
      <Object?>[
        key,
        jsonEncode(normalized),
        DateTime.now().toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> removePreference(String key) => _database.customStatement(
    'DELETE FROM preference_rows WHERE key = ?;',
    <Object?>[key],
  );

  Future<Map<String, Object>> preferenceSnapshot() async {
    final rows = await _database
        .customSelect(
          'SELECT key, value FROM preference_rows ORDER BY key;',
          readsFrom: {_database.preferenceRows},
        )
        .get();
    return Map<String, Object>.unmodifiable({
      for (final row in rows)
        row.read<String>('key'): _decodePreference(
          row.read<String>('key'),
          row.read<String>('value'),
        ),
    });
  }

  Future<BusinessSnapshot> readSnapshot() =>
      _database.transaction(_readSnapshot);

  Future<void> replaceSnapshot(
    BusinessSnapshot snapshot, {
    bool writeReceipt = false,
  }) async {
    final preferences = _validateSnapshot(snapshot);
    await _database.transaction(
      () => _replaceSnapshot(
        snapshot,
        preferences: preferences,
        writeReceipt: writeReceipt,
      ),
    );
  }

  /// Replaces business state, validates the persisted projection and only
  /// then publishes the migration receipt, all within one SQLite transaction.
  Future<void> replaceSnapshotForMigration(
    BusinessSnapshot snapshot, {
    required void Function(BusinessSnapshot persisted) validatePersisted,
  }) async {
    final preferences = _validateSnapshot(snapshot);
    await _database.transaction(() async {
      await _replaceSnapshot(
        snapshot,
        preferences: preferences,
        writeReceipt: false,
      );
      validatePersisted(await _readSnapshot());
      // The legacy store is the user's own state, so every row it carried is
      // content this device now holds on the user's behalf — never factory
      // state. Without this an upgraded device would withhold every provider it
      // has, and none of them would ever reach a peer.
      await markSnapshotUserWritten(snapshot);
      await _writeMigrationReceipt();
    });
  }

  /// Returns false when `PRAGMA wal_checkpoint(FULL)` reports `busy != 0`.
  Future<bool> checkpoint() async {
    final row = await _database
        .customSelect('PRAGMA wal_checkpoint(FULL);')
        .getSingle();
    return row.read<int>('busy') == 0;
  }

  Future<void> transformSnapshot(
    BusinessSnapshot Function(BusinessSnapshot current) transform, {
    bool writeReceipt = false,
  }) => _database.transaction(() async {
    final next = transform(await _readSnapshot());
    final preferences = _validateSnapshot(next);
    await _replaceSnapshot(
      next,
      preferences: preferences,
      writeReceipt: writeReceipt,
    );
  });

  Future<BusinessSnapshot> _readSnapshot() async {
    final entities = <BusinessEntityKind, List<BusinessEntityValue>>{};
    for (final kind in BusinessEntityKind.values) {
      entities[kind] = await _readEntities(kind);
    }
    return BusinessSnapshot(
      entities: entities,
      preferences: await preferenceSnapshot(),
    );
  }

  static Map<String, Object> _validateSnapshot(BusinessSnapshot snapshot) {
    for (final kind in BusinessEntityKind.values) {
      _validateRows(kind, snapshot.entities[kind]!);
    }
    final preferences = <String, Object>{};
    for (final entry in snapshot.preferences.entries) {
      if (entry.key.isEmpty) throw ArgumentError.value(entry.key, 'key');
      preferences[entry.key] = _normalizePreference(entry.key, entry.value);
    }
    return preferences;
  }

  Future<void> _replaceSnapshot(
    BusinessSnapshot snapshot, {
    required Map<String, Object> preferences,
    required bool writeReceipt,
  }) async {
    for (final kind in BusinessEntityKind.values) {
      await _replaceEntities(kind, snapshot.entities[kind]!);
    }
    await _replacePreferences(preferences);
    if (writeReceipt) await _writeMigrationReceipt();
  }

  Future<void> clearAll() async {
    await _database.transaction(() async {
      for (final kind in BusinessEntityKind.values) {
        await _clearEntities(kind);
      }
      await _database.customStatement('DELETE FROM preference_rows;');
    });
  }

  Future<bool> hasMigrationReceipt() async {
    final row = await _database
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key = ?;',
          variables: const <Variable<Object>>[
            Variable<String>(migrationReceiptKey),
          ],
          readsFrom: {_database.chatStorageMetaRows},
        )
        .getSingleOrNull();
    if (row == null) return false;
    if (row.read<String>('value') != 'true') {
      throw StateError('business_migration_receipt');
    }
    return true;
  }

  Future<void> writeMigrationReceipt() =>
      _database.transaction(_writeMigrationReceipt);

  Future<void> clearMigrationReceipt() => _database.customStatement(
    'DELETE FROM chat_storage_meta_rows WHERE key = ?;',
    <Object?>[migrationReceiptKey],
  );

  Future<List<BusinessEntityValue>> _readEntities(
    BusinessEntityKind kind, {
    String? assistantId,
  }) async {
    final isMemory = kind == BusinessEntityKind.assistantMemory;
    final filter = kind.extensionKind != null
        ? ' WHERE kind = ?'
        : assistantId == null
        ? ''
        : ' WHERE assistant_id = ?';
    final rows = await _database
        .customSelect(
          'SELECT ${kind.idColumn} AS entity_id, sort_order, payload'
          '${isMemory ? ', assistant_id' : ''} FROM ${kind.tableName}'
          '$filter ORDER BY sort_order, ${kind.idColumn};',
          variables: kind.extensionKind != null
              ? <Variable<Object>>[Variable<String>(kind.extensionKind!)]
              : assistantId == null
              ? const <Variable<Object>>[]
              : <Variable<Object>>[Variable<String>(assistantId)],
        )
        .get();
    return List<BusinessEntityValue>.unmodifiable(
      rows.map(
        (row) => BusinessEntityValue(
          id: row.read<String>('entity_id'),
          sortOrder: row.read<int>('sort_order'),
          payload: row.read<String>('payload'),
          assistantId: isMemory ? row.read<String>('assistant_id') : null,
        ),
      ),
    );
  }

  Future<void> _clearEntities(
    BusinessEntityKind kind,
  ) => _database.customStatement(
    'DELETE FROM ${kind.tableName}${kind.extensionKind == null ? '' : ' WHERE kind = ?'};',
    <Object?>[if (kind.extensionKind != null) kind.extensionKind],
  );

  Future<void> _replaceEntities(
    BusinessEntityKind kind,
    List<BusinessEntityValue> rows,
  ) async {
    await _clearEntities(kind);
    final updatedAt = DateTime.now().toUtc().microsecondsSinceEpoch;
    await _writeBatches(
      rows.map((row) => _entityUpsert(kind, row, updatedAt: updatedAt)),
    );
  }

  Future<void> _writeBatches(
    Iterable<(String, List<Object?>)> statements,
  ) async {
    final pending = <(String, List<Object?>)>[];
    var characters = 0;
    Future<void> flush() async {
      await _database.batch((batch) {
        for (final (sql, args) in pending) {
          batch.customStatement(sql, args);
        }
      });
      pending.clear();
      characters = 0;
    }

    // Payloads range from short settings to entire memory entries. Limit
    // both queued statements and text sent to the database worker at once.
    for (final statement in statements) {
      final size = statement.$2.whereType<String>().fold(
        0,
        (n, s) => n + s.length,
      );
      if (pending.isNotEmpty &&
          (pending.length >= 128 || characters + size > 1024 * 1024)) {
        await flush();
      }
      pending.add(statement);
      characters += size;
    }
    if (pending.isNotEmpty) await flush();
  }

  Future<void> _upsertEntity(
    BusinessEntityKind kind,
    BusinessEntityValue row, {
    required int updatedAt,
  }) {
    final (sql, args) = _entityUpsert(kind, row, updatedAt: updatedAt);
    return _database.customStatement(sql, args);
  }

  static (String, List<Object?>) _entityUpsert(
    BusinessEntityKind kind,
    BusinessEntityValue row, {
    required int updatedAt,
  }) {
    if (kind.extensionKind != null) {
      return (
        'INSERT INTO extension_entity_rows '
            '(kind, id, sort_order, payload, updated_at) VALUES (?, ?, ?, ?, ?) '
            'ON CONFLICT(kind, id) DO UPDATE SET sort_order = excluded.sort_order, '
            'payload = excluded.payload, updated_at = excluded.updated_at;',
        <Object?>[
          kind.extensionKind,
          row.id,
          row.sortOrder,
          row.payload,
          updatedAt,
        ],
      );
    }
    if (kind == BusinessEntityKind.assistantMemory) {
      return (
        'INSERT INTO assistant_memory_rows '
            '(id, sort_order, assistant_id, payload, updated_at) '
            'VALUES (?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET '
            'sort_order = excluded.sort_order, '
            'assistant_id = excluded.assistant_id, payload = excluded.payload, '
            'updated_at = excluded.updated_at;',
        <Object?>[
          row.id,
          row.sortOrder,
          row.assistantId,
          row.payload,
          updatedAt,
        ],
      );
    }
    if (kind == BusinessEntityKind.memoryEntry) {
      final Object? decoded;
      try {
        decoded = jsonDecode(row.payload);
      } on FormatException {
        throw ArgumentError.value(row.payload, 'payload');
      }
      if (decoded is! Map) {
        throw ArgumentError.value(row.payload, 'payload');
      }
      final payload = decoded.map(
        (key, value) => MapEntry(key.toString(), value),
      );
      final content = payload['content'];
      if (content is! String) {
        throw ArgumentError.value(row.payload, 'payload');
      }
      final scope = payload['scope'];
      if (scope is! String) {
        throw ArgumentError.value(row.payload, 'payload');
      }
      final type = payload['type'];
      if (type is! String) {
        throw ArgumentError.value(row.payload, 'payload');
      }
      final status = payload['status'] is String
          ? payload['status'] as String
          : 'active';
      final createdAt = payload['createdAt'];
      final entryUpdatedAt = payload['updatedAt'];
      if (createdAt is! num || entryUpdatedAt is! num) {
        throw ArgumentError.value(row.payload, 'payload');
      }
      final rawAssistantId = payload['assistantId'];
      final assistantId = rawAssistantId is String ? rawAssistantId : null;
      return (
        'INSERT INTO memory_entry_rows '
            '(id, sort_order, scope, assistant_id, type, status, content, '
            'content_normalized, entry_created_at, entry_updated_at, payload, '
            'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
            'ON CONFLICT(id) DO UPDATE SET '
            'sort_order = excluded.sort_order, scope = excluded.scope, '
            'assistant_id = excluded.assistant_id, type = excluded.type, '
            'status = excluded.status, content = excluded.content, '
            'content_normalized = excluded.content_normalized, '
            'entry_created_at = excluded.entry_created_at, '
            'entry_updated_at = excluded.entry_updated_at, '
            'payload = excluded.payload, updated_at = excluded.updated_at;',
        <Object?>[
          row.id,
          row.sortOrder,
          scope,
          assistantId,
          type,
          status,
          content,
          normalizeMemoryContent(content),
          createdAt.toInt(),
          entryUpdatedAt.toInt(),
          row.payload,
          updatedAt,
        ],
      );
    }
    return (
      'INSERT INTO ${kind.tableName} '
          '(${kind.idColumn}, sort_order, payload, updated_at) '
          'VALUES (?, ?, ?, ?) ON CONFLICT(${kind.idColumn}) DO UPDATE SET '
          'sort_order = excluded.sort_order, payload = excluded.payload, '
          'updated_at = excluded.updated_at;',
      <Object?>[row.id, row.sortOrder, row.payload, updatedAt],
    );
  }

  /// Treats the named conversations as already extracted through their current
  /// max message_order (§6.7).
  ///
  /// Scoped to the conversations a merge restore actually touched: bumping the
  /// watermark of an untouched local conversation would silently skip one round
  /// of background extraction for messages the user just sent.
  ///
  /// Nothing here touches the memory snapshot: it used to clear the
  /// conversation's injection hash so the next turn would re-inject, but the
  /// injection decision no longer reads that column — the carrier's own freeze
  /// row records where the snapshot is, and a restore either brings those rows
  /// along or leaves the conversation without a carrier, which sends the
  /// snapshot to the newest message on its own.
  Future<void> applyPostMergeMemoryConversationState(
    Iterable<String> conversationIds,
  ) async {
    final ids = conversationIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return;
    final placeholders = List.filled(ids.length, '?').join(', ');
    await _database.customStatement('''
UPDATE conversation_rows SET
  last_memory_extracted_order = COALESCE(
    (SELECT MAX(m.message_order)
     FROM message_rows m
     WHERE m.conversation_id = conversation_rows.id),
    -1
  )
WHERE id IN ($placeholders);
''', ids.toList(growable: false));
  }

  /// The `content_normalized` projection must match the model's rule exactly,
  /// or dedupe lookups silently miss rows that differ only in whitespace.
  static String normalizeMemoryContent(String content) =>
      MemoryEntry.normalizeContent(content);

  /// Deletes one entity row — a user-managed row that is going away.
  ///
  /// The row is staged into the recycle bin first, so a mistaken deletion of an
  /// assistant, a provider or a memory entry stays undoable. Bulk replacement
  /// ([_replaceEntities], [clearAll]) deliberately does not come through here:
  /// replacing the whole local state is not a deletion of any one row, which is
  /// the same line the conversation tombstones draw.
  Future<void> _deleteEntity(
    BusinessEntityKind kind,
    String id, {
    RecycleOrigin origin = RecycleOrigin.local,
    RecycleReason reason = RecycleReason.deleted,
    RecycleGroup? group,
  }) async {
    await recycle?.stageEntityRow(
      kind,
      id,
      origin: origin,
      reason: reason,
      group: group,
    );
    await _database.customStatement(
      'DELETE FROM ${kind.tableName} WHERE ${kind.idColumn} = ?'
      '${kind.extensionKind == null ? '' : ' AND kind = ?'};',
      <Object?>[id, if (kind.extensionKind != null) kind.extensionKind],
    );
  }

  Future<void> _replacePreferences(Map<String, Object> preferences) async {
    await _database.customStatement('DELETE FROM preference_rows;');
    final updatedAt = DateTime.now().toUtc().microsecondsSinceEpoch;
    await _writeBatches(
      preferences.entries.map(
        (entry) => (
          'INSERT INTO preference_rows (key, value, updated_at) VALUES (?, ?, ?)',
          <Object?>[entry.key, jsonEncode(entry.value), updatedAt],
        ),
      ),
    );
  }

  Future<void> _writeMigrationReceipt() => _database.customStatement(
    'INSERT INTO chat_storage_meta_rows (key, value) VALUES (?, ?) '
    'ON CONFLICT(key) DO UPDATE SET value = excluded.value;',
    <Object?>[migrationReceiptKey, 'true'],
  );

  static void _validateAssistantRows(List<BusinessEntityValue> rows) =>
      _validateRows(BusinessEntityKind.assistant, rows);

  static void _validateRows(
    BusinessEntityKind kind,
    List<BusinessEntityValue> rows,
  ) {
    final ids = <String>{};
    for (final row in rows) {
      if (row.id.isEmpty) throw ArgumentError.value(row.id, 'id');
      if (row.sortOrder < 0) {
        throw ArgumentError.value(row.sortOrder, 'sortOrder');
      }
      if (!ids.add(row.id)) throw ArgumentError.value(row.id, 'duplicateId');
      final Object? decoded;
      try {
        decoded = jsonDecode(row.payload);
      } on FormatException {
        throw ArgumentError.value(row.payload, 'payload');
      }
      if (decoded is! Map) {
        throw ArgumentError.value(row.payload, 'payload');
      }
      if (kind == BusinessEntityKind.assistantMemory) {
        final assistantId = row.assistantId;
        if (assistantId == null || assistantId.trim().isEmpty) {
          throw ArgumentError.value(assistantId, 'assistantId');
        }
        if (decoded['assistantId'] != assistantId) {
          throw ArgumentError.value(row.payload, 'payload');
        }
      }
    }
  }

  /// Refuses to drop an existing row whose payload no longer decodes: the
  /// caller's snapshot may be missing the row precisely because it failed to
  /// read it, and deleting it would physically erase the surviving data.
  static void _assertDecodablePayload(
    BusinessEntityKind kind,
    BusinessEntityValue row,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(row.payload);
    } on FormatException {
      throw StateError(
        'business_entity_undecodable:${kind.tableName}:${row.id}',
      );
    }
    if (decoded is! Map) {
      throw StateError(
        'business_entity_undecodable:${kind.tableName}:${row.id}',
      );
    }
  }

  static bool _sameEntity(
    BusinessEntityValue left,
    BusinessEntityValue right,
  ) =>
      left.id == right.id &&
      left.sortOrder == right.sortOrder &&
      left.payload == right.payload &&
      left.assistantId == right.assistantId;

  // ---------------------------------------------------------------------------
  // sync (ADR-0003, slice 2)
  //
  // Business rows travel as raw column maps, exactly like conversation
  // subtrees: storage format is wire format, so no translation layer can drift
  // from the schema. Merge is per row, on the row's own clock (`updated_at`,
  // ties to the higher deviceId), which is why an applied row keeps the
  // *peer's* `updated_at` instead of being stamped with `DateTime.now()` — that
  // clock is the entire basis for the next session's comparison.
  //
  // Deletions are not part of the payload: like message rows, they are derived
  // from the plan by diffing against the per-peer checkpoint, so no extra
  // tombstone bookkeeping is written on the hot path of every entity edit.
  //
  // SQL is built from [currentSchemaColumns] — schema facts — while the wire
  // row only ever supplies values, so a peer cannot smuggle a column or clause
  // in through a crafted key.
  // ---------------------------------------------------------------------------

  /// Whether one stored row is invisible to sync — in either direction.
  ///
  /// Workspaces are the only kind with a *row-level* exclusion, for three
  /// reasons that all come down to the folder behind the row:
  ///
  /// * A linked workspace ([isLinkedWorkspace]) is a folder the user already
  ///   had, named by a path on *this* machine's filesystem: device-local by
  ///   definition, exactly as in a backup. A managed workspace is a directory
  ///   Cuplivo owns and copies, which is the thing sync is for.
  /// * The row id is interpolated into `<appData>/workspaces/<id>/files`
  ///   ([AppDirectories.workspaceFilesDir]) and it arrives from the wire. An id
  ///   that is not a single safe path segment ([isSafeWorkspaceId]) would name
  ///   a directory outside the managed tree.
  /// * The payload names the workspace *again*, and that second id is the one
  ///   the app lists, updates and deletes by ([workspacePayloadNamesId]): a row
  ///   whose halves disagree is malformed rather than a workspace, and a delete
  ///   of it would remove the app data root itself.
  ///
  /// All kinds share one table and one wire name, so the rule cannot be per
  /// kind — it is per row, and every path that offers, reads, accepts or
  /// deletes a row applies it, so such a row is invisible in both directions.
  static bool _syncSkipsRow(
    BusinessEntityKind kind,
    String id,
    Object? payload,
  ) {
    if (kind != BusinessEntityKind.workspace) return false;
    if (!isSafeWorkspaceId(id)) return true;
    // A workspace payload is a JSON object or the row is not one either: every
    // reader below decodes it and would otherwise be reading a shape the store
    // cannot even hand back.
    if (payload is! String) return true;
    final decoded = decodePayloadObject(payload);
    if (decoded == null) return true;
    return isLinkedWorkspace(payload) || !workspacePayloadNamesId(decoded, id);
  }

  /// Records the covered rows of [snapshot] that carry content as user-written.
  ///
  /// An import, a restore and the legacy migration each write the user's own
  /// rows wholesale, so the archive is the statement of what the user owns. The
  /// router's order-only placeholder is the exception: a restore re-creates one
  /// for every provider key the archive's order names, and that row is factory
  /// state, not content the user chose. A restored device that recorded it would
  /// offer the placeholder back over a peer's real config.
  Future<void> markSnapshotUserWritten(BusinessSnapshot snapshot) async {
    for (final kind in BusinessEntityKind.values) {
      if (!BusinessWrittenKeys.covers(kind.wireName)) continue;
      await markUserWritten(kind, <String>[
        for (final row in snapshot.entities[kind]!)
          if (!BusinessWrittenKeys.isFactoryRow(kind, row.payload)) row.id,
      ]);
    }
  }

  /// The `chat_storage_meta_rows` marker that makes [seedUserWrittenKeys]
  /// one-time.
  static const userWrittenKeysSeedKey = 'business_user_written_keys_seeded_v1';

  /// Records, once, the covered rows an install already held before this build.
  ///
  /// `markSnapshotUserWritten` hangs off the legacy migration, and that only
  /// runs while [migrationReceiptKey] is absent — but every install that ever
  /// launched the business store (a fresh install included) has already written
  /// that receipt. Without this seed an upgraded install's existing provider
  /// rows would all count as factory state: withheld from the manifest,
  /// announced as held, and replaced by any peer's row whatever the clocks say,
  /// with no loss counted and nothing in the recycle bin.
  ///
  /// Only rows that carry content are recorded. A provider row holding the
  /// router's order-only placeholder is factory state, and recording it would
  /// bring the reported overwrite back for existing installs.
  ///
  /// The marker is written in the same transaction, so the seed happens exactly
  /// once: later launches must not record the defaults a first launch writes
  /// (the four seeded provider configs are factory state too). It runs at the
  /// business store's startup, before any manifest, hello or apply can read the
  /// ledger — never lazily per read.
  Future<void> seedUserWrittenKeys() async {
    await _database.transaction(() async {
      final seeded = await _database
          .customSelect(
            'SELECT value FROM chat_storage_meta_rows WHERE key = ?;',
            variables: <Variable<Object>>[
              const Variable<String>(userWrittenKeysSeedKey),
            ],
            readsFrom: {_database.chatStorageMetaRows},
          )
          .getSingleOrNull();
      if (seeded != null) return;
      final keys = <String>{};
      for (final kind in BusinessEntityKind.values) {
        if (!BusinessWrittenKeys.covers(kind.wireName)) continue;
        for (final row in await _readEntities(kind)) {
          if (BusinessWrittenKeys.isFactoryRow(kind, row.payload)) continue;
          keys.add(syncBusinessKey(kind.wireName, row.id));
        }
      }
      if (keys.isNotEmpty) await _written.add(keys);
      await _database.customStatement(
        'INSERT INTO chat_storage_meta_rows (key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value;',
        <Object?>[userWrittenKeysSeedKey, 'true'],
      );
    });
  }

  /// Rows per `IN (...)` batch. [syncReadEntityRows] names its rows, and the
  /// batch size keeps the statement well under SQLite's bound-variable limit.
  static const _syncIdBatch = 200;

  /// The business keys a user has written on this device, as
  /// `syncBusinessKey` strings. See [BusinessWrittenKeys].
  Future<Set<String>> readUserWrittenKeys() => _written.read();

  /// Records that the user wrote [kind]'s rows [ids] — the settings save path,
  /// an import or a restore.
  ///
  /// This is the only writer of the fact, and it exists at the points where a
  /// *user action* writes a business row. Seeding a default, projecting an order
  /// or repairing a retired host is not one, which is why those sites do not
  /// call it.
  Future<void> markUserWritten(BusinessEntityKind kind, Iterable<String> ids) =>
      _written.add(<String>{
        for (final id in ids)
          if (id.isNotEmpty) syncBusinessKey(kind.wireName, id),
      });

  /// Forgets that the user wrote [kind]'s rows [ids]. See
  /// [BusinessWrittenKeys.remove]: only a restore that leaves a covered row
  /// factory-shaped uses it, and a user's clear must never take this path.
  Future<void> forgetUserWritten(
    BusinessEntityKind kind,
    Iterable<String> ids,
  ) => _written.remove(<String>{
    for (final id in ids)
      if (id.isNotEmpty) syncBusinessKey(kind.wireName, id),
  });

  /// Whether this device offers one row: true for every kind the written-key
  /// fact does not cover, and for a covered row the user has written.
  ///
  /// This is the one predicate behind all three read faces — the manifest
  /// ([syncEntityRefs]), the id list a fetch names ([syncEntityIds]) and the
  /// rows that fetch is served ([syncReadEntityRows]) — so a withheld row
  /// cannot be offered on one face and served on another.
  static bool _offersCoveredRow(
    BusinessEntityKind kind,
    String id,
    Set<String> written,
  ) {
    if (!BusinessWrittenKeys.covers(kind.wireName)) return true;
    return written.contains(syncBusinessKey(kind.wireName, id));
  }

  /// The keys of covered rows this device holds without offering because no
  /// user has written them — factory state.
  ///
  /// The manifest omits exactly these rows, and `SyncHello.heldNotOffered`
  /// announces exactly these keys, so the two can never disagree about which key
  /// is held. The announcement is not optional: a row that is missing from the
  /// manifest is otherwise indistinguishable from a row this device deleted, and
  /// the peer would delete its own copy of it. It is **not** a manual hold: this
  /// device still accepts the peer's version of the row, which is what lets a
  /// fresh device inherit a configured peer's providers (#1152).
  Future<Set<String>> syncWithheldBusinessKeys() async {
    final written = await _written.read();
    final withheld = <String>{};
    for (final kind in _syncKinds) {
      if (!BusinessWrittenKeys.covers(kind.wireName)) continue;
      final extensionFilter = kind.extensionKind == null
          ? ''
          : " WHERE kind = '${kind.extensionKind}'";
      final rows = await _database
          .customSelect(
            'SELECT ${kind.idColumn}, payload FROM '
            '${kind.tableName}$extensionFilter;',
          )
          .get();
      for (final row in rows) {
        final id = row.read<String>(kind.idColumn);
        // The same row-level skip the three read faces apply: a row that is
        // never offered is never announced either, whatever the written-key
        // fact says about its key. (Providers have no row-level skips today;
        // a covered kind that gains one would otherwise announce a row it would
        // not serve.)
        if (_syncSkipsRow(kind, id, row.data['payload'])) continue;
        final key = syncBusinessKey(kind.wireName, id);
        if (!written.contains(key)) withheld.add(key);
      }
    }
    return withheld;
  }

  static final Map<String, BusinessEntityKind> _syncKindByWire = {
    for (final kind in BusinessEntityKind.values) kind.wireName: kind,
  };

  static Iterable<BusinessEntityKind> get _syncKinds => _syncKindByWire.values;

  /// The entity kind behind a wire name, or null for a kind this build does
  /// not sync — an unknown name is ignored rather than fatal.
  static BusinessEntityKind? syncKindForWire(String wire) =>
      _syncKindByWire[wire];

  /// The primary-key column of any synced entity kind — a business kind, one
  /// of the Create tables, or the hosted favorites — or null for a wire name
  /// this build does not sync.
  static String? syncedEntityIdColumn(String kindWire) =>
      GenerationSyncKind.forWire(kindWire)?.idColumn ??
      (kindWire == MessageFavoriteSyncStore.wireName
          ? MessageFavoriteSyncStore.idColumn
          : syncKindForWire(kindWire)?.idColumn);

  /// Whether [kindWire] names an entity kind this build syncs on the business
  /// face, whichever registry owns it.
  static bool isSyncedEntityWire(String kindWire) =>
      GenerationSyncKind.forWire(kindWire) != null ||
      kindWire == MessageFavoriteSyncStore.wireName ||
      syncKindForWire(kindWire) != null;

  /// Every syncable entity row as a manifest ref: wire kind, row id, the row's
  /// mutation clock and a content hash of its payload. The hash is what makes
  /// "same clock, different content" visible, so a clock tie still exchanges
  /// rows and resolves by deviceId instead of silently diverging.
  ///
  /// Rows [_syncSkipsRow] rejects are absent here, which is what keeps a linked
  /// workspace out of every downstream decision: an id this manifest never
  /// announced can also never be fetched, deleted or written into a checkpoint.
  ///
  /// [skipKeys] is the same rule for a *dynamic* decision — the rows this
  /// device holds without offering (`syncBusinessKey` strings, device-local).
  /// They are absent for the same reason, and the caller has to announce them
  /// separately: an absence is otherwise indistinguishable from a deletion.
  Future<List<({String kindWire, String id, int updatedAtUs, String digest})>>
  syncEntityRefs({Set<String> skipKeys = const {}}) async {
    final written = await _written.read();
    final refs =
        <({String kindWire, String id, int updatedAtUs, String digest})>[];
    for (final kind in _syncKinds) {
      final extensionFilter = kind.extensionKind == null
          ? ''
          : " WHERE kind = '${kind.extensionKind}'";
      final rows = await _database
          .customSelect(
            'SELECT ${kind.idColumn}, payload, updated_at, sort_order FROM '
            '${kind.tableName}$extensionFilter;',
          )
          .get();
      for (final row in rows) {
        final payload = row.read<String>('payload');
        final id = row.read<String>(kind.idColumn);
        if (_syncSkipsRow(kind, id, payload)) continue;
        if (skipKeys.contains(syncBusinessKey(kind.wireName, id))) continue;
        if (!_offersCoveredRow(kind, id, written)) continue;
        refs.add((
          kindWire: kind.wireName,
          id: id,
          updatedAtUs: row.read<int>('updated_at'),
          digest: entityRowDigest(payload, row.read<int>('sort_order')),
        ));
      }
    }
    // The Create library travels on the same face: its rows have no payload
    // column of their own, so the store synthesizes the row the plan reads.
    refs.addAll(await _generation.refs(skipKeys: skipKeys));
    // A star is a business row too, hosted outside [BusinessEntityKind].
    refs.addAll(await _favoriteSync.refs(skipKeys: skipKeys));
    return refs;
  }

  /// Every synced preference as a manifest ref. Membership is decided by
  /// [BusinessKeyRegistry], the single authority — device-local keys never
  /// reach the wire.
  Future<List<({String key, int updatedAtUs, String digest})>>
  syncPreferenceRefs() async {
    final rows = await _database
        .customSelect('SELECT key, value, updated_at FROM preference_rows;')
        .get();
    return [
      for (final row in rows)
        if (BusinessKeyRegistry.isSynced(row.read<String>('key')))
          (
            key: row.read<String>('key'),
            updatedAtUs: row.read<int>('updated_at'),
            digest: businessContentDigest(row.read<String>('value')),
          ),
    ];
  }

  /// The row ids of one syncable kind (empty for a kind this build does not
  /// sync). Extension kinds share a table, so the kind column filters — and a
  /// row [_syncSkipsRow] rejects, or a covered row no user has written, is not
  /// an id this device has, which is what keeps the id set equal to the
  /// announced manifest.
  Future<Set<String>> syncEntityIds(String kindWire) async {
    final generation = GenerationSyncKind.forWire(kindWire);
    if (generation != null) return _generation.ids(generation);
    if (kindWire == MessageFavoriteSyncStore.wireName) {
      return _favoriteSync.ids();
    }
    final kind = syncKindForWire(kindWire);
    if (kind == null) return const {};
    final extensionFilter = kind.extensionKind == null
        ? ''
        : " WHERE kind = '${kind.extensionKind}'";
    final rows = await _database
        .customSelect(
          'SELECT ${kind.idColumn}, payload FROM '
          '${kind.tableName}$extensionFilter;',
        )
        .get();
    final written = BusinessWrittenKeys.covers(kind.wireName)
        ? await _written.read()
        : const <String>{};
    final ids = <String>{};
    for (final row in rows) {
      final id = row.read<String>(kind.idColumn);
      if (_syncSkipsRow(kind, id, row.data['payload'])) continue;
      if (!_offersCoveredRow(kind, id, written)) continue;
      ids.add(id);
    }
    return ids;
  }

  /// The named entity rows, as raw column maps ready to travel. A row this
  /// device does not offer is not served either, however it was named: the id
  /// list can arrive from the wire (a fetch request names what a peer wants),
  /// and a linked workspace's row — or a covered row no user has written — must
  /// not leave the device even then. The same filter the manifest, the id list
  /// and the apply path already apply.
  Future<List<Map<String, dynamic>>> syncReadEntityRows(
    String kindWire,
    Set<String> ids,
  ) async {
    final generation = GenerationSyncKind.forWire(kindWire);
    if (generation != null) return _generation.readRows(generation, ids);
    if (kindWire == MessageFavoriteSyncStore.wireName) {
      return _favoriteSync.readRows(ids);
    }
    final kind = syncKindForWire(kindWire);
    if (kind == null || ids.isEmpty) return const [];
    final written = BusinessWrittenKeys.covers(kind.wireName)
        ? await _written.read()
        : const <String>{};
    final rows = <Map<String, dynamic>>[];
    for (final batch in _batched(ids)) {
      final extensionFilter = kind.extensionKind == null
          ? ''
          : " AND kind = '${kind.extensionKind}'";
      final result = await _database
          .customSelect(
            'SELECT * FROM ${kind.tableName} '
            'WHERE ${kind.idColumn} IN '
            '(${List.filled(batch.length, '?').join(', ')})$extensionFilter;',
            variables: [for (final id in batch) Variable<String>(id)],
          )
          .get();
      for (final row in result) {
        final id = row.read<String>(kind.idColumn);
        if (_syncSkipsRow(kind, id, row.data['payload'])) continue;
        if (!_offersCoveredRow(kind, id, written)) continue;
        rows.add(Map<String, dynamic>.from(row.data));
      }
    }
    return rows;
  }

  /// The named preference rows, as raw column maps. Only keys the registry
  /// classifies as synced preferences are read: the caller's key list can
  /// arrive from the wire (a fetch request names what a peer wants), and a
  /// device-local or discarded key must not leave the device even then —
  /// the same filter the manifest, apply and delete paths already apply.
  Future<List<Map<String, dynamic>>> syncReadPreferenceRows(
    Set<String> keys,
  ) async {
    final synced = keys.where(BusinessKeyRegistry.isSynced).toSet();
    if (synced.isEmpty) return const [];
    final rows = <Map<String, dynamic>>[];
    for (final batch in _batched(synced)) {
      final result = await _database
          .customSelect(
            'SELECT * FROM preference_rows WHERE key IN '
            '(${List.filled(batch.length, '?').join(', ')});',
            variables: [for (final key in batch) Variable<String>(key)],
          )
          .get();
      rows.addAll([
        for (final row in result) Map<String, dynamic>.from(row.data),
      ]);
    }
    return rows;
  }

  /// Applies incoming business rows in one transaction, keeping only those that
  /// win their row's LWW comparison. Unknown kinds are skipped: a peer built
  /// with a kind this build does not know must not break the session.
  ///
  /// `*RowsLost` counts the rows whose local *content* a winning incoming row
  /// replaced — a win over an identical row (a bothSend echo) is not a loss.
  Future<SyncBusinessApplyOutcome> syncApplyBusinessRows({
    required Map<String, List<Map<String, dynamic>>> entities,
    required List<Map<String, dynamic>> preferences,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    var entityRowsWritten = 0;
    var entityRowsLost = 0;
    var preferencesWritten = 0;
    var preferencesLost = 0;
    final acceptedKeys = <String>{};
    // Rows that become this device's copy from the wire. The fact that the
    // sender offered a covered row is what tells this device the row is user
    // content: a factory row is withheld there, so it never arrives. Recording
    // it keeps the row offered from here on — otherwise this device would
    // announce the peer's own content as held, and the peer would stop sending
    // updates for it.
    final userWritten = <String>{};
    var generationOutcome = GenerationSyncApplyOutcome.nothing;
    var favoriteOutcome = MessageFavoriteApplyOutcome.nothing;
    await _database.transaction(() async {
      // The rows the user has written, read inside the apply's own transaction:
      // a row outside this set is factory state and loses the comparison below
      // regardless of its clock (#1152).
      final written = await _written.read();
      // The Create library first, in its own dependency order (topic, batch,
      // item): a batch that arrived in this payload must find its topic, and an
      // item its batch. A child that still has no parent is dropped without a
      // receipt, so the peer offers it again on the next session.
      generationOutcome = await _generation.apply(
        entities,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
      // A star depends on a message, which the conversation subtrees have
      // already applied on this face. A row whose message is not here is left
      // unacknowledged so the peer offers it again once the message lands.
      favoriteOutcome = await _favoriteSync.apply(
        entities,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
      for (final entry in entities.entries) {
        final kind = syncKindForWire(entry.key);
        if (kind == null) continue;
        final columns = currentSchemaColumns[kind.tableName]!;
        for (final row in entry.value) {
          final id = row[kind.idColumn];
          if (id is! String || id.isEmpty) continue;
          // A row this device would never offer is a row it never accepts
          // either. For a linked workspace that is not tidiness: the payload
          // names a folder on *this* machine's filesystem, and a peer must not
          // be able to plant one here. The id is half of the same rule — it is
          // what names the folder Cuplivo would create, index and delete.
          if (_syncSkipsRow(kind, id, row['payload'])) continue;
          // A row this build cannot read back is refused *here*, not in the
          // manifest. Hiding it from the manifest would make this device look
          // like it had deleted the row, and the peer — whose copy may still be
          // readable — would remove it and stage it in the bin: one unreadable
          // payload would cost the other side a good row. Refused on apply
          // instead, it stays unacknowledged, so the peer keeps offering it and
          // nothing is destroyed. The compression kinds are why the check
          // exists: `CompressionRepository` decodes every template of the kind in
          // one loop, so a row that lands here is an unlistable library.
          final incomingPayload = row['payload'];
          if (incomingPayload is! String ||
              !BusinessSettingsRouter.isReadablePayload(
                kind,
                incomingPayload,
              )) {
            continue;
          }
          final incomingAt = (row['updated_at'] as num?)?.toInt();
          if (incomingAt == null) continue;
          // An extension kind travels under its own wire name; the row must
          // carry (or receive) exactly that kind value, never another. The
          // table's primary key is (kind, id), so the conflict target grows.
          if (kind.extensionKind != null) row['kind'] = kind.extensionKind;
          final local = await _syncEntityRow(kind, id);
          // The same rule on the *local* half: a row this device does not offer
          // is not one a peer may overwrite either. Only the local payload says
          // whether the user's linked folder sits at this id, and the incoming
          // payload never will — so without this check a peer that guessed (or
          // learned) the id could replace the user's link with a managed
          // workspace.
          //
          // The two skips above are the *only* way this device refuses a row, so
          // past them it ends the apply holding the key — written just below, or
          // kept because its own copy won the comparison. That is the receipt
          // the sender's checkpoint is allowed to trust (`SyncApplyAck`
          // `businessAccepted`); a row dropped here is not in it.
          if (local != null && _syncSkipsRow(kind, id, local.payload)) {
            continue;
          }
          acceptedKeys.add(syncBusinessKey(entry.key, id));
          // A covered row no user has written is factory state: it does not
          // participate in last-write-wins, so the peer's real row replaces it
          // whatever the clocks say. That is the local half of "a factory row
          // neither wins nor is offered" (#1152) — without it a fresh device's
          // placeholder, stamped later than the peer's config, would keep
          // winning the comparison the plan just decided to carry.
          final localIsFactory =
              BusinessWrittenKeys.covers(entry.key) &&
              !written.contains(syncBusinessKey(entry.key, id));
          if (local != null) {
            if (!localIsFactory &&
                !incomingBusinessRowWins(
                  localUpdatedAtUs: local.updatedAtUs,
                  incomingUpdatedAtUs: incomingAt,
                  myDeviceId: myDeviceId,
                  peerDeviceId: peerDeviceId,
                )) {
              continue;
            }
            // The row is written either way — adopting the peer's clock is what
            // makes the next session's digests agree. It is only a *loss* when
            // the local content actually changed: a bothSend echoes this
            // device's own row back at a tied clock, and reporting "your edit
            // was replaced" for an identical row would be false. Factory state
            // is not an edit either, so replacing a placeholder is not a loss
            // and does not put the placeholder in the bin.
            if (!localIsFactory &&
                !_sameEntityContent(local.payload, row['payload'])) {
              entityRowsLost++;
              // This is the only point where a losing local edit still exists:
              // the upsert below replaces it. Staging here is what makes an
              // overwritten edit as recoverable as a deleted one.
              await recycle?.stageEntityRow(
                kind,
                id,
                origin: RecycleOrigin.remote,
                reason: RecycleReason.overwritten,
              );
            }
          }
          await _upsertSyncRow(
            kind.tableName,
            columns,
            row,
            kind.extensionKind == null ? [kind.idColumn] : const ['kind', 'id'],
          );
          if (BusinessWrittenKeys.covers(entry.key)) {
            userWritten.add(syncBusinessKey(entry.key, id));
          }
          entityRowsWritten++;
        }
      }
      for (final row in preferences) {
        final key = row['key'];
        final value = row['value'];
        final incomingAt = (row['updated_at'] as num?)?.toInt();
        if (key is! String || value is! String || incomingAt == null) continue;
        // A peer must not make this device hold a key it never syncs.
        if (!BusinessKeyRegistry.isSynced(key)) {
          continue;
        }
        // Past that guard the row stays here either way, so the sender may
        // record the key as peer-held (see the entity loop above).
        acceptedKeys.add(syncBusinessKey(kSyncPreferenceWire, key));
        final local = await _syncPreferenceRow(key);
        if (local != null) {
          if (!incomingBusinessRowWins(
            localUpdatedAtUs: local.updatedAtUs,
            incomingUpdatedAtUs: incomingAt,
            myDeviceId: myDeviceId,
            peerDeviceId: peerDeviceId,
          )) {
            continue;
          }
          if (local.value != value) {
            preferencesLost++;
            // Same as the entity loss above: the local value is still here and
            // is about to be replaced.
            await recycle?.stagePreferenceRow(
              key,
              origin: RecycleOrigin.remote,
              reason: RecycleReason.overwritten,
            );
          }
        }
        await _upsertSyncRow(
          'preference_rows',
          currentSchemaColumns['preference_rows']!,
          row,
          const ['key'],
        );
        if (BusinessWrittenKeys.covers(kSyncPreferenceWire)) {
          userWritten.add(syncBusinessKey(kSyncPreferenceWire, key));
        }
        preferencesWritten++;
      }
      if (userWritten.isNotEmpty) await _written.add(userWritten);
    });
    return SyncBusinessApplyOutcome(
      entityRowsWritten:
          entityRowsWritten +
          generationOutcome.rowsWritten +
          favoriteOutcome.rowsWritten,
      preferencesWritten: preferencesWritten,
      changed:
          entityRowsWritten > 0 ||
          generationOutcome.rowsWritten > 0 ||
          favoriteOutcome.rowsWritten > 0 ||
          preferencesWritten > 0,
      entityRowsLost:
          entityRowsLost +
          generationOutcome.rowsLost +
          favoriteOutcome.rowsLost,
      preferencesLost: preferencesLost,
      acceptedKeys: {
        ...acceptedKeys,
        ...generationOutcome.acceptedKeys,
        ...favoriteOutcome.acceptedKeys,
      },
    );
  }

  /// Deletes one entity row the peer no longer has.
  ///
  /// Returns false for a kind this build does not sync and for a row this device
  /// keeps out of sync (see [_syncSkipsRow]) — in both cases there is nothing to
  /// remove, which is the honest answer rather than a failure. A row that is
  /// simply already gone still reports true: the caller asked for its absence
  /// and has it.
  ///
  /// The row is staged first: a peer's removal is not protected by any clock, so
  /// a local edit made since the last session is deleted outright, and this is
  /// the only moment it can still be preserved. Staging comes *after* the guards
  /// below, not before them: a row this device never offers is one there is
  /// nothing to remove of, and preserving a copy of it would invent a bin entry
  /// for a deletion that never happened.
  /// [stageRow] is false for the one kind whose row is not a snapshot of its own:
  /// a skill's record belongs to a directory, and the caller that preserved that
  /// directory staged the row inside the same entry (see
  /// `RecycleService.stageSkillBody`). Staging the row here as well would leave a
  /// second entry that restores a record with no body. A favorite is another
  /// kind with no bin entry: it is neither a conversation nor a document, so its
  /// row is removed outright regardless of [stageRow].
  Future<bool> syncDeleteEntity(
    String kindWire,
    String id, {
    bool stageRow = true,
  }) async {
    // A Create row has no bin entry of its own: the pictures are its durable
    // artifact, and the topic/batch/item rows are the index. The delete still
    // returns true for a row already gone — the caller asked for its absence and
    // has it.
    final generation = GenerationSyncKind.forWire(kindWire);
    if (generation != null) return _generation.delete(generation, id);
    if (kindWire == MessageFavoriteSyncStore.wireName) {
      return id.isNotEmpty && await _favoriteSync.delete(id);
    }
    final kind = syncKindForWire(kindWire);
    if (kind == null || id.isEmpty) return false;
    // A row this device never offers is not deletable through sync either. The
    // only way a delete can name a linked workspace is that the peer learned the
    // id out of band or guessed it — nothing about that row was ever announced —
    // and the right answer to "remove what you told me about" is that there is
    // nothing to remove. Only workspace rows can be local-only, so no other kind
    // pays for the lookup.
    if (kind == BusinessEntityKind.workspace) {
      // An id that is not a path segment names no row here, and must not name a
      // folder either ([isSafeWorkspaceId]).
      if (!isSafeWorkspaceId(id)) return false;
      final local = await _syncEntityRow(kind, id);
      if (local != null && _syncSkipsRow(kind, id, local.payload)) return false;
    }
    // The same promise for a factory row this device holds back: it was never
    // offered, so a peer's removal of it says nothing about the user's copy.
    if (BusinessWrittenKeys.covers(kind.wireName)) {
      final local = await _syncEntityRow(kind, id);
      if (local != null &&
          !_offersCoveredRow(kind, id, await _written.read())) {
        return false;
      }
    }
    if (stageRow) {
      await recycle?.stageEntityRow(
        kind,
        id,
        origin: RecycleOrigin.remote,
        reason: RecycleReason.deleted,
      );
    }
    final extensionFilter = kind.extensionKind == null
        ? ''
        : " AND kind = '${kind.extensionKind}'";
    final statement = _database.customStatement(
      'DELETE FROM ${kind.tableName} WHERE ${kind.idColumn} = ?$extensionFilter;',
      <Object?>[id],
    );
    await statement;
    return true;
  }

  /// Deletes one synced preference the peer no longer has. Staged for the same
  /// reason as [syncDeleteEntity].
  Future<bool> syncDeletePreference(String key) async {
    if (key.isEmpty) return false;
    if (!BusinessKeyRegistry.isSynced(key)) return false;
    await recycle?.stagePreferenceRow(
      key,
      origin: RecycleOrigin.remote,
      reason: RecycleReason.deleted,
    );
    await _database.customStatement(
      'DELETE FROM preference_rows WHERE key = ?;',
      <Object?>[key],
    );
    return true;
  }

  /// A local entity row's LWW clock plus the content a loss verdict compares.
  /// One query, because the comparison needs both halves of the same row.
  Future<({int updatedAtUs, Object? payload})?> _syncEntityRow(
    BusinessEntityKind kind,
    String id,
  ) async {
    final extensionFilter = kind.extensionKind == null
        ? ''
        : " AND kind = '${kind.extensionKind}'";
    final row = await _database
        .customSelect(
          'SELECT updated_at, payload FROM ${kind.tableName} '
          'WHERE ${kind.idColumn} = ?$extensionFilter;',
          variables: <Variable<Object>>[Variable<String>(id)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return (
      updatedAtUs: row.read<int>('updated_at'),
      payload: row.read<String?>('payload'),
    );
  }

  /// The same for one synced preference: its clock and its value.
  Future<({int updatedAtUs, Object? value})?> _syncPreferenceRow(
    String key,
  ) async {
    final row = await _database
        .customSelect(
          'SELECT updated_at, value FROM preference_rows WHERE key = ?;',
          variables: <Variable<Object>>[Variable<String>(key)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return (
      updatedAtUs: row.read<int>('updated_at'),
      value: row.read<String?>('value'),
    );
  }

  /// Whether an incoming row carries the content this device already holds.
  /// Compared as JSON text, which is the form both sides travel in.
  static bool _sameEntityContent(Object? local, Object? incoming) =>
      local == incoming;

  /// INSERT ... ON CONFLICT over an allowlisted column list. Values come from
  /// the wire row by column name, so a column the peer cannot name simply
  /// arrives as null and takes its schema default.
  Future<void> _upsertSyncRow(
    String table,
    List<String> columns,
    Map<String, dynamic> row,
    List<String> conflictTarget,
  ) async {
    final updates = columns
        .where((column) => !conflictTarget.contains(column))
        .map((column) => '$column = excluded.$column')
        .join(', ');
    await _database.customStatement(
      'INSERT INTO $table (${columns.join(', ')}) '
      'VALUES (${List.filled(columns.length, '?').join(', ')}) '
      'ON CONFLICT(${conflictTarget.join(', ')}) DO UPDATE SET $updates;',
      [for (final column in columns) row[column]],
    );
  }

  static Iterable<List<String>> _batched(Set<String> ids) sync* {
    final all = ids.toList(growable: false);
    for (var start = 0; start < all.length; start += _syncIdBatch) {
      final end = start + _syncIdBatch;
      yield all.sublist(start, end > all.length ? all.length : end);
    }
  }

  static Object _normalizePreference(String key, Object value) {
    if (value is bool || value is int || value is double || value is String) {
      jsonEncode(value);
      return value;
    }
    if (value is List && value.every((item) => item is String)) {
      return List<String>.unmodifiable(value.cast<String>());
    }
    throw ArgumentError.value(value, key);
  }

  static Object _decodePreference(String key, String encoded) {
    final Object? decoded;
    try {
      decoded = jsonDecode(encoded);
    } on FormatException {
      throw StateError('business_preference_value:$key');
    }
    if (decoded == null) throw StateError('business_preference_value:$key');
    try {
      return _normalizePreference(key, decoded);
    } on ArgumentError {
      throw StateError('business_preference_value:$key');
    }
  }
}
