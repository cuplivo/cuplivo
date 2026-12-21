import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/tts_provider.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Cuplivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_tools.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_tool_result_entry.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

/// A plugin tool's step shows what the plugin declared, not the model-facing
/// `plg__…` id — and its card row lives only while the call is open.
///
/// The same function draws the subagent timeline's activity line
/// (`subagent_step.dart` is a `part` of `chat_message_widget.dart`, so there is
/// one implementation, not two), which is why this test renders the chat step:
/// passing here is the plugin half of both.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  PluginSummary pluginSummary({String? cardTitle, String tool = 'board'}) =>
      PluginSummary(
        id: 'cpl-othello',
        name: '黑白棋',
        description: '下一手并看棋盘',
        installed: true,
        enabled: true,
        availableBuiltin: false,
        capabilities: const <String>[PluginCapabilities.tools],
        tools: [
          PluginToolSpec(
            name: tool,
            description: '看盘并落子',
            parameters: const <String, dynamic>{
              'type': 'object',
              'properties': <String, dynamic>{
                'move': {'type': 'string', 'title': '落子坐标'},
              },
            },
            card: cardTitle == null
                ? null
                : PluginToolCardSpec(
                    title: cardTitle,
                    subtitle: '副标题',
                    open: 'side-panel',
                  ),
            page: cardTitle == null ? null : 'ui/index.html',
          ),
        ],
      );

  Future<void> pumpStep(
    WidgetTester tester, {
    required String toolName,
    PluginSummary? summary,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    String? content = 'ok',
    bool loading = false,
  }) async {
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    final plugins = PluginProvider(
      directoryLoader: () async => Directory.systemTemp,
    );
    if (summary != null) plugins.installed = [summary];
    addTearDown(plugins.dispose);

    final message = ChatMessage(
      id: 'm1',
      role: 'assistant',
      content: '',
      conversationId: 'c1',
      parts: [
        ToolCallPart(
          jsonEncode(<String, Object?>{
            'id': 'call-1',
            'name': toolName,
            'arguments': arguments,
            'content': content,
          }),
        ),
      ],
    );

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
                toolParts: [
                  ToolUIPart(
                    id: 'call-1',
                    toolName: toolName,
                    arguments: arguments,
                    content: content,
                    loading: loading,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('a plugin step titled by its card, never by its function id', (
    tester,
  ) async {
    await pumpStep(
      tester,
      summary: pluginSummary(cardTitle: '下一手并看棋盘'),
      toolName: 'plg__cpl_othello__board',
    );

    // The step's own title reads the plugin's copy, not the function id. The
    // card row that used to repeat it went away with the settled call.
    expect(find.text('下一手并看棋盘'), findsOneWidget);
    expect(find.byType(PluginToolResultEntry), findsNothing);
    expect(find.textContaining('plg__cpl_othello__board'), findsNothing);
  });

  testWidgets('a settled plugin step draws no card row', (tester) async {
    await pumpStep(
      tester,
      summary: pluginSummary(cardTitle: '下一手并看棋盘'),
      toolName: 'plg__cpl_othello__board',
    );
    expect(find.byType(PluginToolResultEntry), findsNothing);
    expect(find.text('Open'), findsNothing);
  });

  testWidgets('an unresolved plugin step draws the card row', (tester) async {
    await pumpStep(
      tester,
      summary: pluginSummary(cardTitle: '下一手并看棋盘'),
      toolName: 'plg__cpl_othello__board',
      content: null,
      loading: true,
    );
    // The step title and the card's own title, which is the affordance for the
    // page this call is blocking on.
    expect(find.text('下一手并看棋盘'), findsNWidgets(2));
    expect(find.byType(PluginToolResultEntry), findsOneWidget);
    expect(find.text('Open'), findsOneWidget);
  });

  testWidgets('a settled plugin step opens the sheet that carries the card', (
    tester,
  ) async {
    await pumpStep(
      tester,
      summary: pluginSummary(cardTitle: '下一手并看棋盘'),
      toolName: 'plg__cpl_othello__board',
    );
    expect(find.byType(PluginToolResultEntry), findsNothing);

    await tester.tap(find.text('下一手并看棋盘'));
    await tester.pumpAndSettle();

    // The sheet, with the result it already printed, and the card it now
    // carries so the page stays one tap away after the call settles.
    expect(find.text('Arguments'), findsOneWidget);
    expect(find.text('Result'), findsOneWidget);
    expect(find.byType(PluginToolResultEntry), findsOneWidget);
    expect(find.text('Open'), findsOneWidget);
  });

  testWidgets('without a card the step falls back to the tool name', (
    tester,
  ) async {
    await pumpStep(
      tester,
      summary: pluginSummary(),
      toolName: 'plg__cpl_othello__board',
    );

    expect(find.text('board'), findsOneWidget);
    expect(find.textContaining('plg__cpl_othello__board'), findsNothing);
  });

  testWidgets('plugin_new(from:) is an edit; a template call is new', (
    tester,
  ) async {
    await pumpStep(
      tester,
      toolName: PluginCreatorToolNames.create,
      arguments: <String, dynamic>{'from': 'cpl-othello'},
    );
    expect(find.text('Edit plugin'), findsWidgets);
    expect(find.text('New plugin'), findsNothing);

    await pumpStep(tester, toolName: PluginCreatorToolNames.create);
    expect(find.text('New plugin'), findsWidgets);
    expect(find.text('Edit plugin'), findsNothing);
  });
}
