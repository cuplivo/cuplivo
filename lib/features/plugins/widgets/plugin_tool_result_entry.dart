import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';
import 'plugin_tool_context.dart';
import 'plugin_tool_page_opener.dart';

/// The one-line entry for a plugin tool that declared a `card`.
///
/// The host only reads the card declaration, lays it out, and binds the open
/// action to this call id. The tool result's own JSON is never recomputed here.
///
/// Whether the row is on screen is the caller's decision: the chat timeline
/// draws it only while the call is still open, where it is the way to the page
/// a `wait` tool is blocked on, and the detail sheet keeps it after the call
/// settles. A plugin that declared no card draws nothing here either way.
class PluginToolResultEntry extends StatelessWidget {
  const PluginToolResultEntry({
    super.key,
    required this.toolName,
    required this.callId,
    required this.conversationId,
    required this.rawResult,
    required this.loading,
  });

  final String toolName;
  final String callId;
  final String conversationId;
  final String? rawResult;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<PluginProvider?>();
    final match = provider?.toolForFunction(toolName);
    final card = match?.tool.card;
    if (card == null) return const SizedBox.shrink();
    final summary = match!.summary;
    final tool = match.tool;
    final l = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    final chat = context.read<ChatService?>();
    final index = pluginMessageIndexForCall(
      chat?.getMessages(conversationId) ?? const [],
      callId,
    );
    // A call that has not answered yet has no result to hand the page; an
    // empty-params refresh for the same call keeps what the page was opened
    // with (`PluginWebClient.prepareInstance`).
    final params = loading
        ? const <String, Object?>{}
        : pluginParamsFromResult(rawResult);
    final pageContext = PluginPageContext(
      conversationId: conversationId,
      conversationTitle: chat?.getConversation(conversationId)?.title ?? '',
      callId: callId,
      messageIndex: index,
      params: params,
      locale: Localizations.localeOf(context).toLanguageTag(),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => _open(
          context,
          provider!,
          summary: summary,
          tool: tool,
          pageContext: pageContext,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
          child: Row(
            children: [
              Icon(Lucide.CornerDownLeft, size: 14, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  card.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                l.pluginCardOpen,
                style: TextStyle(fontSize: 11, color: scheme.primary),
              ),
              const SizedBox(width: 2),
              Icon(Lucide.ChevronRight, size: 15, color: scheme.primary),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _open(
    BuildContext context,
    PluginProvider provider, {
    required PluginSummary summary,
    required PluginToolSpec tool,
    required PluginPageContext pageContext,
  }) => openPluginToolPage(
    context,
    provider,
    summary: summary,
    tool: tool,
    pageContext: pageContext,
  );
}
