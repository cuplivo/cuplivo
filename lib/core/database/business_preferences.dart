import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show compute;

import '../services/recycle/recycle_service.dart';
import 'business_data.dart';
import 'business_repository.dart';
import 'business_settings_router.dart';

typedef _SyntheticEntityIdentity = ({
  String rowId,
  bool hadPayloadId,
  Object? payloadId,
});

typedef _EntityIdentities =
    Map<BusinessEntityKind, Map<String, _SyntheticEntityIdentity>>;

/// An in-memory key-value view over business data in SQLite.
///
/// Callers share and inject one instance so synchronous reads observe the same
/// snapshot. Writes are serialized and update the in-memory view only after the
/// repository operation succeeds.
final class BusinessPreferences {
  BusinessPreferences(this._repository);

  static const _providersOrderKey = 'providers_order_v1';

  final BusinessRepository _repository;
  Map<String, Object> _values = <String, Object>{};
  final _EntityIdentities _syntheticIdentities = {};
  Future<void>? _loadFuture;
  Future<void> _writeTail = Future<void>.value();
  Future<void>? _mutationTail;
  bool _isLoaded = false;
  bool _writesBlockedForRestore = false;
  bool _closed = false;
  Future<void>? _closeFuture;

  bool get isLoaded => _isLoaded;

  /// True while a restore holds the write fence: nothing may be written through
  /// this view until the process restarts, which also means sync must defer
  /// rather than write (ADR-0003 apply path).
  bool get writesBlockedForRestore => _writesBlockedForRestore;

  /// Runs [operation] on the same queue as local writes. Used by sync so an
  /// apply cannot interleave with a provider's read-modify-write of a whole
  /// entity list: either the apply lands first (and the provider's next read
  /// sees it) or the provider's write lands first (and the apply's LWW decides
  /// against the newer row).
  Future<T> serializeExternalWrite<T>(Future<T> Function() operation) =>
      _serialize(operation);

  Future<void> load() {
    if (_isLoaded) return Future<void>.value();
    final inFlight = _loadFuture;
    if (inFlight != null) return inFlight;

    final future = _loadFromRepository();
    _loadFuture = future;
    return future;
  }

  Future<void> _loadFromRepository() async {
    try {
      final snapshot = await _repository.readSnapshot();
      await _applyRuntimeSnapshot(snapshot);
      _isLoaded = true;
    } finally {
      _loadFuture = null;
    }
  }

  /// Re-reads the database into the in-memory view after a writer outside this
  /// process's own preference calls changed it — the recycle bin's restore, and
  /// (later) a sync apply.
  ///
  /// Distinct from [load]: that one is idempotent and returns immediately once
  /// the first read succeeded, which is exactly what a caller needs *not* to
  /// happen here. Accepted writes are drained first so the reload cannot
  /// overwrite a value this process has already queued.
  Future<void> reload() async {
    await flushPendingWrites();
    await _loadFromRepository();
  }

  /// Drains accepted writes, runs one live restore, and keeps this process
  /// read-only after a successful commit. Restore callers already require a
  /// cold restart, so late background writes must not overwrite restored data.
  Future<T> runWithRestoreWriteFence<T>(
    Future<T> Function() operation, {
    bool Function()? canResumeOnError,
  }) async {
    if (_writesBlockedForRestore) {
      throw StateError('business_preferences_restore_fence');
    }
    _writesBlockedForRestore = true;
    await _writeTail;
    try {
      return await operation();
    } catch (_) {
      // A receipt may already be durable when publication reports a late IO
      // error. Accept writes again only when the caller proves no cutover is due.
      if (canResumeOnError?.call() ?? true) _writesBlockedForRestore = false;
      rethrow;
    }
  }

  /// Awaits every write accepted so far. Desktop exit hooks flush through this
  /// so the serialized queue reaches SQLite before the process exits.
  Future<void> flushPendingWrites() async {
    await _mutationTail;
    await _writeTail;
  }

