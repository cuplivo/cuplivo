import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/tts_provider.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Cuplivo/features/chat/widgets/timeline_visibility.dart';
import 'package:Cuplivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_tool_result_entry.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

/// A generic step's extent is its header plus the summary it really draws.
///
/// The nested step list and the message-level extent build on the same
/// function, so this lays a real step out at a fixed width and compares the two
/// at both settings. The live case is measured as header + card: the card is a
/// body this rule does not model, and a waiting step sits at the pinned bottom.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const toolName = 'plg__cpl_othello__board';
  // Enough text to reach the four-line cap at the fixed width.
  const result =
      '{"board":"b1 c3 d4 e5 f6 g7 h8 a1 b2 c3 d4 e5 f6 g7 h8 a1",'
      '"line":"这一手我压住了你的右翼，接下来你要小心不要让我连成一条线。"}';
  const stepKey = ValueKey<String>('tool-id:call-1');

  PluginSummary summary() => PluginSummary(
    id: 'cpl-othello',
    name: '黑白棋',
    description: '',
    installed: true,
    enabled: true,
    availableBuiltin: false,
    capabilities: const <String>[PluginCapabilities.tools],
    tools: <PluginToolSpec>[
      const PluginToolSpec(
        name: 'board',
        description: 'play',
        parameters: <String, dynamic>{},
        card: PluginToolCardSpec(
          title: '下一手',
          subtitle: '这一手的台词与盘面',
          open: 'side-panel',
        ),
        page: 'ui/index.html',
      ),
    ],
  );

  testWidgets('settled and loading step extents match the real row', (
    tester,
  ) async {
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    addTearDown(settings.dispose);
    final plugins = PluginProvider(
      directoryLoader: () async => Directory.systemTemp,
    )..installed = [summary()];
    addTearDown(plugins.dispose);

    Widget app({required bool loading}) => MultiProvider(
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
          body: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: ChatMessageWidget(
                message: ChatMessage(
                  id: 'm1',
                  role: 'assistant',
                  content: '',
                  conversationId: 'c1',
                  parts: <MessagePart>[
                    ToolCallPart(
                      jsonEncode(<String, Object?>{
                        'id': 'call-1',
                        'name': toolName,
                        'arguments': <String, Object?>{},
                        'content': loading ? null : result,
                      }),
                    ),
                  ],
                ),
                showModelIcon: false,
                toolParts: [
                  ToolUIPart(
                    id: 'call-1',
                    toolName: toolName,
                    arguments: const <String, dynamic>{},
                    content: loading ? null : result,
                    loading: loading,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    double measureStep() => tester.getSize(find.byKey(stepKey)).height;

    double estimateFor({required bool showSummary, String? content = result}) {
      final step = find.byKey(stepKey);
      final element = tester.element(step);
      final text = toolStepSummaryText(
        toolName: toolName,
        arguments: const <String, dynamic>{},
        content: content,
        metadata: null,
        showSummary: showSummary,
      );
      return estimateToolStepExtent(
        element,
        text: text,
        contentWidth: tester.getSize(step).width - timelineStepContentInset,
        fontScale: MediaQuery.textScalerOf(element).scale(1),
        pendingApproval: false,
        showSummary: text.isNotEmpty,
      );
    }

    await tester.pumpWidget(app(loading: false));
    await tester.pumpAndSettle();
    final offEstimate = estimateFor(showSummary: false);
    final offActual = measureStep();
    expect(
      offActual,
      moreOrLessEquals(offEstimate, epsilon: 0.5),
      reason: 'the summary-off step is exactly its header',
    );
    expect(find.byType(PluginToolResultEntry), findsNothing);

    await settings.setShowToolResultSummary(true);
    await tester.pumpAndSettle();
    final onEstimate = estimateFor(showSummary: true);
    final onActual = measureStep();
    expect(
      onActual,
      moreOrLessEquals(onEstimate, epsilon: 0.5),
      reason: 'the four-line summary is laid out, not counted by characters',
    );
    expect(onActual, greaterThan(offActual));

    await tester.pumpWidget(app(loading: true));
    await tester.pump(const Duration(milliseconds: 300));
    final loadingEstimate = estimateFor(showSummary: true, content: null);
    expect(
      loadingEstimate,
      moreOrLessEquals(timelineStepHeaderExtent(1), epsilon: 0.5),
      reason: 'a loading step draws no summary',
    );
    expect(find.byType(PluginToolResultEntry), findsOneWidget);
    final card = tester.getSize(find.byType(PluginToolResultEntry)).height;
    expect(
      measureStep() - loadingEstimate,
      moreOrLessEquals(
        timelineStepBodyTopInset + timelineStepBodyBottomInset + card,
        epsilon: 0.5,
      ),
      reason: 'the only body a waiting step adds is its card',
    );
  });
}
