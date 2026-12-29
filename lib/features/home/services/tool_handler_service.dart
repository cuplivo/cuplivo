import '../../../core/services/subagent/delegation.dart';
import '../../../core/models/usage_event.dart';
import '../../../utils/kelivo_file_uri.dart';
import '../../../core/services/api/request_image_context.dart';
import '../../../core/services/api/request_tool_declarations.dart';
import '../../../core/database/business_preferences.dart';
import '../../../core/services/plugins/plugin_tool_approval.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_page_context.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/core/services/conversation_tool_permissions.dart';
import 'package:Cuplivo/core/models/tool_permission_mode.dart';
import 'package:Cuplivo/utils/mcp_structured_image.dart';
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import '../../../core/models/assistant.dart';
import '../../../core/models/chat_message.dart';
import '../../../core/models/reasoning_request.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/environment_provider.dart';
import '../../../core/providers/mcp_provider.dart';
import '../../../core/providers/memory_provider.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/tts_provider.dart';
import '../../../core/services/api/chat_api_service.dart';
import '../../../core/services/api/builtin_tools.dart' as native_tools;
import '../../../core/services/api/json_schema_utils.dart';
import '../../../core/services/model_spec/model_spec_resolver.dart';
import '../../../core/services/media/chat_image_generation_service.dart';
import '../../../core/services/media/media_generation_runner.dart';
import '../../../core/services/media/media_models.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/browser/browser_tools_service.dart';
import '../../../core/services/mcp/mcp_tool_service.dart';
import '../../../core/services/memory/memory_pipeline.dart';
import '../../../core/services/memory/memory_tools.dart';
import '../../../core/services/search/search_tool_service.dart';
import '../../../core/services/search/web_fetch_service.dart';
import '../../../core/services/search/web_fetch_tool_service.dart';
import '../../../core/services/tools/tool_schema_overrides.dart';
import '../../../core/services/tools/view_image_tool.dart';
import '../../../core/services/skills/skills_service.dart';
import '../../../core/services/workspace/tool_run_registry.dart';
import '../../../core/services/workspace/workspace_runtime.dart';
import '../../../core/services/workspace/workspace_tools_service.dart';
import '../../../core/providers/workspace_provider.dart';
import '../../plugins/creator/plugin_creator_service.dart';
import '../../plugins/creator/plugin_creator_tools.dart';
import '../../plugins/providers/plugin_provider.dart';
import '../../plugins/widgets/plugin_tool_context.dart';
import '../../plugins/widgets/plugin_tool_page_opener.dart';
import '../../plugins/services/plugin_wait_call.dart';
import '../../../core/services/plugins/plugin_renderer.dart';
import 'ask_user_interaction_service.dart';
import 'built_in_tool_names.dart';
import 'local_tools_service.dart';
import 'app_control_ui.dart';
import '../../../core/services/app_control/app_control_service.dart';
import 'tool_approval_service.dart';

/// 工具调用处理服务
///
/// 处理各类工具调用：
/// - MCP 工具
/// - Memory 工具 (§10)
/// - Search 工具
class ToolHandlerService {
  ToolHandlerService({required this.contextProvider});

  /// Build context (used for accessing providers)
  final BuildContext contextProvider;

  WorkspaceToolsService _workspaceTools() {
    try {
      final chat = contextProvider.read<ChatService>();
      final workspaces = contextProvider.read<WorkspaceProvider>();
      final skills = contextProvider.read<SkillsService?>();
      return WorkspaceToolsService(
        registry: contextProvider.read<ToolRunRegistry>(),
        runtimeProvider: contextProvider.read<WorkspaceRuntimeProvider>(),
        updateConversationExtras: chat.updateConversationExtras,
        readPermissionState: ConversationToolPermissions.forChat(chat).read,
        permissionChanges: chat,
        touchLastUsed: workspaces.touchLastUsed,
        onSkillRead: skills?.incrementUseCount,
        refreshSkills: skills?.rescan,
        isLinkedSkillEntrypoint: skills?.isLinkedEntrypointTarget,
        loadEnvironment: contextProvider
            .read<EnvironmentProvider?>()
            ?.loadExecutionConfig,
        isToolEnabled: (id, name) =>
            workspaces.byId(id)?.isToolEnabled(name) ?? false,
        // A file-tool write under `/plugins/<id>/` is how the creator edits
        // installed code; tell the list immediately, not on the next refresh.
        onPluginCodeChanged: (id) async {
          try {
            contextProvider.read<PluginProvider>().markCodeChanged(id);
          } catch (_) {
            // No plugin provider in this surface: the write still succeeded.
          }
        },
      );
    } catch (_) {
      return WorkspaceToolsService();
    }
  }

  // ============================================================================
  // Tool Schema Sanitization
  // ============================================================================

  // Match the model segment, including names such as databricks-gemini-3-pro.
  static final _geminiRelayId = RegExp(
    r'^gemini-|[-_:]gemini-\d',
    caseSensitive: false,
  );

  /// Sanitize/translate JSON Schema to each provider's accepted subset.
  ///
  /// Different providers (Google, OpenAI, Claude) have different requirements
  /// for tool parameter schemas. This method normalizes schemas to work across
  /// all providers.
  static Map<String, dynamic> sanitizeToolParametersForProvider(
    Map<String, dynamic> schema,
    ProviderKind kind, {
    String? upstreamModelId,
    String? upstreamModelFamily,
  }) {
    final native = kind == ProviderKind.google;
    final input = _deepCloneMap(schema);
    final resolved = resolveJsonSchemaRefs(input, preserveJsonSchema: !native);
    final family = upstreamModelFamily?.toLowerCase();
    final geminiRelay =
        kind == ProviderKind.openai &&
        (family == 'gemini' ||
            (family?.startsWith('gemini-') ?? false) ||
            _geminiRelayId.hasMatch(upstreamModelId?.split('/').last ?? ''));
    if (!native && !geminiRelay) return resolved;
    if (geminiRelay &&
        identical(input, resolved) &&
        hasJsonSchemaReferences(resolved)) {
      return resolved;
    }
    return _sanitizeGoogleNode(resolved, native: native, parameterRoot: true)
        as Map<String, dynamic>;
  }

