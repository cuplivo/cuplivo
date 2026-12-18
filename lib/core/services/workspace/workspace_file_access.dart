import '../../models/tool_permission_mode.dart';
import '../plugins/plugin_drafts.dart';
import 'network_path_check.dart';
import 'package:path/path.dart' as p;
import '../conversation_tool_permissions.dart';
import '../api/tool_call_cancellation.dart';
import '../skills/skill.dart';
import 'workspace_paths.dart';
import 'workspace_runtime.dart';

/// One call's approved target. Never shared across calls or conversations.
class WorkspaceFileAccess {
  WorkspaceFileAccess({
    required this.paths,
    required this.permission,
    required this.arguments,
    this.skillsOnly = false,
    this.pluginsOnly = false,
  });
  final WorkspacePaths paths;
  final ToolCallPermission permission;
  final Map<String, dynamic> arguments;
  final bool skillsOnly;
  final bool pluginsOnly;
  final _targets = <String, String>{};

  Future<ResolvedPath> resolve(
    String path,
    String? cwd, {
    bool write = false,
  }) async {
    final state = permission.check();
    final networkTarget =
        !paths.sandboxed && state.mode != ToolPermissionMode.fullAccess
        ? await networkTargetForApproval(path, cwd ?? paths.modelRoot)
        : null;
    if (networkTarget != null) {
      await permission.authorize(
        needed: true,
        arguments: arguments,
        requestedPath: path,
        realTarget: networkTarget,
      );
      if (networkTarget !=
          await networkTargetForApproval(path, cwd ?? paths.modelRoot)) {
        throw const ToolPermissionException(
          'path_changed',
          'Network target changed while awaiting approval',
        );
      }
    }
    await paths.refreshExternalMounts();
    final lexical = paths.resolve(path, cwd: paths.normalizeCwd(cwd));
    final resolved = await paths.resolveReal(
      path,
      cwd: paths.normalizeCwd(cwd),
    );
    _checkZones(lexical, resolved, write);
    final previous = _targets[path];
    if (previous != null && !p.equals(previous, resolved.hostPath)) {
      throw const ToolPermissionException(
        'path_changed',
        'Target changed while awaiting approval',
      );
    }
    _targets[path] = resolved.hostPath;
    await permission.authorize(
      needed: _needsApproval(resolved, write: write),
      requireOwnApproval: _isInstalledPluginWrite(resolved, write: write),
      arguments: arguments,
      requestedPath: path,
      realTarget: resolved.modelPath,
    );
    await paths.refreshExternalMounts();
    final current = await paths.resolveReal(path, cwd: paths.normalizeCwd(cwd));
    if (!p.equals(current.hostPath, resolved.hostPath)) {
      throw const ToolPermissionException(
        'path_changed',
        'Target changed while awaiting approval',
      );
    }
    _checkZones(
      paths.resolve(path, cwd: paths.normalizeCwd(cwd)),
      current,
      write,
    );
    await permission.authorize(
      needed: _needsApproval(current, write: write),
      requireOwnApproval: _isInstalledPluginWrite(current, write: write),
      arguments: arguments,
      requestedPath: path,
      realTarget: current.modelPath,
    );
    permission.check();
    return current;
  }

  /// Writes into an installed plugin ask; reads do not.
  ///
  /// The creator loop is read, edit, retry, so a card per read would make
  /// editing an installed plugin unusable. A write changes what the app runs,
  /// and that is the thing the user is consenting to. Drafts are free in both
  /// directions: `plugin_new` and `plugin_install` already own their moments.
  bool _needsApproval(ResolvedPath resolved, {required bool write}) {
    if (resolved.zone == WorkspaceZone.outside) return true;
    return _isInstalledPluginWrite(resolved, write: write);
  }

  /// True only for a write into an installed `<id>/` tree.
  ///
  /// `resolve` passes this to `ToolCallPermission.authorize` as
  /// `requireOwnApproval`, which makes it ask even in a full-access
  /// conversation — the same rule `plugin_install` applies.
  bool _isInstalledPluginWrite(ResolvedPath resolved, {required bool write}) {
    if (!write || resolved.zone != WorkspaceZone.plugins) return false;
    final root = paths.pluginsHostDir;
    if (root == null) return false;
    final relative = WorkspacePaths.relativeToHostRoot(root, resolved.hostPath);
    if (relative == null) return false;
    return !PluginDrafts.isDraftRelativePath(relative);
  }

  void _checkZones(ResolvedPath lexical, ResolvedPath real, bool write) {
    if (skillsOnly && real.zone != WorkspaceZone.skills) {
      throw const ToolPermissionException(
        'path_outside_skills',
        'read_file is limited to /skills',
      );
    }
    if (pluginsOnly && real.zone != WorkspaceZone.plugins) {
      throw const ToolPermissionException(
        'path_outside_plugins',
        'Plugin creator tools are limited to /plugins',
      );
    }
    if (paths.sandboxed && real.zone == WorkspaceZone.outside) {
      throw const ToolPermissionException(
        'path_outside',
        'Target is outside the authorized area',
      );
    }
    if (write &&
        (paths.isReadOnlyPath(lexical.hostPath) ||
            paths.isReadOnlyPath(real.hostPath))) {
      throw const ToolPermissionException(
        'mount_readonly',
        'This external mount is read-only',
      );
    }
    if (write &&
        (_isReservedSkillPath(lexical) || _isReservedSkillPath(real))) {
      throw const ToolPermissionException(
        'path_outside',
        'This path is reserved for skill library metadata',
      );
    }
    if (write) {
      _checkPluginWrite(lexical);
      _checkPluginWrite(real);
    }
  }

  /// The only writable shapes under `/plugins`: `.drafts/<draftId>/…` and
  /// installed `<id>/…`. Everything else (the root, `.trash`, `.superseded`,
  /// `.sync-*`, a file directly in the root) is bookkeeping, not plugin code.
  void _checkPluginWrite(ResolvedPath target) {
    if (target.zone != WorkspaceZone.plugins) return;
    final root = paths.pluginsHostDir;
    if (root == null) return;
    final relative = WorkspacePaths.relativeToHostRoot(root, target.hostPath);
    if (relative == null) return;
    final normalized = relative.replaceAll('\\', '/');
    if (PluginDrafts.isDraftRelativePath(normalized)) return;
    final segments = normalized.split('/');
    if (normalized.isEmpty ||
        segments.length < 2 ||
        segments.first.startsWith('.')) {
      throw const ToolPermissionException(
        'path_outside',
        'This path is reserved for plugin bookkeeping',
      );
    }
  }

  bool _isReservedSkillPath(ResolvedPath target) {
    if (target.zone != WorkspaceZone.skills) return false;
    final relative = WorkspacePaths.relativeToHostRoot(
      paths.skillsHostDir,
      target.hostPath,
    );
    return relative?.toLowerCase().startsWith(bundledSkillStoragePrefix) ??
        false;
  }

  /// Scans never follow descendant links, even after approving an external root.
  Future<void> checkDescendant(String root, String path) async {
    ToolCallCancellation.current?.throwIfCancelled();
    final real = await WorkspacePaths.resolveHostPath(path);
    if (!p.equals(root, real) && !p.isWithin(root, real)) {
      throw const ToolPermissionException(
        'path_changed',
        'Directory entry moved outside the approved scan',
      );
    }
  }
}