  /// Drain accepted mutations before closing the shared database. Late timers
  /// and callbacks may still run while the desktop engine is terminating.
  Future<void> close() => _closeFuture ??= Future<void>.microtask(() async {
    await _mutationTail;
    _closed = true;
    await _writeTail;
  });

  /// Shared by assistant-related stores and assistant duplication. Lock the
  /// whole read-modify-write operation, not just its final SQLite write.
  Future<T> runExclusiveMutation<T>(Future<T> Function() operation) async {
    if (_closeFuture != null) throw StateError('business_preferences_closed');
    final result = (_mutationTail ?? Future<void>.value()).then(
      (_) => operation(),
    );
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    _mutationTail = tail;
    try {
      return await result;
    } finally {
      if (identical(_mutationTail, tail)) _mutationTail = null;
    }
  }

  Object? get(String key) => _copyForRead(_values[key]);

  bool containsKey(String key) => _values.containsKey(key);

  Set<String> getKeys() => Set<String>.unmodifiable(_values.keys);

  bool? getBool(String key) => _values[key] as bool?;

  int? getInt(String key) => _values[key] as int?;

  double? getDouble(String key) => (_values[key] as num?)?.toDouble();

  String? getString(String key) => _values[key] as String?;

  List<String>? getStringList(String key) {
    final value = _values[key];
    if (value == null) return null;
    return List<String>.of((value as List).cast<String>());
  }

  Future<bool> setBool(String key, bool value) => _setValue(key, value);

  Future<bool> setInt(String key, int value) => _setValue(key, value);

  Future<bool> setDouble(String key, double value) => _setValue(key, value);

  /// Writes one list-shaped kind, and stamps [removalGroup] on whatever rows the
  /// write removes.
  ///
  /// Only the assistant list needs it. Deleting an assistant drops its row by
  /// rewriting this list — the write is what performs the delete, through
  /// `synchronizeEntities` — and the caller that decided on the deletion already
  /// holds the group the rest of that act carries. Every other key leaves it
  /// null, which is the same write as before.
  Future<bool> setString(
    String key,
    String value, {
    RecycleGroup? removalGroup,
  }) => _setValue(key, value, removalGroup: removalGroup);

  Future<bool> setStringList(String key, List<String> value) =>
      _setValue(key, List<String>.unmodifiable(value));

  /// Records that the user has written these rows of [kind] — the device-local
  /// fact sync reads before offering a covered row
  /// (`BusinessRepository.syncWithheldBusinessKeys`).
  ///
  /// Queued with the local writes, so a sync apply cannot read the fact between
  /// the record and the write it describes.
  Future<void> markUserWritten(BusinessEntityKind kind, Iterable<String> ids) =>
      _serialize(() => _repository.markUserWritten(kind, ids));

  Future<bool> remove(String key) async {
    await load();
    return _serialize(() async {
      final kind = _entityKindForKey(key);
      if (kind != null) {
        final next = Map<String, Object>.from(_values)..remove(key);
        final routed = await _routeUpdate(next, const {});
        await _repository.synchronizeEntities(kind, routed.entities[kind]!);
        await _applyRuntimeSnapshot(routed, only: {kind});
      } else {
        _validatePreferenceKey(key);
        await _repository.removePreference(key);
        _values.remove(key);
      }
      return true;
    });
  }

  Future<bool> _setValue(
    String key,
    Object value, {
    RecycleGroup? removalGroup,
  }) => setMany({key: value}, removalGroup: removalGroup);

