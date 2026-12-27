import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/tts_provider.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:Cuplivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Cuplivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

/// The card's open action must not erase what the page was opened with.
///
/// A `wait: "user"` call opens its page with the call's snapshot. The card that
/// is drawn while the call is open has no result payload, so its page context
/// has empty params — and before #1165 that empty refresh replaced the stored
/// context, losing the arguments a page re-reads after a reload.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const conversationId = 'c1';
  const callId = 'call-1';
  final key = PluginRuntimeKey.conversation('cpl-card', conversationId);

  late Directory root;
  late PluginWebClient client;
  late _FakeView view;

  PluginSummary summary() => PluginSummary(
    id: 'cpl-card',
    name: 'Board',
    description: '',
    installed: true,
    enabled: true,
    availableBuiltin: false,
    capabilities: const <String>[
      PluginCapabilities.tools,
      PluginCapabilities.workspace,
    ],
    tools: <PluginToolSpec>[
      PluginToolSpec(
        name: 'board',
        description: 'play',
        parameters: const <String, dynamic>{},
        card: PluginToolCardSpec(
          title: '下一手并看棋盘',
          subtitle: '',
          open: 'side-panel',
        ),
        page: 'ui/index.html',
      ),
    ],
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_card_context');
    final catalogRoot = Directory(p.join(root.path, 'plugins'));
    final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-card'));
    await pluginDir.create(recursive: true);
    await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-card',
        'name': 'Board',
        'description': 'test',
        'version': '1.0.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'ui': 'ui/index.html',
        'capabilities': <String>['storage', 'workspace'],
      }),
    );
    await File(p.join(pluginDir.path, 'main.js')).writeAsString('var ok = 1;');
    await Directory(p.join(pluginDir.path, 'ui')).create();
    await File(p.join(pluginDir.path, 'ui', 'index.html')).writeAsString(
      '<!doctype html><html><body><p id="root"></p></body></html>',
    );

    view = _FakeView();
    client = PluginWebClient(
      catalog: PluginCatalog(directory: catalogRoot),
      storeRoot: (_) => p.join(root.path, 'store'),
      mountView: (_) async => view,
    );
    // The wait handler opened this page for call-1 with the call's snapshot.
    await client.prepareInstance(
      key,
      context: const PluginPageContext(
        conversationId: conversationId,
        conversationTitle: 'Board',
        callId: callId,
        messageIndex: 1,
        params: <String, Object?>{'step': 1, 'turn': 'white'},
        locale: 'en',
      ),
    );
    PluginPageEngines.instance.mountable = false;
    // The page is on screen, which is the case where opening it again focuses
    // it instead of pushing a second route.
    PluginPageEngines.instance.reportVisibility(key, 'host', true);
  });

  tearDown(() async {
    await PluginPageEngines.instance.debugReset();
    if (await root.exists()) await root.delete(recursive: true);
    await client.dispose();
  });

  testWidgets('a card tapped open for the same call keeps the page params', (
    tester,
  ) async {
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    final plugins = _ClientProvider(client)..installed = [summary()];
    addTearDown(plugins.dispose);

    final message = ChatMessage(
      id: 'm1',
      role: 'assistant',
      content: '',
      conversationId: conversationId,
      parts: <MessagePart>[
        ToolCallPart(
          jsonEncode(<String, Object?>{
            'id': callId,
            'name': 'plg__cpl_card__board',
            'arguments': <String, Object?>{},
            'content': null,
          }),
        ),
      ],
    );

    Future<Map<String, Object?>> pageContext() async {
      final answer = await view.callFromPage(<String, Object?>{
        'kind': 'call',
        'op': 'context',
        'payload': <String, Object?>{},
      });
      return ((answer! as Map)['result'] as Map).cast<String, Object?>();
    }

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider(
            create: (_) =>
                TtsProvider(preferences: createBusinessTestPreferences()),
          ),
          ChangeNotifierProvider(create: (_) => ToolApprovalService()),
          ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
          ChangeNotifierProvider<PluginProvider>.value(value: plugins),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ChatMessageWidget(
                message: message,
                showModelIcon: false,
                toolParts: const [
                  ToolUIPart(
                    id: callId,
                    toolName: 'plg__cpl_card__board',
                    arguments: <String, dynamic>{},
                    loading: true,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Open'), findsOneWidget);
    try {
      expect((await pageContext())['params'], <String, Object?>{
        'step': 1,
        'turn': 'white',
      });

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump();

      final kept = await pageContext();
      expect(kept['callId'], callId);
      expect(kept['params'], <String, Object?>{'step': 1, 'turn': 'white'});
    } finally {
      // The pool's idle timer was re-armed inside this fake-async body; cancel
      // it here, before the binding's pending-timer check.
      await client.dispose();
    }
  });
}

/// A WebView that is not a browser: the test answers as the page would.
final class _FakeView implements PluginWebView {
  Future<Object?> Function(Object? message)? _handler;

  Future<Object?> callFromPage(Object? message) => _handler!(message);

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
  }

  @override
  Future<void> loadDocument({
    required String html,
    required Directory folder,
    required String page,
  }) async {}

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {}

  @override
  Future<void> dispose() async {}
}

/// Opens pages through a real [PluginWebClient], as the provider does in the app.
final class _ClientProvider extends PluginProvider {
  _ClientProvider(this.client)
    : super(directoryLoader: () async => Directory.systemTemp);

  @override
  final PluginWebClient client;

  @override
  Future<bool> preparePageInstance(
    PluginRuntimeKey key, {
    PluginPageContext? context,
  }) async {
    await client.prepareInstance(key, context: context);
    return true;
  }
}
