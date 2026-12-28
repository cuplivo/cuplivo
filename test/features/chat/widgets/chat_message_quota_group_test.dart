import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/tts_provider.dart';
import 'package:Cuplivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Cuplivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../support/business_test_harness.dart';

Widget _buildHarness({required Widget child}) {
  SharedPreferences.setMockInitialValues(const {});
  return MultiProvider(
    providers: [
      ChangeNotifierProvider(
        create: (_) => SettingsProvider(createBusinessTestPreferences()),
      ),
      ChangeNotifierProvider(
        create: (_) =>
            TtsProvider(preferences: createBusinessTestPreferences()),
      ),
      ChangeNotifierProvider(create: (_) => ToolApprovalService()),
      ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
    ],
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: child),
    ),
  );
}

ChatMessage _quotaMessage({String? senderId}) => ChatMessage(
  id: 'quota',
  role: 'assistant',
  conversationId: 'c1',
  senderId: senderId,
  parts: const [ProviderQuotaErrorPart(providerName: 'Go', raw: 'HTTP 429')],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a chat reply keeps the quota switch-and-retry action', (
    tester,
  ) async {
    await tester.pumpWidget(
      _buildHarness(
        child: ChatMessageWidget(
          message: _quotaMessage(),
          showModelIcon: false,
          onRegenerate: () {},
          onSwitchModelAndRetry: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Switch model and retry'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('a group reply hides the dead switch action but keeps Retry', (
    tester,
  ) async {
    await tester.pumpWidget(
      _buildHarness(
        child: ChatMessageWidget(
          message: _quotaMessage(senderId: 'member-1'),
          showModelIcon: false,
          onRegenerate: () {},
          onSwitchModelAndRetry: () {},
        ),
      ),
    );
    await tester.pump();

    expect(
      find.text('Switch model and retry'),
      findsNothing,
      reason: 'a group topic ignores the model picker, so the action is dead',
    );
    expect(find.text('Retry'), findsOneWidget);
  });
}
