import 'dart:convert';

import '../../../core/services/plugins/plugin_drafts.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_renderer.dart';
import '../../home/services/tool_approval_service.dart';
import '../providers/plugin_provider.dart';
import 'plugin_creator_install.dart';
import 'plugin_creator_tools.dart';
import 'plugin_try_text.dart';

/// The four creator tools, as the tool handler calls them.
///
/// Every answer is one model-facing line (JSON for the two file tools, a
/// `status · …` sentence for try and install). Nothing here throws for a
/// plugin-side reason: a broken draft is the model's next instruction, not an
/// exception that ends the turn.
class PluginCreatorService {
  PluginCreatorService({
    required this.provider,
    required this.approvals,
    required this.assistantId,
    required this.conversationId,
    required this.toolCallId,
    required this.locale,
    this.pluginsModelRoot,
  });

  final PluginProvider provider;
  final ToolApprovalService? approvals;
  final String assistantId;
  final String? conversationId;
  final String? toolCallId;
  final String locale;

  /// `/plugins` in the conversation's path vocabulary, or the host path in
  /// native mode. Null only in a test that skips the workspace context.
  final String? pluginsModelRoot;

  /// Answers [name] when it is one of the four, otherwise returns null so the
  /// caller's unknown-tool path decides.
  Future<String?> handle(String name, Map<String, dynamic> args) async {
    if (!PluginCreatorToolNames.all.contains(name)) return null;
    final conversation = conversationId;
    if (conversation == null || conversation.isEmpty) {
      return 'error · plugin tools need a conversation';
    }
    if (!provider.supported) {
      return 'error · this build has no embedded browser, so plugins cannot run';
    }
    try {
      return switch (name) {
        PluginCreatorToolNames.create => await _create(conversation, args),
        PluginCreatorToolNames.write => await _write(conversation, args),
        PluginCreatorToolNames.tryRun => await _try(conversation, args),
        PluginCreatorToolNames.install => await _install(conversation, args),
        _ => null,
      };
    } on PluginDraftException catch (error) {
      return _draftFailure(error);
    } catch (error) {
      return 'error · $error';
    }
  }

  Future<String> _create(
    String conversationId,
    Map<String, dynamic> args,
  ) async {
    final template = '${args['template'] ?? ''}';
    final id = '${args['id'] ?? ''}';
    final name = '${args['name'] ?? ''}';
    if (template != 'footer' && template != 'panel') {
      return 'error · template must be "footer" or "panel"';
    }
    final drafts = await provider.drafts();
    final draft = await drafts.create(
      conversationId: conversationId,
      template: template,
      id: id,
      name: name,
    );
    return jsonEncode(<String, Object?>{
      'draftId': draft.id,
      'id': draft.pluginId,
      'template': draft.template,
      'path': pluginsModelRoot == null
          ? draft.directory.path
          : '$pluginsModelRoot/${PluginDrafts.draftsDirName}/${draft.id}',
      'files': <String>[
        'plugin.json',
        'main.js',
        if (draft.template == 'panel') 'ui/index.html',
      ],
      'next': 'plugin_write',
    });
  }

  Future<String> _write(
    String conversationId,
    Map<String, dynamic> args,
  ) async {
    final draftId = '${args['draftId'] ?? ''}';
    final path = '${args['path'] ?? ''}';
    final content = args['content'];
    if (content is! String) return 'error · content must be a string';
    final drafts = await provider.drafts();
    final draft = await drafts.open(draftId, conversationId: conversationId);
    final written = await drafts.write(draft, path, content);
    return jsonEncode(<String, Object?>{
      'path': written.path,
      'bytes': written.bytes,
      'lines': written.lines,
    });
  }

  Future<String> _try(String conversationId, Map<String, dynamic> args) async {
    final draftId = '${args['draftId'] ?? ''}';
    final slot = '${args['slot'] ?? 'chat.footer'}';
    if (slot != 'chat.footer') {
      return 'error · only the chat.footer slot can be tried';
    }
    final drafts = await provider.drafts();
    final draft = await drafts.open(draftId, conversationId: conversationId);
    final PluginManifest manifest;
    try {
      manifest = await drafts.manifest(draft);
    } on PluginDraftException catch (error) {
      return 'error · plugin.json: ${error.message ?? 'not valid'}';
    }
    final rawInputs = args['inputs'];
    final inputs = rawInputs is Map
        ? rawInputs.map((key, value) => MapEntry('$key', value))
        : const <String, Object?>{};
    final watch = Stopwatch()..start();
    try {
      final source = await provider.tryDraft(
        draft: draft,
        manifest: manifest,
        slot: slot,
        inputs: inputs,
        timeout: const Duration(seconds: 10),
      );
      final elapsed = watch.elapsedMilliseconds;
      if (manifest.ui.isNotEmpty) {
        // A page draws itself; asking it for a slot would fail over a render()
        // it never needed. Loading it was the whole check.
        return 'ok · page loaded ${manifest.ui} · $elapsed ms';
      }
      return 'ok · ${flattenPluginSource(source)} · $elapsed ms';
    } on PluginHostException catch (error) {
      final detail = error.detail ?? error.code.name;
      final status = detail.contains('denied') ? 'denied' : 'error';
      return '$status · $detail · ${watch.elapsedMilliseconds} ms';
    } catch (error) {
      return 'error · $error · ${watch.elapsedMilliseconds} ms';
    }
  }

  Future<String> _install(
    String conversationId,
    Map<String, dynamic> args,
  ) async {
    final draftId = '${args['draftId'] ?? ''}';
    final callId = toolCallId;
    final approvalsService = approvals;
    if (callId == null || callId.isEmpty) {
      return 'error · this call has no id, so the user cannot approve it';
    }
    if (approvalsService == null) {
      return 'error · approvals are unavailable in this request';
    }
    final drafts = await provider.drafts();
    final draft = await drafts.open(draftId, conversationId: conversationId);
    final PluginManifest manifest;
    try {
      manifest = await drafts.manifest(draft);
    } on PluginDraftException catch (error) {
      return 'error · plugin.json: ${error.message ?? 'not valid'}';
    }
    final installed = provider.installed
        .where((summary) => summary.id == manifest.id)
        .firstOrNull;
    final result = await requestPluginInstallApproval(
      approvals: approvalsService,
      toolCallId: callId,
      arguments: pluginInstallArguments(
        draft: draft,
        manifest: manifest,
        locale: locale,
        replacesVersion: installed?.version,
      ),
      conversationId: conversationId,
      assistantId: assistantId,
    );
    if (!result.approved) {
      // The draft stays: "not now" is an answer, not a cancellation of the work.
      return 'denied · the user did not approve the install';
    }
    try {
      final installedManifest = await provider.installDraft(draft);
      await drafts.delete(draft);
      return 'installed · ${installedManifest.displayName(locale)} '
          '(${installedManifest.id}) ${installedManifest.version}';
    } catch (error) {
      return 'error · install failed: $error';
    }
  }

  String _draftFailure(PluginDraftException error) {
    return switch (error.reason) {
      PluginDraftFailure.notFound =>
        'error · no such draft in this conversation',
      PluginDraftFailure.invalidManifest =>
        'error · ${error.message ?? 'plugin.json is not valid'}',
      _ => 'error · ${error.message ?? error.reason.name}',
    };
  }
}
