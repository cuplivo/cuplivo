import 'dart:async';

import 'package:flutter/foundation.dart';

import '../database/business_preferences.dart';

/// Refreshes the business state something just changed, without a restart
/// (ADR-0003 decision 8: apply → one state reload).
///
/// Two layers, in order:
///
/// 1. [BusinessPreferences.reload] re-reads the database into the in-memory
///    key-value view every provider reads through.
/// 2. Each registered provider callback re-runs its own `_load()` so it
///    re-interprets that view — a provider that cached a parsed model list
///    must re-parse it, which the preference reload alone cannot do.
///
/// A third kind of reader needs to know *what* arrived: a plugin page keeps the
/// document it loaded, so a folder a session installed has to name itself before
/// that page can be dropped ([registerLandedFolders]). It is one announcement
/// with one extra fact, not a second reload path — both lists are drained by the
/// same [reloadAll].
///
/// A failing callback is logged and skipped: one provider that cannot reload
/// must not leave the rest of the app showing pre-apply state.
class BusinessStateReloader {
  BusinessStateReloader(this.preferences);

  final BusinessPreferences preferences;
  final List<Future<void> Function()> _reloaders = [];
  final List<Future<void> Function(Set<String> landedFolders)>
  _folderReloaders = [];

  /// Registers one provider's reload entry point. Called during app wiring.
  void register(Future<void> Function() reload) => _reloaders.add(reload);

  /// Registers a reader that acts on *which* plugin folders a session installed.
  ///
  /// Only a folder that arrived over the wire is a page this device did not
  /// choose to reload; the reader drops exactly those runtimes.
  void registerLandedFolders(
    Future<void> Function(Set<String> landedFolders) reload,
  ) => _folderReloaders.add(reload);

  Future<void> reloadAll({Set<String> landedPluginFolders = const {}}) async {
    await preferences.reload();
    for (final reload in List<Future<void> Function()>.of(_reloaders)) {
      try {
        await reload();
      } catch (error, stack) {
        debugPrint('state reload: provider reload failed: $error\n$stack');
      }
    }
    for (final reload in List<Future<void> Function(Set<String>)>.of(
      _folderReloaders,
    )) {
      try {
        await reload(landedPluginFolders);
      } catch (error, stack) {
        debugPrint('state reload: folder reload failed: $error\n$stack');
      }
    }
  }
}
