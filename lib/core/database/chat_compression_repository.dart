part of 'chat_database_repository.dart';

extension ChatCompressionRepository on ChatDatabaseRepository {
  /// A conversation's compression settings as stored in [schema], with the
  /// global defaults folded underneath and the conversation's overrides on top.
  ///
  /// The `compression_defaults_v1` row is a read-time default since #1152 — a
  /// fresh install no longer writes it — so an absent row is derived from the
  /// legacy keys here, the same value `SettingsProvider` serves
  /// ([CompressionConfig.legacyDefault]). Without that derivation this reader
  /// (the snapshot merge) would see `const CompressionConfig()` instead of the
  /// prompt/turns/model the source device actually ran with.
  Future<Map<String, dynamic>> compressionSettingsFrom(
    String schema,
    String id,
  ) async {
    if (schema != 'main' && schema != 'merge_source') {
      throw ArgumentError('schema');
    }
    final row = await _db
        .customSelect(
          'SELECT payload FROM $schema.extension_entity_rows WHERE kind=? AND id=?',
          variables: [
            Variable<String>(CompressionConfig.conversationKind),
            Variable<String>(id),
          ],
        )
        .getSingleOrNull();
    final defaultsRow = await _db
        .customSelect(
          'SELECT value FROM $schema.preference_rows WHERE key=?',
          variables: [const Variable<String>('compression_defaults_v1')],
        )
        .getSingleOrNull();
    dynamic defaults = defaultsRow == null
        ? null
        : jsonDecode(defaultsRow.read<String>('value'));
    if (defaults is String) defaults = jsonDecode(defaults);
    final defaultValues = defaults is Map
        ? defaults.cast<String, dynamic>()
        : (await _legacyCompressionDefaults(schema)).toJson();
    return {
      ...const CompressionConfig().toJson(),
      ...defaultValues,
      if (row != null)
        ...Map<String, dynamic>.from(
          jsonDecode(row.read<String>('payload')) as Map,
        ),
    };
  }

  /// The defaults a device that never saved a `compression_defaults_v1` row
  /// serves, read from the legacy keys in [schema].
  Future<CompressionConfig> _legacyCompressionDefaults(String schema) async {
    final rows = await _db
        .customSelect(
          'SELECT key, value FROM $schema.preference_rows '
          "WHERE key IN ('compress_prompt_v1', "
          "'compress_keep_user_messages_v1', 'compress_model_v1');",
        )
        .get();
    String? prompt;
    int? keepRecentUserTurns;
    String? providerId;
    String? modelId;
    for (final row in rows) {
      final value = jsonDecode(row.read<String>('value'));
      switch (row.read<String>('key')) {
        case 'compress_prompt_v1':
          if (value is String) prompt = value;
        case 'compress_keep_user_messages_v1':
          if (value is int) keepRecentUserTurns = value;
        case 'compress_model_v1':
          if (value is String && value.contains('::')) {
            final parts = value.split('::');
            if (parts.length >= 2) {
              providerId = parts[0];
              modelId = parts.sublist(1).join('::');
            }
          }
      }
    }
    return CompressionConfig.legacyDefault(
      prompt: prompt,
      keepRecentUserTurns: keepRecentUserTurns,
      providerId: providerId,
      modelId: modelId,
    );
  }

  Future<Map<String, String>> _importCompressionLibrary() async {
    final ids = <String, String>{};
    final rows = await _db
        .customSelect(
          'SELECT id,payload FROM merge_source.extension_entity_rows WHERE kind=?',
          variables: [const Variable<String>(CompressionTemplate.entityKind)],
        )
        .get();
    for (final row in rows) {
      final raw = row.read<String>('payload');
      final id = _deterministicMergeId(
        'compression-template',
        row.read<String>('id'),
        raw,
      );
      ids[row.read<String>('id')] = id;
      final template = CompressionTemplate.fromJson({
        ...Map<String, dynamic>.from(jsonDecode(raw) as Map),
        'id': id,
      });
      await compression.saveTemplate(template);
    }
    final recipes = await _db
        .customSelect(
          'SELECT id,payload FROM merge_source.extension_entity_rows WHERE kind=?',
          variables: [const Variable<String>(CompressionRecipe.entityKind)],
        )
        .get();
    for (final row in recipes) {
      final raw = row.read<String>('payload');
      final recipe = CompressionRecipe.fromJson(
        Map<String, dynamic>.from(jsonDecode(raw) as Map),
      );
      final template = CompressionTemplate.fromJson({
        ...recipe.template.toJson(),
        'id': ids[recipe.template.id] ?? recipe.template.id,
      });
      await compression.saveRecipe(
        CompressionRecipe(
          id: _deterministicMergeId(
            'compression-recipe',
            row.read<String>('id'),
            raw,
          ),
          name: recipe.name,
          template: template,
          focus: recipe.focus,
          settings: recipe.settings.withOverrides({
            'templateId': template.id,
            'mode': 'off',
          }),
        ),
      );
    }
    return ids;
  }

  Future<Object> _compressionFingerprint(String schema, String id) async {
    final settings = await compressionSettingsFrom(schema, id);
    // External imports always turn automation off and remap custom template IDs.
    // Compare the template contents, not transport identities or automation mode.
    settings.remove('mode');
    final template = settings.remove('templateId');
    final row = await _db
        .customSelect(
          'SELECT payload FROM $schema.extension_entity_rows WHERE kind=? AND id=?',
          variables: [
            const Variable<String>(CompressionTemplate.entityKind),
            Variable<String>(template as String),
          ],
        )
        .getSingleOrNull();
    settings['template'] = row == null
        ? template
        : (Map<String, dynamic>.from(
            jsonDecode(row.read<String>('payload')) as Map,
          )..remove('id'));
    return settings;
  }
}
