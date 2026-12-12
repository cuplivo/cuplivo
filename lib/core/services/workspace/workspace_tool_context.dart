import 'dart:io';

import 'package:path/path.dart' as p;

import '../../models/workspace.dart';
import '../../models/tool_permission_mode.dart';
import '../../models/workspace_binding.dart';
import 'workspace_paths.dart';
import 'workspace_runtime.dart';

class WorkspaceToolContext {
  const WorkspaceToolContext({
    required this.workspace,
    required this.binding,
    required this.paths,
    required this.sessionDir,
    required this.outputsDir,
    this.conversationId,
    this.assistantId,
    this.permissionMode = ToolPermissionMode.requestApproval,
    this.runtimeStatus,
    this.runtimeRegistered = false,
    this.skillsOnly = false,
    this.pluginsOnly = false,
  });

  /// Sandboxed `read_file` over `/skills` when no workspace is bound.
  factory WorkspaceToolContext.skillsOnly({
    required String skillsHostDir,
    String? conversationId,
    String? assistantId,
  }) {
    final placeholder = p.join(
      Directory.systemTemp.path,
      'kelivo-skills-only-unused',
    );
    final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return WorkspaceToolContext(
      workspace: Workspace(
        id: 'skills-only',
        name: '',
        kind: WorkspaceKind.managed,
        createdAt: epoch,
        updatedAt: epoch,
      ),
      binding: const WorkspaceBinding(),
      paths: WorkspacePaths.sandboxed(
        workspaceHostRoot: placeholder,
        sessionHostDir: placeholder,
        skillsHostDir: skillsHostDir,
      ),
      sessionDir: Directory(placeholder),
      outputsDir: Directory(p.join(placeholder, 'outputs')),
      conversationId: conversationId,
      assistantId: assistantId,
      skillsOnly: true,
    );
  }

  /// Sandboxed file tools over `/plugins` when the creator kit is on but no
  /// workspace is bound.
  ///
  /// Same `WorkspaceToolsService` and `HostFileTools` as a bound conversation:
  /// only the roots differ. The shell is not exposed here, so there is no
  /// runtime and no tool `shell` in this context.
  factory WorkspaceToolContext.pluginsOnly({
    required String pluginsHostDir,
    required Directory sessionDir,
    String? conversationId,
    String? assistantId,
    ToolPermissionMode permissionMode = ToolPermissionMode.requestApproval,
  }) {
    final placeholder = p.join(
      Directory.systemTemp.path,
      'kelivo-plugins-only-unused',
    );
    final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return WorkspaceToolContext(
      workspace: Workspace(
        id: 'plugins-only',
        name: '',
        kind: WorkspaceKind.managed,
        createdAt: epoch,
        updatedAt: epoch,
      ),
      binding: const WorkspaceBinding(cwd: WorkspacePaths.guestPlugins),
      paths: WorkspacePaths.sandboxed(
        workspaceHostRoot: placeholder,
        sessionHostDir: sessionDir.path,
        skillsHostDir: p.join(placeholder, 'skills'),
        pluginsHostDir: pluginsHostDir,
      ),
      sessionDir: sessionDir,
      outputsDir: Directory(p.join(sessionDir.path, 'outputs')),
      conversationId: conversationId,
      assistantId: assistantId,
      permissionMode: permissionMode,
      pluginsOnly: true,
    );
  }

  final Workspace workspace;
  final WorkspaceBinding binding;
  final WorkspacePaths paths;
  final Directory sessionDir;
  final Directory outputsDir;
  final String? conversationId;
  final String? assistantId;
  final ToolPermissionMode permissionMode;
  final RuntimeStatus? runtimeStatus;
  final bool runtimeRegistered;
  final bool skillsOnly;
  final bool pluginsOnly;

  String get cwd {
    final raw = binding.cwd.isNotEmpty ? binding.cwd : workspace.defaultCwd;
    return paths.normalizeCwd(raw.isEmpty ? null : raw);
  }
}