  static dynamic _sanitizeGoogleNode(
    dynamic node, {
    required bool native,
    bool parameterRoot = false,
  }) {
    if (node is List) {
      return [
        for (final child in node) _sanitizeGoogleNode(child, native: native),
      ];
    }
    if (node is! Map) return node;

    final m = Map<String, dynamic>.from(node);
    // Function parameters themselves must remain an object on both transports.
    if (!parameterRoot) {
      final alternatives = geminiRequiredObjectAlternatives(m, native: native);
      if (alternatives != null) {
        return {
          'anyOf': [
            for (final option in alternatives)
              _sanitizeGoogleNode(option, native: native),
          ],
        };
      }
    }
    if (native) {
      // A wrapper can delegate to its selected branch. When other validation
      // keywords are present, they must be processed in their own scope.
      final selected = firstStandaloneGoogleBranch(m);
      if (selected != null) {
        return _sanitizeGoogleNode(
          selected,
          native: true,
          parameterRoot: parameterRoot,
        );
      }
      _simplifyNativeGoogleNode(m);
    }
    if (m['items'] is Map || m['items'] is List) {
      m['items'] = _sanitizeGoogleNode(m['items'], native: native);
    }
    if (m['properties'] is Map) {
      m['properties'] = <String, dynamic>{
        for (final entry in (m['properties'] as Map).entries)
          entry.key as String: _sanitizeGoogleNode(entry.value, native: native),
      };
    }
    if (!native) {
      for (final key in ['anyOf', 'oneOf', 'allOf']) {
        if (m[key] is List) m[key] = _sanitizeGoogleNode(m[key], native: false);
      }
    }
    return m;
  }

  static void _simplifyNativeGoogleNode(Map<String, dynamic> m) {
    // Remove $schema as it's not needed for tool definitions
    m.remove(r'$schema');

    // Google's native Schema does not have const.
    if (m.containsKey('const')) {
      final v = m['const'];
      if (v is String || v is num || v is bool) {
        m['enum'] = [v];
        // Keep the declared type in sync so a non-string const is not mistaken
        // for a string enum downstream.
        if (m['type'] == null) {
          if (v is bool) {
            m['type'] = 'boolean';
          } else if (v is int) {
            m['type'] = 'integer';
          } else if (v is num) {
            m['type'] = 'number';
          } else {
            m['type'] = 'string';
          }
        }
      }
      m.remove('const');
    }

    for (final key in jsonSchemaCompositionKeywords) {
      final variants = m.remove(key);
      if (variants is! List || variants.isEmpty || variants.first is! Map) {
        continue;
      }
      final first = Map<String, dynamic>.from(variants.first as Map);
      _simplifyNativeGoogleNode(first);
      m
        ..remove('type')
        ..remove('properties')
        ..remove('items')
        ..addAll(first);
    }

    // Google's native Schema needs a single type.
    final t = m['type'];
    if (t is List && t.isNotEmpty) {
      m['type'] = t.first.toString();
    }

    // Keep Google's existing conversion of tuple-form items.
    final items = m['items'];
    if (items is List && items.isNotEmpty) {
      m['items'] = items.first;
    }
    const allowed = {
      'type',
      'description',
      'properties',
      'required',
      'items',
      'enum',
      'pattern',
    };
    if (m['type'] != 'string' || m['pattern'] is! String) m.remove('pattern');
    m.removeWhere((k, v) => !allowed.contains(k));
  }

  static Map<String, dynamic> _deepCloneMap(Map<String, dynamic> input) {
    return jsonDecode(jsonEncode(input)) as Map<String, dynamic>;
  }

  static String _toolError({
    required String error,
    required String message,
    required String tool,
    String? instruction,
  }) {
    return jsonEncode({
      'type': 'tool_error',
      'error': error,
      'message': message,
      'tool': tool,
      if (instruction != null) 'instruction': instruction,
    });
  }

  /// The app's language, for anything the host hands to a page or a tool. A
  /// surface without a localization scope (a headless run) gets `en`.
  String _localeTag() {
    try {
      return Localizations.localeOf(contextProvider).toLanguageTag();
    } catch (_) {
      return 'en';
    }
  }

  /// Waits for the page a `wait: "user"` tool opened (round A11g).
  ///
  /// [params] is the handler's successful first call: it becomes the page's
  /// opening context and nothing else. Only [runPluginWaitTool] calls this, so
  /// the tool handler's own refusal payload can never reach here. The returned
  /// JSON is the page's answer — the tool result the model reads — or a
  /// cancellation, which is deliberately a plain answer
  /// (`{ok:false, error:"cancelled", reason:…}`) rather than a tool error: the
  /// user left, they did not fail.
  ///
  /// A second wait on the same page — plugin *and* conversation — is refused
  /// here, before it registers or opens anything
  /// (`{ok:false, error:"another call is already waiting on this page"}`): the
  /// page holds one call context, so the older call could never be answered.
  /// Two different plugins in one conversation own two pages and may each wait.
  /// That refusal is also a plain answer the model can act on.
  Future<String> _blockForPageReply({
    required PluginProvider pluginProvider,
    required PluginSummary summary,
    required PluginToolSpec tool,
    required String toolName,
    required Map<String, Object?> params,
    required String? conversationId,
    required String? toolCallId,
  }) async {
    final conversation = conversationId;
    final call = toolCallId;
    if (conversation == null ||
        conversation.isEmpty ||
        call == null ||
        call.isEmpty) {
      return _toolError(
        error: 'wait_unavailable',
        message:
            'This tool waits for the user on a page, and this call has no page '
            'to wait on.',
        tool: toolName,
      );
    }
    // One page, one wait: the page holds a single call context and an answer
    // resolves by page key — plugin and conversation — so a second registered
    // wait on it could never be answered and would take the page away from the
    // call already waiting. (Another plugin owns another page and may wait.)
    // Refuse before anything registers, pins or opens. The check is synchronous
    // against the same registry `awaitToolReply` writes before its first await,
    // so a retry of the *same* call still passes (idempotent), and two calls for
    // one page cannot both pass.
    final refusal = pluginWaitRefusal(
      pluginId: summary.id,
      conversationId: conversation,
      callId: call,
    );
    if (refusal != null) return refusal;
    ChatService? chat;
    try {
      chat = contextProvider.read<ChatService?>();
    } catch (_) {
      chat = null;
    }
    final locale = _localeTag();
    final pageContext = PluginPageContext(
      conversationId: conversation,
      conversationTitle: chat?.getConversation(conversation)?.title ?? '',
      callId: call,
      messageIndex: pluginMessageIndexForCall(
        chat?.getMessages(conversation) ?? const <ChatMessage>[],
        call,
      ),
      params: pluginParamsFromResult(jsonEncode(params)),
      locale: locale,
    );
    final reply = await awaitToolReply(
      pluginId: summary.id,
      conversationId: conversation,
      callId: call,
      openPage: () async {
        final opened = await openPluginToolPage(
          contextProvider,
          pluginProvider,
          summary: summary,
          tool: tool,
          pageContext: pageContext,
        );
        if (!opened) return false;
        // The page is on screen now (or was already): tell it which call it is
        // answering. A push to a page that is still starting is a no-op, and the
        // page's own `context()` read covers that case.
        await pluginProvider.pushResult(
          pluginId: summary.id,
          conversationId: conversation,
          callId: call,
          params: pageContext.params,
        );
        return true;
      },
    );
    if (reply['error'] == 'cancelled') return jsonEncode(reply);
    return jsonEncode(<String, Object?>{'ok': true, ...reply});
  }

