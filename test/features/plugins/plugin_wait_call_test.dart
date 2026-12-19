import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/services/api/tool_call_cancellation.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/features/plugins/services/plugin_wait_call.dart';

/// A `wait: "user"` call stays open until the page answers it (round A11g).
///
/// Every way out is pinned here: an answer, a second answer, a closed page, a
/// stopped generation, and a page that never opened. A call that ends without
/// one of these is the bug this file exists to catch.
void main() {
  final replies = PluginToolReplies.instance;

  setUp(() => replies.cancelAll(reason: 'test reset'));
  tearDown(() => replies.cancelAll(reason: 'test reset'));

  test('the answer is the result; the snapshot never is', () async {
    var opened = 0;
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-1',
      openPage: () async => opened++,
    );
    expect(replies.isWaiting('c1', 'call-1'), isTrue);

    final answered = replies.reply(
      conversationId: 'c1',
      callId: 'call-1',
      pluginId: 'cpl-othello',
      payload: const <String, Object?>{'move': 'd3', 'black': 3},
    );
    expect(answered['ok'], isTrue);

    expect(await call, {'move': 'd3', 'black': 3});
    expect(opened, 1);
    expect(replies.pendingCount, 0);
  });

  test('a second answer to the same call is refused by name', () async {
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-2',
      openPage: () async {},
    );
    replies.reply(
      conversationId: 'c1',
      callId: 'call-2',
      pluginId: 'cpl-othello',
      payload: const <String, Object?>{'move': 'c4'},
    );
    await call;

    final again = replies.reply(
      conversationId: 'c1',
      callId: 'call-2',
      pluginId: 'cpl-othello',
      payload: const <String, Object?>{'move': 'f6'},
    );
    expect(again['ok'], isFalse);
    expect(again['error'], 'already answered');
  });

  test(
    'closing the page ends the call as cancelled, not as an error',
    () async {
      final call = awaitToolReply(
        pluginId: 'cpl-othello',
        conversationId: 'c1',
        callId: 'call-3',
        openPage: () async {},
      );
      replies.cancel(
        conversationId: 'c1',
        callId: 'call-3',
        reason: 'the page was closed',
      );

      final result = await call;
      expect(result['ok'], isFalse);
      expect(result['error'], 'cancelled');
      expect(result['reason'], 'the page was closed');
      expect(replies.pendingCount, 0);
    },
  );

  test('stopping the generation cancels it and empties the registry', () async {
    final cancelled = Completer<void>();
    final cancellation = ToolCallCancellation(
      isCancelled: () => cancelled.isCompleted,
      cancelled: cancelled.future,
    );
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-4',
      openPage: () async {},
      cancellation: cancellation,
    );
    expect(replies.pendingCount, 1);

    cancelled.complete();

    final result = await call;
    expect(result['error'], 'cancelled');
    expect(result['reason'], 'the generation was stopped');
    expect(replies.pendingCount, 0);
  });

  test('a page that cannot open never leaves a call hanging', () async {
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-5',
      openPage: () async => throw StateError('no engine'),
    );

    final result = await call;
    expect(result['error'], 'cancelled');
    expect('${result['reason']}', contains('no engine'));
    expect(replies.pendingCount, 0);
  });

  test('a page is not opened for a call already cancelled', () async {
    final cancelled = Completer<void>();
    final cancellation = ToolCallCancellation(
      isCancelled: () => true,
      cancelled: cancelled.future,
    );
    var opened = 0;
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-6',
      openPage: () async => opened++,
      cancellation: cancellation,
    );

    final result = await call;
    expect(result['error'], 'cancelled');
    expect(opened, 0, reason: 'a board nobody listens to is worse than none');
  });

  test(
    'a reply names a waiting call, its own plugin, and an address',
    () async {
      final call = awaitToolReply(
        pluginId: 'cpl-othello',
        conversationId: 'c1',
        callId: 'call-7',
        openPage: () async {},
      );

      // Nothing is waiting under another call id.
      expect(
        replies.reply(
          conversationId: 'c1',
          callId: 'call-other',
          pluginId: 'cpl-othello',
          payload: const <String, Object?>{},
        )['error'],
        'no call is waiting here',
      );
      // Another plugin cannot answer it.
      expect(
        replies.reply(
          conversationId: 'c1',
          callId: 'call-7',
          pluginId: 'cpl-abyss',
          payload: const <String, Object?>{'move': 'a1'},
        )['error'],
        'that call belongs to another plugin',
      );
      // A page with no call in its context cannot answer anything.
      expect(
        replies.reply(
          conversationId: 'c1',
          callId: null,
          pluginId: 'cpl-othello',
          payload: const <String, Object?>{},
        )['error'],
        'this page is not answering a tool call',
      );
      // The right plugin still can, after all of that.
      expect(
        replies.reply(
          conversationId: 'c1',
          callId: 'call-7',
          pluginId: 'cpl-othello',
          payload: const <String, Object?>{'move': 'e6'},
        )['ok'],
        isTrue,
      );
      expect(await call, {'move': 'e6'});
    },
  );
}
