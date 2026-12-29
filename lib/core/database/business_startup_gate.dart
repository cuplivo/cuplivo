import 'business_migration_engine.dart';
import 'business_preferences.dart';
import 'business_repository.dart';

/// Completes the one-time legacy migration before exposing business state.
///
/// Keeping this gate outside the widget tree prevents providers from observing
/// an empty database when migration, verification, or legacy cleanup fails.
final class BusinessStartupGate {
  BusinessStartupGate._();

  static Future<BusinessPreferences> migrateAndLoad({
    required BusinessRepository repository,
    required LegacyBusinessPreferences legacyPreferences,
    bool loadPreferences = true,
  }) async {
    // A failed migration must reach the startup failure screen. Exposing the
    // rolled-back database would let providers seed new default identities
    // while existing conversations still refer to the original assistants.
    await BusinessMigrationEngine(
      repository: repository,
      legacyPreferences: legacyPreferences,
    ).run();
    // The one-time seed of the written-key ledger, for the installs the
    // migration does not cover: it hangs off the legacy migration, which has
    // long since run on every device that already holds business rows. It has
    // to happen here — before the store is published and before any manifest,
    // hello or apply can read the ledger — not lazily on a read.
    await repository.seedUserWrittenKeys();
    final preferences = BusinessPreferences(repository);
    if (loadPreferences) await preferences.load();
    return preferences;
  }
}
