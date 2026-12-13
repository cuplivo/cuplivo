import '../models/backup_scope.dart';
import 'backup_content_filter.dart';
import 'backup_portability.dart';
import 'business_data.dart';
import 'business_repository.dart';
import 'business_settings_merger.dart';
import 'business_settings_router.dart';

final class BusinessRestoreService {
  BusinessRestoreService(this._repository);

  final BusinessRepository _repository;

  /// The kinds whose carrier moved from the snapshot database to
  /// `settings.json` in this release.
  ///
  /// An archive written before the promotion carries every template and recipe
  /// in its database half and names neither key in its settings half, so an
  /// overwrite must not read that silence as an empty library. Every other kind
  /// keeps the overwrite rule — the settings half is the statement, and a kind
  /// it does not name is replaced; memory entries in particular are derived
  /// state that must not outlive the history the archive replaced.
  static const _libraryKinds = {
    BusinessEntityKind.compressionTemplate,
    BusinessEntityKind.compressionRecipe,
  };

  Future<Map<String, Object>> exportSettings() async =>
      BusinessSettingsRouter.exportSnapshot(
        BackupPortability.portable(await _repository.readSnapshot()),
      );

  Future<void> overwrite(
    Map<String, Object?> imported, {
    BackupScope scope = const BackupScope(),
    bool preserveExplicitEmptyInstructionList = false,
    Map<String, Object?>? entityRowIds,
    bool assumePreV3EmbeddingMigrationWhenVersionMissing = false,
  }) async {
    final selected = BackupContentFilter.select(
      _portablePreferences(imported),
      scope,
    );
    // A key the archive names is the archive's answer for that kind, empty list
    // included. Naming neither library key means the archive predates the
    // promotion, so the rows already present are its only copy.
    final keepLocal = {
      for (final kind in _libraryKinds)
        if (!selected.containsKey(kind.sourceKey)) kind,
    };
    final replacement = BackupPortability.portable(
      BusinessSettingsRouter.normalizeAndRoute(
        selected,
        preserveExplicitEmptyInstructionList:
            preserveExplicitEmptyInstructionList,
        entityRowIds: entityRowIds == null
            ? null
            : BackupContentFilter.select(entityRowIds, scope),
        assumePreV3EmbeddingMigrationWhenVersionMissing:
            assumePreV3EmbeddingMigrationWhenVersionMissing,
      ),
    );
    // A scope that excludes providers leaves the local rows in place
    // (`preserveUnselected`). They are this device's own state — the archive
    // said nothing about them — so they have to be recorded like the archive's
    // own configs, or an unmarked local row would be withheld afterwards and a
    // peer's older row could replace it with no loss reported and nothing in the
    // bin. The payload filter inside [BusinessRepository.markSnapshotUserWritten]
    // keeps the order-only placeholders factory state.
    final preservedProviders = scope.includes(BackupCategory.providers)
        ? const <BusinessEntityValue>[]
        : await _repository.readEntities(BusinessEntityKind.provider);
    await _repository.transformSnapshot(
      (current) => BackupPortability.preserveDeviceState(
        BackupContentFilter.preserveUnselected(
          replacement,
          current,
          scope,
          keepLocal: keepLocal,
        ),
        current,
      ),
      writeReceipt: true,
    );
    await _recordRestoredProviders(replacement);
    if (preservedProviders.isNotEmpty) {
      await _repository.markSnapshotUserWritten(
        BusinessSnapshot(
          entities: {BusinessEntityKind.provider: preservedProviders},
          preferences: const {},
        ),
      );
    }
  }

  Future<void> merge(
    Map<String, Object?> imported, {
    BackupScope scope = const BackupScope(),
    bool preserveExplicitEmptyInstructionList = false,
    Map<String, Object?>? entityRowIds,
    bool assumePreV3EmbeddingMigrationWhenVersionMissing = false,
  }) async {
    // Validate and normalize before opening the write transaction. The
    // transaction then merges those immutable imported rows with its current
    // snapshot, preserving both sides' database identities.
    final incoming = BackupPortability.portable(
      BusinessSettingsRouter.normalizeAndRoute(
        BackupContentFilter.select(_portablePreferences(imported), scope),
        preserveExplicitEmptyInstructionList:
            preserveExplicitEmptyInstructionList,
        entityRowIds: entityRowIds == null
            ? null
            : BackupContentFilter.select(entityRowIds, scope),
        assumePreV3EmbeddingMigrationWhenVersionMissing:
            assumePreV3EmbeddingMigrationWhenVersionMissing,
      ),
    );
    await _repository.transformSnapshot((current) {
      return BusinessSettingsMerger.mergeSnapshots(
        current,
        incoming,
        incomingKeys: BackupContentFilter.select(imported, scope).keys.toSet(),
      );
    }, writeReceipt: true);
    await _recordRestoredProviders(incoming);
  }

  /// The provider rows the archive itself carried, recorded as the user's own.
  ///
  /// A restore writes the user's state, so every provider config in the archive
  /// is content this device now holds for them — and without the record it
  /// would stay on this device forever. The order-only placeholder is not: a
  /// restore re-creates one for every provider key the archive's order names,
  /// which is factory state and must not be offered back over a peer's config.
  /// A scope that excludes providers leaves the archive without any, so nothing
  /// is recorded and the local copy keeps its own history.
  Future<void> _recordRestoredProviders(BusinessSnapshot restored) =>
      _repository.markSnapshotUserWritten(restored);

  static Map<String, Object?> _portablePreferences(
    Map<String, Object?> values,
  ) => {...values}
    ..removeWhere(
      (key, _) => BackupPortability.devicePreferenceKeys.contains(key),
    );
}