  /// Publishes the cache only after every write has committed successfully.
  Future<bool> setMany(
    Map<String, Object> values, {
    RecycleGroup? removalGroup,
  }) async {
    final updates = values.map(
      (key, value) => MapEntry(key, _copyForStorage(value)),
    );
    await load();
    return _serialize(() async {
      final kinds = <BusinessEntityKind>{};
      final preferenceUpdates = <String, Object>{};
      for (final entry in updates.entries) {
        final kind = _entityKindForKey(entry.key);
        if (kind == null) {
          _validatePreferenceKey(entry.key);
          // The registry table is the authority for what a preference key is. A
          // key written without a row is stored and backed up but silently
          // never synced — the defect class that produced #1018, #1054 and
          // #1062. CI's writer scan catches it in review; this catches it in the
          // build that introduces it. Scoped to the app's own `_vN` convention,
          // so a key from outside the app (a plugin, a restored artifact) is
          // stored and fail-closed instead of crashing a debug build.
          assert(
            BusinessKeyRegistry.ruleFor(entry.key) != null ||
                !BusinessKeyRegistry.appKeyPattern.hasMatch(entry.key),
            'Unregistered preference key: ${entry.key}',
          );
          preferenceUpdates[entry.key] = entry.value;
        } else {
          kinds.add(kind);
        }
      }
      final routed = kinds.isEmpty
          ? null
          : await _routeUpdate({..._values, ...updates}, kinds);
      await _repository.writeBatch(
        entities: {for (final kind in kinds) kind: routed!.entities[kind]!},
        preferences: preferenceUpdates,
        removalGroup: removalGroup,
      );
      if (routed != null) await _applyRuntimeSnapshot(routed, only: kinds);
      _values.addAll(preferenceUpdates);
      return true;
    });
  }

