import 'dart:convert';

import '../../database/business_preferences.dart';

/// Asks the conversation's permission layer one question.
typedef PluginApprovalRequest =
    Future<void> Function({
      required bool needed,
      required Map<String, dynamic> arguments,
    });

/// Per-tool "ask me first" for plugin tools, stored as one preference map.
///
/// The model is MCP's: approval belongs to the tool, not to the plugin and not
/// to the conversation, and `false` is the default because a plugin tool already
/// passes the conversation's permission mode — this is one extra question on top
/// of it, not a second gate.
///
/// The value is `{pluginId: {toolName: true}}`; absence means off, so turning a
/// tool back off removes its entry rather than storing `false`. The key has a
/// row in `BusinessKeyRegistry.rules`, which is what makes it travel with the
/// plugin folder and what lets the writer scan see it.
class PluginToolApproval {
  PluginToolApproval(this.preferences);

  static const String preferenceKey = 'plugin_tool_approval_v1';

  final BusinessPreferences preferences;

  /// Whether this plugin tool asks before it runs. Default: no.
  bool needsApproval(String pluginId, String toolName) {
    final tools = _read()[pluginId];
    return tools is Map && tools[toolName] == true;
  }

  Future<void> setNeedsApproval(
    String pluginId,
    String toolName,
    bool value,
  ) async {
    await preferences.load();
    final all = _read();
    final tools = Map<String, Object?>.from(
      all[pluginId] is Map
          ? (all[pluginId]! as Map).map(
              (key, value) => MapEntry(key.toString(), value),
            )
          : const <String, Object?>{},
    );
    if (value) {
      tools[toolName] = true;
    } else {
      tools.remove(toolName);
    }
    if (tools.isEmpty) {
      all.remove(pluginId);
    } else {
      all[pluginId] = tools;
    }
    if (all.isEmpty) {
      await preferences.remove(preferenceKey);
      return;
    }
    await preferences.setString(preferenceKey, jsonEncode(all));
  }

  /// The one place the two-stage question is decided.
  ///
  /// Same shape as MCP: ask with the switch as it stands, then re-read it once,
  /// because the switch can be turned on while the first answer is pending —
  /// and that turn must still be approved. A full-access conversation answers
  /// the first question itself, so it is asked exactly once. One implementation,
  /// because a second copy of this rule is how "approval" starts meaning two
  /// things.
  Future<void> authorizeOnce({
    required String pluginId,
    required String toolName,
    required Map<String, dynamic> arguments,
    required PluginApprovalRequest authorize,
  }) async {
    final needed = needsApproval(pluginId, toolName);
    await authorize(needed: needed, arguments: arguments);
    if (!needed && needsApproval(pluginId, toolName)) {
      await authorize(needed: true, arguments: arguments);
    }
  }

  /// The whole map. A corrupt blob reads as empty, which is the same answer as
  /// "never configured" (off): failing to parse must not turn every plugin tool
  /// into an approval card.
  Map<String, Object?> _read() {
    final raw = preferences.getString(preferenceKey);
    if (raw == null || raw.isEmpty) return <String, Object?>{};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map
          ? Map<String, Object?>.from(decoded)
          : <String, Object?>{};
    } on FormatException {
      return <String, Object?>{};
    }
  }
}
