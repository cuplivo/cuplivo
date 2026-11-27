import '../models/backup_scope.dart';
import 'business_data.dart';
import 'business_settings_router.dart';

/// Assigns each portable business key to exactly one backup category.
final class BackupContentFilter {
  BackupContentFilter._();

  static BackupCategory categoryForKey(String key) {
    if (key == 'environment_variables_v1') {
      return BackupCategory.environmentVariables;
    }
    if (key == 'assistants_v1' ||
        key == 'current_assistant_id_v1' ||
        key == 'orphaned_conversations_assistant_id_v1' ||
        key.startsWith('assistant_tag')) {
      return BackupCategory.assistants;
    }
    if (key.startsWith('provider') ||
        key == 'selected_model_v1' ||
        key == 'pinned_models_v1' ||
        key == BusinessKeyRegistry.subagentModelsKey ||
        key == BusinessKeyRegistry.modelSelectorCollapsedGroupsKey ||
        key == 'reasoning_choice_by_model_v1') {
      return BackupCategory.providers;
    }
    if (key.startsWith('mcp_')) return BackupCategory.mcp;
    if (key.startsWith('world_books_')) return BackupCategory.worldBooks;
    if (key == 'assistant_memories_v1' ||
        key.startsWith('memory_') ||
        key == 'user_profile_fields_v1') {
      return BackupCategory.memories;
    }
    // A group chat is chat structure, not an assistant: it rides with the
    // conversations it owns, so restoring a backup that has the chats but not
    // the groups would leave every group conversation read-only.
    if (key.startsWith('group_chats_')) return BackupCategory.chats;
    if (key.startsWith('skills_')) return BackupCategory.skills;
    if (key.startsWith('workspaces_')) return BackupCategory.workspaces;
    if (key.startsWith('quick_phrases_')) return BackupCategory.quickPhrases;
    if (key.startsWith('instruction_injection')) {
      return BackupCategory.instructions;
    }
    // The compression library is a prompt library: a template is what the
    // summariser is told, and a recipe is that template with the settings it was
    // saved under. That makes the category broader than the one feature that
    // named it, so its label names the material ("Prompt library") rather than
    // Instruction Injection — a toggle that reads as one feature while restoring
    // two is how a user overwrites a library they did not know it carried.
    // Exact keys, not a `compression_` prefix — `compression_
    // defaults_v1` is a preference and keeps its own category.
    if (key == 'compression_templates_v1' || key == 'compression_recipes_v1') {
      return BackupCategory.instructions;
    }
    if (key.startsWith('search_')) return BackupCategory.searchServices;
    if (key.startsWith('tts_') || key.startsWith('asr_')) {
      return BackupCategory.speechServices;
    }
    return BackupCategory.settings;
  }

  static Map<String, T> select<T>(Map<String, T> values, BackupScope scope) => {
    for (final entry in values.entries)
      if (scope.includes(categoryForKey(entry.key))) entry.key: entry.value,
  };

  static BusinessSnapshot selectSnapshot(
    BusinessSnapshot snapshot,
    BackupScope scope,
  ) => BusinessSnapshot(
    entities: {
      for (final entry in snapshot.entities.entries)
        if (scope.includes(categoryForKey(entry.key.sourceKey)))
          entry.key: entry.value,
    },
    preferences: select(snapshot.preferences, scope),
  );

  /// The archive's answer for every business kind: its own rows where the
  /// archive speaks, the target's rows where it does not.
  ///
  /// [keepLocal] names the kinds the caller knows this archive cannot speak
  /// about even though its settings half is otherwise authoritative — a kind
  /// whose carrier moved after the archive was written. Those keep the rows
  /// already there instead of the empty list a missing key routes to.
  static BusinessSnapshot preserveUnselected(
    BusinessSnapshot incoming,
    BusinessSnapshot local,
    BackupScope scope, {
    Set<BusinessEntityKind> keepLocal = const {},
  }) => BusinessSnapshot(
    entities: {
      for (final kind in BusinessEntityKind.values)
        kind:
            scope.includes(categoryForKey(kind.sourceKey)) &&
                !keepLocal.contains(kind)
            ? incoming.entities[kind]!
            : local.entities[kind]!,
    },
    preferences: {
      ...select(incoming.preferences, scope),
      for (final entry in local.preferences.entries)
        if (!scope.includes(categoryForKey(entry.key))) entry.key: entry.value,
    },
  );
}
