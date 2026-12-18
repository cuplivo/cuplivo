import '../../../core/services/plugins/plugin_drafts.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../home/services/tool_approval_service.dart';
import 'plugin_creator_tools.dart';

/// What the install card is allowed to show.
///
/// Built only from parsed manifest facts — never from author text. The same rule
/// as the U2 consent card: the user consents to capabilities the app can name,
/// not to a description the model wrote.
Map<String, dynamic> pluginInstallArguments({
  required PluginDraft draft,
  required PluginManifest manifest,
  required String locale,
  String? replacesVersion,
}) => <String, dynamic>{
  'draftId': draft.id,
  'id': manifest.id,
  'name': manifest.displayName(locale),
  'version': manifest.version,
  'capabilities': manifest.capabilities.toList()..sort(),
  'modelRoles': [for (final role in manifest.modelRoles) role.title(locale)],
  'httpAllow': manifest.httpAllow,
  if (replacesVersion != null) 'replaces': replacesVersion,
};

/// Asks for install approval and treats a blanket grant as "not an answer".
///
/// `ToolApprovalService.approveConversationTools` releases every pending request
/// with `byFullAccess: true` when the user switches the conversation to full
/// access. That consent is for the chat, not for this plugin, so the request is
/// made again and the card is shown. `plugin_install` never goes through
/// `ToolCallPermission.authorize`, which is where the conversation-wide shortcut
/// lives.
Future<ToolApprovalResult> requestPluginInstallApproval({
  required ToolApprovalService approvals,
  required String toolCallId,
  required Map<String, dynamic> arguments,
  String? conversationId,
  String? assistantId,
}) async {
  for (var attempt = 0; attempt < 3; attempt++) {
    final result = await approvals.requestApproval(
      toolCallId: toolCallId,
      toolName: PluginCreatorToolNames.install,
      arguments: arguments,
      conversationId: conversationId,
      assistantId: assistantId,
    );
    if (!result.approved) return result;
    if (!result.byFullAccess) return result;
  }
  return ToolApprovalResult.denied('plugin install needs its own approval');
}
