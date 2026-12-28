import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart' show TableInfo, Variable;

import '../models/media_creation.dart';
import '../services/sync/sync_merge.dart';
import '../services/sync/sync_models.dart';
import 'app_database.dart';
import 'media_repository.dart';
import 'schema_columns.dart';

/// The Create tables as sync entities.
///
/// The three tables are upstream's — they carry no `payload`, `sort_order` or
/// `updated_at`, which is the shape the business face reads and writes — so the
/// entity row is **synthesized** here from the row's travelling columns. This is
/// the smallest honest adapter: the wire struct stays the business one (a map of
/// `id` / `payload` / `updated_at` / `sort_order`), the plan, the checkpoint and
/// the reports stay the generic ones, and no column, table or DDL is added to a
/// schema this fork does not own.
///
/// The kinds are deliberately **not** [BusinessEntityKind]s. That enum is also
/// the archive's settings vocabulary, and its rows are read through
/// `id/payload/sort_order/updated_at`; a table-backed member would fail the read
/// and make a Kelivo-target export throw in `droppableExtensionKind`. Create rows
/// already travel in an archive through the SQLite snapshot (upstream schema 8,
/// which both this build and the pinned Kelivo release open), so the archive
/// needs no entity key for them at all.
enum GenerationSyncKind {
  topic('generation_topic_rows'),
  batch('generation_batch_rows'),
  item('generation_item_rows');

  const GenerationSyncKind(this.wireName);

  /// The business wire kind: the table name, like every kind that owns a table.
  final String wireName;

  String get table => wireName;

  /// The primary-key column of the entity row.
  String get idColumn => 'id';

  static GenerationSyncKind? forWire(String wire) {
    for (final kind in values) {
      if (kind.wireName == wire) return kind;
    }
    return null;
  }

  /// The columns that travel in the synthesized payload. `favorite` is absent on
  /// purpose: it is a per-device taste, and the upsert never names it, so a
  /// local one survives every incoming apply.
  List<String> get payloadColumns => switch (this) {
    GenerationSyncKind.topic => const [
      'id',
      'title',
      'title_source',
      'created_at',
    ],
    GenerationSyncKind.batch => const [
      'id',
      'topic_id',
      'provider_id',
      'model_id',
      'mode',
      'prompt',
      'negative_prompt',
      'params_json',
      'references_json',
      'status',
      // `error_json` is deliberately absent: the failure belongs to the device
      // that ran the job, and a received batch must not show the peer's
      // diagnostics or offer its retry.
      'source',
      'parent_item_id',
      'conversation_id',
      'message_id',
      'created_at',
      'started_at',
      'finished_at',
    ],
    GenerationSyncKind.item => const [
      'id',
      'batch_id',
      'ordinal',
      'mode',
      'path',
      'thumbnail_path',
      'width',
      'height',
      'duration_ms',
      'mime',
      'byte_size',
      'revised_prompt',
      'status',
      'created_at',
    ],
  };

  /// The column the row's LWW clock is read from. A topic has an edit clock of
  /// its own (and a rename moves it, which is what lets a rename travel); a
  /// batch's is when it finished; an item's is when it was written, which is the
  /// moment it became ready.
  String get clockColumn => switch (this) {
    GenerationSyncKind.topic => 'updated_at',
    GenerationSyncKind.batch => 'finished_at',
    GenerationSyncKind.item => 'created_at',
  };

  /// The fallback when [clockColumn] is null on the row.
  String get fallbackClockColumn => 'created_at';

  int clockOf(Map<String, dynamic> row) =>
      (row[clockColumn] ?? row[fallbackClockColumn]) as int;

  /// Whether the wire payload carries a face this build accepts.
  ///
  /// The read normalises every batch that still holds pictures to one of these
  /// two ([wireStatusOf]), so a crafted `queued`/`failed` row is refused here
  /// rather than installed.
  bool travels(Map<String, dynamic> row) {
    switch (this) {
      case GenerationSyncKind.topic:
        return true;
      case GenerationSyncKind.batch:
        return kCreationSyncedBatchStatuses.contains(row['status']);
      case GenerationSyncKind.item:
        return row['status'] == kCreationSyncedItemStatus;
    }
  }

