import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_install_record.dart';
import 'package:Cuplivo/core/services/workspace/workspace_tools_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/utils/mcp_structured_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class AllowApproval extends ToolApprovalService {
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
    return ToolApprovalResult.approved();
  }
}

void main() {
  late Directory root;
  late Directory plugins;
  late Directory session;
  late WorkspaceToolContext context;
  late List<String> changed;
  late WorkspaceToolsService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_code_tool_');
    plugins = Directory(p.join(root.path, 'plugins'));
    session = Directory(p.join(root.path, 'session'));
    final pluginDir = Directory(p.join(plugins.path, 'daily-tokens'));
    await pluginDir.create(recursive: true);
    await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'daily-tokens',
        'name': 'Daily',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>[],
      }),
    );
    final entry = File(p.join(pluginDir.path, 'main.js'));
    await entry.writeAsString('// original\n');
    await PluginInstallRecord.write(
      pluginDir,
      PluginInstallRecord(
        source: 'folder',
        version: '0.1.0',
        installedAt: DateTime(2026),
        codeHash: (await PluginInstallRecord.codeHashOf(pluginDir))!,
      ),
    );

    context = WorkspaceToolContext.pluginsOnly(
      pluginsHostDir: plugins.path,
      sessionDir: session,
      conversationId: 'conv-1',
      assistantId: 'assistant-1',
    );
    changed = <String>[];
    service = WorkspaceToolsService(
      onPluginCodeChanged: (id) async => changed.add(id),
    );
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'editing installed code reports the id and makes isModified true',
    () async {
      final approval = AllowApproval();
      addTearDown(approval.dispose);
      final result = await service.handle(
        context,
        'edit_file',
        {
          'path': '/plugins/daily-tokens/main.js',
          'old_string': '// original\n',
          'new_string': '// changed\n',
        },
        toolCallId: 'edit-installed',
        approvalService: approval,
      );
      final payload = jsonDecode(ClientToolResult.fromHandler(result).content);
      expect((payload as Map)['ok'], isTrue);
      expect(approval.calls, 1);
      expect(changed, ['daily-tokens']);
      expect(
        await File(
          p.join(plugins.path, 'daily-tokens', 'main.js'),
        ).readAsString(),
        '// changed\n',
      );
      expect(
        await PluginCatalog(directory: plugins).isModified('daily-tokens'),
        isTrue,
      );
    },
  );
}
