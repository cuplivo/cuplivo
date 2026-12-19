import 'dart:io';

import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_settings_router.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pins the registry, the single authority for what LAN sync carries (ADR-0003
/// decision 6). `business_settings_router.dart` holds the table; this file is the
/// contract a change to it has to meet, because a key that never syncs produces
/// no error and no warning — only a new device missing a setting.
void main() {
  const rules = BusinessKeyRegistry.rules;

  Iterable<String> keysWhere(bool Function(KeyRule rule) test) sync* {
    for (final entry in rules.entries) {
      if (test(entry.value)) yield entry.key;
    }
  }

  test('the synced face is pinned', () {
    final synced = keysWhere((rule) => rule.policy == KeyPolicy.synced).toList()
      ..sort();
    expect(synced, <String>[
      'app_locale_v1',
      'asr_selected_service_id_v1',
      'asr_services_v1',
      'assistant_tag_map_v1',
      'auto_compression_mode_v1',
      'avatar_type',
      'avatar_value',
      'backup_reminder_enabled_v1',
      'backup_reminder_interval_days_v1',
      'backup_reminder_minutes_of_day_v1',
      'balance_refresh_interval_v1',
      'balance_refresh_on_reply_v1',
      'chat_bubble_style_overrides_v1',
      'chat_bubble_style_thinking_tool_card_v1',
      'chat_owner_order_v1',
      'compress_generation_thinking_enabled_v1',
      'compress_keep_user_messages_v1',
      'compress_limit_mode_v1',
      'compress_max_chars_v1',
      'compress_model_v1',
      'compress_new_conversation',
      'compress_prompt_v1',
      'compression_defaults_v1',
      'creation_auto_title_v1',
      'creation_composer_v1',
      'custom_theme_selected_v1',
      'custom_themes_v1',
      'group_director_model_v1',
      'image_model_v1',
      'instruction_injections_active_ids_by_assistant_v1',
      'mcp_presentation_v1',
      'memory_extract_prompt_en_v1',
      'memory_extract_prompt_zh_v1',
      'memory_gate_prompt_en_v1',
      'memory_gate_prompt_zh_v1',
      'memory_injection_max_items_v1',
      'memory_legacy_mode_v1',
      'memory_legacy_prompt_en_v1',
      'memory_legacy_prompt_zh_v1',
      'memory_migrate_prompt_en_v1',
      'memory_migrate_prompt_zh_v1',
      'memory_migration_batch_size_v1',
      'memory_model_thinking_enabled_v1',
      'memory_model_v1',
      'memory_profile_distill_prompt_en_v1',
      'memory_profile_distill_prompt_zh_v1',
      'memory_prompt_lang_v1',
      'memory_rules_prompt_en_v1',
      'memory_rules_prompt_zh_v1',
      'memory_smart_add_batch_prompt_en_v1',
      'memory_smart_add_batch_prompt_zh_v1',
      'memory_smart_add_prompt_en_v1',
      'memory_smart_add_prompt_zh_v1',
      'native_compression_v1',
      'ocr_enabled_v1',
      'ocr_generation_thinking_enabled_v1',
      'ocr_model_v1',
      'ocr_prompt_v1',
      'pinned_models_v1',
      'plugin_creator_prompt_v1',
      'plugin_tool_approval_v1',
      'prompt_enhance_model_v1',
      'prompt_enhance_prompt_v1',
      'provider_group_map_v1',
      'provider_quota_remaining_v1',
      'provider_ungrouped_position_v1',
      's3_config_v1',
      'search_common_v1',
      'search_enabled_v1',
      'search_selected_v1',
      'subagent_concurrency',
      'subagent_max_requests',
      'subagent_models_v1',
      'suggestion_generation_enabled_v1',
      'suggestion_generation_thinking_enabled_v1',
      'suggestion_insert_on_tap_only_v1',
      'suggestion_model_v1',
      'suggestion_prompt_v1',
      'summary_generation_thinking_enabled_v1',
      'summary_model_v1',
      'summary_prompt_v1',
      'theme_mode_v1',
      'theme_palette_v1',
      'title_generation_enabled_v1',
      'title_generation_thinking_enabled_v1',
      'title_model_v1',
      'title_on_first_message_v1',
      'title_prompt_v1',
      'tool_schema_overrides_v1',
      'translate_custom_languages_v1',
      'translate_generation_thinking_enabled_v1',
      'translate_model_v1',
      'translate_prompt_v1',
      'translate_target_lang_v1',
      'translate_visible_language_codes_v1',
      'tts_pitch_v1',
      'tts_selected_service_id_v1',
      'tts_speech_rate_v1',
      'use_dynamic_color_v1',
      'user_name',
      'video_model_v1',
      'webdav_config_v1',
      'world_books_active_ids_by_assistant_v1',
      'world_books_grouping_v1',
    ]);
  });

  test('every preference key the app writes has a row', () {
    // The table can only be exhaustive over what the scan can discover, so the
    // scan resolves the one hop it used to miss: a write whose key argument is a
    // getter (`JsonBlobStore.writeAll` writes `setString(storageKey, …)`, which is
    // how desktop_scheduled_tasks_v1 once slipped through).
    final sources = <String, String>{};
    // Sorted: `listSync` returns filesystem order, and the same scan has to give
    // the same answer on every machine — an unsorted walk is what made an
    // earlier version of this test green on Windows and red on Linux CI.
    final paths = [
      for (final entity in Directory('lib').listSync(recursive: true))
        if (entity is File && entity.path.endsWith('.dart'))
          entity.path.replaceAll(r'\', '/'),
    ]..sort();
    for (final path in paths) {
      if (path.contains('/l10n/') || path.endsWith('.g.dart')) continue;
      sources[path] = File(path).readAsStringSync();
    }
    expect(sources, isNotEmpty, reason: 'run this test from the package root');

    final constantPattern = RegExp(
      r"const\s+(?:String\s+)?(\w+)\s*=\s*'([^']+)'",
    );
    final constantsByFile = <String, Map<String, String>>{};
    for (final entry in sources.entries) {
      final local = <String, String>{};
      for (final match in constantPattern.allMatches(entry.value)) {
        local[match.group(1)!] = match.group(2)!;
      }
      constantsByFile[entry.key] = local;
    }

    // `Class.staticConst` — `ScheduledTaskStore.preferenceKey` in `main.dart` —
    // resolves through the class that declares it. A bare name is read from its
    // own file only: `key` is a JS snippet's name in one file and a closure
    // parameter in another, and resolving a bare name across every file made
    // this scan depend on directory listing order — green on Windows, red on
    // Linux CI, where a different file won the lookup (review of #1068).
    // A class header carries modifiers: `abstract final class
    // AttachmentRetention` declares `preferenceKey`, and a pattern that only
    // matched a bare `class` could not attribute it, so the write below
    // appeared in the pinned unresolved list instead of being checked.
    final classHeaderPattern = RegExp(
      r'^(?:abstract\s+|final\s+|base\s+|sealed\s+|interface\s+|mixin\s+)*'
      r'class\s+(\w+)',
      multiLine: true,
    );
    final qualifiedArgumentPattern = RegExp(
      r'^([A-Za-z_]\w*)\.([A-Za-z_]\w*)$',
    );
    final staticConstants = <String, Map<String, String>>{};
    for (final entry in sources.entries) {
      final headers = [
        for (final match in classHeaderPattern.allMatches(entry.value))
          (name: match.group(1)!, at: match.start),
      ];
      if (headers.isEmpty) continue;
      for (final match in constantPattern.allMatches(entry.value)) {
        String? owner;
        for (final header in headers) {
          if (header.at < match.start) owner = header.name;
        }
        if (owner == null) continue;
        (staticConstants[owner] ??= <String, String>{})[match.group(1)!] = match
            .group(2)!;
      }
    }

    // A key can also be an entity's *source key*:
    // `static final String _profileKey = BusinessEntityKind.userProfileField.sourceKey`
    // (`memory_repository.dart`) writes the profile blob through this same store.
    // Resolved from the enum rather than from source, so the scan can name it.
    final entitySourceKeyPattern = RegExp(
      r'(?:static\s+(?:final|const)|final|const)\s+(?:String\s+)?(\w+)\s*=\s*'
      r'BusinessEntityKind\.(\w+)\.sourceKey',
    );
    final entitySourceKeys = {
      for (final kind in BusinessEntityKind.values) kind.name: kind.sourceKey,
    };
    final entityConstantsByFile = <String, Map<String, String>>{};
    for (final entry in sources.entries) {
      final local = <String, String>{};
      for (final match in entitySourceKeyPattern.allMatches(entry.value)) {
        final sourceKey = entitySourceKeys[match.group(2)!];
        if (sourceKey != null) local[match.group(1)!] = sourceKey;
      }
      entityConstantsByFile[entry.key] = local;
    }

    // One-hop getter resolution: `String get storageKey => _itemsKey;` in the
    // subclass file, with `_itemsKey` a constant in that same file.
    final getterPattern = RegExp(
      r"String\s+get\s+(\w+)\s*=>\s*(?:'([^']+)'|(\w+))\s*;",
    );
    final getterKeys = <String, Set<String>>{};
    for (final entry in sources.entries) {
      for (final match in getterPattern.allMatches(entry.value)) {
        final resolved =
            match.group(2) ?? constantsByFile[entry.key]![match.group(3)!];
        if (resolved == null) continue;
        // A getter can also be a *derived* value — `image_context.dart`'s
        // `key => '$messageId|$slot|$imageIndex'` — and treating that as a key
        // made any write whose argument happens to be called `key` look like a
        // writer of it. Only a getter that resolves to something static is one.
        if (resolved.contains(r'$')) continue;
        getterKeys.putIfAbsent(match.group(1)!, () => <String>{}).add(resolved);
      }
    }
    expect(
      getterKeys['storageKey'],
      contains('desktop_scheduled_tasks_v1'),
      reason: 'the getter hop is what makes a JsonBlobStore write visible',
    );

    // This scan is the exhaustive guard, so it does not filter by
    // `BusinessKeyRegistry.appKeyPattern`: that convention is narrower than the
    // app's real vocabulary. `user_name`, `avatar_type` and `avatar_value` are
    // synced and version-less, `auto_retry_options` was backed up and
    // version-less, and a scan that reads only `_vN` names cannot see any of
    // them — which is how the last one stayed outside the table while both
    // guards reported it clean (review of #1068). The debug assert in
    // `BusinessPreferences.setMany` keeps the narrower pattern on purpose: at
    // runtime it cannot tell an app key from a plugin's, so it must fail closed
    // for anything it does not recognise. Exhaustiveness is this test's job.
    //
    // The argument is not always one name: `setChatInputBackgroundOpacity`
    // writes `setDouble(brightness == Brightness.dark ? keyA : keyB, v)`, and a
    // one-name capture missed both keys until the debug assert fired on them in
    // CI. Every token of the argument is resolved instead, `'${_prefix}name'` is
    // expanded from the const the interpolation names (`desktop_side_panel_*`
    // writes five keys that way), and an argument nothing can resolve is a
    // failure rather than a silent pass.
    final writePattern = RegExp(
      r"[A-Za-z_][\w.]*\s*\.\s*"
      r'(?:setBool|setInt|setDouble|setString|setStringList)'
      r"\(\s*([^,()]+?)\s*,",
    );
    final tokenPattern = RegExp(r"'([^']*)'|([A-Za-z_]\w*)");
    final written = <String, String>{};
    final unresolved = <String>{};
    for (final entry in sources.entries) {
      final fileConstants = constantsByFile[entry.key]!;
      for (final match in writePattern.allMatches(entry.value)) {
        final argument = match.group(1)!;
        final candidates = <String>[];
        final qualified = qualifiedArgumentPattern.firstMatch(argument);
        if (qualified != null) {
          final staticValue =
              staticConstants[qualified.group(1)!]?[qualified.group(2)!];
          if (staticValue != null) candidates.add(staticValue);
        }
        for (final token in tokenPattern.allMatches(argument)) {
          final literal = token.group(1);
          if (literal != null) {
            final expanded = _expandInterpolations(literal, fileConstants);
            if (expanded != null) candidates.add(expanded);
            continue;
          }
          final name = token.group(2)!;
          final local = fileConstants[name];
          if (local != null) candidates.add(local);
          final entitySourceKey = entityConstantsByFile[entry.key]?[name];
          if (entitySourceKey != null) candidates.add(entitySourceKey);
          final viaGetter = getterKeys[name];
          if (viaGetter != null) candidates.addAll(viaGetter);
        }
        if (candidates.isEmpty) {
          // Every write the scan cannot name is listed, not skipped: an
          // identifier here is a parameter or a value the caller supplies, and
          // the list below pins the ones that exist so a new one is looked at.
          unresolved.add('$argument (${entry.key})');
        }
        for (final key in candidates) {
          written.putIfAbsent(key, () => entry.key);
        }
      }
    }

    // A scan that quietly matched nothing would guard nothing, so pin a floor and
    // a few keys the app certainly writes — including one only the getter hop can
    // see.
    expect(written.length, greaterThan(150));
    expect(
      written.keys,
      containsAll(<String>[
        'theme_mode_v1',
        'assistants_v1',
        'memory_model_v1',
        'custom_themes_v1',
        'local_snapshot_enabled_v1',
        'desktop_scheduled_tasks_v1',
        // One key per shape the filter used to hide: version-less AND backed up
        // (`auto_retry_options`, the one that was missing from the table), and
        // built by interpolation (`'${_prefix}open_v1'`), which the scan now
        // expands from the const it names.
        'auto_retry_options',
        'desktop_side_panel_open_v1',
      ]),
    );

    // Pinned, not ignored: a write whose key argument the scan cannot name is
    // listed so a new one is seen. Each entry's key is accounted for elsewhere:
    //
    // - `_setDate(key, …)` in the backup reminder is called with
    //   `backup_reminder_enabled_at_v1` / `backup_reminder_last_backup_at_v1`,
    //   both rows in the table;
    // - `prefs.setInt(key, …)` in `main.dart` is `SharedPreferences`, not the
    //   business store: its key is `restore_archive_prune_cold_starts_v1`, which
    //   never travels anywhere;
    // - `_groupingKey` in the world-book store is the alias that store keeps for
    //   `WorldBookGrouping.preferenceKey`; the row is `world_books_grouping_v1`,
    //   which the table carries (and which sync needed to carry it);
    // - `slot.settingKey` in the settings provider is the write helper's record
    //   field, so the scan sees a field read rather than a literal; the two keys
    //   it is built with, `display_use_legacy_details_block_style_v1` and
    //   `display_chat_math_font_v1`, are rows too.
    expect(unresolved.toList()..sort(), <String>[
      // A qualified enum constant, not a class constant: the scan cannot name
      // it, but the key is `backup_encryption_algorithm_v1`, which has a row.
      'BackupEncryptionAlgorithm.preferenceKey (lib/core/providers/settings_provider.dart)',
      '_groupingKey (lib/core/services/world_book_store.dart)',
      'key (lib/core/providers/backup_reminder_provider.dart)',
      // The app-control receipt key is read through a local, but the write is
      // `BusinessKeyRegistry.appControlReceiptKey`, which has a row and is
      // platform-only.
      'key (lib/core/providers/settings_provider.dart)',
      'key (lib/main.dart)',
      'slot.settingKey (lib/core/providers/settings_provider.dart)',
    ]);

    final unclassified = [
      for (final key in written.keys)
        if (!_isClassified(key)) '$key (${written[key]})',
    ]..sort();
    expect(
      unclassified,
      isEmpty,
      reason:
          'A key written to the preference store must have a row in '
          'BusinessKeyRegistry.rules: anything else is fail-closed and never '
          'syncs (ADR-0003 decision 6), which is how the memory model, the '
          'compress extras, the whole local-snapshot family and four '
          'organization keys (#1054, #1062) silently stayed behind.',
    );
  });
}

bool _isClassified(String key) =>
    BusinessKeyRegistry.ruleFor(key) != null ||
    BusinessKeyRegistry.entityKindFor(key) != null ||
    BusinessKeyRegistry.isProviderOrder(key) ||
    BusinessKeyRegistry.isPlatformOnly(key);

/// A key literal with its same-file `'${name}'` interpolations substituted, or
/// null when the argument is built at runtime.
///
/// `desktop_side_panel_controller.dart` writes five keys as
/// `'${_prefix}open_v1'`, where `_prefix` is a `static const` in the same file.
/// Reading the literal verbatim yields `${_prefix}open_v1`, which is not a key
/// and matches no pattern, so the whole family used to be skipped in silence.
/// Anything still carrying a `$` after the substitution is dynamic — a value, or
/// a key no scan can name — and is reported separately rather than dropped.
String? _expandInterpolations(
  String literal,
  Map<String, String> fileConstants,
) {
  if (!literal.contains(r'$')) return literal;
  const unreadable = '\u0000';
  final replaced = literal.replaceAllMapped(
    RegExp(r'\$\{(\w+)\}'),
    (match) => fileConstants[match.group(1)!] ?? unreadable,
  );
  return replaced.contains(r'$') || replaced.contains(unreadable)
      ? null
      : replaced;
}