  /// The status a batch is published under: `succeeded` only when it finished
  /// cleanly, `partial` for everything else that still holds a picture.
  ///
  /// The peer must not adopt a job (a `running` row would be work it never
  /// asked for) and must not be offered a retry for a call it did not make (a
  /// `failed` row would). What is durable and shareable is the result set: some
  /// pictures exist, and the next successful attempt will replace the face with
  /// its newer clock. A batch with no ready picture is not offered at all.
  String wireStatusOf(Map<String, dynamic> row) =>
      row['status'] == kCreationSyncedSucceededStatus
      ? kCreationSyncedSucceededStatus
      : GenerationStatus.partial.name;

  /// The `WHERE` clause for rows this device offers, for the one query [reads]
  /// as a set rather than a row at a time. Items need their batch's face, so
  /// the clause is expressed over the joined table.
  ///
  /// A batch that still holds a ready picture stays offered whatever its latest
  /// attempt did: a retry re-queues the same batch and can end `failed`,
  /// `cancelled` or `interrupted`, and a row that stopped being offered reads
  /// to the peer as a deletion — the picture would vanish there for good, since
  /// a failed retry never re-offers it. The face it carries is [wireStatusOf],
  /// not its raw status. Deleting the last picture is the intentional way to
  /// withdraw it; that is the one case where the peer deletes too.
  String get offersWhere => switch (this) {
    GenerationSyncKind.topic => '1 = 1',
    GenerationSyncKind.batch => _batchOfferedSql(
      statusColumn: 'status',
      idExpression: 'generation_batch_rows.id',
    ),
    GenerationSyncKind.item =>
      "status = ${_sqlLiteral(kCreationSyncedItemStatus)} AND EXISTS ("
          'SELECT 1 FROM generation_batch_rows b '
          'WHERE b.id = generation_item_rows.batch_id'
          ' AND (${_batchOfferedSql(statusColumn: 'b.status', idExpression: 'b.id')}))',
  };

  /// A batch is offered when it succeeded, or when it still holds at least one
  /// ready picture (a finished batch, a retry in flight, or a retry that ended
  /// badly).
  String _batchOfferedSql({
    required String statusColumn,
    required String idExpression,
  }) =>
      '$statusColumn = ${_sqlLiteral(kCreationSyncedSucceededStatus)} '
      'OR EXISTS (SELECT 1 FROM generation_item_rows i '
      'WHERE i.batch_id = $idExpression '
      'AND i.status = ${_sqlLiteral(kCreationSyncedItemStatus)})';

  /// The id of the parent row a travelling child needs, or null for a root.
  String? get parentColumn => switch (this) {
    GenerationSyncKind.topic => null,
    GenerationSyncKind.batch => 'topic_id',
    GenerationSyncKind.item => 'batch_id',
  };

  /// The table the parent row lives in.
  String? get parentTable => switch (this) {
    GenerationSyncKind.topic => null,
    GenerationSyncKind.batch => 'generation_topic_rows',
    GenerationSyncKind.item => 'generation_batch_rows',
  };
}

/// The clean-finish face. Every other status that still holds a picture is
/// published as `partial` (see [GenerationSyncKind.wireStatusOf]).
const String kCreationSyncedSucceededStatus = 'succeeded';

/// The batch faces the wire may carry: this build's read normalises to them and
/// the apply accepts only them.
///
/// Written as the enum's wire names, because a const set cannot call
/// `GenerationStatus.succeeded.name` (an extension member); the guard test
/// checks every member is a real status.
const Set<String> kCreationSyncedBatchStatuses = {'succeeded', 'partial'};

/// The batch statuses that mean "work in progress on this device". Their raw
/// value is never published; a retrying batch with pictures is normalised.
const Set<String> kCreationActiveBatchStatuses = {
  'queued',
  'running',
  'downloading',
};

/// The item status that travels: only a finished picture has bytes to land.
const String kCreationSyncedItemStatus = 'ready';

String _sqlLiteral(String value) => "'${value.replaceAll("'", "''")}'";

