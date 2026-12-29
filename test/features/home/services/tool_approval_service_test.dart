import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> expectStillPending(Future<dynamic> future) async {
  var completed = false;
  future.whenComplete(() {
    completed = true;
  });
  await Future<void>.delayed(Duration.zero);
  expect(completed, isFalse);
}

void main() {
  test(
    'full access releases matching conversation tools and rejects stale workspaces',
    () async {
      final service = ToolApprovalService();
      addTearDown(service.dispose);
      final requests = [
        for (final (chat, workspace, tool, id)
            in <(String?, String?, String, String)>[
              ('a', 'ws1', 'shell', 'first'),
              ('a', 'ws1', 'shell', 'second'),
              ('b', 'ws1', 'shell', 'first'),
              ('a', 'ws2', 'shell', 'other-workspace'),
              ('a', 'ws1', 'write_file', 'outside-write'),
              ('a', null, 'mcp_tool', 'mcp'),
              (null, 'ws1', 'shell', 'unscoped'),
            ])
          service.requestApproval(
            toolCallId: id,
            toolName: tool,
            arguments: const {},
            conversationId: chat,
            workspaceId: workspace,
          ),
      ];

      service.approveConversationTools(conversationId: 'a', workspaceId: 'ws1');
      expect((await requests[0]).approved, isTrue);
      expect((await requests[1]).approved, isTrue);
      expect((await requests[3]).denyReason, 'context_changed');
      expect((await requests[4]).byFullAccess, isTrue);
      expect((await requests[5]).byFullAccess, isTrue);
      expect(service.pendingRequests, hasLength(2));
      await expectStillPending(requests[2]);
      await expectStillPending(requests[6]);
      service.cancelAll();
      expect((await requests[2]).approved, isFalse);
      expect((await requests[6]).approved, isFalse);
    },
  );

  test('a grant releases only the calls recorded for its owner', () async {
    final service = ToolApprovalService();
    addTearDown(service.dispose);
    final own = service.requestApproval(
      toolCallId: 'own',
      toolName: 'echo',
      arguments: const {},
      conversationId: 'a',
      assistantId: 'a1',
    );
    final other = service.requestApproval(
      toolCallId: 'other',
      toolName: 'echo',
      arguments: const {},
      conversationId: 'a',
      assistantId: 'a2',
    );
    // No owner at all is a claim too: it is what a group topic and a global
    // conversation record, so a 1:1 grant must not reach it.
    final ownerless = service.requestApproval(
      toolCallId: 'ownerless',
      toolName: 'echo',
      arguments: const {},
      conversationId: 'a',
    );

    service.approveConversationTools(conversationId: 'a', assistantId: 'a1');

    expect((await own).approved, isTrue);
    expect((await other).denyReason, 'context_changed');
    expect((await ownerless).denyReason, 'context_changed');
    expect(service.hasPending, isFalse);
  });

  test(
    'two conversations sharing a placeholder id keep both Completers',
    () async {
      final service = ToolApprovalService();
      final futureA = service.requestApproval(
        toolCallId: 'round-0:tool-1',
        toolName: 'lookup',
        arguments: const {'q': 'a'},
        conversationId: 'conversation-a',
      );
      final futureB = service.requestApproval(
        toolCallId: 'round-0:tool-1',
        toolName: 'lookup',
        arguments: const {'q': 'b'},
        conversationId: 'conversation-b',
      );

      expect(service.pendingRequests, hasLength(2));
      expect(
        service.pendingFor(
          toolCallId: 'round-0:tool-1',
          conversationId: 'conversation-a',
        ),
        isNotNull,
      );
      expect(
        service.pendingFor(
          toolCallId: 'round-0:tool-1',
          conversationId: 'conversation-b',
        ),
        isNotNull,
      );

      service.approve('round-0:tool-1', conversationId: 'conversation-a');
      final resultA = await futureA;
      expect(resultA.approved, isTrue);
      await expectStillPending(futureB);
      expect(
        service.isPending('round-0:tool-1', conversationId: 'conversation-b'),
        isTrue,
      );
      expect(
        service.isPending('round-0:tool-1', conversationId: 'conversation-a'),
        isFalse,
      );

      service.approve('round-0:tool-1', conversationId: 'conversation-b');
      final resultB = await futureB;
      expect(resultB.approved, isTrue);
      expect(service.hasPending, isFalse);
    },
  );

  test(
    'requestApproval does not overwrite an existing Completer for the same key',
    () async {
      final service = ToolApprovalService();
      final first = service.requestApproval(
        toolCallId: 'round-0:tool-1',
        toolName: 'lookup',
        arguments: const {'q': 'first'},
        conversationId: 'conversation-a',
      );
      final second = service.requestApproval(
        toolCallId: 'round-0:tool-1',
        toolName: 'lookup',
        arguments: const {'q': 'second'},
        conversationId: 'conversation-a',
      );

      expect(service.pendingRequests, hasLength(1));
      service.approve('round-0:tool-1', conversationId: 'conversation-a');
      expect((await first).approved, isTrue);
      expect((await second).approved, isTrue);
    },
  );

  test('unscoped requests with the same toolCallId do not overwrite', () async {
    final service = ToolApprovalService();
    final first = service.requestApproval(
      toolCallId: 'round-0:tool-1',
      toolName: 'lookup',
      arguments: const {'q': 'first'},
    );
    final second = service.requestApproval(
      toolCallId: 'round-0:tool-1',
      toolName: 'lookup',
      arguments: const {'q': 'second'},
    );

    expect(service.pendingRequests, hasLength(2));
    await expectStillPending(first);
    await expectStillPending(second);

    service.cancelAll();
    expect((await first).approved, isFalse);
    expect((await second).approved, isFalse);
  });

  test(
    'a request without full-access consent is skipped by a blanket grant',
    () async {
      final service = ToolApprovalService();
      addTearDown(service.dispose);
      final future = service.requestApproval(
        toolCallId: 'installed-write',
        toolName: 'edit_file',
        allowFullAccess: false,
        arguments: const {},
        conversationId: 'a',
        assistantId: 'a1',
      );
      expect(
        service
            .pendingFor(toolCallId: 'installed-write', conversationId: 'a')!
            .allowFullAccess,
        isFalse,
      );

      service.approveConversationTools(conversationId: 'a', assistantId: 'a1');
      await expectStillPending(future);
      expect(
        service.isPending('installed-write', conversationId: 'a'),
        isTrue,
        reason: 'the card is still the only way to answer',
      );

      service.approve('installed-write', conversationId: 'a');
      final result = await future;
      expect(result.approved, isTrue);
      expect(result.byFullAccess, isFalse);
    },
  );

  test(
    'a duplicate call id conflicts when either request disallows full access',
    () async {
      final service = ToolApprovalService();
      addTearDown(service.dispose);
      final restricted = service.requestApproval(
        toolCallId: 'restricted-first',
        toolName: 'edit_file',
        allowFullAccess: false,
        arguments: const {},
        conversationId: 'a',
      );
      final duplicate = await service.requestApproval(
        toolCallId: 'restricted-first',
        toolName: 'edit_file',
        arguments: const {},
        conversationId: 'a',
      );
      expect(duplicate.approved, isFalse);
      expect(duplicate.denyReason, 'call_id_conflict');

      final ordinary = service.requestApproval(
        toolCallId: 'restricted-second',
        toolName: 'shell',
        arguments: const {},
        conversationId: 'a',
      );
      final conflict = await service.requestApproval(
        toolCallId: 'restricted-second',
        toolName: 'shell',
        allowFullAccess: false,
        arguments: const {},
        conversationId: 'a',
      );
      expect(conflict.approved, isFalse);
      expect(conflict.denyReason, 'call_id_conflict');

      service.cancelAll();
      expect((await restricted).approved, isFalse);
      expect((await ordinary).approved, isFalse);
    },
  );

  test('cancelForConversation leaves the other chat waiting', () async {
    final service = ToolApprovalService();
    final futureA = service.requestApproval(
      toolCallId: 'round-0:tool-1',
      toolName: 'lookup',
      arguments: const {},
      conversationId: 'conversation-a',
    );
    final futureB = service.requestApproval(
      toolCallId: 'round-0:tool-1',
      toolName: 'lookup',
      arguments: const {},
      conversationId: 'conversation-b',
    );

    service.cancelForConversation('conversation-a');
    expect((await futureA).approved, isFalse);
    await expectStillPending(futureB);
    expect(
      service.pendingFor(
        toolCallId: 'round-0:tool-1',
        conversationId: 'conversation-b',
      ),
      isNotNull,
    );
  });
}
