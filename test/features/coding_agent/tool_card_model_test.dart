import 'package:Cuplivo/core/services/paseo_client/models/timeline_item.dart';
import 'package:Cuplivo/features/chat/widgets/workspace_tool_ui.dart';
import 'package:Cuplivo/features/coding_agent/models/tool_card_model.dart';
import 'package:flutter_test/flutter_test.dart';

ToolCardModel _paseo(
  ToolCallDetail detail, {
  String name = 'tool',
  String status = 'completed',
  Object? error,
}) => ToolCardModel.fromPaseoDetail(
  callName: name,
  detail: detail,
  status: status,
  error: error,
);

void main() {
  group('fromPaseoDetail — 11 variants', () {
    test('shell: command summary, output block, exit meta', () {
      final m = _paseo(
        const ToolShellDetail(
          command: 'ls -la',
          cwd: '/repo',
          output: 'total 0',
          exitCode: 0,
        ),
        name: 'shell',
      );
      expect(m.toolName, 'shell');
      expect(m.summaryLines, contains('ls -la'));
      expect(m.codeBlocks.single.code, 'total 0');
      expect(m.metaLines.join(), contains('0'));
    });

    test('read: path summary, content block, offset meta', () {
      final m = _paseo(
        const ToolReadDetail(
          filePath: 'lib/main.dart',
          content: 'void main() {}',
          offset: 3,
          limit: 10,
        ),
        name: 'read',
      );
      expect(m.summaryLines, contains('lib/main.dart'));
      expect(m.codeBlocks.single.code, 'void main() {}');
      expect(m.metaLines.join(), contains('3'));
    });

    test('edit: unified diff block wins over old/new strings', () {
      final m = _paseo(
        const ToolEditDetail(
          filePath: 'a.dart',
          oldString: 'old',
          newString: 'new',
          unifiedDiff: '@@ -1 +1 @@\n-old\n+new',
        ),
        name: 'edit',
      );
      expect(m.codeBlocks.single.code, contains('@@'));
      expect(m.codeBlocks.single.language, 'diff');
    });

    test('edit without diff synthesizes +/- lines', () {
      final m = _paseo(
        const ToolEditDetail(
          filePath: 'a.dart',
          oldString: 'old',
          newString: 'new',
        ),
        name: 'edit',
      );
      expect(m.codeBlocks.single.code, contains('-old'));
      expect(m.codeBlocks.single.code, contains('+new'));
    });

    test('write: path + content block', () {
      final m = _paseo(
        const ToolWriteDetail(filePath: 'b.dart', content: 'hello'),
        name: 'write',
      );
      expect(m.summaryLines, contains('b.dart'));
      expect(m.codeBlocks.single.code, 'hello');
    });

    test('search: query summary, counts meta, content block', () {
      final m = _paseo(
        const ToolSearchDetail(
          query: 'needle',
          content: 'hit line',
          numFiles: 3,
          numMatches: 7,
          durationMs: 42,
        ),
        name: 'search',
      );
      expect(m.summaryLines, contains('needle'));
      expect(m.metaLines.join(), contains('3'));
      expect(m.metaLines.join(), contains('7'));
      expect(m.codeBlocks.single.code, 'hit line');
    });

    test('fetch: url summary, code meta, result block', () {
      final m = _paseo(
        const ToolFetchDetail(
          url: 'https://example.com',
          result: 'body',
          code: 200,
          codeText: 'OK',
          bytes: 512,
        ),
        name: 'fetch',
      );
      expect(m.summaryLines, contains('https://example.com'));
      expect(m.metaLines.join(), contains('200'));
      expect(m.codeBlocks.single.code, 'body');
    });

    test('worktree_setup: branch summary, command lines, log block', () {
      final m = _paseo(
        const ToolWorktreeSetupDetail(
          worktreePath: '/wt',
          branchName: 'feat/x',
          log: 'created',
          commands: <WorktreeSetupCommand>[
            WorktreeSetupCommand(
              index: 0,
              command: 'git worktree add',
              cwd: '/repo',
              status: 'completed',
              exitCode: 0,
            ),
          ],
        ),
        name: 'worktree_setup',
      );
      expect(m.summaryLines, contains('feat/x'));
      expect(m.summaryLines.join(), contains('git worktree add'));
      expect(m.codeBlocks.single.code, contains('created'));
    });

    test('sub_agent: description summary, action lines, log block', () {
      final m = _paseo(
        const ToolSubAgentDetail(
          description: 'explore repo',
          log: 'child log',
          actions: <SubAgentAction>[
            SubAgentAction(index: 0, toolName: 'grep', summary: '3 hits'),
          ],
        ),
        name: 'sub_agent',
      );
      expect(m.summaryLines, contains('explore repo'));
      expect(m.summaryLines.join(), contains('grep'));
      expect(m.codeBlocks.single.code, 'child log');
    });

    test('plain_text: label keeps tool name, text is summary', () {
      final m = _paseo(
        const ToolPlainTextDetail(
          label: 'Note',
          text: 'heads up',
          icon: 'wrench',
        ),
        name: 'custom',
      );
      expect(m.toolName, 'Note');
      expect(m.summaryLines, contains('heads up'));
    });

    test('plan: text becomes planText, no summary noise', () {
      final m = _paseo(const ToolPlanDetail(text: '1. do thing'), name: 'plan');
      expect(m.planText, '1. do thing');
      expect(m.toolName, 'plan');
    });

    test('unknown detail: raw type is the title, input shown', () {
      final m = _paseo(
        const ToolUnknownDetail(
          input: <String, dynamic>{'x': 1},
          rawType: 'future_tool',
        ),
        name: 'future_tool',
      );
      expect(m.toolName, 'future_tool');
      expect(m.summaryLines.join(), contains('x'));
    });

    test('status mapping + raw label kept for unknowns', () {
      expect(
        _paseo(const ToolPlanDetail(text: ''), status: 'running').status,
        ToolStatus.running,
      );
      expect(
        _paseo(const ToolPlanDetail(text: ''), status: 'failed').status,
        ToolStatus.failed,
      );
      expect(
        _paseo(const ToolPlanDetail(text: ''), status: 'canceled').status,
        ToolStatus.canceled,
      );
      final odd = _paseo(const ToolPlanDetail(text: ''), status: 'weird');
      expect(odd.status, ToolStatus.unknown);
      expect(odd.statusLabel, 'weird');
    });

    test('error object becomes errorText', () {
      final m = _paseo(
        const ToolShellDetail(command: 'x'),
        status: 'failed',
        error: 'boom',
      );
      expect(m.errorText, 'boom');
      expect(m.isFailed, isTrue);
    });
  });

  group('fromChatPart — characterization', () {
    test('shell part: command summary + tail block', () {
      final m = ToolCardModel.fromChatPart(
        const WorkspaceToolPart(
          id: '1',
          toolName: 'shell',
          arguments: <String, dynamic>{'command': 'echo hi'},
          content: 'hi\n',
          metadata: <String, dynamic>{
            'tool': 'shell',
            'status': 'completed',
            'stdoutPreview': 'hi\n',
            'exitCode': 0,
          },
        ),
      );
      expect(m.toolName, 'shell');
      expect(m.summaryLines, contains('echo hi'));
      expect(m.status, ToolStatus.completed);
    });

    test('loading part maps to running regardless of meta', () {
      final m = ToolCardModel.fromChatPart(
        const WorkspaceToolPart(
          id: '2',
          toolName: 'read_file',
          arguments: <String, dynamic>{'path': 'a.dart'},
          loading: true,
        ),
      );
      expect(m.status, ToolStatus.running);
      expect(m.summaryLines, contains('a.dart'));
    });

    test('error meta maps to failed with message', () {
      final m = ToolCardModel.fromChatPart(
        const WorkspaceToolPart(
          id: '3',
          toolName: 'shell',
          arguments: <String, dynamic>{'command': 'false'},
          content: 'exit 1',
          metadata: <String, dynamic>{
            'tool': 'shell',
            'status': 'error',
            'code': 'exit_1',
          },
        ),
      );
      expect(m.status, ToolStatus.failed);
    });

    test('write_file: line count meta from arguments content', () {
      final m = ToolCardModel.fromChatPart(
        const WorkspaceToolPart(
          id: '4',
          toolName: 'write_file',
          arguments: <String, dynamic>{'path': 'c.dart', 'content': 'a\nb\nc'},
          metadata: <String, dynamic>{
            'tool': 'write_file',
            'status': 'success',
          },
        ),
      );
      expect(m.metaLines.join(), contains('3'));
      expect(m.codeBlocks.single.code, 'a\nb\nc');
    });
  });
}