/// What one generation apply did, in the business face's own terms so the
/// caller can fold it into [SyncBusinessApplyOutcome].
class GenerationSyncApplyOutcome {
  const GenerationSyncApplyOutcome({
    this.rowsWritten = 0,
    this.rowsLost = 0,
    this.acceptedKeys = const {},
  });

  final int rowsWritten;

  /// Local rows whose content an incoming winning row actually replaced.
  final int rowsLost;

  /// The keys this device holds after the apply — the peer's receipt.
  final Set<String> acceptedKeys;

  static const nothing = GenerationSyncApplyOutcome();
}

/// Reads, applies and deletes the Create tables as sync entities.
///
/// Rows are returned in the business wire shape, so the caller treats them like
/// any other entity row: the manifest takes the clock and the digest, the
/// session carries the map as-is, and the checkpoint stores what the peer
/// acknowledged.
final class GenerationSyncStore {
  GenerationSyncStore(this._database);

  final AppDatabase _database;

  /// Every row this device offers, as manifest refs. [skipKeys] are the manual
  /// holds: a key the user chose to keep is not advertised, so it can neither be
  /// requested by id nor planned into a send.
  Future<List<({String kindWire, String id, int updatedAtUs, String digest})>>
  refs({Set<String> skipKeys = const {}}) async {
    final refs =
        <({String kindWire, String id, int updatedAtUs, String digest})>[];
    for (final kind in GenerationSyncKind.values) {
      for (final row in await _read(kind)) {
        final id = row['id'] as String;
        if (skipKeys.contains(syncBusinessKey(kind.wireName, id))) continue;
        final payload = _payloadOf(kind, row);
        refs.add((
          kindWire: kind.wireName,
          id: id,
          updatedAtUs: kind.clockOf(row),
          digest: entityRowDigest(payload, 0),
        ));
      }
    }
    return refs;
  }

  /// The ids of one kind this device offers, keyed the same way as [refs].
  Future<Set<String>> ids(GenerationSyncKind kind) async => {
    for (final row in await _read(kind)) row['id'] as String,
  };

  /// The named rows, in the business wire shape. A row that no longer travels
  /// is not served, however it was named: the id list can arrive from the peer.
  Future<List<Map<String, dynamic>>> readRows(
    GenerationSyncKind kind,
    Set<String> ids,
  ) async {
    if (ids.isEmpty) return const [];
    final rows = await _read(kind, ids: ids);
    return [
      for (final row in rows)
        {
          'id': row['id'],
          'payload': _payloadOf(kind, row),
          'updated_at': kind.clockOf(row),
          'sort_order': 0,
        },
    ];
  }

