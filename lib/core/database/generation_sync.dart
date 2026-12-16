import 'dart:convert';

import 'package:drift/drift.dart' show TableInfo, Variable;

import '../models/media_creation.dart';
import '../services/sync/sync_merge.dart';
import '../services/sync/sync_models.dart';
import 'app_database.dart';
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
      'error_json',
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

  /// Whether a row of this kind may travel at all.
  ///
  /// Only terminal state crosses. A batch that is still `queued`, `running` or
  /// `downloading` on the sender is work on *that* device; sending it would ask
  /// the peer to adopt a job it never made, or to retry one that failed there.
  /// The batch statuses that travel are the ones that produced pictures, and an
  /// item travels only when it is ready and its batch is travelling too — an
  /// item of a running batch would arrive with no parent to hang off.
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

  /// The `WHERE` clause for rows this device offers, for the one query [reads]
  /// as a set rather than a row at a time. Items need their batch's status, so
  /// the clause is expressed over the joined table.
  ///
  /// A batch that already has a ready picture stays offered while it is
  /// **retried**: a chat-image retry re-queues the same batch id, and a row that
  /// stopped being offered reads to the peer as a deletion — the picture would
  /// vanish there until (or unless) the retry finished. Withdrawing a published
  /// row is the one thing an in-place retry must not do.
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

  /// A batch is offered when it is terminal, or when it is active again but
  /// already produced at least one ready picture (a retry).
  String _batchOfferedSql({
    required String statusColumn,
    required String idExpression,
  }) =>
      '$statusColumn IN '
      '(${kCreationSyncedBatchStatuses.map(_sqlLiteral).join(', ')}) '
      'OR ($statusColumn IN '
      '(${kCreationActiveBatchStatuses.map(_sqlLiteral).join(', ')}) '
      'AND EXISTS (SELECT 1 FROM generation_item_rows i '
      'WHERE i.batch_id = $idExpression '
      'AND i.status = ${_sqlLiteral(kCreationSyncedItemStatus)}))';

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

/// The batch statuses that travel. `failed`, `cancelled` and `interrupted` stay
/// on the device that ran the job: they produced no picture, and their retry
/// affordance belongs to the user whose provider call produced the failure.
///
/// Written as the enum's wire names, because a const set cannot call
/// `GenerationStatus.succeeded.name` (an extension member); the guard test
/// checks every member is a real status.
const Set<String> kCreationSyncedBatchStatuses = {'succeeded', 'partial'};

/// The batch statuses that mean "work in progress on this device".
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

  /// The offered rows of [kind], ordered by id so both sides read one order.
  Future<List<Map<String, dynamic>>> _read(
    GenerationSyncKind kind, {
    Set<String>? ids,
  }) async {
    final idFilter = ids == null || ids.isEmpty
        ? ''
        : ' AND id IN (${List.filled(ids.length, '?').join(', ')})';
    final rows = await _database
        .customSelect(
          'SELECT * FROM ${kind.table} '
          'WHERE ${kind.offersWhere}$idFilter ORDER BY id;',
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
    if (kind == GenerationSyncKind.batch &&
        kCreationActiveBatchStatuses.contains(values['status'])) {
      // A batch that is retried in place keeps the terminal face it already had
      // on the peer: it did produce pictures, and publishing `queued` would both
      // be refused by the receiver's gate and withdraw a row that is already out
      // there. When the retry finishes, its newer clock replaces this.
      values['status'] = GenerationStatus.partial.name;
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
    // Re-gate the status here as well as on the read: a crafted or stale row
    // must not install work this device would never have offered.
    if (!kind.travels(incoming)) return null;
    // A child with no parent here yet is held, not written: the peer keeps
    // offering it and the next session lands it once the parent has arrived.
    final parentTable = kind.parentTable;
    final parentColumn = kind.parentColumn;
    if (parentTable != null && parentColumn != null) {
      final parentId = incoming[parentColumn];
      if (parentId is String && parentId.isNotEmpty) {
        final exists = await _database
            .customSelect(
              'SELECT 1 FROM $parentTable WHERE id = ?;',
              variables: [Variable<String>(parentId)],
            )
            .getSingleOrNull();
        if (exists == null) return null;
      } else if (kind == GenerationSyncKind.item) {
        return null;
      }
    }
    final local = await _readRow(kind, wireId);
    if (local != null) {
      if (!incomingBusinessRowWins(
        localUpdatedAtUs: kind.clockOf(local),
        incomingUpdatedAtUs: incomingClock,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      )) {
        return (written: false, lost: false);
      }
      final lost = _payloadOf(kind, local) != _canonical(kind, incoming);
      await _upsert(kind, incoming, clock: incomingClock);
      return (written: true, lost: lost);
    }
    await _upsert(kind, incoming, clock: incomingClock);
    return (written: true, lost: false);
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

  /// Whether the non-nullable columns arrived with a value the table can store.
  /// A malformed row is refused rather than thrown: one bad row must not abort a
  /// session that carries good ones.
  static bool _requiredColumnsValid(
    GenerationSyncKind kind,
    Map<String, dynamic> values,
  ) {
    bool text(String column) => values[column] is String;
    bool integer(String column) => values[column] is int;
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
            (values['topic_id'] == null || values['topic_id'] is String);
      case GenerationSyncKind.item:
        return text('id') &&
            text('batch_id') &&
            integer('ordinal') &&
            text('mode') &&
            text('path') &&
            text('status') &&
            text('mime') &&
            integer('byte_size') &&
            integer('created_at');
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
    // These are terminal and intentionally device-local: they produced no
    // picture, and their retry belongs to the device that made the call.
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