  // ============================================================================
  // Tool Definitions Builder
  // ============================================================================

  Future<McpToolRouteSnapshot> captureMcpToolRoutes(
    Assistant? assistant, {
    String? conversationId,
    bool discoverWorkspaceTools = false,
  }) async {
    final service = contextProvider.read<McpToolService>();
    final provider = contextProvider.read<McpProvider>();
    final assistants = contextProvider.read<AssistantProvider>();
    final conversation = conversationId == null
        ? null
        : contextProvider.read<ChatService>().getConversation(conversationId);
    if (discoverWorkspaceTools) {
      return service.prepareRoutesForAssistant(
        provider,
        assistants,
        assistantId: assistant?.id,
        conversation: conversation,
        reservedNames: BuiltInToolNames.all,
      );
    }
    return service.captureRoutesForAssistant(
      provider,
      assistants,
      assistantId: assistant?.id,
      conversation: conversation,
      reservedNames: BuiltInToolNames.all,
    );
  }

  /// Build tool definitions for API call.
  ///
  /// Returns a list of tool definitions including:
  /// - Search tool (if enabled and model supports tools)
  /// - Memory tools (if assistant has memory / past-recall enabled)
  /// - MCP tools (from the effective conversation or assistant selection)
  /// Whether the chat being generated is a throwaway one.
  ///
  /// Scheduled sends can target a different conversation from the visible one.
  bool _isTemporaryConversation(String? conversationId) {
    try {
      final chatService = contextProvider.read<ChatService>();
      return chatService.isTemporaryConversation(
        conversationId ?? chatService.currentConversationId,
      );
    } catch (_) {
      return false;
    }
  }

  static bool _restrictedInSubtask(String name) =>
      name == Delegation.name ||
      name == LocalToolNames.askUser ||
      name == LocalToolNames.textToSpeech ||
      MemoryTools.writeToolNames.contains(name) ||
      MemoryTools.legacyToolNames.contains(name);

  List<Map<String, dynamic>> buildToolDefinitions(
    SettingsProvider settings,
    Assistant? assistant,
    String providerKey,
    String modelId,
    bool hasBuiltInSearch, {
    required bool Function(String providerKey, String modelId) isToolModel,
    Iterable<String>? delegationModels,
    McpToolRouteSnapshot? mcpRouteSnapshot,
    WorkspaceToolContext? workspaceContext,
    String? conversationId,
  }) {
    final List<Map<String, dynamic>> toolDefs = <Map<String, dynamic>>[];
    final supportsTools = isToolModel(providerKey, modelId);
    final model = ModelSpecResolver.instance.resolve(
      settings.getProviderConfig(providerKey),
      modelId,
    );
    final canImageInput = model.spec.supportsImageInput;

    // Search tool (skip when Gemini built-in search is active)
    if (assistant?.searchEnabled == true &&
        !hasBuiltInSearch &&
        supportsTools) {
      toolDefs.add(SearchToolService.getToolDefinition());
      if (settings.webFetchMode != WebFetchMode.off &&
          !native_tools.BuiltInToolsHelper.isBuiltInFetchEnabled(
            cfg: settings.getProviderConfig(providerKey),
            modelId: modelId,
          )) {
        toolDefs.add(WebFetchToolService.getToolDefinition());
      }
    }

    // Memory tools (§10.1)
    if (settings.legacyMemoryMode) {
      if (assistant?.enableMemory == true && supportsTools) {
        toolDefs.addAll(
          MemoryTools.legacyDefinitions(settings.resolvedMemoryPromptLang),
        );
      }
    } else if (supportsTools && assistant != null) {
      toolDefs.addAll(
        MemoryTools.buildDefinitions(
          lang: settings.resolvedMemoryPromptLang,
          assistant: assistant,
          allowMemoryWrites: !_isTemporaryConversation(conversationId),
        ),
      );
    }

    // Local tools
    final imageModel =
        conversationId != null &&
            !_isTemporaryConversation(conversationId) &&
            supportsTools &&
            (assistant?.localToolIds.contains(LocalToolNames.generateImage) ??
                false)
        ? resolveDefaultImageModel(settings)
        : null;
    toolDefs.addAll(
      LocalToolsService.buildToolDefinitions(
        assistant: assistant,
        supportsTools: supportsTools,
        imageCapabilities: imageModel?.capabilities,
      ).where(
        (definition) =>
            (definition['function'] as Map)['name'] !=
                BrowserToolsService.toolName ||
            conversationId != null,
      ),
    );

    // Plugin tools: enabled plugins that were granted "tools". The model sees
    // the qualified plg__ name; a plugin without the grant contributes nothing.
    if (supportsTools) {
      try {
        toolDefs.addAll(
          contextProvider.read<PluginProvider?>()?.pluginToolDefinitions(
                enabledToolIds: assistant?.localToolIds ?? const <String>[],
              ) ??
              const <Map<String, dynamic>>[],
        );
      } catch (_) {
        // A surface without a plugin provider simply has no plugin tools.
      }
    }

    // MCP tools
    final mcpTools = _buildMcpToolDefinitions(
      settings: settings,
      assistant: assistant,
      providerKey: providerKey,
      model: model,
      supportsTools: supportsTools,
      mcpRouteSnapshot: mcpRouteSnapshot,
      conversationId: conversationId,
    );
    toolDefs.addAll(mcpTools);

    if (supportsTools && workspaceContext != null) {
      toolDefs.addAll(
        _workspaceTools()
            .buildToolDefinitions(workspaceContext)
            .where(
              (definition) =>
                  canImageInput ||
                  (definition['function'] as Map)['name'] != 'view_image',
            ),
      );
    }

    // Keep one candidate for images returned later in the tool loop. Each
    // outgoing request gates conversation lookup independently of file access.
    if (supportsTools && canImageInput && conversationId != null) {
      final index = toolDefs.indexWhere(
        (tool) => (tool['function'] as Map?)?['name'] == ViewImageTool.name,
      );
      if (index < 0) {
        toolDefs.add(ViewImageTool.withHistory());
      } else {
        toolDefs[index] = ViewImageTool.withHistory(toolDefs[index]);
      }
    }

    final owner = conversationId == null
        ? null
        : contextProvider.read<ChatService?>()?.getConversation(conversationId);
    if (owner?.subagent != null) {
      toolDefs.removeWhere(
        (t) => _restrictedInSubtask(t['function']['name'] as String),
      );
    } else if (supportsTools && Delegation.canDelegate(assistant, owner)) {
      final roster = Delegation.roster(
        assistant!,
        contextProvider.read<AssistantProvider>().assistants,
      );
      if (roster.isNotEmpty) {
        toolDefs.add(
          Delegation.definition(
            roster.keys,
            models: delegationModels ?? Delegation.modelChoices(settings).keys,
          ),
        );
      }
    }

    final overrides = settings.toolSchemaOverrides;
    if (overrides.isEmpty) return toolDefs;
    return ToolSchemaOverrides.apply(toolDefs, overrides);
  }

