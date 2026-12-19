import 'dart:convert';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_tool_context.dart';
import 'package:Cuplivo/l10n/app_localizations_en.dart';
import 'package:Cuplivo/l10n/app_localizations_zh.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage message(String id, List<MessagePart> parts) =>
    ChatMessage(id: id, role: 'assistant', conversationId: 'c1', parts: parts);

void main() {
  test('the message index is found from the call id, never invented', () {
    final messages = [
      message('m1', [const TextPart('start')]),
      message('m2', [
        ToolCallPart(jsonEncode({'id': 'call-42', 'name': 'board'})),
      ]),
    ];
    expect(pluginMessageIndexForCall(messages, 'call-42'), 2);
    expect(pluginMessageIndexForCall(messages, 'missing'), isNull);
    // The anchor becomes half of the side-panel tab title, so it is the app's
    // language, not a literal: it used to read Chinese on every locale.
    expect(pluginAnchorLabel(AppLocalizationsZh(), 2), '第 2 条消息');
    expect(pluginAnchorLabel(AppLocalizationsZh(), null), '工具调用');
    expect(pluginAnchorLabel(AppLocalizationsEn(), 2), 'Message 2');
    expect(pluginAnchorLabel(AppLocalizationsEn(), null), 'Tool call');
  });

  test('result params are passed through as an object, or empty', () {
    expect(pluginParamsFromResult('{"black":34,"white":30,"line":"hi"}'), {
      'black': 34,
      'white': 30,
      'line': 'hi',
    });
    expect(pluginParamsFromResult('not json'), isEmpty);
    expect(pluginParamsFromResult('[]'), isEmpty);
  });
}
