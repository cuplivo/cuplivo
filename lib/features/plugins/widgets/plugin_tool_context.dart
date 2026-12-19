import 'dart:convert';

import '../../../core/models/chat_message.dart';
import '../../../core/models/message_part.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';

/// The 1-based message index containing [callId], or null when the tool call is
/// not in the loaded message list. The host never invents a number here.
int? pluginMessageIndexForCall(List<ChatMessage> messages, String callId) {
  for (var i = 0; i < messages.length; i++) {
    for (final part in messages[i].parts) {
      if (part is! ToolCallPart) continue;
      try {
        final decoded = jsonDecode(part.payloadJson);
        if (decoded is Map && decoded['id']?.toString() == callId) {
          return i + 1;
        }
      } on FormatException {
        // A malformed older call cannot own this id.
      }
    }
  }
  return null;
}

/// The tool result's structured payload, verbatim. A non-object result yields
/// an empty map; the host does not shape or invent fields.
Map<String, Object?> pluginParamsFromResult(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const <String, Object?>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, Object?>.from(decoded);
  } on FormatException {
    // Leave params empty rather than showing a partial object.
  }
  return const <String, Object?>{};
}

/// Which message (or call) a plugin page is anchored to, in the app's language.
///
/// It becomes half of the side-panel tab's title, so it is a translated string:
/// the literals this returned used to read Chinese on every locale.
String pluginAnchorLabel(AppLocalizations l10n, int? messageIndex) =>
    messageIndex == null
    ? l10n.pluginAnchorCall
    : l10n.pluginAnchorMessage(messageIndex);

/// The one-line title a plugin tool's step shows.
///
/// It is the title the plugin declared for the call (`tools[i].card.title`), or
/// the tool's own name (`board`) — never the model-facing function id
/// (`plg__cpl_othello__board`), which is an address, not a label.
String pluginToolTitle(PluginProvider? provider, String functionName) {
  final match = provider?.toolForFunction(functionName);
  final declared = match?.tool.card?.title.trim() ?? '';
  if (declared.isNotEmpty) return declared;
  final name = match?.tool.name.trim() ?? '';
  return name.isEmpty ? functionName : name;
}

/// How a plugin tool's argument is labelled: the schema's
/// `parameters.properties[key].title` when the plugin declared one, else the
/// key. The host does not capitalise, translate or otherwise dress it up.
String pluginParameterLabel(
  PluginProvider? provider,
  String functionName,
  String key,
) {
  final parameters = provider?.toolForFunction(functionName)?.tool.parameters;
  final properties = parameters?['properties'];
  if (properties is Map) {
    final spec = properties[key];
    if (spec is Map) {
      final title = spec['title'];
      if (title is String && title.trim().isNotEmpty) return title.trim();
    }
  }
  return key;
}
