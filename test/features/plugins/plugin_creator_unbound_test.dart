import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/tool_permission_mode.dart';
import 'package:Cuplivo/core/services/workspace/workspace_tools_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/utils/mcp_structured_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Waits for the approval card instead of assuming it appeared within a fixed
/// delay: under a full-suite run the card can take longer than that.
Future<void> waitForPending(
  ToolApprovalService approvals, {
  String toolCallId = 'blanket-installed',
  String conversationId = 'conv-1',
}) async {
  bool pending() =>
      approvals.isPending(toolCallId, conversationId: conversationId);
  if (pending()) return;
  final completer = Completer<void>();
  void listener() {
    if (pending() && !completer.isCompleted) completer.complete();
  }

  approvals.addListener(listener);
  try {
    if (pending()) return;
    await completer.future.timeout(const Duration(seconds: 5));
  } finally {
    approvals.removeListener(listener);
  }
}

class DenyApproval extends ToolApprovalService {
  int calls = 0;

  @override
  Future<ToolApprovalResult> requestApproval({
    required String toolCallId,
    required String toolName,
    bool allowFullAccess = true,
    required Map<String, dynamic> arguments,
    String? conversationId,
    String? workspaceId,
    String? assistantId,
    String? requestedPath,
    String? realTarget,
  }) async {
    calls++;
    return ToolApprovalResult.denied();
  }
}

