import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_drafts.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_install.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('the install card arguments', () {
    late Directory root;
    late PluginDrafts drafts;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('creator_install_test');
      drafts = PluginDrafts(root: root);
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test(
      'name what the user grants, never a description the model wrote',
      () async {
        final draft = await drafts.create(
          conversationId: 'c1',
          template: 'footer',
          id: 'daily-tokens',
          name: 'Daily tokens',
        );
        await File(p.join(draft.directory.path, 'plugin.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'schema': 1,
            'id': 'daily-tokens',
            'name': 'Daily tokens',
            'description': 'x',
            'version': '0.2.0',
            'api': 1,
            'runtime': 'js',
            'entry': 'main.js',
            'capabilities': <String>['footer', 'storage', 'http', 'llm'],
            'http': <String, Object?>{
              'allow': <String>['api.deepseek.com'],
            },
            'llm': <String, Object?>{
              'roles': <Object?>[
                <String, Object?>{'id': 'define', 'title': 'Write the line'},
              ],
            },
          }),
        );
        final manifest = await drafts.manifest(draft);

        final arguments = pluginInstallArguments(
          draft: draft,
          manifest: manifest,
          locale: 'en',
          replacesVersion: '0.1.0',
        );

        expect(arguments['name'], 'Daily tokens');
        expect(arguments['id'], 'daily-tokens');
        expect(arguments['version'], '0.2.0');
        expect(arguments['capabilities'], <String>[
          'footer',
          'http',
          'llm',
          'storage',
        ]);
        expect(arguments['modelRoles'], <String>['Write the line']);
        expect(arguments['httpAllow'], <String>['api.deepseek.com']);
        expect(arguments['replaces'], '0.1.0');
        expect(
          arguments.containsKey('description'),
          isFalse,
          reason: 'the card shows facts, not authored copy',
        );
      },
    );
  });

  group('the install approval', () {
    late ToolApprovalService approvals;

    setUp(() {
      approvals = ToolApprovalService();
    });

    test('waits for a real card and takes its answer', () async {
      final future = requestPluginInstallApproval(
        approvals: approvals,
        toolCallId: 'call-1',
        conversationId: 'c1',
        arguments: <String, dynamic>{'id': 'daily-tokens'},
      );
      expect(approvals.isPending('call-1', conversationId: 'c1'), isTrue);
      expect(
        approvals
            .pendingFor(toolCallId: 'call-1', conversationId: 'c1')!
            .allowFullAccess,
        isFalse,
        reason: 'only the install card itself can consent to installing',
      );

      approvals.approve('call-1', conversationId: 'c1');
      final result = await future;

      expect(result.approved, isTrue);
      expect(result.byFullAccess, isFalse);
      expect(approvals.hasPending, isFalse);
    });

    test(
      'a blanket full-access grant leaves the install card waiting',
      () async {
        final future = requestPluginInstallApproval(
          approvals: approvals,
          toolCallId: 'call-1',
          conversationId: 'c1',
          assistantId: 'a1',
          arguments: <String, dynamic>{'id': 'daily-tokens'},
        );

        // What the service does when the user switches the conversation to full
        // access: the install request is not one of the calls it may release.
        approvals.approveConversationTools(
          conversationId: 'c1',
          assistantId: 'a1',
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          approvals.isPending('call-1', conversationId: 'c1'),
          isTrue,
          reason: 'the card is still the only way to answer',
        );
        approvals.approve('call-1', conversationId: 'c1');
        final result = await future;
        expect(result.approved, isTrue);
        expect(result.byFullAccess, isFalse);
      },
    );

    test('a denial is returned as a denial', () async {
      final future = requestPluginInstallApproval(
        approvals: approvals,
        toolCallId: 'call-1',
        conversationId: 'c1',
        arguments: <String, dynamic>{'id': 'daily-tokens'},
      );

      approvals.deny('call-1', conversationId: 'c1', reason: 'not now');
      final result = await future;
      expect(result.approved, isFalse);
      expect(result.denyReason, 'not now');
    });
  });
}
