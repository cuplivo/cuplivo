import 'dart:convert';
import 'dart:io';

/// Where a plugin's model role gets its model from.
///
/// The plugin names a purpose; this is the user's answer to "which model pays
/// for it". Resolution happens at call time, never at binding time, so
/// "follow the chat model" keeps following when that model changes.
enum PluginModelSource {
  /// Whatever the chat model is right now.
  chat,

  /// Whatever one of the app's task models is — the same value the task itself
  /// would use, including its fallback to the chat model when unset.
  task,

  /// One specific provider and model.
  specific,

  /// The user does not want this plugin to spend a model.
  off,
}

class PluginModelBinding {
  const PluginModelBinding({
    required this.source,
    this.task,
    this.provider,
    this.modelId,
  });

  const PluginModelBinding.chat()
    : source = PluginModelSource.chat,
      task = null,
      provider = null,
      modelId = null;

  const PluginModelBinding.off()
    : source = PluginModelSource.off,
      task = null,
      provider = null,
      modelId = null;

  const PluginModelBinding.task(String this.task)
    : source = PluginModelSource.task,
      provider = null,
      modelId = null;

  const PluginModelBinding.specific(String this.provider, String this.modelId)
    : source = PluginModelSource.specific,
      task = null;

  final PluginModelSource source;

  /// One of the app's task names, for [PluginModelSource.task].
  final String? task;
  final String? provider;
  final String? modelId;

  /// `chat`, `off`, `task:<name>`, or `<provider>::<model>`.
  String encode() => switch (source) {
    PluginModelSource.chat => 'chat',
    PluginModelSource.off => 'off',
    PluginModelSource.task => 'task:${task ?? 'translate'}',
    PluginModelSource.specific => '$provider::$modelId',
  };

  static PluginModelBinding? decode(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    if (raw == 'chat') return const PluginModelBinding.chat();
    if (raw == 'off') return const PluginModelBinding.off();
    if (raw.startsWith('task:')) {
      final task = raw.substring(5);
      if (task.isEmpty) return null;
      return PluginModelBinding.task(task);
    }
    final split = raw.indexOf('::');
    if (split <= 0 || split + 2 >= raw.length) return null;
    return PluginModelBinding.specific(
      raw.substring(0, split),
      raw.substring(split + 2),
    );
  }
}

/// The per-plugin, per-role bindings, in one small device-local file.
///
/// Not a preference key: `BusinessKeyRegistry` is a table of *static* keys, and
/// this is a `plugin × role` matrix nobody can enumerate up front. Not plugin
/// data either — the plugin must not be able to read or rewrite which model
/// pays for it. `<appData>/plugin-models.json` is the small honest place: it is
/// this device's answer, so it never syncs and never enters an archive.
class PluginModelBindings {
  PluginModelBindings(this.file);

  final File file;

  static const String fileName = 'plugin-models.json';

  Future<Map<String, Map<String, PluginModelBinding>>> read() async {
    if (!await file.exists()) return const {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const {};
      final out = <String, Map<String, PluginModelBinding>>{};
      for (final entry in decoded.entries) {
        final roles = entry.value;
        if (roles is! Map) continue;
        final binding = <String, PluginModelBinding>{};
        for (final role in roles.entries) {
          final parsed = PluginModelBinding.decode(role.value);
          if (parsed != null) binding[role.key.toString()] = parsed;
        }
        if (binding.isNotEmpty) out[entry.key.toString()] = binding;
      }
      return out;
    } on FormatException {
      // A corrupt file means "nothing is bound", not a broken app: every role
      // then falls back to the chat model, which is the default anyway.
      return const {};
    }
  }

  Future<PluginModelBinding?> get(String pluginId, String roleId) async =>
      (await read())[pluginId]?[roleId];

  Future<void> set(
    String pluginId,
    String roleId,
    PluginModelBinding binding,
  ) async {
    final all = Map<String, Map<String, PluginModelBinding>>.from(await read());
    final roles = Map<String, PluginModelBinding>.from(
      all[pluginId] ?? const <String, PluginModelBinding>{},
    );
    roles[roleId] = binding;
    all[pluginId] = roles;
    await _write(all);
  }

  Future<void> remove(String pluginId) async {
    final all = Map<String, Map<String, PluginModelBinding>>.from(await read());
    if (all.remove(pluginId) == null) return;
    await _write(all);
  }

  Future<void> _write(Map<String, Map<String, PluginModelBinding>> all) async {
    final encoded = <String, Map<String, String>>{
      for (final entry in all.entries)
        entry.key: {
          for (final role in entry.value.entries) role.key: role.value.encode(),
        },
    };
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(encoded));
    await temp.rename(file.path);
  }
}