void main() {
  late Directory root;
  late Directory plugins;
  late Directory session;
  late WorkspaceToolContext context;
  late WorkspaceToolsService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_unbound_');
    plugins = Directory(p.join(root.path, 'plugins'))..createSync();
    session = Directory(p.join(root.path, 'session'))..createSync();
    context = WorkspaceToolContext.pluginsOnly(
      pluginsHostDir: plugins.path,
      sessionDir: session,
      conversationId: 'conv-1',
      assistantId: 'assistant-1',
    );
    service = WorkspaceToolsService();
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Map<String, dynamic> jsonOf(Object? raw) {
    final result = ClientToolResult.fromHandler(raw);
    return Map<String, dynamic>.from(jsonDecode(result.content) as Map);
  }

  String contentOf(Object? raw) => ClientToolResult.fromHandler(raw).content;

  test('the plugins-only context is a file-tool view of /plugins', () {
    expect(context.pluginsOnly, isTrue);
    expect(context.skillsOnly, isFalse);
    expect(context.cwd, '/plugins');
    expect(context.paths.modelPluginsDir, '/plugins');

    final names = service
        .buildToolDefinitions(context)
        .map((definition) => (definition['function'] as Map)['name'])
        .toSet();
    expect(
      names,
      containsAll(<String>{
        'read_file',
        'write_file',
        'edit_file',
        'list_dir',
        'glob',
        'grep',
      }),
    );
    expect(names, isNot(contains('shell')));

    final href = WorkspaceToolsService.linkFor(
      context.paths.resolve('/plugins/daily-tokens/main.js', cwd: '/plugins'),
      paths: context.paths,
    );
    expect(href, 'kelivo://plugins/daily-tokens/main.js');
  });

  test('the prompt lists drafts and installed code, with no workspace', () {
    final prompt = WorkspaceToolsService.buildPromptFragment(context);
    expect(prompt, contains('/plugins/.drafts/<draftId>/'));
    expect(prompt, contains('/plugins/<id>/'));
    expect(prompt, contains('writes ask the user'));
    expect(prompt, isNot(contains('- /workspace')));
    expect(prompt, isNot(contains('cwd: /workspace')));
  });

  test('writing a draft needs no approval', () async {
    final approval = DenyApproval();
    addTearDown(approval.dispose);
    final payload = jsonOf(
      await service.handle(
        context,
        'write_file',
        {
          'path': '/plugins/.drafts/d-1234abcd/main.js',
          'content':
              'async function render() { return "root = Text(text=\\"hi\\")"; }',
        },
        toolCallId: 'draft-write',
        approvalService: approval,
      ),
    );

    expect(payload['ok'], isTrue);
    expect(approval.calls, 0);
    expect(
      await File(
        p.join(plugins.path, '.drafts', 'd-1234abcd', 'main.js'),
      ).readAsString(),
      contains('root = Text'),
    );
  });

  test('reading installed code needs no approval', () async {
    final file = File(p.join(plugins.path, 'daily-tokens', 'main.js'));
    await file.parent.create(recursive: true);
    await file.writeAsString('// installed code\n');

    final approval = DenyApproval();
    addTearDown(approval.dispose);
    final content = contentOf(
      await service.handle(
        context,
        'read_file',
        {'path': '/plugins/daily-tokens/main.js'},
        toolCallId: 'installed-read',
        approvalService: approval,
      ),
    );

    expect(content, contains('installed code'));
    expect(approval.calls, 0);
  });

  test('writing installed code is denied without the user', () async {
    final file = File(p.join(plugins.path, 'daily-tokens', 'main.js'));
    await file.parent.create(recursive: true);
    await file.writeAsString('// original\n');

    final approval = DenyApproval();
    addTearDown(approval.dispose);
    final payload = jsonOf(
      await service.handle(
        context,
        'write_file',
        {'path': '/plugins/daily-tokens/main.js', 'content': '// changed\n'},
        toolCallId: 'installed-write',
        approvalService: approval,
      ),
    );

    expect(payload['error'], 'approval_denied');
    expect(approval.calls, 1);
    expect(await file.readAsString(), '// original\n');
  });

  test('bookkeeping paths cannot be written at all', () async {
    final approval = DenyApproval();
    addTearDown(approval.dispose);
    final payload = jsonOf(
      await service.handle(
        context,
        'write_file',
        {'path': '/plugins/.superseded/demo/main.js', 'content': '// no\n'},
        toolCallId: 'superseded-write',
        approvalService: approval,
      ),
    );

    expect(payload['error'], 'path_outside');
    expect(approval.calls, 0);
  });

  test('creator mode is confined to /plugins', () async {
    final payload = jsonOf(
      await service.handle(context, 'write_file', {
        'path': '/chat/attachments/x.txt',
        'content': 'no\n',
      }, toolCallId: 'chat-write'),
    );
    expect(payload['error'], 'path_outside_plugins');
    expect(
      await File(p.join(session.path, 'attachments', 'x.txt')).exists(),
      isFalse,
    );
  });

  test('full access still writes a draft without a card', () async {
    final approval = DenyApproval();
    addTearDown(approval.dispose);
    final full = WorkspaceToolContext.pluginsOnly(
      pluginsHostDir: plugins.path,
      sessionDir: session,
      conversationId: 'conv-1',
      permissionMode: ToolPermissionMode.fullAccess,
    );
    final payload = jsonOf(
      await service.handle(
        full,
        'write_file',
        {
          'path': '/plugins/.drafts/d-1234abcd/main.js',
          'content': '// draft\n',
        },
        toolCallId: 'full-draft',
        approvalService: approval,
      ),
    );
    expect(payload['ok'], isTrue);
    expect(approval.calls, 0);
  });

  test('full access still asks before writing installed code', () async {
    final file = File(p.join(plugins.path, 'daily-tokens', 'main.js'));
    await file.parent.create(recursive: true);
    await file.writeAsString('// original\n');
    final approval = DenyApproval();
    addTearDown(approval.dispose);
    final full = WorkspaceToolContext.pluginsOnly(
      pluginsHostDir: plugins.path,
      sessionDir: session,
      conversationId: 'conv-1',
      permissionMode: ToolPermissionMode.fullAccess,
    );
    final payload = jsonOf(
      await service.handle(
        full,
        'write_file',
        {'path': '/plugins/daily-tokens/main.js', 'content': '// changed\n'},
        toolCallId: 'full-installed',
        approvalService: approval,
      ),
    );
    expect(payload['error'], 'approval_denied');
    expect(approval.calls, 1);
    expect(await file.readAsString(), '// original\n');
  });

  test(
    'a blanket grant is not consent for an installed write',
    () async {
      final file = File(p.join(plugins.path, 'daily-tokens', 'main.js'));
      await file.parent.create(recursive: true);
      await file.writeAsString('// original\n');
      final approvals = ToolApprovalService();
      addTearDown(approvals.dispose);
      final full = WorkspaceToolContext.pluginsOnly(
        pluginsHostDir: plugins.path,
        sessionDir: session,
        conversationId: 'conv-1',
        permissionMode: ToolPermissionMode.fullAccess,
      );
      final future = service.handle(
        full,
        'write_file',
        {'path': '/plugins/daily-tokens/main.js', 'content': '// changed\n'},
        toolCallId: 'blanket-installed',
        approvalService: approvals,
      );
      await waitForPending(approvals);
      expect(
        approvals
            .pendingFor(
              toolCallId: 'blanket-installed',
              conversationId: 'conv-1',
            )!
            .allowFullAccess,
        isFalse,
      );

      approvals.approveConversationTools(conversationId: 'conv-1');
      await Future<void>.delayed(Duration.zero);
      expect(
        approvals.isPending('blanket-installed', conversationId: 'conv-1'),
        isTrue,
        reason: 'the installed write still waits for its own card',
      );

      approvals.deny(
        'blanket-installed',
        conversationId: 'conv-1',
        reason: 'not now',
      );
      final payload = jsonOf(await future);
      expect(payload['error'], 'approval_denied');
      expect(await file.readAsString(), '// original\n');
    },
  );
}
