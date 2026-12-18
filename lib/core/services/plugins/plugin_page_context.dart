import 'package:flutter/foundation.dart';

/// The read-only context a plugin page gets from `cuplivo.context()`.
///
/// `conversationTitle` is a label, not chat content. `params` is the tool
/// result's structured JSON, passed through verbatim: the host does not trim,
/// recompute or add display values.
///
/// `callId` and `invitation` are the two halves of A11c's contract. The address
/// is the instance — the host already knows which call opened this page, so the
/// page never sends the id back. The evidence is [invitation]
/// (`callId#turn`): the page hands it to `cuplivo.submit`, the host compares it
/// with the turn recorded in the tool result, and a turn that was answered once
/// cannot be answered again.
@immutable
class PluginPageContext {
  const PluginPageContext({
    required this.conversationId,
    required this.conversationTitle,
    required this.callId,
    required this.messageIndex,
    required this.params,
    required this.locale,
    this.invitation = '',
  });

  final String conversationId;
  final String conversationTitle;

  /// The tool call this page belongs to, when it has one.
  final String? callId;

  /// 1-based index in the conversation's message list, or null when the host
  /// cannot resolve it. Never invented.
  final int? messageIndex;

  /// `callId#turn`: the one thing a page may hand back to its own call.
  ///
  /// Empty when the page is not anchored to a tool call (a panel opened from
  /// the plugin list); `cuplivo.submit` is then refused with a readable reason
  /// rather than writing somewhere else.
  final String invitation;

  final Map<String, Object?> params;
  final String locale;

  Map<String, Object?> toJson() => {
    'conversationId': conversationId,
    'conversationTitle': conversationTitle,
    // The address is here so a page can tell which call it is, and the
    // invitation is here because that is the only thing it may send back.
    'callId': callId,
    'invitation': invitation,
    'anchor': {if (messageIndex != null) 'messageIndex': messageIndex},
    'params': params,
    'locale': locale,
  };
}