  /// Applies incoming rows in dependency order: a topic before its batches, a
  /// batch before its items.
  ///
  /// A child whose parent is neither held nor in the same apply is **dropped
  /// without a receipt**: the peer keeps offering it, and it lands on the
  /// session after the parent does. That is the hold-and-retry answer, and it is
  /// what keeps a page boundary from turning a session into a foreign-key
  /// failure.
  Future<GenerationSyncApplyOutcome> apply(
    Map<String, List<Map<String, dynamic>>> entities, {
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    if (entities.isEmpty) return GenerationSyncApplyOutcome.nothing;
    var written = 0;
    var lost = 0;
    final accepted = <String>{};
    for (final kind in GenerationSyncKind.values) {
      final rows = entities[kind.wireName];
      if (rows == null || rows.isEmpty) continue;
      for (final row in rows) {
        final outcome = await _applyRow(
          kind,
          row,
          myDeviceId: myDeviceId,
          peerDeviceId: peerDeviceId,
        );
        if (outcome == null) continue;
        accepted.add(syncBusinessKey(kind.wireName, row['id'] as String));
        if (outcome.written) written++;
        if (outcome.lost) lost++;
      }
    }
    return GenerationSyncApplyOutcome(
      rowsWritten: written,
      rowsLost: lost,
      acceptedKeys: accepted,
    );
  }

  /// Deletes one row the peer no longer has. A topic's or batch's children go
  /// with it through the schema's own cascade; a child whose parent already went
  /// is simply gone, which is the answer the caller asked for.
  Future<bool> delete(GenerationSyncKind kind, String id) async {
    if (id.isEmpty) return false;
    // A deleted batch's device-local origin mark is not a row the schema's
    // cascade can reach; a topic's go with its batches.
    final media = MediaRepository(_database);
    if (kind == GenerationSyncKind.batch) {
      await media.clearBatchReceived(id);
    } else if (kind == GenerationSyncKind.topic) {
      final batchIds = await _database
          .customSelect(
            'SELECT id FROM generation_batch_rows WHERE topic_id = ?;',
            variables: [Variable<String>(id)],
          )
          .get();
      for (final row in batchIds) {
        await media.clearBatchReceived(row.read<String>('id'));
      }
    }
    await _database.customStatement(
      'DELETE FROM ${kind.table} WHERE id = ?;',
      <Object?>[id],
    );
    _database.markTablesUpdated(_generationTables);
    return true;
  }

  /// Every Create table, because a topic or batch delete cascades and the
  /// gallery watches all three: one stale stream would show a deleted picture
  /// until the next unrelated write.
  Set<TableInfo> get _generationTables => {
    _database.generationTopicRows,
    _database.generationBatchRows,
    _database.generationItemRows,
  };

  /// How many ids one `IN (...)` may name. SQLite's default bind-variable cap is
  /// 999; the business read chunks at 200 for the same reason, so a large library
  /// cannot make this query fail on the variable limit.
  static const int _syncIdBatch = 200;

  /// The offered rows of [kind], ordered by id so both sides read one order.
  Future<List<Map<String, dynamic>>> _read(
    GenerationSyncKind kind, {
    Set<String>? ids,
  }) async {
    if (ids == null) return _select(kind, null);
    final all = ids.toList(growable: false);
    final rows = <Map<String, dynamic>>[];
    for (var start = 0; start < all.length; start += _syncIdBatch) {
      final end = start + _syncIdBatch;
      rows.addAll(
        await _select(
          kind,
          all.sublist(start, end > all.length ? all.length : end),
        ),
      );
    }
    return rows;
  }

  Future<List<Map<String, dynamic>>> _select(
    GenerationSyncKind kind,
    List<String>? ids,
  ) async {
    final idFilter = ids == null || ids.isEmpty
        ? ''
        : ' AND id IN (${List.filled(ids.length, '?').join(', ')})';
    final rows = await _database
        .customSelect(
          // The offer predicate is an OR; the id filter must bind to the whole
          // of it, not to its last arm only.
          'SELECT * FROM ${kind.table} '
          'WHERE (${kind.offersWhere})$idFilter ORDER BY id;',
          variables: [
            for (final id in ids ?? const <String>[]) Variable<String>(id),
          ],
        )
        .get();
    return [for (final row in rows) Map<String, dynamic>.from(row.data)];
  }

  String _payloadOf(GenerationSyncKind kind, Map<String, dynamic> row) {
    final values = {
      for (final column in kind.payloadColumns) column: row[column],
    };
    if (kind == GenerationSyncKind.batch) {
      // Only a clean finish keeps its own name; a retry in flight and a retry
      // that ended badly are both published as the durable fact the peer can
      // use — pictures exist, and nothing here is work for it.
      values['status'] = kind.wireStatusOf(values);
    }
    return jsonEncode(values);
  }

  Future<({bool written, bool lost})?> _applyRow(
    GenerationSyncKind kind,
    Map<String, dynamic> row, {
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    final wireId = row['id'];
    final payload = row['payload'];
    final incomingClock = row['updated_at'];
    if (wireId is! String || wireId.isEmpty) return null;
    if (payload is! String || incomingClock is! int) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final incoming = <String, dynamic>{
      for (final column in kind.payloadColumns) column: decoded[column],
    };
    // The payload's own id must be the row's: a peer cannot re-home one row's
    // content under another id.
    if (incoming['id'] != wireId) return null;
    if (!_requiredColumnsValid(kind, incoming)) return null;
    // Enum-valued columns are checked here, not left to SQLite: an unknown
    // `mode`/`source`/`title_source` would otherwise abort the whole apply
    // transaction, and the checkpoint would never advance past it.
    if (!_fieldsReadable(kind, incoming)) return null;
    // Re-gate the status here as well as on the read: a crafted or stale row
    // must not install work this device would never have offered.
    if (!kind.travels(incoming)) return null;
    // A child with no parent here yet is held, not written: the peer keeps
    // offering it and the next session lands it once the parent has arrived.
    //
    // A **batch** may legitimately have no topic — a chat-image batch is
    // enqueued with a NULL `topic_id` — so only an item must name one. An empty
    // or non-string id is malformed for either kind: it would bypass this check
    // and then break the foreign key inside the transaction.
    final parentTable = kind.parentTable;
    final parentColumn = kind.parentColumn;
    if (parentTable != null && parentColumn != null) {
      final parentId = incoming[parentColumn];
      final optional = kind == GenerationSyncKind.batch;
      if (parentId != null || !optional) {
        if (parentId is! String || parentId.isEmpty) return null;
        final exists = await _database
            .customSelect(
              'SELECT 1 FROM $parentTable WHERE id = ?;',
              variables: [Variable<String>(parentId)],
            )
            .getSingleOrNull();
        if (exists == null) return null;
      }
    }
    // Last-write-wins first: a row this device's newer copy beats must not
    // mutate anything — including the ordinal slot it would otherwise contest.
    final local = await _readRow(kind, wireId);
    if (local != null &&
        !incomingBusinessRowWins(
          localUpdatedAtUs: kind.clockOf(local),
          incomingUpdatedAtUs: incomingClock,
          myDeviceId: myDeviceId,
          peerDeviceId: peerDeviceId,
        )) {
      return (written: false, lost: false);
    }
    // Two devices that retried the same batch both compute the next ordinal, so
    // an incoming item can collide with a local one on the unique
    // `(batch_id, ordinal)` index. Resolve it into a deterministic assignment
    // instead of letting SQLite abort the session — but only now that the row is
    // known to be written.
    final values = kind == GenerationSyncKind.item
        ? await _resolveItemOrdinal(incoming)
        : incoming;
    if (local != null) {
      final lost = _payloadOf(kind, local) != _canonical(kind, values);
      await _upsert(kind, values, clock: incomingClock);
      return (written: true, lost: lost);
    }
    await _upsert(kind, values, clock: incomingClock);
    if (kind == GenerationSyncKind.batch) {
      // Device-local origin: this batch came from the peer, so the Create
      // timeline here must not offer Retry for a call this device never made.
      await MediaRepository(
        _database,
      ).markBatchReceived(wireId, originDeviceId: peerDeviceId);
    }
    return (written: true, lost: false);
  }

  /// A free ordinal that both devices compute for the same item, whatever order
  /// they apply in: a large value derived from the id alone.
  ///
  /// Natural ordinals are small (`existing.last.ordinal + 1`), so the offset
  /// keeps renumbered rows out of their way; a collision would need two ids with
  /// the same first six sha256 bytes. Renumbered rows sort after the natural
  /// ones in the gallery, which is what "a late arrival" means.
  static int _renumberedOrdinal(String id) {
    final digest = crypto.sha256.convert(utf8.encode(id)).bytes;
    var value = 0;
    for (var i = 0; i < 6; i++) {
      value = (value << 8) | digest[i];
    }
    return 1000000 + value;
  }

  /// Gives `(batch_id, ordinal)` one owner. The **newer** item (by
  /// `created_at`, ties to the higher id) keeps the contested ordinal; the
  /// older one moves to its [_renumberedOrdinal]. Both devices reach the same
  /// verdict from the two rows alone, so a concurrent retry converges instead
  /// of trading the slot forever.
  Future<Map<String, dynamic>> _resolveItemOrdinal(
    Map<String, dynamic> incoming,
  ) async {
    final id = incoming['id'] as String;
    final batchId = incoming['batch_id'] as String;
    final ordinal = incoming['ordinal'] as int;
    final occupant = await _database
        .customSelect(
          'SELECT id, created_at FROM generation_item_rows '
          'WHERE batch_id = ? AND ordinal = ? AND id <> ? LIMIT 1;',
          variables: [
            Variable<String>(batchId),
            Variable<int>(ordinal),
            Variable<String>(id),
          ],
        )
        .getSingleOrNull();
    if (occupant == null) return incoming;
    final occupantId = occupant.read<String>('id');
    final occupantCreated = occupant.read<int>('created_at');
    final incomingCreated = incoming['created_at'] as int;
    final incomingOwnsSlot =
        incomingCreated > occupantCreated ||
        (incomingCreated == occupantCreated && id.compareTo(occupantId) > 0);
    if (!incomingOwnsSlot) {
      return {...incoming, 'ordinal': _renumberedOrdinal(id)};
    }
    await _renumber(occupantId, _renumberedOrdinal(occupantId));
    return incoming;
  }

  Future<void> _renumber(String id, int ordinal) async {
    await _database.customStatement(
      'UPDATE generation_item_rows SET ordinal = ? WHERE id = ?;',
      <Object?>[ordinal, id],
    );
    _database.markTablesUpdated(_generationTables);
  }

  Future<Map<String, dynamic>?> _readRow(
    GenerationSyncKind kind,
    String id,
  ) async {
    final row = await _database
        .customSelect(
          'SELECT * FROM ${kind.table} WHERE id = ?;',
          variables: [Variable<String>(id)],
        )
        .getSingleOrNull();
    return row == null ? null : Map<String, dynamic>.from(row.data);
  }

  /// INSERT ... ON CONFLICT over the travelling columns. `favorite` is not among
  /// them on either side, so an incoming apply leaves a local favourite alone.
  Future<void> _upsert(
    GenerationSyncKind kind,
    Map<String, dynamic> values, {
    required int clock,
  }) async {
    final columns = [
      ...kind.payloadColumns,
      // A topic's clock is its own column; the other kinds derive it from a
      // timestamp they already carry.
      if (kind == GenerationSyncKind.topic) 'updated_at',
    ];
    final updates = columns
        .where((column) => column != kind.idColumn)
        .map((column) => '$column = excluded.$column')
        .join(', ');
    await _database.customStatement(
      'INSERT INTO ${kind.table} (${columns.join(', ')}) '
      'VALUES (${List.filled(columns.length, '?').join(', ')}) '
      'ON CONFLICT(${kind.idColumn}) DO UPDATE SET $updates;',
      [
        for (final column in columns)
          column == 'updated_at' && kind == GenerationSyncKind.topic
              ? clock
              : values[column],
      ],
    );
    _database.markTablesUpdated(_generationTables);
  }

  String _canonical(GenerationSyncKind kind, Map<String, dynamic> values) =>
      jsonEncode({
        for (final column in kind.payloadColumns) column: values[column],
      });

  /// Whether the travelling columns arrived with a value the table can store.
  /// Both the required (non-nullable) and the present nullable columns are
  /// checked: SQLite's dynamic typing would accept a string into an integer
  /// column, and the typed row the gallery reads would then throw for every
  /// later read and watch. A malformed row is refused rather than thrown: one
  /// bad row must not abort a session that carries good ones.
  static bool _requiredColumnsValid(
    GenerationSyncKind kind,
    Map<String, dynamic> values,
  ) {
    bool text(String column) => values[column] is String;
    bool integer(String column) => values[column] is int;
    bool textOrNull(String column) {
      final value = values[column];
      return value == null || value is String;
    }

    bool integerOrNull(String column) {
      final value = values[column];
      return value == null || value is int;
    }

    switch (kind) {
      case GenerationSyncKind.topic:
        return text('id') &&
            text('title') &&
            text('title_source') &&
            integer('created_at');
      case GenerationSyncKind.batch:
        return text('id') &&
            text('provider_id') &&
            text('model_id') &&
            text('mode') &&
            text('prompt') &&
            text('params_json') &&
            text('references_json') &&
            text('status') &&
            text('source') &&
            integer('created_at') &&
            textOrNull('topic_id') &&
            textOrNull('negative_prompt') &&
            textOrNull('parent_item_id') &&
            textOrNull('conversation_id') &&
            textOrNull('message_id') &&
            integerOrNull('started_at') &&
            integerOrNull('finished_at');
      case GenerationSyncKind.item:
        return text('id') &&
            text('batch_id') &&
            integer('ordinal') &&
            text('mode') &&
            text('path') &&
            text('status') &&
            text('mime') &&
            integer('byte_size') &&
            integer('created_at') &&
            textOrNull('thumbnail_path') &&
            integerOrNull('width') &&
            integerOrNull('height') &&
            integerOrNull('duration_ms') &&
            textOrNull('revised_prompt');
    }
  }

  /// The enum-valued columns the table stores by name. A value outside the enum
  /// would make SQLite abort the transaction (the column is a text enum with no
  /// CHECK constraint, but the app reads it as an enum and throws), so it is
  /// refused here with the rest of the malformed rows.
  static bool _fieldsReadable(
    GenerationSyncKind kind,
    Map<String, dynamic> values,
  ) {
    bool isName<T extends Enum>(List<T> valuesOf, Object? value) =>
        value is String && valuesOf.any((member) => member.name == value);
    switch (kind) {
      case GenerationSyncKind.topic:
        return isName(GenerationTitleSource.values, values['title_source']);
      case GenerationSyncKind.batch:
        return isName(MediaMode.values, values['mode']) &&
            isName(GenerationSource.values, values['source']) &&
            kCreationSyncedBatchStatuses.contains(values['status']);
      case GenerationSyncKind.item:
        return isName(MediaMode.values, values['mode']) &&
            values['status'] == kCreationSyncedItemStatus;
    }
  }
}

/// The travelling columns of a Create table, checked against the schema map the
/// sync writer already trusts.
///
/// A payload column that is not in `currentSchemaColumns` would be named in an
/// INSERT SQLite refuses — on a user's device, not in a test — so the guard test
/// runs this over every kind.
List<String> generationSyncColumnProblems() {
  final problems = <String>[];
  for (final kind in GenerationSyncKind.values) {
    final columns = currentSchemaColumns[kind.table];
    if (columns == null) {
      problems.add('${kind.wireName}: table not in the schema map');
      continue;
    }
    for (final column in [
      ...kind.payloadColumns,
      kind.clockColumn,
      kind.fallbackClockColumn,
      if (kind == GenerationSyncKind.topic) 'updated_at',
    ]) {
      if (!columns.contains(column)) {
        problems.add('${kind.wireName}: column $column is not in the table');
      }
    }
    if (kind.payloadColumns.contains('favorite')) {
      problems.add(
        '${kind.wireName}: favorite is device-local and must not travel',
      );
    }
    for (final status in {
      ...kCreationSyncedBatchStatuses,
      ...kCreationActiveBatchStatuses,
    }) {
      if (!GenerationStatus.values.any((value) => value.name == status)) {
        problems.add('${kind.wireName}: $status is not a batch status');
      }
    }
    if (!GenerationItemStatus.values.any(
      (value) => value.name == kCreationSyncedItemStatus,
    )) {
      problems.add(
        '${kind.wireName}: $kCreationSyncedItemStatus is not an item status',
      );
    }
  }
  // The status sets restate two enum getters (`isActive`, and the terminal
  // complement). A status added upstream without a decision here would silently
  // travel or stay; this is the test that forces the decision.
  final active = {
    for (final status in GenerationStatus.values)
      if (status.isActive) status.name,
  };
  if (active.length != kCreationActiveBatchStatuses.length ||
      !active.containsAll(kCreationActiveBatchStatuses)) {
    problems.add(
      'the active batch statuses are out of date: enum has $active, the sync '
      'gates use $kCreationActiveBatchStatuses',
    );
  }
  final terminal = {
    for (final status in GenerationStatus.values)
      if (!status.isActive) status.name,
  };
  final unclassified = terminal.difference({
    ...kCreationSyncedBatchStatuses,
    // Terminal, and never published under their own name: when such a batch
    // still holds pictures it is published as `partial` (wireStatusOf), and when
    // it holds none it is not offered at all.
    'failed',
    'cancelled',
    'interrupted',
  });
  if (unclassified.isNotEmpty) {
    problems.add(
      'terminal batch statuses with no travel decision: $unclassified',
    );
  }
  return problems;
}
