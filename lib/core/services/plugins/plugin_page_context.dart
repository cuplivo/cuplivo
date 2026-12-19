import 'package:flutter/foundation.dart';

/// The read-only context a plugin page gets from `cuplivo.context()`.
///
/// `conversationTitle` is a label, not chat content. `params` is the tool
/// result's structured JSON, passed through verbatim: the host does not trim,
/// recompute or add display values.
///
/// [callId] is the call this page answers. A page never sends it back: the host
/// knows it, so `cuplivo.reply` resolves the waiting call from here and a page
/// cannot name a call it was not opened for (round A11g).
@immutable
class PluginPageContext {
  const PluginPageContext({
    required this.conversationId,
    required this.conversationTitle,
    required this.callId,
    required this.messageIndex,
    required this.params,
    required this.locale,
  });

  final String conversationId;
  final String conversationTitle;

  /// The tool call this page belongs to, when it has one.
  final String? callId;

  /// 1-based index in the conversation's message list, or null when the host
  /// cannot resolve it. Never invented.
  final int? messageIndex;

  final Map<String, Object?> params;
  final String locale;

  Map<String, Object?> toJson() => {
    'conversationId': conversationId,
    'conversationTitle': conversationTitle,
    'callId': callId,
    'anchor': {if (messageIndex != null) 'messageIndex': messageIndex},
    'params': params,
    'locale': locale,
  };
}
