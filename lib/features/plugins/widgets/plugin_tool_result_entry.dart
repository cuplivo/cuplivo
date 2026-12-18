import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../../../core/services/plugins/plugin_runtime_pool.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/responsive/screen_type_helper.dart';
import '../../side_panel/desktop_side_panel_controller.dart';
import '../pages/plugin_panel_page.dart';
import '../providers/plugin_provider.dart';
import 'plugin_tool_context.dart';

/// The one-line entry under a plugin tool result that declared a `card`.
///
/// The host only reads the card declaration, lays it out, and binds the open
/// action to this call id. The tool result's own JSON is never recomputed here.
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
    if (card == null || loading) return const SizedBox.shrink();
    final summary = match!.summary;
    final tool = match.tool;
    final l = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    final chat = context.read<ChatService?>();
    final index = pluginMessageIndexForCall(
      chat?.getMessages(conversationId) ?? const [],
      callId,
    );
    final params = pluginParamsFromResult(rawResult);
    // `callId#turn` is what this page may hand back to this call. The turn is
    // the one stamped into the result the card is drawn from, so a page opened
    // from an older result answers the turn that result belongs to.
    final turn = params['pluginTurn'];
    final pageContext = PluginPageContext(
      conversationId: conversationId,
      conversationTitle: chat?.getConversation(conversationId)?.title ?? '',
      callId: callId,
      messageIndex: index,
      params: params,
      locale: Localizations.localeOf(context).toLanguageTag(),
      invitation: '$callId#${turn is num ? turn.toInt() : 0}',
    );
    final anchorLabel = pluginAnchorLabel(index);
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
          anchorLabel: anchorLabel,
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
                l.browserCardOpen,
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
    required String anchorLabel,
  }) async {
    final page = tool.page;
    if (page == null || page.isEmpty) return;
    // One page per conversation (A11d): a second tool call in this conversation
    // opens the same board instead of a second copy of it.
    final key = PluginRuntimeKey.conversation(summary.id, conversationId);
    if (ResponsiveHelper.isDesktop(context)) {
      DesktopSidePanelController.instance.openPluginTab(
        PluginTab(
          pluginId: summary.id,
          instanceId: key.instanceId,
          pluginName: summary.name,
          anchorLabel: anchorLabel,
          page: page,
          params: pageContext.params,
          context: pageContext,
        ),
      );
      return;
    }
    final ready = await provider.preparePageInstance(key, context: pageContext);
    if (!context.mounted || !ready) return;
    await Navigator.of(context).push<void>(
      pluginWorkspaceRoute(
        pluginId: summary.id,
        instanceKey: key,
        title: (tool.card?.title.isNotEmpty ?? false)
            ? tool.card!.title
            : summary.name,
        prepare: () => provider.preparePageInstance(key, context: pageContext),
      ),
    );
  }
}
