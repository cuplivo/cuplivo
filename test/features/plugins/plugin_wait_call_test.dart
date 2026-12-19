import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/services/api/tool_call_cancellation.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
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

  group("a wait tool's first call", () {
    test('blocks only on a success payload, and hands a refusal back', () async {
      // The fifth device run: the model asked to wait on its own turn, the tool
      // answered `{ok:false,error:…}`, and the host still registered a call and
      // opened a board drawn from the error. A refusal is the tool's answer.
      final refusal = jsonEncode(<String, Object?>{
        'ok': false,
        'error': '现在轮到你（黑方）落子，用户还没有可走的这一手：先用 play 走一手。',
      });
      var blocked = 0;
      final returned = await runPluginWaitTool(
        result: refusal,
        block: (_) async {
          blocked++;
          return 'the page answered';
        },
      );
      expect(returned, refusal, reason: 'the model reads why, unchanged');
      expect(blocked, 0, reason: 'no page opens on an error payload');
      expect(replies.pendingCount, 0, reason: 'and nothing stays registered');

      final snapshot = jsonEncode(<String, Object?>{
        'ok': true,
        'board': <String>['........'],
        'turn': 'white',
      });
      Map<String, Object?>? seen;
      final answered = await runPluginWaitTool(
        result: snapshot,
        block: (params) async {
          seen = params;
          return 'the page answered';
        },
      );
      expect(answered, 'the page answered');
      expect(seen, isNotNull);
      expect(seen!['turn'], 'white');
    });

    test('cannot be talked into blocking by a payload that is not one', () {
      // Not JSON, not a map, or a map that says it failed: all no snapshot.
      for (final result in <String>[
        'not json',
        '[]',
        '"ok"',
        '{}',
        jsonEncode(<String, Object?>{'ok': false, 'error': 'no'}),
        jsonEncode(<String, Object?>{'board': <String>[]}),
      ]) {
        expect(pluginWaitSnapshot(result), isNull, reason: result);
      }
      expect(
        pluginWaitSnapshot(jsonEncode(<String, Object?>{'ok': true}))?.keys,
        contains('ok'),
        reason: 'a success payload is a snapshot even without extra fields',
      );
    });
  });

  test('the answer is the result; the snapshot never is', () async {
    var opened = 0;
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-1',
      openPage: () async {
        opened++;
        return true;
      },
    );
    expect(replies.isWaiting('c1', 'call-1'), isTrue);
    // The owner is acquired (and the page opened) after one microtask, so the
    // call is registered before its page: a reply that beats the page still
    // finds its call.
    await Future<void>.delayed(Duration.zero);
    expect(opened, 1);

    final answered = replies.reply(
      conversationId: 'c1',
      callId: 'call-1',
      pluginId: 'cpl-othello',
      payload: const <String, Object?>{'move': 'd3', 'black': 3},
    );
    expect(answered['ok'], isTrue);

    expect(await call, {'move': 'd3', 'black': 3});
    expect(replies.pendingCount, 0);
  });

  test('a second answer to the same call is refused by name', () async {
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-2',
      openPage: () async => true,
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
        openPage: () async => true,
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
      openPage: () async => true,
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

  test('a page that says it did not open cancels the call', () async {
    // The opener must report whether a page is actually on screen: a call that
    // stays registered for a page nobody can see is a generation that never ends.
    final call = awaitToolReply(
      pluginId: 'cpl-othello',
      conversationId: 'c1',
      callId: 'call-5b',
      openPage: () async => false,
    );

    final result = await call;
    expect(result['error'], 'cancelled');
    expect('${result['reason']}', contains('could not be opened'));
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
      openPage: () async {
        opened++;
        return true;
      },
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
        openPage: () async => true,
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

  test('every wait on a page ends when that page is released', () async {
    // One rule for "the page is gone": `PluginPages.release` cancels by
    // plugin + conversation, so two calls blocked on the same page both end —
    // not only the one whose call id the client happened to remember.
    final key = PluginRuntimeKey.conversation('cpl-othello', 'c1');
    final pages = PluginPages(
      cancelWaits: (key, reason) => replies.cancelPage(
        pluginId: key.pluginId,
        conversationId: key.conversationId,
        reason: reason,
      ),
    );
    await pages.acquire(key, PluginPageOwner.sidePanel);
    final first = replies.wait(
      conversationId: 'c1',
      callId: 'call-a',
      pluginId: 'cpl-othello',
    );
    final second = replies.wait(
      conversationId: 'c1',
      callId: 'call-b',
      pluginId: 'cpl-othello',
    );
    expect(replies.pendingCount, 2);

    await pages.release(key, PluginPageOwner.sidePanel);

    for (final call in [first, second]) {
      expect(await call, containsPair('error', 'cancelled'));
      expect(await call, containsPair('reason', 'the page was released'));
    }
    expect(replies.pendingCount, 0);
  });
}
