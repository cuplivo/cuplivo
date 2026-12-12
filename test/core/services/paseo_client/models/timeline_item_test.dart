import 'package:Cuplivo/core/services/paseo_client/models/timeline_item.dart';
import 'package:flutter_test/flutter_test.dart';

String? typeOf(AgentTimelineItem i) => switch (i) {
  UserMessageItem() => 'user_message',
  AssistantMessageItem() => 'assistant_message',
  ReasoningItem() => 'reasoning',
  ToolCallItem() => 'tool_call',
  TodoItem() => 'todo',
  ErrorItem() => 'error',
  NotificationItem() => 'notification',
  CompactionItem() => 'compaction',
  PluginItem() => 'plugin',
  ProviderSwitchItem() => 'provider_switch',
  UnknownTimelineItem() => 'unknown',
};

void main() {
  group('10 timeline item variants parse', () {
    final cases = <String, Map<String, Object?>>{
      'user_message': {
        'type': 'user_message',
        'text': 'hi',
        'messageId': 'm1',
        'clientMessageId': 'c1',
        'images': [
          {
            'id': 'i1',
            'fileName': 'a.png',
            'mimeType': 'image/png',
            'size': 42,
            'path': '/tmp/a.png',
          },
        ],
      },
      'assistant_message': {
        'type': 'assistant_message',
        'text': 'yo',
        'messageId': 'm2',
      },
      'reasoning': {'type': 'reasoning', 'text': 'thinking'},
      'tool_call': {
        'type': 'tool_call',
        'callId': 'c9',
        'name': 'Bash',
        'status': 'completed',
        'error': null,
        'detail': {'type': 'shell', 'command': 'ls', 'exitCode': 0},
      },
      'todo': {
        'type': 'todo',
        'items': [
          {'text': 't1', 'completed': true, 'status': 'completed'},
        ],
      },
      'error': {'type': 'error', 'message': 'boom'},
      'notification': {
        'type': 'notification',
        'level': 'warning',
        'message': 'careful',
      },
      'compaction': {
        'type': 'compaction',
        'status': 'completed',
        'trigger': 'auto',
        'preTokens': 1200,
      },
      'plugin': {
        'type': 'plugin',
        'id': 'p1',
        'pluginId': 'plug',
        'kind': 'card',
        'version': 2,
        'data': {'k': 'v'},
      },
      'provider_switch': {
        'type': 'provider_switch',
        'fromProvider': 'claude',
        'toProvider': 'codex',
        'fromModel': null,
        'context': {
          'includedItems': 3,
          'truncated': false,
          'charCount': 10,
          'budgetChars': 100,
        },
      },
    };
    for (final e in cases.entries) {
      test(e.key, () {
        final stats = PaseoParseStats();
        final item = AgentTimelineItem.fromWire(e.value, stats);
        expect(typeOf(item), e.key);
        expect(stats.unknownItemTypes, 0);
      });
    }

    test('unknown type is preserved and counted, never throws', () {
      final stats = PaseoParseStats();
      final item = AgentTimelineItem.fromWire({
        'type': 'future_row',
        'x': 1,
      }, stats);
      expect(item, isA<UnknownTimelineItem>());
      expect((item as UnknownTimelineItem).rawType, 'future_row');
      expect(stats.unknownItemTypes, 1);
      expect(stats.unknownItemTypeNames, ['future_row']);
    });

    test('non-map and missing type fall to unknown placeholder', () {
      final stats = PaseoParseStats();
      expect(
        AgentTimelineItem.fromWire(null, stats),
        isA<UnknownTimelineItem>(),
      );
      expect(
        AgentTimelineItem.fromWire({'text': 'x'}, stats),
        isA<UnknownTimelineItem>(),
      );
      expect(stats.unknownItemTypes, 2);
    });
  });

  group('11 tool detail variants parse', () {
    final cases = <String, Map<String, Object?>>{
      'shell': {
        'type': 'shell',
        'command': 'ls -la',
        'cwd': '/w',
        'output': 'ok',
        'exitCode': 0,
      },
      'read': {
        'type': 'read',
        'filePath': '/a.dart',
        'content': 'x',
        'offset': 3,
        'limit': 9,
      },
      'edit': {
        'type': 'edit',
        'filePath': '/a.dart',
        'oldString': 'a',
        'newString': 'b',
      },
      'write': {'type': 'write', 'filePath': '/a.dart', 'content': 'body'},
      'search': {
        'type': 'search',
        'query': 'foo',
        'toolName': 'grep',
        'numMatches': 4,
        'mode': 'count',
        'webResults': [
          {'title': 'T', 'url': 'https://x'},
        ],
      },
      'fetch': {'type': 'fetch', 'url': 'https://x', 'code': 200, 'bytes': 12},
      'worktree_setup': {
        'type': 'worktree_setup',
        'worktreePath': '/wt',
        'branchName': 'feat',
        'log': 'log',
        'commands': [
          {
            'index': 1,
            'command': 'git worktree add',
            'cwd': '/wt',
            'status': 'completed',
            'exitCode': 0,
          },
        ],
      },
      'sub_agent': {'type': 'sub_agent', 'subAgentType': 'explore', 'log': ''},
      'plain_text': {
        'type': 'plain_text',
        'label': 'L',
        'text': 'T',
        'icon': 'brain',
      },
      'plan': {'type': 'plan', 'text': 'the plan'},
      'unknown': {
        'type': 'unknown',
        'input': {'a': 1},
        'output': 'out',
      },
    };
    for (final e in cases.entries) {
      test(e.key, () {
        final stats = PaseoParseStats();
        final d = ToolCallDetail.fromWire(e.value, stats);
        expect(d.wireType, e.key);
        expect(stats.unknownDetailTypes, 0);
      });
    }

    test('unknown detail type maps to ToolUnknownDetail and counts', () {
      final stats = PaseoParseStats();
      final d = ToolCallDetail.fromWire({'type': 'mystery', 'q': 1}, stats);
      expect(d, isA<ToolUnknownDetail>());
      expect((d as ToolUnknownDetail).rawType, 'mystery');
      expect(stats.unknownDetailTypes, 1);
    });

    test('worktree command log defaults to empty string', () {
      final stats = PaseoParseStats();
      final d = ToolCallDetail.fromWire(cases['worktree_setup'], stats);
      final cmd = (d as ToolWorktreeSetupDetail).commands.single;
      expect(cmd.log, '');
      expect(cmd.isKnownStatus, isTrue);
    });
  });

  group('tolerant field defaults (no guessing)', () {
    test('missing fields read as neutral defaults', () {
      final stats = PaseoParseStats();
      final item = AgentTimelineItem.fromWire({
        'type': 'assistant_message',
      }, stats);
      expect((item as AssistantMessageItem).text, '');
      expect(item.messageId, isNull);
    });

    test('tool_call error kept raw; unknown status counted', () {
      final stats = PaseoParseStats();
      final item = AgentTimelineItem.fromWire({
        'type': 'tool_call',
        'callId': 'c',
        'name': 'n',
        'status': 'weird',
        'error': {'msg': 'x'},
        'detail': {'type': 'plain_text', 'text': 't'},
      }, stats);
      final call = item as ToolCallItem;
      expect(call.isKnownStatus, isFalse);
      expect(call.error, {'msg': 'x'});
      expect(stats.unknownToolStatuses, 1);
    });

    test('notification unknown level keeps raw string', () {
      final stats = PaseoParseStats();
      final item =
          AgentTimelineItem.fromWire({
                'type': 'notification',
                'level': 'urgent',
                'message': 'm',
              }, stats)
              as NotificationItem;
      expect(item.level, 'urgent');
      expect(item.isKnownLevel, isFalse);
    });
  });
}