  Future<T> _serialize<T>(Future<T> Function() operation) {
    if (_closed) {
      return Future<T>.error(StateError('business_preferences_closed'));
    }
    if (_writesBlockedForRestore) {
      return Future<T>.error(StateError('business_preferences_restore_fence'));
    }
    final result = _writeTail.then((_) => operation());
    _writeTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  BusinessEntityKind? _entityKindForKey(String key) {
    if (key == _providersOrderKey) return BusinessEntityKind.provider;
    for (final kind in BusinessEntityKind.values) {
      if (kind.sourceKey == key) return kind;
    }
    return null;
  }

  // Keep SQLite writes serialized here. Only the pure JSON work crosses
  // isolates, and readers see the new cache only after the commit succeeds.
  Future<BusinessSnapshot> _routeUpdate(
    Map<String, Object> next,
    Set<BusinessEntityKind> kinds,
  ) async {
    final request = (next, kinds, _syntheticIdentities);
    final assistants = next[BusinessEntityKind.assistant.sourceKey];
    return assistants is String &&
            assistants.length >= businessJsonWorkerThreshold
        ? compute(_route, request)
        : _route(request);
  }

  static BusinessSnapshot _route(
    (Map<String, Object>, Set<BusinessEntityKind>, _EntityIdentities) request,
  ) {
    final (next, kinds, identities) = request;
    final normalized = BusinessSettingsRouter.normalizeAndRoute(next);
    if (identities.isEmpty) return normalized;
    return BusinessSnapshot(
      entities: {
        ...normalized.entities,
        for (final kind in kinds)
          if (identities.containsKey(kind))
            kind: _restoreSyntheticIdentities(
              identities[kind],
              next[kind.sourceKey]!,
              normalized.entities[kind]!,
            ),
      },
      preferences: normalized.preferences,
    );
  }

  Future<void> _applyRuntimeSnapshot(
    BusinessSnapshot snapshot, {
    Set<BusinessEntityKind>? only,
  }) async {
    final kinds = only ?? BusinessEntityKind.values.toSet();
    final request = (snapshot, kinds);
    final large = needsBusinessJsonWorker(
      snapshot.entities[BusinessEntityKind.assistant]!.map(
        (row) => row.payload.length,
      ),
    );
    final (values, identities) = large
        ? await compute(_projectRuntime, request)
        : _projectRuntime(request);
    if (only == null) {
      _values = values;
    } else {
      for (final kind in kinds) {
        _values[kind.sourceKey] = values[kind.sourceKey]!;
        if (kind == BusinessEntityKind.provider) {
          _values[_providersOrderKey] = values[_providersOrderKey]!;
        }
      }
    }
    _syntheticIdentities.removeWhere((kind, _) => kinds.contains(kind));
    _syntheticIdentities.addAll(identities);
  }

  static (Map<String, Object>, _EntityIdentities) _projectRuntime(
    (BusinessSnapshot, Set<BusinessEntityKind>) request,
  ) {
    final (snapshot, kinds) = request;
    final values = BusinessSettingsRouter.exportRuntimeSnapshot(snapshot);
    return (
      values,
      {
        for (final kind in kinds)
          if (_readSyntheticIdentities(kind, snapshot, values[kind.sourceKey])
              case final ids?)
            kind: ids,
      },
    );
  }

  static List<BusinessEntityValue> _restoreSyntheticIdentities(
    Map<String, _SyntheticEntityIdentity>? identities,
    Object value,
    List<BusinessEntityValue> rows,
  ) {
    if (identities == null || identities.isEmpty || value is! String) {
      return rows;
    }
    final decoded = jsonDecode(value);
    if (decoded is! List || decoded.length != rows.length) return rows;
    return <BusinessEntityValue>[
      for (var index = 0; index < rows.length; index++)
        () {
          final item = decoded[index];
          if (item is! Map || !item.containsKey('id')) return rows[index];
          final identity = identities[_identityToken(item['id'])];
          if (identity == null) return rows[index];
          final payload = (jsonDecode(rows[index].payload) as Map).map(
            (key, fieldValue) => MapEntry(key.toString(), fieldValue),
          );
          if (identity.hadPayloadId) {
            payload['id'] = identity.payloadId;
          } else {
            payload.remove('id');
          }
          return rows[index].copyWith(
            id: identity.rowId,
            payload: jsonEncode(payload),
          );
        }(),
    ];
  }

  static Map<String, _SyntheticEntityIdentity>? _readSyntheticIdentities(
    BusinessEntityKind kind,
    BusinessSnapshot snapshot,
    Object? runtimeValue,
  ) {
    if (kind == BusinessEntityKind.provider || runtimeValue is! String) {
      return null;
    }
    final rows = List<BusinessEntityValue>.of(snapshot.entities[kind]!)
      ..sort(_compareRows);
    final runtimeItems = jsonDecode(runtimeValue);
    if (runtimeItems is! List || runtimeItems.length != rows.length) {
      return null;
    }
    final identities = <String, _SyntheticEntityIdentity>{};
    for (var index = 0; index < rows.length; index++) {
      final payload = (jsonDecode(rows[index].payload) as Map).map(
        (key, value) => MapEntry(key.toString(), value),
      );
      final rawId = payload['id'];
      if (rawId != null && rawId.toString().trim().isNotEmpty) continue;
      final runtimeItem = runtimeItems[index];
      if (runtimeItem is! Map || !runtimeItem.containsKey('id')) continue;
      identities[_identityToken(runtimeItem['id'])] = (
        rowId: rows[index].id,
        hadPayloadId: payload.containsKey('id'),
        payloadId: rawId,
      );
    }
    return identities.isEmpty ? null : identities;
  }

  static String _identityToken(Object? value) => jsonEncode(value);

  static int _compareRows(BusinessEntityValue left, BusinessEntityValue right) {
    final byOrder = left.sortOrder.compareTo(right.sortOrder);
    return byOrder != 0 ? byOrder : left.id.compareTo(right.id);
  }

  static void _validatePreferenceKey(String key) {
    if (BusinessKeyRegistry.isPlatformOnly(key) ||
        BusinessKeyRegistry.isDiscarded(key)) {
      throw ArgumentError.value(key, 'key', 'Not a business preference');
    }
  }

  static Object _copyForStorage(Object value) {
    if (value is List) {
      return List<String>.unmodifiable(value.cast<String>());
    }
    return value;
  }

  static Object? _copyForRead(Object? value) {
    if (value is List) return List<String>.of(value.cast<String>());
    return value;
  }
}
