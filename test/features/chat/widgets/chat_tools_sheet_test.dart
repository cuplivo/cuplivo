import 'package:Cuplivo/core/models/conversation_mcp_settings.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/media_creation.dart';
import 'package:Cuplivo/core/models/workspace_binding.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/environment_provider.dart';
import 'package:Cuplivo/core/providers/mcp_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/workspace_provider.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/core/services/sandbox/environment_manager.dart';
import 'package:Cuplivo/core/services/workspace/workspace_runtime.dart';
import 'package:Cuplivo/features/chat/widgets/chat_tools_sheet.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/provider/pages/providers_page.dart';
import 'package:Cuplivo/desktop/tools_popover.dart';
import 'package:Cuplivo/features/home/services/local_tool_labels.dart';
import 'package:Cuplivo/features/home/services/local_tools_service.dart';
import 'package:Cuplivo/features/workspace/widgets/workspace_section.dart';
import 'package:Cuplivo/features/workspace/pages/workspace_settings_page.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/ios_switch.dart';
import 'package:Cuplivo/shared/widgets/ios_tactile.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => p.join(path, 'cache');

  @override
  Future<String?> getTemporaryPath() async => p.join(path, 'tmp');
}

class _FakeChatService extends ChatService {
  _FakeChatService(this.conversation);

  Conversation? conversation;
  @override
  String? get currentConversationId => conversation?.id;

  @override
  Conversation? getConversation(String id) =>
      conversation?.id == id ? conversation : null;

  @override
  Future<void> setConversationMcpServers(
    String conversationId,
    List<String>? ids,
  ) async {
    final current = getConversation(conversationId)!;
    conversation = current.copyWith(
      mcpServerIds: ids ?? [],
      extras: ConversationMcpSettings.updateExtras(
        current.extras,
        override: ids != null,
      ),
    );
    notifyListeners();
  }

  @override
  Future<void> updateConversationExtras(
    String conversationId,
    Map<String, dynamic> Function(Map<String, dynamic> current) update, {
    Conversation? expectedOwner,
  }) async {
    final current = getConversation(conversationId);
    if (current == null) return;
    conversation = current.copyWith(
      extras: update(Map<String, dynamic>.from(current.extras)),
    );
    notifyListeners();
  }
}

class _FakeMcpProvider extends McpProvider {
  _FakeMcpProvider({required super.preferences});

  List<McpServerConfig> fakeServers = const <McpServerConfig>[];
  final workspaceCatalogs = <McpWorkspaceScope, List<McpToolConfig>>{};
  @override
  List<McpToolConfig> cachedWorkspaceTools(McpWorkspaceScope scope) =>
      workspaceCatalogs[scope] ?? const [];
  @override
  McpStatus statusForScope(McpWorkspaceScope scope) =>
      workspaceCatalogs.containsKey(scope)
      ? McpStatus.connected
      : McpStatus.onDemand;

  @override
  List<McpServerConfig> get servers => fakeServers;

  @override
  McpStatus statusFor(String id) => McpStatus.connected;

  @override
  List<McpServerConfig> get connectedServers => fakeServers;

  @override
  bool get hasAnyEnabled => fakeServers.isNotEmpty;
}

McpServerConfig _server(String id, String name, {int tools = 2}) {
  return McpServerConfig(
    id: id,
    enabled: true,
    name: name,
    transport: McpTransportType.sse,
    tools: [
      for (var i = 0; i < tools; i++)
        McpToolConfig(enabled: i == 0, name: '$id-tool-$i'),
    ],
  );
}