  /// Build MCP tool definitions from connected servers.
  List<Map<String, dynamic>> _buildMcpToolDefinitions({
    required SettingsProvider settings,
    required Assistant? assistant,
    required String providerKey,
    required ResolvedModelSpec model,
    required bool supportsTools,
    McpToolRouteSnapshot? mcpRouteSnapshot,
    String? conversationId,
  }) {
    if (!supportsTools) return [];

    final mcp = contextProvider.read<McpProvider>();
    final toolSvc = contextProvider.read<McpToolService>();
    final tools = toolSvc.listAvailableToolsForAssistant(
      mcp,
      contextProvider.read<AssistantProvider>(),
      assistant?.id,
      conversation: conversationId == null
          ? null
          : contextProvider.read<ChatService>().getConversation(conversationId),
      routeSnapshot: mcpRouteSnapshot,
      reservedNames: BuiltInToolNames.all,
    );

    if (tools.isEmpty) return [];

    final providerCfg = settings
        .getProviderConfig(providerKey)
        .forModelProtocol(model.spec.id);
    final providerKind = ProviderConfig.classify(
      providerCfg.id,
      explicitType: providerCfg.providerType,
    );
    final upstreamId = model.spec.upstreamId;
    final catalog = model.catalog?.model;
    // A lookup can fall back to the display alias. Only use family metadata
    // from the model that will actually receive the tool declaration.
    final family =
        catalog != null &&
            catalog.id.split('/').last.toLowerCase() ==
                upstreamId.split('/').last.toLowerCase()
        ? catalog.family
        : null;

    return tools.map((t) {
      Map<String, dynamic> baseSchema;
      if (t.schema != null && t.schema!.isNotEmpty) {
        baseSchema = Map<String, dynamic>.from(t.schema!);
      } else {
        final props = <String, dynamic>{
          for (final p in t.params) p.name: {'type': (p.type ?? 'string')},
        };
        final required = [
          for (final p in t.params.where((e) => e.required)) p.name,
        ];
        baseSchema = {
          'type': 'object',
          'properties': props,
          if (required.isNotEmpty) 'required': required,
        };
      }
      final sanitized = sanitizeToolParametersForProvider(
        baseSchema,
        providerKind,
        upstreamModelId: upstreamId,
        upstreamModelFamily: family,
      );
      return {
        'type': 'function',
        'function': {
          'name': t.name,
          if ((t.description ?? '').isNotEmpty) 'description': t.description,
          'parameters': sanitized,
        },
      };
    }).toList();
  }

  // ============================================================================
  // Tool Call Handler
  // ============================================================================

