import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'app_database.dart';
import 'business_data.dart';
import 'business_settings_router.dart';

/// The device-local record of which business rows the user has written.
///
/// This is the fact sync cannot derive from a row: a payload's *content* cannot
/// say whether the user chose it or the app put it there. A fresh device seeds
/// twenty-two `provider_rows` that carry the order only, four more that carry a
/// default config, and stamps all of them `DateTime.now()` — so the first sync
/// lets that factory state win last-write-wins against a peer that configured
/// the same provider months ago (#1152). Recording the user's own writes is
/// what lets sync tell the two apart without reading a default out of a payload
/// (which would also misread a half-filled provider, or a value the user
/// deliberately set back to the default).
///
/// The set is **device-local**. It lives in `chat_storage_meta_rows`, never in
/// a payload, never on the sync wire and never in a backup archive: the fact
/// exists only where the user wrote, and a receiving device cannot know it. That
/// is why the merge itself stays untouched — only the manifest (what this
/// device offers) and the hello (what it holds back) read this set.
///
/// Keys are **kept** when a row is cleared or deleted: a clear still has to
/// travel as the user's clear, which is exactly what last-write-wins does once
/// the cleared row is offered, and a row that comes back from the recycle bin
/// has to come back offered. The one exception is a **restore** that leaves a
/// covered row factory-shaped: the restored state says "no config for this key",
/// which is the archive's statement rather than a user write, so the key is
/// dropped and the row is withheld again ([remove]). Keeping the key costs one
/// string and decides nothing on its own: coverage ([coveredKindWires]) is what
/// decides whether the fact is consulted at all.
final class BusinessWrittenKeys {
  BusinessWrittenKeys(this._database);

  /// The `chat_storage_meta_rows` key holding the JSON list.
  static const storageKey = 'business_user_written_keys_v1';

  /// The kinds whose rows are offered only once a user write recorded them.
  ///
  /// Enrolling a second kind means adding its wire name here and recording its
  /// write sites: the row filter in `BusinessRepository` (manifest, id list and
  /// fetch read), the hello announcement and the apply-side recorder all read
  /// this one set, so nothing else has to be replumbed.
  ///
  /// Enrolling a kind also enrols its **history**: the one-time seed
  /// ([BusinessRepository.seedUserWrittenKeys]) records every existing row of a
  /// covered kind that carries content, so on the upgrade that adds the kind
  /// every such row becomes "user-written" — offered to a peer — without the
  /// user touching it. That is the intended reading for a kind whose existing
  /// rows are user content, and the reason a kind whose factory rows carry
  /// content (rather than a recognisable placeholder) needs a filter of its own
  /// before it may be covered.
  static final Set<String> coveredKindWires = <String>{
    BusinessEntityKind.provider.wireName,
  };

  /// Whether [kindWire]'s rows are offered only after a user write.
  static bool covers(String kindWire) => coveredKindWires.contains(kindWire);

  /// Whether [payload] is the router's factory placeholder rather than content.
  ///
  /// A provider key that has an order but no config is stored as
  /// `{"enabled":"__kelivo_provider_order_only__"}` so the row can carry the
  /// order without pretending to be a config. It is the one payload that is
  /// *known* to be factory state, which is what a restore or a legacy migration
  /// uses to tell "the archive carried this provider" from "the order named it".
  static bool isFactoryRow(BusinessEntityKind kind, String payload) =>
      kind == BusinessEntityKind.provider &&
      BusinessSettingsRouter.isProviderOrderOnlyPayload(payload);

  final AppDatabase _database;

  /// Every recorded key, as `syncBusinessKey` strings. An unreadable value reads
  /// as "nothing recorded", which withholds every covered row rather than
  /// offering factory state — the failure the set exists to prevent.
  Future<Set<String>> read() async {
    final row = await _database
        .customSelect(
          'SELECT value FROM chat_storage_meta_rows WHERE key = ?;',
          variables: <Variable<Object>>[const Variable<String>(storageKey)],
          readsFrom: {_database.chatStorageMetaRows},
        )
        .getSingleOrNull();
    if (row == null) return const <String>{};
    final raw = row.read<String>('value');
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      debugPrint('business written keys: unreadable value, holding everything');
      return const <String>{};
    }
    if (decoded is! List) return const <String>{};
    return <String>{
      for (final key in decoded)
        if (key is String && key.isNotEmpty) key,
    };
  }

  /// Adds [keys] to the set. Idempotent, and safe to call while a caller's own
  /// transaction is open: the read and the write below are one transaction.
  Future<void> add(Iterable<String> keys) async {
    final incoming = <String>{
      for (final key in keys)
        if (key.isNotEmpty) key,
    };
    if (incoming.isEmpty) return;
    await _database.transaction(() async {
      final merged = <String>{...await read(), ...incoming}.toList()..sort();
      await _database.customStatement(
        'INSERT INTO chat_storage_meta_rows (key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value;',
        <Object?>[storageKey, jsonEncode(merged)],
      );
    });
  }

  /// Drops [keys] from the set.
  ///
  /// Called only by a restore that leaves a covered row factory-shaped: the
  /// archive carried no config for the key, so the restored state is not a user
  /// write (see the class doc). A user's clear does not come through here — the
  /// clear keeps its key, which is what makes the cleared row compete.
  Future<void> remove(Iterable<String> keys) async {
    final outgoing = <String>{
      for (final key in keys)
        if (key.isNotEmpty) key,
    };
    if (outgoing.isEmpty) return;
    await _database.transaction(() async {
      final current = await read();
      final next = current.difference(outgoing);
      if (next.length == current.length) return;
      final sorted = next.toList()..sort();
      await _database.customStatement(
        'INSERT INTO chat_storage_meta_rows (key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value;',
        <Object?>[storageKey, jsonEncode(sorted)],
      );
    });
  }
}
