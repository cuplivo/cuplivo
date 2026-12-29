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

/// Asks for install consent that a blanket full-access grant cannot replace.
///
/// `plugin_install` never goes through `ToolCallPermission.authorize`, where the
/// conversation-wide full-access shortcut lives, so the request is made with
/// `allowFullAccess: false`: `approveConversationTools` skips it, the card stays
/// up, and only an explicit approve or deny answers it.
Future<ToolApprovalResult> requestPluginInstallApproval({
  required ToolApprovalService approvals,
  required String toolCallId,
  required Map<String, dynamic> arguments,
  String? conversationId,
  String? assistantId,
}) {
  return approvals.requestApproval(
    toolCallId: toolCallId,
    toolName: PluginCreatorToolNames.install,
    allowFullAccess: false,
    arguments: arguments,
    conversationId: conversationId,
    assistantId: assistantId,
  );
}