  /// Build tool call handler function.
  ///
  /// Returns a function that handles tool calls by name and arguments.
  /// Supports:
  /// - Search tool calls
  /// - Memory tool calls (§10)
  /// - MCP tool calls
  ToolCallHandler? buildToolCallHandler(
    SettingsProvider settings,
    Assistant? assistant, {
    ToolApprovalService? approvalService,
    AskUserInteractionService? askUserService,
    String? conversationId,
    McpToolRouteSnapshot? mcpRouteSnapshot,
    WorkspaceToolContext? workspaceContext,
    String? requestProvider,
    String? requestModel,
    bool unattended = false,
  }) {
    final mcp = contextProvider.read<McpProvider>();
    final toolSvc = contextProvider.read<McpToolService>();
    // Capture AssistantProvider reference before async gap to avoid
    // use_build_context_synchronously warning
    final assistantProvider = contextProvider.read<AssistantProvider>();
    ChatService? permissionChat;
    try {
      permissionChat = contextProvider.read<ChatService>();
    } catch (_) {}
    final runner = contextProvider.read<MediaGenerationRunner?>();
    final imageGeneration = runner == null || permissionChat == null
        ? null
        : ChatImageGenerationService(
            runner: runner,
            chat: permissionChat,
            settings: settings,
          );
    final imageCalls = <(String, String), Future<ClientToolResult>>{};
    final controlCalls =
        <String, ({String digest, Future<ClientToolResult> result})>{};

    final routes =
        mcpRouteSnapshot ??
        toolSvc.captureRoutesForAssistant(
          mcp,
          assistantProvider,
          assistantId: assistant?.id,
          conversation: conversationId == null
              ? null
              : permissionChat?.getConversation(conversationId),
          reservedNames: BuiltInToolNames.all,
        );

    String approvalIdFor(String name, String? toolCallId) {
      final trimmed = toolCallId?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
      return '${name}_${DateTime.now().microsecondsSinceEpoch}';
    }

    ToolCallPermission permissionFor(String name, String? toolCallId) {
      final calendarChange = CalendarEventChange.handles(name);
      final chat = permissionChat;
      final permissions = chat == null
          ? null
          : ConversationToolPermissions.forChat(chat);
      // A call is checked against the conversation's owner, never against the
      // assistant speaking this round. A group topic owns no assistant — its
      // speaker is a member chosen per message — so the two disagree by
      // construction, and every MCP call in a group died as `context_changed`
      // (#1144). In a 1:1 they name the same assistant, so an owner change while
      // a call waits still invalidates it. The owner is read per call, so a move
      // mid-round lets later calls continue against the new owner (re-approving
      // when they need it), while the workspace tools keep their round-start
      // context and refuse.
      final owner = permissions == null || conversationId == null
          ? assistant?.id
          : permissions.read(conversationId)?.assistantId;
      return ToolCallPermission(
        toolName: name,
        toolCallId: approvalIdFor(name, toolCallId),
        conversationId: conversationId,
        assistantId: owner,
        approvals: approvalService,
        stateChanges: calendarChange
            ? Listenable.merge([chat, assistantProvider])
            : chat,
        isEnabled: calendarChange
            ? () =>
                  DeviceLocalTools.calendarSupported &&
                  assistant != null &&
                  assistant.localToolIds.contains(name) &&
                  assistantProvider.resolveConversationAssistant(owner)?.id ==
                      assistant.id &&
                  assistantProvider
                          .getById(assistant.id)
                          ?.localToolIds
                          .contains(name) ==
                      true &&
                  (RequestToolDeclarations.current == null ||
                      RequestToolDeclarations.current!.advertisedName(name) !=
                          null)
            : null,
        readState: () => chat != null && conversationId != null
            ? permissions!.read(conversationId)
            : ToolPermissionState(assistantId: assistant?.id),
      );
    }

    Future<Object?> approveAndExecuteMcp(
      String name,
      Map<String, dynamic> args,
      ToolCallPermission permission,
    ) async {
      void checkEnabled() {
        if (!toolSvc.isToolEnabledForAssistant(
          mcp,
          assistantProvider,
          assistantId: assistant?.id,
          conversation: conversationId == null
              ? null
              : permissionChat?.getConversation(conversationId),
          toolName: name,
          routeSnapshot: routes,
        )) {
          throw const ToolPermissionException(
            'tool_disabled',
            'This MCP tool is disabled',
          );
        }
      }

      bool needsApproval() => toolSvc.toolNeedsApprovalForAssistant(
        mcp,
        assistantProvider,
        assistantId: assistant?.id,
        conversation: conversationId == null
            ? null
            : permissionChat?.getConversation(conversationId),
        toolName: name,
        routeSnapshot: routes,
        reservedNames: BuiltInToolNames.all,
      );
      checkEnabled();
      final needed = needsApproval();
      await permission.authorize(needed: needed, arguments: args);
      checkEnabled();
      if (!needed && needsApproval()) {
        await permission.authorize(needed: true, arguments: args);
        checkEnabled();
      }
      return toolSvc.callToolForAssistant(
        mcp,
        assistantProvider,
        assistantId: assistant?.id,
        conversation: conversationId == null
            ? null
            : permissionChat?.getConversation(conversationId),
        checkPermission: permission.checkAuthorized,
        readConversation: () => conversationId == null
            ? null
            : permissionChat?.getConversation(conversationId),
        toolName: name,
        arguments: args,
        routeSnapshot: routes,
        reservedNames: BuiltInToolNames.all,
      );
    }

    final workspaceTools = workspaceContext == null ? null : _workspaceTools();
    final askUserEnabled =
        assistant?.localToolIds.contains(LocalToolNames.askUser) ?? false;
    // The creator prompt and the three tool cards are localized; the tools
    // themselves return English lines, like every other tool here.
    final creatorLocale =
        Localizations.maybeLocaleOf(contextProvider)?.toLanguageTag() ?? 'en';

    return (name, args, {toolCallId}) async {
      if (conversationId != null &&
          permissionChat?.getConversation(conversationId)?.subagent != null &&
          _restrictedInSubtask(name)) {
        return _toolError(
          error: 'tool_disabled',
          message: 'This tool is unavailable in a subtask.',
          tool: name,
        );
      }
      final permission = permissionFor(name, toolCallId);
      Future<Object?> execute() async {
        try {
          if (name == LocalToolNames.appControl) {
            final chat = permissionChat;
            if (chat == null ||
                assistant == null ||
                conversationId == null ||
                !assistant.localToolIds.contains(name)) {
              throw const ToolPermissionException(
                'tool_disabled',
                'App control is disabled.',
              );
            }
            final callPermission = ToolCallPermission(
              toolName: name,
              toolCallId: permission.toolCallId,
              conversationId: conversationId,
              assistantId: chat.getConversation(conversationId)?.assistantId,
              approvals: approvalService,
              stateChanges: Listenable.merge([
                assistantProvider,
                chat,
                if (workspaceContext != null)
                  contextProvider.read<WorkspaceProvider?>(),
              ]),
              isEnabled: () =>
                  contextProvider.mounted &&
                  assistantProvider
                          .resolveConversationAssistant(
                            chat.getConversation(conversationId)?.assistantId,
                          )
                          ?.id ==
                      assistant.id &&
                  assistantProvider
                          .getById(assistant.id)
                          ?.localToolIds
                          .contains(name) ==
                      true &&
                  (RequestToolDeclarations.current == null ||
                      RequestToolDeclarations.current!.advertisedName(name) !=
                          null),
              readState: () {
                final state = ConversationToolPermissions.forChat(
                  chat,
                ).read(conversationId);
                return unattended && state != null
                    ? ToolPermissionState(
                        assistantId: state.assistantId,
                        workspaceId: state.workspaceId,
                      )
                    : state;
              },
            );
            Future<ClientToolResult> perform() => AppControlService(
              read: contextProvider.read,
              assistantId: assistant.id,
              conversationId: conversationId,
              currentProvider: requestProvider,
              currentModel: requestModel,
              workspace: workspaceContext,
              fileToolEnabled: (tool) =>
                  workspaceContext != null &&
                  (contextProvider
                          .read<WorkspaceProvider>()
                          .byId(workspaceContext.workspace.id)
                          ?.isToolEnabled(tool) ??
                      false),
              openPage: unattended
                  ? null
                  : (page) => openAppControlPage(contextProvider, page),
            ).run(args, callPermission);
            callPermission.check();
            final id = toolCallId;
            if (id == null || id.isEmpty) return await perform();
            final digest = sha256
                .convert(
                  utf8.encode(jsonEncode([args['command'], args['input']])),
                )
                .toString();
            final existing = controlCalls[id];
            if (existing != null) {
              if (existing.digest != digest) {
                throw const ToolPermissionException(
                  'call_id_conflict',
                  'The tool call ID was already used for another command.',
                );
              }
              return await existing.result;
            }
            final result = perform().then(
              (result) => callPermission.byFullAccess
                  ? ClientToolResult(
                      result.content,
                      metadata: {
                        ...?result.metadata,
                        'toolPermission': 'fullAccess',
                      },
                    )
                  : result,
            );
            controlCalls[id] = (digest: digest, result: result);
            return await result;
          }

          // The creator kit is three tool names behind one local switch. It does
          // not go through `LocalToolsService` (which maps one id to one
          // handler) and, for install, it never goes through `authorize`:
          // `plugin_install` asks the user itself, so a conversation with full
          // access still gets a card.
          if (PluginCreatorToolNames.all.contains(name)) {
            final creatorAssistant = assistant;
            if (!LocalToolsService.pluginCreatorEnabled(creatorAssistant)) {
              throw const ToolPermissionException(
                'tool_disabled',
                'Plugin creator tools are off for this assistant.',
              );
            }
            return await PluginCreatorService(
              provider: contextProvider.read<PluginProvider>(),
              approvals: approvalService,
              assistantId: creatorAssistant!.id,
              conversationId: conversationId,
              toolCallId: toolCallId,
              locale: creatorLocale,
              pluginsModelRoot: workspaceContext?.paths.modelPluginsDir,
            ).handle(name, args);
          }

          if (name.startsWith('plg__')) {
            final pluginProvider = contextProvider.read<PluginProvider?>();
            final match = pluginProvider?.toolForFunction(name);
            if (pluginProvider == null ||
                match == null ||
                assistant == null ||
                !assistant.localToolIds.contains(name)) {
              return _toolError(
                error: 'unknown_tool',
                message: 'No enabled plugin provides this tool.',
                tool: name,
              );
            }
            // The same conversation permission mode and per-call card as every
            // other client tool; plugin tools are not a separate trust system.
            //
            // Whether this tool asks is the tool's own switch (MCP's model):
            // off by default, stored as a business preference, and read here as
            // the same two-stage question the MCP branch asks below — after the
            // first answer the switch may have been turned on, and that turn
            // must still be approved. The decision is made once, in
            // `PluginToolApproval`, not repeated here.
            PluginToolApproval? approval;
            try {
              approval = PluginToolApproval(
                contextProvider.read<BusinessPreferences>(),
              );
            } catch (_) {
              // A surface without the preference store (a headless tool run)
              // keeps the default: no card.
            }
            if (approval == null) {
              await permission.authorize(needed: false, arguments: args);
            } else {
              await approval.authorizeOnce(
                pluginId: match.summary.id,
                toolName: match.tool.name,
                arguments: args,
                authorize: permission.authorize,
              );
            }
            try {
              final result = await pluginProvider.invokeTool(
                match.summary.id,
                match.tool.name,
                args,
                // The facts only the host knows about this call. A plugin's
                // data store is per plugin, so per-conversation state (a game,
                // a checklist) needs the conversation id here — otherwise every
                // conversation shares one file (round A11k's sixth device run).
                context: <String, Object?>{
                  'conversationId': conversationId ?? '',
                  'callId': toolCallId ?? '',
                  'locale': _localeTag(),
                },
              );
              // Round A11g: a tool that declares `wait: "user"` does not return
              // yet. The snapshot above is the page's opening state, not the
              // result; the call stays open until the page answers through
              // `cuplivo.reply`, and *that* payload is what the model reads.
              //
              // A refusal is not a snapshot: `runPluginWaitTool` hands it back
              // unchanged, so nothing is registered and no page opens (round
              // A11j's fifth device run opened a board on an error payload and
              // showed an empty one).
              if (match.tool.waitsForUser) {
                return await runPluginWaitTool(
                  result: result,
                  block: (snapshot) => _blockForPageReply(
                    pluginProvider: pluginProvider,
                    summary: match.summary,
                    tool: match.tool,
                    toolName: name,
                    params: snapshot,
                    conversationId: conversationId,
                    toolCallId: toolCallId,
                  ),
                );
              }
              // A11d: one page per conversation. If that page is open, the new
              // result repaints it in place; if it is not, nothing is started
              // and the card's next open loads this result as its params.
              final conversation = conversationId;
              final call = toolCallId;
              if (conversation != null &&
                  conversation.isNotEmpty &&
                  call != null &&
                  call.isNotEmpty) {
                unawaited(
                  pluginProvider.pushResult(
                    pluginId: match.summary.id,
                    conversationId: conversation,
                    callId: call,
                    params: pluginParamsFromResult(result),
                  ),
                );
              }
              return result;
            } on PluginHostException catch (error) {
              return _toolError(
                error: error.code.name,
                message: error.detail ?? 'The plugin did not return a result.',
                tool: name,
              );
            } catch (error) {
              return _toolError(
                error: 'plugin_tool_failed',
                message: error.toString(),
                tool: name,
              );
            }
          }

          if (name == LocalToolNames.generateImage) {
            final imageContext = RequestImageContext.current;
            final declarations = RequestToolDeclarations.current;
            bool enabled() =>
                assistant != null &&
                (assistantProvider
                        .getById(assistant.id)
                        ?.localToolIds
                        .contains(name) ??
                    false);
            if (imageGeneration == null ||
                imageContext == null ||
                conversationId == null ||
                !enabled() ||
                (declarations != null &&
                    declarations.advertisedName(name) == null)) {
              return ChatImageGenerationService.error(
                'The image generation tool is unavailable.',
              );
            }
            Future<ClientToolResult> run() => imageGeneration.run(
              args,
              defaults: assistant?.imageToolDefaults ?? const {},
              conversationId: conversationId,
              context: imageContext,
              enabled: enabled,
              toolCallId: toolCallId,
            );
            final id = toolCallId;
            return id == null || id.isEmpty
                ? await run()
                : await imageCalls.putIfAbsent((
                    imageContext.targetMessageId,
                    id,
                  ), run);
          }
          final candidateHandle = name == ViewImageTool.name
              ? ViewImageTool.imageIdFromPath(args['path'])
              : null;
          final handleInPath =
              candidateHandle != null &&
                  RequestImageContext.current?.isGeneratedHandle(
                        candidateHandle,
                      ) ==
                      true
              ? candidateHandle
              : null;
          if (name == ViewImageTool.name &&
              (args['image_id'] != null ||
                  args['path'] == null ||
                  handleInPath != null)) {
            if (args['path'] != null && args['image_id'] != null) {
              return _toolError(
                error: 'invalid_arguments',
                message: 'Supply either image_id or path, never both.',
                tool: name,
              );
            }
            final imageContext = RequestImageContext.current;
            final chat = permissionChat;
            if (imageContext == null ||
                conversationId == null ||
                chat == null) {
              return const ClientToolResult(
                'Image is unavailable in the current conversation context.',
              );
            }
            final imageSettings = await chat.imageContextSettings(
              conversationId,
            );
            final allowed = await chat.imageContextHistory(
              conversationId,
              throughMessageId: imageContext.targetMessageId,
            );
            final handle = (args['image_id'] ?? handleInPath ?? '').toString();
            final result = imageContext.readImage(
              handle,
              allowHistory: imageSettings.allowRecall,
              allowedMessages: allowed.map((m) => m.id).toSet(),
              excluded: imageSettings.excluded,
              offset: args['offset'] is int ? args['offset'] as int : 0,
            );
            final source = mcpResultImageUris(
              readMcpResultMetadata(result.metadata),
            ).firstOrNull;
            if (source != null &&
                KelivoFileUri.generationImageItemId(source) != null &&
                (await chat.chatRepositoryOrNull?.mediaRepository.ownsImage(
                          source,
                        ) !=
                        true ||
                    await imageContext.localAttachmentPath(handle) == null)) {
              return const ClientToolResult(
                'This image was removed from Creation and is no longer available.',
              );
            }
            return result;
          }
          if (name == ViewImageTool.name && workspaceContext == null) {
            return _toolError(
              error: 'tool_disabled',
              message:
                  'File viewing requires an enabled workspace image viewer.',
              tool: name,
            );
          }
          if (name == BrowserToolsService.toolName) {
            final current = assistant == null
                ? null
                : assistantProvider.getById(assistant.id);
            if (current == null ||
                !current.localToolIds.contains(LocalToolNames.browser) ||
                conversationId == null) {
              return _toolError(
                error: 'permission_denied',
                message:
                    'Browser control is disabled for this assistant or conversation.',
                tool: name,
              );
            }
            return await BrowserToolsService().handle(
              conversationId,
              args,
              capturePreview: settings.showBrowserPageCards,
              temporary: _isTemporaryConversation(conversationId),
            );
          }
          if (workspaceContext != null &&
              workspaceTools != null &&
              WorkspaceToolsService.toolNames.contains(name)) {
            return await workspaceTools.handle(
              workspaceContext,
              name,
              args,
              toolCallId: toolCallId ?? '',
              approvalService: approvalService,
              conversationId: conversationId,
            );
          }

          if (routes.containsExposedName(name)) {
            return await approveAndExecuteMcp(name, args, permission);
          }

          // Search tool
          if (name == SearchToolService.toolName &&
              assistant?.searchEnabled == true) {
            final q = (args['query'] ?? '').toString();
            return await SearchToolService.executeSearch(q, settings);
          }
          if (name == WebFetchToolService.toolName &&
              assistant?.searchEnabled == true) {
            return await WebFetchToolService.executeFetch(args, settings);
          }

          // Memory tools
          final memoryResult = await _handleMemoryToolCall(
            name,
            args,
            assistant,
            conversationId: conversationId,
            canUseUserProfile: () =>
                assistant != null &&
                (assistantProvider.getById(assistant.id)?.canUseUserProfile ??
                    false),
          );
          if (memoryResult != null) {
            return memoryResult;
          }

          if (CalendarEventChange.handles(name)) {
            return await CalendarEventChange.run(permission, args);
          }
          // Full access skips only the ordinary execution prompt.
          if (LocalToolNames.requiresUserApproval.contains(name)) {
            final current = assistant == null
                ? null
                : assistantProvider.getById(assistant.id);
            if (current == null || !current.localToolIds.contains(name)) {
              return _toolError(
                error: 'tool_disabled',
                message: 'This tool is disabled',
                tool: name,
              );
            }
            await permission.authorize(needed: true, arguments: args);
            final latest = assistantProvider.getById(current.id);
            if (latest == null || !latest.localToolIds.contains(name)) {
              return _toolError(
                error: 'tool_disabled',
                message: 'This tool is disabled',
                tool: name,
              );
            }
          }

          // Re-read phone-control permission on every call so disabling it also
          // stops a tool loop that was built with an older assistant snapshot.
          if (name == LocalToolNames.phoneControl) {
            final current = assistant == null
                ? null
                : assistantProvider.getById(assistant.id);
            if (current == null || !current.localToolIds.contains(name)) {
              return _toolError(
                error: 'permission_denied',
                message: 'Phone control is disabled for this assistant.',
                tool: name,
              );
            }
          }

          // Local tools
          final localResult = await LocalToolsService.tryHandleToolCall(
            name,
            args,
            assistant,
            onSpeakText: (text) async {
              final tts = contextProvider.read<TtsProvider>();
              if (!tts.isAvailable) {
                throw StateError('Text-to-speech is unavailable.');
              }
              unawaited(
                tts.speak(text).catchError((Object error, StackTrace stack) {
                  FlutterError.reportError(
                    FlutterErrorDetails(
                      exception: error,
                      stack: stack,
                      library: 'Cuplivo local tools',
                      context: ErrorDescription('while playing text-to-speech'),
                    ),
                  );
                }),
              );
            },
          );
          if (localResult != null) {
            return localResult;
          }

          if (name == LocalToolNames.askUser && askUserEnabled) {
            if (askUserService == null) {
              return _toolError(
                error: 'ask_user_unavailable',
                message: 'Ask user interaction service is unavailable.',
                tool: name,
              );
            }
            try {
              final result = await askUserService.requestAnswer(
                toolCallId: (toolCallId?.trim().isNotEmpty == true)
                    ? toolCallId!.trim()
                    : '${name}_${DateTime.now().microsecondsSinceEpoch}',
                arguments: args,
                conversationId: conversationId,
              );
              return result.toJsonString();
            } on AskUserInvalidRequestException catch (e) {
              return _toolError(
                error: 'invalid_ask_user_request',
                message: e.message,
                tool: name,
              );
            }
          }

          if (BuiltInToolNames.functions.contains(name)) {
            throw const ToolPermissionException(
              'tool_disabled',
              'This built-in tool is unavailable for this request.',
            );
          }

          final retryName = name == 'ask_user_input' && askUserEnabled
              ? RequestToolDeclarations.current?.advertisedName(
                  LocalToolNames.askUser,
                )
              : null;
          return _toolError(
            error: 'unknown_tool',
            message: 'Unknown tool name.',
            tool: name,
            instruction: retryName == null
                ? null
                : 'Retry using the full tool name `$retryName`.',
          );
        } on ToolPermissionException catch (e) {
          permission.byFullAccess = false;
          return ClientToolResult(
            _toolError(error: e.code, message: e.message, tool: name),
            metadata: {'toolPermissionError': e.code},
          );
        } catch (e) {
          // Catch unexpected exceptions and return error JSON to LLM
          // This prevents tool failures from terminating the chat flow
          return _toolError(
            error: 'execution_error',
            message: e.toString(),
            tool: name,
            instruction:
                'The tool execution failed unexpectedly. You may try again with different parameters or inform the user about the issue.',
          );
        }
      }

      final result = await execute();
      if (!permission.byFullAccess) return result;
      final client = ClientToolResult.fromHandler(result);
      return ClientToolResult(
        client.content,
        metadata: {...?client.metadata, 'toolPermission': 'fullAccess'},
      );
    };
  }

