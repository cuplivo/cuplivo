/// Contract test for the timeline page payload (plan §9).
///
/// Fixture: `test/fixtures/paseo/timeline_page.json`, hand-derived
/// from the zod shapes in
/// `ref/paseo/packages/protocol/src/messages.ts` (0.20.3):
/// `FetchAgentTimelineResponseMessageSchema`,
/// `AgentTimelineEntryPayloadSchema`,
/// `AgentTimelineItemPayloadSchema`,
/// `ToolCallDetailPayloadSchema`, and
/// `WorktreeSetupDetailPayloadSchema`.
///
/// The Dart models are tolerant readers (never throw); this test
/// pins that a zod-valid page parses with zero unknown-variant
/// fallbacks and every field lands where the schema says it does —
/// the Dart-side half of "无损往返" for the read path. (The write
/// path carries no timeline payloads, so there is nothing to encode
/// back.)
library;

import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/paseo_client/models/timeline_cursor.dart';
import 'package:Cuplivo/core/services/paseo_client/models/timeline_item.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final doc =
      jsonDecode(
            File('test/fixtures/paseo/timeline_page.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final pageWire = doc['page'] as Map<String, dynamic>;
  final expect_ = doc['expect'] as Map<String, dynamic>;

  test('zod-shaped page parses losslessly into Dart models', () {
    final stats = PaseoParseStats();
    final page = FetchTimelinePage.fromWire(pageWire, stats);

    expect(stats.unknownItemTypes, expect_['statsUnknowns']);
    expect(stats.unknownDetailTypes, expect_['statsUnknowns']);
    expect(stats.unknownToolStatuses, expect_['statsUnknowns']);

    expect(page.agentId, 'agent-1');
    expect(page.direction, 'after');
    expect(page.projection, 'projected');
    expect(page.epoch, 'e1');
    expect(page.window.minSeq, 1);
    expect(page.window.maxSeq, 6);
    expect(page.window.nextSeq, 7);
    expect(page.startCursor, const AgentTimelineCursor(epoch: 'e1', seq: 1));
    expect(page.endCursor, const AgentTimelineCursor(epoch: 'e1', seq: 6));
    expect(page.mergeWindow, isFalse);
    expect(page.hasOlder, isFalse);
    expect(page.hasNewer, isFalse);
    expect(page.activeSegmentStartSeq, 6);

    expect(page.entries, hasLength(expect_['entryCount']));
    final types = [for (final e in page.entries) e.item.wireType];
    expect(types, expect_['itemTypes']);

    // user_message with image.
    final user = page.entries[0].item as UserMessageItem;
    expect(user.text, 'hi');
    expect(user.messageId, 'm1');
    expect(user.clientMessageId, 'c1');
    expect(user.images.single.mimeType, 'image/png');
    expect(page.entries[0].collapsed, isEmpty);

    // assistant_message merged turn.
    final assistant = page.entries[1].item as AssistantMessageItem;
    expect(assistant.text, 'yo');
    expect(page.entries[1].turnId, 't1');
    expect(page.entries[1].collapsed, ['assistant_merge']);
    expect(page.entries[1].seqEnd, 3);

    // tool_call shell detail, completed.
    final shell = page.entries[2].item as ToolCallItem;
    expect(shell.status, 'completed');
    expect(shell.isKnownStatus, isTrue);
    final shellDetail = shell.detail as ToolShellDetail;
    expect(shellDetail.command, 'ls');
    expect(shellDetail.cwd, '/work');
    expect(shellDetail.output, 'a.txt');
    expect(shellDetail.exitCode, 0);
    expect(page.entries[2].collapsed, ['tool_lifecycle']);

    // tool_call read detail, failed with raw error kept.
    final read = page.entries[3].item as ToolCallItem;
    expect(read.status, 'failed');
    expect(read.error, 'boom');
    final readDetail = read.detail as ToolReadDetail;
    expect(readDetail.filePath, '/work/a.dart');
    expect(readDetail.offset, 0);
    expect(readDetail.limit, 10);

    // todo items.
    final todo = page.entries[4].item as TodoItem;
    expect(todo.items, hasLength(2));
    expect(todo.items[0].completed, isTrue);
    expect(todo.items[0].status, 'completed');
    expect(todo.items[0].id, 'todo1');
    expect(todo.items[0].activeForm, 'doing');
    expect(todo.items[1].status, 'pending');

    // Retirements: carried before entries; presence flagged.
    expect(page.hasRetirementsField, expect_['hasRetirementsField']);
    expect(page.retirements, hasLength(expect_['retirements']));
    expect(page.retirements.single.seq, 7);
    expect(page.retirements.single.retireFromSeq, 4);
  });

  test('every detail variant in the Item union parses identically', () {
    // One tool_call per detail variant, built from the zod branch
    // shapes (messages.ts ToolCallDetailPayloadSchema). Each must
    // land on its Dart class with the wire type intact and zero
    // unknown counters.
    final cases = <String, Map<String, dynamic>>{
      'shell': {
        'type': 'shell',
        'command': 'ls -la',
        'cwd': '/w',
        'output': 'x',
        'exitCode': 2,
      },
      'read': {
        'type': 'read',
        'filePath': '/f',
        'content': 'c',
        'offset': 3,
        'limit': 9,
      },
      'edit': {
        'type': 'edit',
        'filePath': '/f',
        'oldString': 'a',
        'newString': 'b',
        'unifiedDiff': '@@',
      },
      'write': {'type': 'write', 'filePath': '/f', 'content': 'c'},
      'search': {
        'type': 'search',
        'query': 'q',
        'toolName': 'grep',
        'content': 'hit',
        'filePaths': ['/a', '/b'],
        'webResults': [
          {'title': 'T', 'url': 'https://x'},
        ],
        'annotations': ['n1'],
        'numFiles': 2,
        'numMatches': 5,
        'durationMs': 12,
        'durationSeconds': 0.5,
        'truncated': true,
        'mode': 'content',
      },
      'fetch': {
        'type': 'fetch',
        'url': 'https://x',
        'prompt': 'p',
        'result': 'r',
        'code': 200,
        'codeText': 'OK',
        'bytes': 123,
        'durationMs': 42,
      },
      'worktree_setup': {
        'type': 'worktree_setup',
        'worktreePath': '/wt',
        'branchName': 'feat/x',
        'log': 'done',
        'commands': [
          {
            'index': 1,
            'command': 'git worktree add',
            'cwd': '/w',
            'log': '',
            'status': 'completed',
            'exitCode': 0,
            'durationMs': 9,
          },
        ],
        'truncated': false,
      },
      'sub_agent': {
        'type': 'sub_agent',
        'subAgentType': 'explore',
        'description': 'look',
        'childSessionId': 'child-1',
        'log': 'l',
        'actions': [
          {'index': 1, 'toolName': 'Read', 'summary': 'maybe'},
        ],
      },
      'plain_text': {
        'type': 'plain_text',
        'label': 'L',
        'text': 't',
        'icon': 'wrench',
      },
      'plan': {'type': 'plan', 'text': 'step plan'},
      'unknown': {
        'type': 'unknown',
        'input': {'a': 1},
        'output': null,
      },
    };
    for (final e in cases.entries) {
      final stats = PaseoParseStats();
      final item = AgentTimelineItem.fromWire({
        'type': 'tool_call',
        'callId': 'c1',
        'name': 'Tool',
        'status': 'completed',
        'error': null,
        'detail': e.value,
      }, stats);
      final tc = item as ToolCallItem;
      expect(tc.detail.wireType, e.key, reason: e.key);
      expect(stats.unknownDetailTypes, 0, reason: e.key);
      expect(stats.unknownItemTypes, 0, reason: e.key);
    }
  });
}
