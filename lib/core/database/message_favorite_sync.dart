import 'package:drift/drift.dart' show Variable;

import '../services/sync/sync_merge.dart';
import '../services/sync/sync_models.dart';
import 'app_database.dart';
import 'message_favorites_repository.dart';

/// The business-face host for starred replies.
///
/// A star is an `extension_entity_rows` row, but it is neither a conversation
/// document nor a [BusinessEntityKind]. The enum is also the archive's settings
/// vocabulary and carrier: putting stars there would add a second backup
/// carrier beside the chat snapshot and make a Kelivo-targeted sanitize drop
/// them as unreadable. It travels on the business face through this host,
/// exactly as the Create library travels through its own kind registry.
///
/// The business face still owns the lifecycle. [refs] feeds the entity
/// manifest, [readRows] serves a fetch, [apply] merges an incoming row by its
/// clock, and [delete] is the peer's `iDelete`. There are no tombstones: a local
/// unstar or a message delete removes the row, and its absence from the next
/// manifest is the deletion.
final class MessageFavoriteSyncStore {
  MessageFavoriteSyncStore(this._database);

  final AppDatabase _database;

  /// The wire kind, the same string the extension row carries.
  static const String wireName = MessageFavoritesRepository.kind;

  /// The row id is the message id.
  static const String idColumn = 'id';

  /// The conversation the message belongs to.
  static const String ownerColumn = 'owner_id';

  /// The columns a wire row needs. `kind` is the host's own value and is set on
  /// write rather than trusted from the wire.
  static const List<String> requiredColumns = [
    'id',
    'owner_id',
    'payload',
    'sort_order',
    'updated_at',
  ];

  static const int _batch = 200;

  static String _key(String id) => syncBusinessKey(wireName, id);

  /// The offered rows as business manifest references, keyed by message id.
  Future<List<({String kindWire, String id, int updatedAtUs, String digest})>>
  refs({Set<String> skipKeys = const {}}) async {
    final rows = await _database
        .customSelect(
          'SELECT id, payload, sort_order, updated_at FROM '
          'extension_entity_rows WHERE kind = ? ORDER BY id;',
          variables: [const Variable<String>(wireName)],
        )
        .get();
    final result =
        <({String kindWire, String id, int updatedAtUs, String digest})>[];
    for (final row in rows) {
      final id = row.read<String>('id');
      if (skipKeys.contains(_key(id))) continue;
      final payload = row.read<String>('payload');
      result.add((
        kindWire: wireName,
        id: id,
        updatedAtUs: row.read<int>('updated_at'),
        digest: entityRowDigest(payload, row.read<int>('sort_order')),
      ));
    }
    return result;
  }

  /// Every favorite message id this device holds.
  Future<Set<String>> ids() async {
    final rows = await _database
        .customSelect(
          'SELECT id FROM extension_entity_rows WHERE kind = ?;',
          variables: [const Variable<String>(wireName)],
        )
        .get();
    return {for (final row in rows) row.read<String>('id')};
  }

  /// The raw extension rows for the requested message ids, owner included.
  Future<List<Map<String, dynamic>>> readRows(Set<String> ids) async {
    if (ids.isEmpty) return const [];
    final result = <Map<String, dynamic>>[];
    final all = ids.toList(growable: false);
    for (var start = 0; start < all.length; start += _batch) {
      final end = start + _batch > all.length ? all.length : start + _batch;
      final batch = all.sublist(start, end);
      final rows = await _database
          .customSelect(
            'SELECT * FROM extension_entity_rows WHERE kind = ? AND id IN '
            '(${List.filled(batch.length, '?').join(', ')}) ORDER BY id;',
            variables: [
              const Variable<String>(wireName),
              for (final id in batch) Variable<String>(id),
            ],
          )
          .get();
      for (final row in rows) {
        result.add(Map<String, dynamic>.from(row.data));
      }
    }
    return result;
  }