  /// Handle memory tool calls (§10).
  ///
  /// Returns null if the tool is not a memory tool or the relevant gate is off.
  Future<String?> _handleMemoryToolCall(
    String name,
    Map<String, dynamic> args,
    Assistant? assistant, {
    String? conversationId,
    required bool Function() canUseUserProfile,
  }) async {
    final settings = contextProvider.read<SettingsProvider>();
    if (settings.legacyMemoryMode) {
      if (MemoryTools.allToolNames.contains(name)) return null;
      return _handleLegacyMemoryToolCall(name, args, assistant);
    }

    if (assistant == null) return null;
    if (!MemoryTools.allToolNames.contains(name)) return null;

    final memoryV2 = contextProvider.read<MemoryProviderV2>();
    ChatService? chatService;
    try {
      chatService = contextProvider.read<ChatService>();
    } catch (_) {
      chatService = null;
    }

    MemoryPipelineService? pipeline;
    try {
      pipeline = contextProvider.read<MemoryPipelineService>();
    } catch (_) {
      pipeline = null;
    }

    Future<String> Function(String prompt)? memoryLlmCall;
    final provKey = settings.memoryModelProvider;
    final mdlId = settings.memoryModelId;
    if (provKey != null && mdlId != null) {
      final cfg = settings.getProviderConfig(provKey);
      final reasoning = settings.memoryModelThinkingEnabled
          ? (assistant.reasoning ?? ReasoningRequest.auto)
          : ReasoningRequest.off;
      memoryLlmCall = (prompt) => ChatApiService.generateText(
        attribution: UsageAttribution(
          UsagePurpose.memory,
          conversationId: conversationId,
          assistantId: assistant.id,
        ),
        conversationId: conversationId,
        config: cfg,
        modelId: mdlId,
        prompt: prompt,
        reasoning: reasoning,
      );
    }

    final temporary =
        chatService?.isTemporaryConversation(conversationId) ?? false;
    return MemoryTools.handle(
      name: name,
      args: args,
      assistant: assistant,
      canUseUserProfile: canUseUserProfile,
      repository: memoryV2.repository,
      chatRepository: memoryV2.chatRepository,
      chatService: chatService,
      conversationId: conversationId,
      // Reload without changing which assistants the open memory UI is showing.
      onMutated: memoryV2.reloadCurrentScope,
      smartAdd: pipeline?.smartAdd,
      promptLang: settings.resolvedMemoryPromptLang,
      memoryLlmCall: memoryLlmCall,
      smartAddPromptZh: settings.memorySmartAddPromptZh,
      smartAddPromptEn: settings.memorySmartAddPromptEn,
      // Temporary chats are discarded on exit; their tool traces must not linger.
      traceRecorder: temporary ? null : pipeline?.traceRecorder,
      conversationTitle: conversationId == null
          ? null
          : chatService?.getConversation(conversationId)?.title,
    );
  }