/// One plugin as a tools panel reads it: the manifest's tools, and whether the
/// plugin itself is switched on.
PluginSummary _plugin({
  required String id,
  required String name,
  required bool enabled,
  List<String> tools = const <String>['board'],
}) {
  return PluginSummary(
    id: id,
    name: name,
    description: 'test plugin',
    installed: true,
    enabled: enabled,
    availableBuiltin: false,
    capabilities: const <String>[PluginCapabilities.tools],
    tools: [
      for (final tool in tools)
        PluginToolSpec(
          name: tool,
          description: tool,
          parameters: const <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{},
          },
          card: PluginToolCardSpec(
            title: 'Card $tool',
            subtitle: 'subtitle',
            open: 'side-panel',
          ),
          page: 'ui/index.html',
        ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;
  late AppDatabase database;
  late WorkspaceProvider workspaces;
  late EnvironmentProvider environment;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late _FakeMcpProvider mcp;
  late PluginProvider plugins;
  late BusinessPreferences uiPreferences;
  late String assistantId;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('kelivo_chat_tools_sheet_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
    workspaces = WorkspaceProvider(store: ExtensionEntityStore(database));
    await workspaces.loaded;
    // Every createBusinessTestPreferences() call resets the SharedPreferences
    // mock store, so build them all up front: doing it while a provider load
    // is in flight swaps the store out from under it.
    final settingsPreferences = createBusinessTestPreferences();
    final environmentPreferences = createBusinessTestPreferences();
    final assistantPreferences = createBusinessTestPreferences();
    final mcpPreferences = createBusinessTestPreferences();
    uiPreferences = createBusinessTestPreferences();
    await uiPreferences.load();
    settings = SettingsProvider(settingsPreferences);
    environment = EnvironmentProvider(preferences: environmentPreferences);
    await environment.loaded;
    mcp = _FakeMcpProvider(preferences: mcpPreferences);
    plugins = PluginProvider(directoryLoader: () async => tempDir);
    await assistantPreferences.load();
    assistantId = 'assistant-under-test';
    await assistantPreferences.setString(
      'assistants_v1',
      jsonEncode([Assistant(id: assistantId, name: 'Tester').toJson()]),
    );
    await assistantPreferences.setString(
      'current_assistant_id_v1',
      assistantId,
    );
    assistants = AssistantProvider(preferences: assistantPreferences);
    await assistants.loaded;
    await settings.loaded;
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPathProvider;
    await database.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<AppLocalizations> pumpSheet(
    WidgetTester tester, {
    List<McpServerConfig> servers = const [],
    Conversation? conversation,
    bool desktop = false,
    bool Function(String providerKey, String modelId)? modelSupportsTools,
  }) async {
    mcp.fakeServers = servers;
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final anchor = GlobalKey();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<WorkspaceProvider>.value(value: workspaces),
          ChangeNotifierProvider<ChatService>(
            create: (_) => _FakeChatService(conversation),
          ),
          ChangeNotifierProvider<WorkspaceRuntimeProvider>(
            create: (_) => WorkspaceRuntimeProvider(),
          ),
          ChangeNotifierProvider<EnvironmentProvider>.value(value: environment),
          ChangeNotifierProvider<AssistantProvider>.value(value: assistants),
          ChangeNotifierProvider<McpProvider>.value(value: mcp),
          ChangeNotifierProvider<PluginProvider>.value(value: plugins),
          Provider<BusinessPreferences>.value(value: uiPreferences),
          Provider<EnvironmentManager?>.value(value: null),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AppSnackBarOverlay(
            child: Scaffold(
              body: desktop
                  ? Builder(
                      builder: (context) => Align(
                        alignment: Alignment.bottomCenter,
                        child: SizedBox(
                          key: anchor,
                          width: 400,
                          height: 44,
                          child: TextButton(
                            onPressed: () => showDesktopToolsPopover(
                              context,
                              anchorKey: anchor,
                              assistantId: assistantId,
                              conversationId: conversation?.id,
                              supportsModelTools: true,
                              modelSupportsTools: modelSupportsTools,
                            ),
                            child: const Text('Open tools'),
                          ),
                        ),
                      ),
                    )
                  : ChatToolsSheet(
                      assistantId: assistantId,
                      conversationId: conversation?.id,
                      modelSupportsTools: modelSupportsTools,
                    ),
            ),
          ),
        ),
      ),
    );
    if (desktop) await tester.tap(find.text('Open tools'));
    await tester.pump();
    return AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
  }

  for (final desktop in [false, true]) {
    testWidgets(
      'the conversation shows its own MCP tool count and on-demand state, desktop=$desktop',
      (tester) async {
        await tester.runAsync(
          () => uiPreferences.setStringList(
            'display_chat_tools_expanded_groups_v1',
            ['mcp'],
          ),
        );
        final shared = _server('shared', 'Workspace service').copyWith(
          transport: McpTransportType.stdio,
          followConversationWorkspace: true,
        );
        mcp.workspaceCatalogs[(serverId: shared.id, workspaceId: 'A')] = [
          shared.tools.first,
        ];
        final conversation = Conversation(
          title: 'Target',
          assistantId: assistantId,
          extras: const WorkspaceBinding(workspaceId: 'A').applyTo({}),
        );
        final l10n = await pumpSheet(
          tester,
          desktop: desktop,
          conversation: conversation,
          servers: [shared],
        );
        final row = find.byKey(
          desktop
              ? const ValueKey('desktop-tools-mcp-shared')
              : ChatToolsSheet.mcpServerKey('shared'),
        );
        if (desktop) await tester.scrollUntilVisible(row, 250);
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: row, matching: find.text('1/1')),
          findsOneWidget,
        );
        final chat = tester.element(find.byType(Scaffold)).read<ChatService>();
        await chat.updateConversationExtras(
          conversation.id,
          const WorkspaceBinding(workspaceId: 'B').applyTo,
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: row, matching: find.text(l10n.mcpStatusOnDemand)),
          findsOneWidget,
        );
      },
    );
    testWidgets(
      'app control opt-in can be cancelled and is shown once, desktop=$desktop',
      (tester) async {
        final l = await pumpSheet(tester, desktop: desktop);
        if (!desktop) {
          await tester.tap(find.text(l.assistantEditPageLocalToolsTab));
        }
        await tester.pumpAndSettle();
        final title = find.text(l.appControlTitle);
        Future<void> tapControl({bool reopen = false}) async {
          if (desktop && reopen) {
            await tester.tap(find.text('Open tools'));
            await tester.pumpAndSettle();
          }
          await tester.scrollUntilVisible(
            title,
            180,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          await tester.tap(title);
          await tester.pumpAndSettle();
        }

        await tapControl();
        expect(find.text(l.appControlEnableTitle), findsOneWidget);
        for (final label in [l.homePageCancel, l.appControlEnableAction]) {
          final press = find.ancestor(
            of: find.text(label),
            matching: find.byType(IosCardPress),
          );
          expect(tester.widget<IosCardPress>(press).focusable, isTrue);
          expect(
            find.descendant(of: press, matching: find.byType(InkWell)),
            findsNothing,
          );
        }
        await tester.tap(find.text(l.homePageCancel));
        await tester.pumpAndSettle();
        expect(
          assistants.getById(assistantId)!.localToolIds,
          isNot(contains('kelivo')),
        );
        await tapControl(reopen: true);
        await tester.tap(find.text(l.appControlEnableAction));
        await tester.pumpAndSettle();
        expect(
          assistants.getById(assistantId)!.localToolIds,
          contains('kelivo'),
        );
        await tapControl(reopen: true);
        await tapControl();
        expect(find.text(l.appControlEnableTitle), findsNothing);
      },
      variant: TargetPlatformVariant.only(
        desktop ? TargetPlatform.macOS : TargetPlatform.android,
      ),
    );
    testWidgets('local tools omit the image recall switch, desktop=$desktop', (
      tester,
    ) async {
      final l10n = await pumpSheet(
        tester,
        conversation: Conversation(id: 'images', title: 'Images'),
        desktop: desktop,
      );
      if (!desktop) {
        await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
      }
      await tester.pumpAndSettle();
      final lastTool = localToolTitle(l10n, availableLocalToolIds().last);
      await tester.scrollUntilVisible(
        find.text(lastTool),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text(l10n.workspaceToolTitleViewImage), findsNothing);
      expect(find.text(l10n.imageContextAllowRecall), findsNothing);
    });

    testWidgets(
      desktop
          ? 'desktop tools popover omits workspace controls'
          : 'keyboard folds workspace and announces state on mobile',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await tester.runAsync(
          () => uiPreferences.setStringList(
            'display_chat_tools_expanded_groups_v1',
            ['mcp', if (desktop) 'workspace'],
          ),
        );
        final l10n = await pumpSheet(tester, desktop: desktop);
        await tester.pumpAndSettle();
        final title = find.text(l10n.workspacesTitle);
        if (desktop) {
          final position = tester
              .state<ScrollableState>(find.byType(Scrollable).first)
              .position;
          position.jumpTo(position.maxScrollExtent);
          await tester.pumpAndSettle();
          expect(title, findsNothing);
          expect(find.byType(WorkspaceSection), findsNothing);
          expect(tester.takeException(), isNull);
          semantics.dispose();
          return;
        }
        await tester.scrollUntilVisible(
          title,
          250,
          scrollable: find.byType(Scrollable).first,
        );
        final header = find.ancestor(
          of: title,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.expanded != null,
          ),
        );
        expect(
          tester.getSemantics(header).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        Focus.of(tester.element(title)).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(header).flagsCollection.isExpanded,
          Tristate.isTrue,
        );
        expect(find.byType(WorkspaceSection), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(header).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        expect(find.byType(WorkspaceSection), findsNothing);
        expect(tester.takeException(), isNull);
        semantics.dispose();
      },
    );
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      'workspace row settings opens the existing workspace and environment page on $platform',
      (tester) async {
        final workspace = await tester.runAsync(
          () => workspaces.create(name: 'Test workspace'),
        );
        final l10n = await pumpSheet(
          tester,
          conversation: Conversation(
            title: 'Chat',
            extras: WorkspaceBinding(workspaceId: workspace!.id).applyTo({}),
          ),
        );
        await tester.pumpAndSettle();
        final action = find.byKey(WorkspaceSection.manageKey);
        final files = find.byKey(WorkspaceSection.filesKey);
        expect(
          find.descendant(
            of: find.byKey(WorkspaceSection.nameKey),
            matching: action,
          ),
          findsOneWidget,
        );
        expect(
          tester.getCenter(action).dx,
          lessThan(tester.getCenter(files).dx),
        );
        expect(tester.getCenter(action).dy, tester.getCenter(files).dy);
        await tester.ensureVisible(action);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(find.byType(WorkspaceSettingsPage), findsOneWidget);
        expect(find.text(l10n.settingsPageWorkspace), findsOneWidget);
        expect(find.text(l10n.workspaceEnvTitle), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  for (final desktop in [false, true]) {
    testWidgets(
      'image tool requires choosing a default before enabling, desktop=$desktop',
      (tester) async {
        const hapticChannel = MethodChannel('haptic_feedback');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(hapticChannel, (_) async => null);
        addTearDown(
          () => messenger.setMockMethodCallHandler(hapticChannel, null),
        );
        const model = 'gpt-image-2';
        final provider = ProviderConfig(
          id: 'images-test',
          name: 'Test image provider',
          enabled: true,
          apiKey: 'fixture',
          baseUrl: 'https://images.example.test/v1',
          models: const [model],
        );
        await tester.runAsync(
          () => settings.setProviderConfig(provider.id, provider),
        );
        final l10n = await pumpSheet(tester, desktop: desktop);
        if (!desktop) {
          await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
        }
        await tester.pumpAndSettle();
        final configure = find.text(l10n.creationSelectDefaultImage);
        expect(configure, findsOneWidget);
        await tester.tap(configure);
        await tester.pumpAndSettle();
        expect(find.text(model), findsOneWidget);
        expect(
          assistants.getById(assistantId)!.localToolIds,
          isNot(contains(LocalToolNames.generateImage)),
        );
        Navigator.of(tester.element(find.text(model))).pop();
        await tester.pumpAndSettle();
        expect(settings.creationModel(CreationModelSlot.image), isNull);
        expect(
          assistants.getById(assistantId)!.localToolIds,
          isNot(contains(LocalToolNames.generateImage)),
        );
        if (desktop) {
          await tester.tap(find.text('Open tools'));
          await tester.pumpAndSettle();
        }
        await tester.tap(configure);
        await tester.pumpAndSettle();
        await tester.tap(find.text(model));
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(settings.creationModel(CreationModelSlot.image), (
          providerKey: provider.id,
          modelId: model,
        ));
        expect(
          assistants.getById(assistantId)!.localToolIds,
          contains(LocalToolNames.generateImage),
        );
      },
      variant: TargetPlatformVariant.only(
        desktop ? TargetPlatform.macOS : TargetPlatform.iOS,
      ),
    );
  }

  testWidgets(
    'a previously enabled image tool shows setup instead of an active switch when its model is missing',
    (tester) async {
      final assistant = assistants.getById(assistantId)!;
      await tester.runAsync(
        () => assistants.updateAssistant(
          assistant.copyWith(localToolIds: [LocalToolNames.generateImage]),
        ),
      );
      final l10n = await pumpSheet(tester);
      await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
      await tester.pumpAndSettle();
      final row = find.byKey(
        ChatToolsSheet.localToolKey(LocalToolNames.generateImage),
      );
      expect(
        tester
            .widget<IosSwitch>(
              find.descendant(of: row, matching: find.byType(IosSwitch)),
            )
            .value,
        isFalse,
      );
      expect(find.text(l10n.creationSelectDefaultImage), findsOneWidget);
      await tester.tap(find.text(l10n.creationSelectDefaultImage));
      await tester.pumpAndSettle();
      expect(find.byType(ProvidersPage), findsOneWidget);
      expect(settings.creationModel(CreationModelSlot.image), isNull);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('tool sheet has no standalone browser entry', (tester) async {
    await pumpSheet(tester);
    expect(find.byKey(const ValueKey('chat-tools-open-browser')), findsNothing);
  });

  testWidgets('shows the local tools group folded with an enabled count', (
    tester,
  ) async {
    final l10n = await pumpSheet(tester);

    expect(find.byKey(ChatToolsSheet.localGroupKey), findsOneWidget);
    expect(
      find.text('0/${availableLocalToolIds().length}'),
      findsOneWidget,
      reason: 'the folded header still reports how many tools are on',
    );
    expect(
      find.byKey(ChatToolsSheet.localToolKey(LocalToolNames.timeInfo)),
      findsNothing,
      reason: 'local tools start folded',
    );
    expect(find.text(l10n.assistantEditPageLocalToolsTab), findsOneWidget);
  });

  testWidgets('unfolding local tools keeps the count alongside the rows', (
    tester,
  ) async {
    final l10n = await pumpSheet(tester);
    final count = '0/${availableLocalToolIds().length}';
    expect(find.text(count), findsOneWidget);

    await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
    await tester.pumpAndSettle();

    expect(
      find.text(count),
      findsOneWidget,
      reason: 'the enabled count stays visible while choosing tools',
    );
    expect(
      find.byKey(ChatToolsSheet.localToolKey(LocalToolNames.timeInfo)),
      findsOneWidget,
    );
  });

  testWidgets('reopening the sheet restores the last fold state', (
    tester,
  ) async {
    final l10n = await pumpSheet(tester);
    final timeInfo = find.byKey(
      ChatToolsSheet.localToolKey(LocalToolNames.timeInfo),
    );
    expect(timeInfo, findsNothing);

    await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
    await tester.pumpAndSettle();
    expect(timeInfo, findsOneWidget);
    // The write goes through SQLite, which the fake clock does not advance.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );

    // Tear the sheet down and open a fresh one, as reopening it would.
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpSheet(tester);

    expect(
      timeInfo,
      findsOneWidget,
      reason: 'the group the user opened stays open next time',
    );
  });

  testWidgets('unfolding local tools and tapping one enables it', (
    tester,
  ) async {
    final l10n = await pumpSheet(tester);

    await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
    await tester.pumpAndSettle();

    final row = find.byKey(
      ChatToolsSheet.localToolKey(LocalToolNames.timeInfo),
    );
    expect(row, findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(
      assistants.getById(assistantId)!.localToolIds,
      contains(LocalToolNames.timeInfo),
    );
    // AssistantProvider notifies only after persisting, which needs real async
    // time the fake clock does not advance.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();

    final enabledCount = '1/${availableLocalToolIds().length}';
    expect(
      find.text(enabledCount),
      findsOneWidget,
      reason: 'the count updates while the local tools remain expanded',
    );

    await tester.tap(find.text(l10n.assistantEditPageLocalToolsTab));
    await tester.pumpAndSettle();
    expect(find.text(enabledCount), findsOneWidget);
  });

  testWidgets('hides the MCP group when nothing is connected', (tester) async {
    await pumpSheet(tester);
    expect(find.byKey(ChatToolsSheet.mcpGroupKey), findsNothing);
  });

  testWidgets('a member whose model cannot call tools gets no tool rows', (
    tester,
  ) async {
    await tester.runAsync(
      () => assistants.updateAssistant(
        assistants
            .getById(assistantId)!
            .copyWith(chatModelProvider: 'p', chatModelId: 'm'),
      ),
    );
    await pumpSheet(
      tester,
      servers: [_server('s1', 'Alpha')],
      modelSupportsTools: (_, _) => false,
    );
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
    // A group opens this sheet for the whole roster, so the gate has to be the
    // member on show: a model that cannot call tools is offered none.
    expect(find.byKey(ChatToolsSheet.localGroupKey), findsNothing);
    expect(find.byKey(ChatToolsSheet.mcpGroupKey), findsNothing);
    // ...and the panel says why instead of showing an empty body.
    expect(find.text(l10n.chatToolsEmptyModelCannotUseTools), findsOneWidget);
    // The workspace binding is the conversation's, not the model's.
    expect(find.byKey(ChatToolsSheet.workspaceGroupKey), findsOneWidget);
  });

  testWidgets('the same roster keeps its tool rows for a capable model', (
    tester,
  ) async {
    await tester.runAsync(
      () => assistants.updateAssistant(
        assistants
            .getById(assistantId)!
            .copyWith(chatModelProvider: 'p', chatModelId: 'm'),
      ),
    );
    await pumpSheet(
      tester,
      servers: [_server('s1', 'Alpha')],
      modelSupportsTools: (_, _) => true,
    );
    await tester.pumpAndSettle();

    expect(find.byKey(ChatToolsSheet.localGroupKey), findsOneWidget);
    expect(find.byKey(ChatToolsSheet.mcpGroupKey), findsOneWidget);
  });

  testWidgets('MCP servers toggle the assistant selection', (tester) async {
    final l10n = await pumpSheet(tester, servers: [_server('s1', 'Alpha')]);

    final header = find.byKey(ChatToolsSheet.mcpGroupKey);
    expect(header, findsOneWidget);
    expect(
      find.descendant(of: header, matching: find.text('0/1')),
      findsOneWidget,
    );
    final row = find.byKey(ChatToolsSheet.mcpServerKey('s1'));
    expect(row, findsOneWidget);
    expect(find.text('Alpha'), findsOneWidget);

    await tester.tap(
      find.descendant(of: row, matching: find.byType(IosSwitch)),
    );
    await tester.pumpAndSettle();
    expect(assistants.getById(assistantId)!.mcpServerIds, ['s1']);

    // AssistantProvider notifies only after persisting, so the row would still
    // be reading the pre-toggle selection without real async time.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: header, matching: find.text('1/1')),
      findsOneWidget,
    );
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(assistants.getById(assistantId)!.mcpServerIds, isEmpty);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: header, matching: find.text('0/1')),
      findsOneWidget,
    );

    await tester.tap(find.text(l10n.mcpAssistantSheetTitle));
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    expect(
      find.descendant(of: header, matching: find.text('0/1')),
      findsOneWidget,
    );
  });

  for (final desktop in [false, true]) {
    testWidgets(
      'MCP customization stays in this conversation (desktop: $desktop)',
      (tester) async {
        await tester.runAsync(
          () => assistants.updateAssistant(
            assistants
                .getById(assistantId)!
                .copyWith(mcpServerIds: ['s1'], allowConversationMcp: true),
          ),
        );
        final conversation = Conversation(
          id: 'custom',
          title: 'Custom',
          assistantId: assistantId,
        );
        final l10n = await pumpSheet(
          tester,
          conversation: conversation,
          desktop: desktop,
          servers: [_server('s1', 'Alpha'), _server('s2', 'Beta')],
        );
        await tester.pumpAndSettle();
        final chat =
            tester.element(find.byType(Scaffold)).read<ChatService>()
                as _FakeChatService;
        final inheritKey = ValueKey(
          desktop ? 'desktop-tools-mcp-inherit' : 'chat-tools-mcp-inherit',
        );
        if (desktop) {
          await tester.scrollUntilVisible(find.byKey(inheritKey), 250);
          await tester.pumpAndSettle();
        }
        expect(find.byKey(inheritKey), desktop ? findsOneWidget : findsNothing);
        expect(find.textContaining(l10n.mcpSelectionInherited), findsWidgets);
        if (!desktop) {
          expect(
            find.text('${l10n.mcpSelectionInherited} · 1/2'),
            findsOneWidget,
          );
        }
        final beta = find.byKey(
          desktop
              ? const ValueKey('desktop-tools-mcp-s2')
              : ChatToolsSheet.mcpServerKey('s2'),
        );
        await tester.ensureVisible(beta);
        await tester.tap(beta);
        await tester.pumpAndSettle();
        expect(chat.conversation!.mcpServerIds, ['s1', 's2']);
        expect(ConversationMcpSettings.isOverridden(chat.conversation), isTrue);
        expect(assistants.getById(assistantId)!.mcpServerIds, ['s1']);
        expect(find.textContaining(l10n.mcpSelectionCustom), findsWidgets);
        if (!desktop) {
          expect(find.text('${l10n.mcpSelectionCustom} · 2/2'), findsOneWidget);
        }

        await tester.tap(
          find.byKey(
            ValueKey(
              desktop ? 'desktop-tools-mcp-clear' : 'chat-tools-mcp-clear',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(chat.conversation!.mcpServerIds, isEmpty);
        expect(ConversationMcpSettings.isOverridden(chat.conversation), isTrue);
        if (!desktop) {
          expect(find.text('${l10n.mcpSelectionCustom} · 0/2'), findsOneWidget);
        }
        if (desktop) {
          await tester.tap(find.text('Open tools'));
          await tester.pumpAndSettle();
        }
        final custom = chat.conversation!;
        await tester.runAsync(
          () => assistants.updateAssistant(
            assistants
                .getById(assistantId)!
                .copyWith(allowConversationMcp: false),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(inheritKey), findsNothing);
        expect(
          ConversationMcpSettings.effectiveServerIds(
            assistants.getById(assistantId),
            chat.conversation,
          ),
          ['s1'],
        );
        await tester.runAsync(
          () => assistants.updateAssistant(
            assistants
                .getById(assistantId)!
                .copyWith(allowConversationMcp: true),
          ),
        );
        await tester.pumpAndSettle();
        expect(chat.conversation, same(custom));
        expect(
          ConversationMcpSettings.effectiveServerIds(
            assistants.getById(assistantId),
            chat.conversation,
          ),
          isEmpty,
        );
        if (desktop) {
          await tester.scrollUntilVisible(find.byKey(inheritKey), 250);
        } else {
          await tester.ensureVisible(find.byKey(inheritKey));
        }
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(inheritKey));
        await tester.pumpAndSettle();
        expect(
          ConversationMcpSettings.isOverridden(chat.conversation),
          isFalse,
        );
        expect(
          ConversationMcpSettings.effectiveServerIds(
            assistants.getById(assistantId),
            chat.conversation,
          ),
          ['s1'],
        );
        expect(assistants.getById(assistantId)!.mcpServerIds, ['s1']);
        if (!desktop) {
          expect(
            find.text('${l10n.mcpSelectionInherited} · 1/2'),
            findsOneWidget,
          );
        }
      },
    );
  }

  testWidgets('workspace group hosts the workspace section', (tester) async {
    await pumpSheet(tester);

    expect(find.byKey(ChatToolsSheet.workspaceGroupKey), findsOneWidget);
    expect(find.byType(WorkspaceSection), findsOneWidget);
    expect(find.byKey(WorkspaceSection.bindKey), findsOneWidget);
  });

  for (final desktop in [false, true]) {
    testWidgets(
      'both tools panels list plugin tools, and a stopped plugin says why, desktop=$desktop',
      (tester) async {
        plugins.installed = [
          _plugin(
            id: 'cpl-on',
            name: 'Board',
            enabled: true,
            tools: const ['board', 'status'],
          ),
          _plugin(id: 'cpl-off', name: 'Stopped board', enabled: false),
        ];
        // One of the enabled plugin's two tools is on for this assistant.
        await tester.runAsync(
          () => assistants.updateAssistant(
            assistants
                .getById(assistantId)!
                .copyWith(
                  localToolIds: [pluginFunctionName('cpl-on', 'board')],
                ),
          ),
        );
        final l10n = await pumpSheet(tester, desktop: desktop);
        await tester.pumpAndSettle();

        final onRow = find.byKey(
          desktop
              ? const ValueKey('desktop-tools-plugin-cpl-on')
              : ChatToolsSheet.pluginKey('cpl-on'),
        );
        final offRow = find.byKey(
          desktop
              ? const ValueKey('desktop-tools-plugin-cpl-off')
              : ChatToolsSheet.pluginKey('cpl-off'),
        );
        if (desktop) {
          await tester.scrollUntilVisible(onRow, 250);
          await tester.pumpAndSettle();
        }
        expect(onRow, findsOneWidget);
        expect(offRow, findsOneWidget);

        // The stopped plugin says so where the count would be. (An exact match:
        // the row's own name also starts with "Stopped".)
        final stoppedLine =
            '${l10n.pluginStateDisabled} · '
            '${l10n.assistantLocalPluginToolsCount(1)}';
        expect(
          find.descendant(of: offRow, matching: find.text(stoppedLine)),
          findsOneWidget,
        );
        // …and tapping it changes nothing: a stopped plugin cannot be switched
        // on from here.
        final before = assistants.getById(assistantId)!.localToolIds.toList();
        await tester.tap(offRow);
        await tester.pumpAndSettle();
        expect(assistants.getById(assistantId)!.localToolIds, before);

        // The enabled plugin's row is a whole-suite switch, and it is already
        // on (one of its two tools is), so the first tap turns the suite off …
        await tester.tap(onRow);
        await tester.pumpAndSettle();
        // The write lands on a real database and the provider notifies only
        // after persisting, which needs real time the fake clock never gives.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(assistants.getById(assistantId)!.localToolIds, isEmpty);

        // … and the second switches every declared tool on.
        await tester.tap(onRow);
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(
          assistants.getById(assistantId)!.localToolIds,
          containsAll([
            pluginFunctionName('cpl-on', 'board'),
            pluginFunctionName('cpl-on', 'status'),
          ]),
        );
      },
    );
  }

  testWidgets('a group the stored value never mentions starts expanded', (
    tester,
  ) async {
    // The value predates the plugin group: it names the MCP group only. An old
    // build wrote only the open groups, so "absent" used to mean "folded" — and
    // the plugin group was folded forever for anyone who had folded anything.
    plugins.installed = [_plugin(id: 'cpl-on', name: 'Board', enabled: true)];
    await tester.runAsync(
      () => uiPreferences.setStringList(
        'display_chat_tools_expanded_groups_v1',
        ['mcp'],
      ),
    );
    await pumpSheet(tester);
    await tester.pumpAndSettle();

    expect(find.byKey(ChatToolsSheet.pluginKey('cpl-on')), findsOneWidget);
  });

  testWidgets('a plugin group the user folded stays folded', (tester) async {
    plugins.installed = [_plugin(id: 'cpl-on', name: 'Board', enabled: true)];
    await tester.runAsync(
      () => uiPreferences.setStringList(
        'display_chat_tools_expanded_groups_v1',
        ['mcp', 'plugins:folded'],
      ),
    );
    await pumpSheet(tester);
    await tester.pumpAndSettle();

    expect(find.byKey(ChatToolsSheet.pluginKey('cpl-on')), findsNothing);
  });

  for (final desktop in [false, true]) {
    testWidgets(
      'both tools panels name a plugin in the UI language, desktop=$desktop',
      (tester) async {
        // A real folder: the row's label comes from the manifest's locale map,
        // through the same relabel a language switch runs.
        await tester.runAsync(() async {
          final dir = Directory(p.join(tempDir.path, 'cpl-othello'));
          await dir.create(recursive: true);
          await File(p.join(dir.path, 'plugin.json')).writeAsString(
            jsonEncode(<String, Object?>{
              'schema': 1,
              'id': 'cpl-othello',
              'name': <String, String>{'en': 'Othello', 'zh': '黑白棋'},
              'description': <String, String>{
                'en': 'Play a game',
                'zh': '下一手并看棋盘',
              },
              'version': '0.3.1',
              'api': 1,
              'runtime': 'js',
              'entry': 'main.js',
              'capabilities': <String>['tools'],
              'tools': <Object?>[
                <String, Object?>{
                  'name': 'board',
                  'description': '看盘并落子',
                  'parameters': <String, Object?>{
                    'type': 'object',
                    'properties': <String, Object?>{},
                  },
                },
              ],
            }),
          );
          await File(
            p.join(dir.path, 'main.js'),
          ).writeAsString('var ready = true;');
          await plugins.refresh();
        });
        plugins.applyLocale('zh');

        await pumpSheet(tester, desktop: desktop);
        await tester.pumpAndSettle();
        final row = find.byKey(
          desktop
              ? const ValueKey('desktop-tools-plugin-cpl-othello')
              : ChatToolsSheet.pluginKey('cpl-othello'),
        );
        if (desktop) {
          await tester.scrollUntilVisible(row, 250);
          await tester.pumpAndSettle();
        }
        expect(
          find.descendant(of: row, matching: find.text('黑白棋')),
          findsOneWidget,
        );
        expect(find.text('Othello'), findsNothing);
      },
    );
  }

  testWidgets('workspace name appears once when expanded or folded', (
    tester,
  ) async {
    final workspace = (await tester.runAsync(
      () => workspaces.create(name: 'Test workspace'),
    ))!;
    final l10n = await pumpSheet(
      tester,
      conversation: Conversation(
        title: 'Chat',
        extras: WorkspaceBinding(workspaceId: workspace.id).applyTo({}),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(workspace.name), findsOneWidget);
    expect(find.byType(WorkspaceSection), findsOneWidget);

    await tester.tap(find.text(l10n.workspacesTitle));
    await tester.pumpAndSettle();

    expect(find.byType(WorkspaceSection), findsNothing);
    expect(find.text(workspace.name), findsOneWidget);

    await tester.tap(find.text(l10n.workspacesTitle));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceSection), findsOneWidget);
    expect(find.text(workspace.name), findsOneWidget);
  });
}
