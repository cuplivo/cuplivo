import 'dart:io';

import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/database/media_repository.dart';
import 'package:Cuplivo/core/providers/asr_provider.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/group_chat_provider.dart';
import 'package:Cuplivo/core/providers/chat_owners_provider.dart';
import 'package:Cuplivo/core/providers/backup_reminder_provider.dart';
import 'package:Cuplivo/core/providers/instruction_injection_provider.dart';
import 'package:Cuplivo/core/providers/mcp_provider.dart';
import 'package:Cuplivo/core/providers/quick_phrase_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/tag_provider.dart';
import 'package:Cuplivo/core/providers/update_provider.dart';
import 'package:Cuplivo/core/providers/user_provider.dart';
import 'package:Cuplivo/core/providers/workspace_provider.dart';
import 'package:Cuplivo/core/providers/world_book_provider.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/media/media_file_store.dart';
import 'package:Cuplivo/core/services/media/media_generation_runner.dart';
import 'package:Cuplivo/core/services/workspace/workspace_runtime.dart';
import 'package:Cuplivo/features/home/widgets/message_list_view.dart';
import 'package:Cuplivo/features/media/providers/media_creation_controller.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_web_host.dart';
import 'package:Cuplivo/features/search/controllers/conversation_search_controller.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import 'business_test_harness.dart';

Future<void> pumpHomeUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 200 && !ready(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
  await tester.pumpAndSettle();
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

Future<void> finishHomeIo(WidgetTester tester, Future<void> operation) async {
  var done = false;
  Object? error;
  operation.then<void>(
    (_) => done = true,
    onError: (Object value) {
      error = value;
      done = true;
    },
  );
  for (var i = 0; i < 500 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  expect(done, isTrue, reason: 'home operation did not finish');
  if (error != null) throw error!;
}

Future<SettingsProvider> pumpHomePage(
  WidgetTester tester, {
  required Widget home,
  required Future<void> Function(ChatService chat, String? assistantId) seed,
  bool withCreation = false,
  PluginProvider? plugins,
  List<NavigatorObserver> navigatorObservers = const <NavigatorObserver>[],
  void Function(PluginWebHostState state)? onPluginHost,
}) async {
  late BusinessTestHarness harness;
  late Directory root;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late ChatService chat;
  MediaGenerationRunner? runner;
  MediaCreationController? media;
  final oldPaths = PathProviderPlatform.instance;
  await tester.runAsync(() async {
    root = await Directory.systemTemp.createTemp('home-page-test-');
    PathProviderPlatform.instance = _Paths(root.path);
    harness = await BusinessTestHarness.create();
    settings = SettingsProvider(harness.preferences);
    assistants = AssistantProvider(preferences: harness.preferences);
    await Future.wait([settings.loaded, assistants.loaded]);
    await settings.setNewChatOnLaunch(false);
    chat = ChatService(
      existingRepository: ChatDatabaseRepository(harness.database),
    );
    await seed(chat, assistants.currentAssistantId);
    if (withCreation) {
      runner = MediaGenerationRunner(
        repository: MediaRepository(harness.database),
        files: const MediaFileStore(),
      );
      await runner!.initialized;
      media = MediaCreationController(
        runner: runner!,
        settings: settings,
        preferences: harness.preferences,
      );
    }
  });
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    // Composer disposal starts work in the fake-clock zone. Advance it
    // alongside real file/DB I/O until ChatService has flushed the draft.
    await finishHomeIo(tester, chat.close());
    media?.dispose();
    runner?.dispose();
    settings.dispose();
    assistants.dispose();
    await tester.runAsync(() async {
      await harness.close();
      await root.delete(recursive: true);
    });
    PathProviderPlatform.instance = oldPaths;
  });

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settings),
        ChangeNotifierProvider.value(value: assistants),
        ChangeNotifierProvider(
          create: (_) =>
              GroupChatProvider(store: ExtensionEntityStore(harness.database)),
        ),
        ChangeNotifierProvider(
          create: (ctx) => ChatOwnersProvider(
            assistants: ctx.read<AssistantProvider>(),
            groups: ctx.read<GroupChatProvider>(),
            preferences: harness.preferences,
          ),
        ),
        ChangeNotifierProvider.value(value: chat),
        if (media != null)
          ChangeNotifierProvider<MediaCreationController>.value(value: media!),
        ChangeNotifierProvider(create: (_) => WorkspaceRuntimeProvider()),
        ChangeNotifierProvider(
          create: (_) =>
              WorkspaceProvider(store: ExtensionEntityStore(harness.database)),
        ),
        ChangeNotifierProvider(create: (_) => AsrProvider()),
        ChangeNotifierProvider(
          create: (_) => UserProvider(preferences: harness.preferences),
        ),
        ChangeNotifierProvider(
          create: (_) => BackupReminderProvider(
            preferences: harness.preferences,
            autoLoad: false,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) => TagProvider(preferences: harness.preferences),
        ),
        ChangeNotifierProvider(create: (_) => UpdateProvider()),
        ChangeNotifierProvider(
          create: (_) => McpProvider(preferences: harness.preferences),
        ),
        ChangeNotifierProvider(
          create: (_) => ConversationSearchController(
            chatService: chat,
            assistantProvider: assistants,
            businessPreferences: harness.preferences,
          ),
        ),
        ChangeNotifierProvider(
          create: (_) => QuickPhraseProvider(preferences: harness.preferences),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              InstructionInjectionProvider(preferences: harness.preferences),
        ),
        ChangeNotifierProvider(
          create: (_) => WorldBookProvider(preferences: harness.preferences),
        ),
        if (plugins != null)
          ChangeNotifierProvider<PluginProvider>.value(value: plugins),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        navigatorObservers: navigatorObservers,
        // The host wraps the navigator in the app itself (`main.dart`'s
        // `MaterialApp.builder`), not around the `MaterialApp`: a full-window
        // panel draws a bar that reads `MaterialLocalizations`.
        builder: onPluginHost == null
            ? null
            : (context, child) => PluginWebHost(
                // A widget test has no platform view, and the claim bookkeeping
                // is what these cases measure.
                mountable: false,
                buildHost: onPluginHost,
                child: child ?? const SizedBox.shrink(),
              ),
        home: home,
      ),
    ),
  );
  await pumpHomeUntil(tester, () {
    final list = tester.widget<MessageListView>(find.byType(MessageListView));
    return list.messages.isNotEmpty && !list.isLoadingWindow;
  });
  return settings;
}