  /// Handle legacy create/edit/delete_memory calls via [MemoryProvider].
  ///
  /// Returns null if memory is disabled or [name] is not a legacy memory tool.
  Future<String?> _handleLegacyMemoryToolCall(
    String name,
    Map<String, dynamic> args,
    Assistant? assistant,
  ) async {
    if (assistant?.enableMemory != true) return null;
    if (name != 'create_memory' &&
        name != 'edit_memory' &&
        name != 'delete_memory') {
      return null;
    }

    try {
      final mp = contextProvider.read<MemoryProvider>();

      if (name == 'create_memory') {
        final content = (args['content'] ?? '').toString();
        if (content.isEmpty) {
          return _toolError(
            error: 'invalid_memory_content',
            message: 'Memory content must not be empty.',
            tool: name,
          );
        }
        final m = await mp.add(assistantId: assistant!.id, content: content);
        return m.content;
      } else if (name == 'edit_memory') {
        final id = (args['id'] as num?)?.toInt() ?? -1;
        final content = (args['content'] ?? '').toString();
        if (id <= 0) {
          return _toolError(
            error: 'invalid_memory_id',
            message: 'Memory id must be a positive integer.',
            tool: name,
          );
        }
        if (content.isEmpty) {
          return _toolError(
            error: 'invalid_memory_content',
            message: 'Memory content must not be empty.',
            tool: name,
          );
        }
        final m = await mp.update(id: id, content: content);
        if (m == null) {
          return _toolError(
            error: 'memory_not_found',
            message: 'No memory record was found for id $id.',
            tool: name,
            instruction:
                'Use the available memory records shown in context, or create a new memory instead of editing a missing one.',
          );
        }
        return m.content;
      } else if (name == 'delete_memory') {
        final id = (args['id'] as num?)?.toInt() ?? -1;
        if (id <= 0) {
          return _toolError(
            error: 'invalid_memory_id',
            message: 'Memory id must be a positive integer.',
            tool: name,
          );
        }
        final ok = await mp.delete(id: id);
        if (!ok) {
          return _toolError(
            error: 'memory_not_found',
            message: 'No memory record was found for id $id.',
            tool: name,
            instruction:
                'Use the available memory records shown in context, or skip deleting a missing memory.',
          );
        }
        return 'deleted';
      }
    } catch (e) {
      return _toolError(
        error: 'memory_execution_error',
        message: e.toString(),
        tool: name,
        instruction:
            'The memory tool failed. Retry only after correcting the parameters, or inform the user about the issue.',
      );
    }

    return null;
  }
}
