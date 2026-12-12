import 'package:Cuplivo/core/services/paseo_client/models/timeline_cursor.dart';
import 'package:Cuplivo/core/services/paseo_client/models/timeline_item.dart';
import 'package:Cuplivo/features/coding_agent/widgets/agent_timeline_row_view.dart';
import 'package:Cuplivo/features/coding_agent/widgets/tool_card_view.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';

import '../../support/business_test_harness.dart';
import '../../support/markdown_render_helpers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Cuplivo/core/providers/settings_provider.dart';

TimelineEntry _entry(AgentTimelineItem item, {int seq = 1}) => TimelineEntry(
  provider: 'fake-acp',
  item: item,
  timestamp: '2026-01-01T00:00:00Z',
  seqStart: seq,
  seqEnd: seq,
);

Future<AppLocalizations> _pumpRow(
  WidgetTester tester,
  AgentTimelineItem item, {
  bool streaming = false,
}) async {
  tester.view.physicalSize = const Size(420, 1100);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  late SettingsProvider settings;
  await tester.runAsync(() async {
    settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
  });
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<SettingsProvider>.value(
      value: settings,
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => AppSnackBarOverlay(child: child!),
        home: Scaffold(
          body: SingleChildScrollView(
            child: AgentTimelineRowView(
              entry: _entry(item),
              streaming: streaming,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  return AppLocalizations.of(
    tester.element(find.byType(AgentTimelineRowView)),
  )!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('user_message renders text', (tester) async {
    await _pumpRow(tester, const UserMessageItem(text: 'please fix the bug'));
    expect(find.textContaining('please fix the bug'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('assistant_message renders markdown text', (tester) async {
    await _pumpRow(
      tester,
      const AssistantMessageItem(text: 'Here is the **answer**.'),
    );
    // markstream 分片渲染进原生段落批；条件等段落出现后读纯文本
    // （pumpAndSettle 在含无限动画的行上永不落定）。
    for (var i = 0; i < 50; i++) {
      await tester.pump();
      if (markdownParagraphs(
        tester,
      ).any((pg) => pg.text.toPlainText().contains('answer'))) {
        break;
      }
    }
    expect(
      markdownParagraph(tester, 'answer').text.toPlainText(),
      contains('answer'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('reasoning: collapsed by default, expands on tap', (
    tester,
  ) async {
    final l10n = await _pumpRow(
      tester,
      const ReasoningItem(text: 'deep secret thoughts'),
    );
    expect(find.textContaining('deep secret thoughts'), findsNothing);
    expect(find.text(l10n.codingAgentWorkbenchReasoning), findsOneWidget);
    await tester.tap(find.text(l10n.codingAgentWorkbenchReasoning));
    await tester.pump();
    expect(find.textContaining('deep secret thoughts'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tool_call shell renders command + output when running', (
    tester,
  ) async {
    await _pumpRow(
      tester,
      const ToolCallItem(
        callId: 'c1',
        name: 'shell',
        mcp: null,
        detail: ToolShellDetail(command: 'echo hi', output: 'hi'),
        metadata: null,
        agentMessage: null,
        error: null,
        status: 'running',
        isKnownStatus: true,
      ),
    );
    expect(find.textContaining('echo hi'), findsWidgets);
    expect(find.byType(ToolCardView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('todo renders task texts with done state', (tester) async {
    await _pumpRow(
      tester,
      const TodoItem(
        items: <AgentTaskItem>[
          AgentTaskItem(text: 'first step', completed: true),
          AgentTaskItem(text: 'second step', completed: false),
        ],
      ),
    );
    expect(find.text('first step'), findsOneWidget);
    expect(find.text('second step'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error item renders its message', (tester) async {
    await _pumpRow(tester, const ErrorItem(message: 'something broke'));
    expect(find.text('something broke'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('notification renders message', (tester) async {
    await _pumpRow(
      tester,
      const NotificationItem(
        level: 'warning',
        message: 'careful now',
        isKnownLevel: true,
      ),
    );
    expect(find.text('careful now'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compaction renders divider label', (tester) async {
    final l10n = await _pumpRow(
      tester,
      const CompactionItem(status: 'completed', isKnownStatus: true),
    );
    expect(
      find.textContaining(l10n.codingAgentWorkbenchCompaction),
      findsWidgets,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('plugin renders generic card header, body collapsed', (
    tester,
  ) async {
    await _pumpRow(
      tester,
      const PluginItem(
        id: 'p1',
        pluginId: 'demo',
        kind: 'chart',
        version: 1,
        data: <String, dynamic>{'secret': 'value'},
      ),
    );
    expect(find.textContaining('demo'), findsWidgets);
    expect(find.textContaining('secret'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('provider_switch renders from→to divider', (tester) async {
    final l10n = await _pumpRow(
      tester,
      const ProviderSwitchItem(
        fromProvider: 'claude',
        toProvider: 'gpt',
        context: ProviderSwitchContext(
          includedItems: 3,
          truncated: false,
          charCount: 100,
          budgetChars: 1000,
        ),
      ),
    );
    expect(
      find.textContaining(
        l10n.codingAgentWorkbenchProviderSwitch('claude', 'gpt'),
      ),
      findsWidgets,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('unknown item renders labeled placeholder, never dropped', (
    tester,
  ) async {
    final l10n = await _pumpRow(
      tester,
      const UnknownTimelineItem(rawType: 'future_thing', raw: null),
    );
    expect(
      find.textContaining(l10n.codingAgentWorkbenchUnknownItem('future_thing')),
      findsWidgets,
    );
    expect(tester.takeException(), isNull);
  });
}