  /// Applies incoming favorite rows.
  ///
  /// A row whose message is not here yet, or whose owner is not that message's
  /// conversation, is refused without a receipt: the peer keeps offering it,
  /// and it lands once the conversation and message have arrived. It never
  /// becomes an orphan for the startup sweep to find. No loss is staged in the
  /// recycle bin: a favorite is neither a conversation nor a document.
  Future<MessageFavoriteApplyOutcome> apply(
    Map<String, List<Map<String, dynamic>>> entities, {
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    final rows = entities[wireName];
    if (rows == null || rows.isEmpty) {
      return MessageFavoriteApplyOutcome.nothing;
    }
    var written = 0;
    var lost = 0;
    var changed = false;
    final accepted = <String>{};
    for (final row in rows) {
      final id = row['id'];
      final owner = row['owner_id'];
      final payload = row['payload'];
      final sortOrder = row['sort_order'];
      final updatedAt = row['updated_at'];
      if (id is! String ||
          id.isEmpty ||
          owner is! String ||
          owner.isEmpty ||
          payload is! String ||
          sortOrder is! int ||
          sortOrder < 0 ||
          updatedAt is! int) {
        continue;
      }
      final message = await _database
          .customSelect(
            'SELECT conversation_id, role FROM message_rows WHERE id = ?;',
            variables: [Variable<String>(id)],
          )
          .getSingleOrNull();
      if (message == null ||
          message.read<String>('conversation_id') != owner ||
          message.read<String>('role') != 'assistant') {
        continue;
      }
      final key = _key(id);
      final local = await _read(id);
      if (local != null) {
        if (!incomingBusinessRowWins(
          localUpdatedAtUs: local.updatedAtUs,
          incomingUpdatedAtUs: updatedAt,
          myDeviceId: myDeviceId,
          peerDeviceId: peerDeviceId,
        )) {
          accepted.add(key);
          continue;
        }
        if (local.payload != payload ||
            local.ownerId != owner ||
            local.sortOrder != sortOrder) {
          lost++;
        }
      }
      await _database.customStatement(
        'INSERT INTO extension_entity_rows '
        '(kind, id, sort_order, owner_id, payload, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(kind, id) DO UPDATE SET '
        'sort_order = excluded.sort_order, '
        'owner_id = excluded.owner_id, '
        'payload = excluded.payload, '
        'updated_at = excluded.updated_at;',
        <Object?>[wireName, id, sortOrder, owner, payload, updatedAt],
      );
      written++;
      accepted.add(key);
      changed = true;
    }
    if (changed) {
      _database.markTablesUpdated({_database.extensionEntityRows});
    }
    return MessageFavoriteApplyOutcome(
      rowsWritten: written,
      rowsLost: lost,
      acceptedKeys: accepted,
    );
  }

  Future<_FavoriteRow?> _read(String id) async {
    final row = await _database
        .customSelect(
          'SELECT id, owner_id, payload, sort_order, updated_at FROM '
          'extension_entity_rows WHERE kind = ? AND id = ?;',
          variables: [const Variable<String>(wireName), Variable<String>(id)],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return _FavoriteRow(
      ownerId: row.readNullable<String>('owner_id'),
      payload: row.read<String>('payload'),
      sortOrder: row.read<int>('sort_order'),
      updatedAtUs: row.read<int>('updated_at'),
    );
  }

  /// Removes the row the peer no longer has.
  ///
  /// The bin never sees a favorite: it is neither a conversation nor a
  /// document, and a peer's unstar is the ordinary way this row goes. An
  /// already-absent row answers true — the caller asked for its absence and has
  /// it. The extension table's watchers are notified here so the star and the
  /// favorites list update without a restart.
  Future<bool> delete(String id) async {
    if (id.isEmpty) return false;
    await _database.customStatement(
      'DELETE FROM extension_entity_rows WHERE kind = ? AND id = ?;',
      <Object?>[wireName, id],
    );
    _database.markTablesUpdated({_database.extensionEntityRows});
    return true;
  }
}

final class _FavoriteRow {
  const _FavoriteRow({
    required this.ownerId,
    required this.payload,
    required this.sortOrder,
    required this.updatedAtUs,
  });

  final String? ownerId;
  final String payload;
  final int sortOrder;
  final int updatedAtUs;
}

final class MessageFavoriteApplyOutcome {
  const MessageFavoriteApplyOutcome({
    required this.rowsWritten,
    required this.rowsLost,
    required this.acceptedKeys,
  });

  final int rowsWritten;
  final int rowsLost;
  final Set<String> acceptedKeys;

  static const nothing = MessageFavoriteApplyOutcome(
    rowsWritten: 0,
    rowsLost: 0,
    acceptedKeys: {},
  );
}
