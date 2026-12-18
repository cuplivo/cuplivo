/// Which roots of one kind exist on this device, and where each one's files
/// live.
///
/// A source is the only part of the file plane that knows what a root *is*. The
/// plane asks it for candidates, resolves each through
/// [SyncFileRootSource.resolveRoot], and from then on every decision — walk,
/// plan, land, delete, ledger, caps — is the shared implementation in
/// `sync_file_plane.dart`.
///
/// This file holds one source per kind. They are small on purpose: the rules
/// live in the plane, and a second copy of a rule here would be the drift the
/// extraction exists to prevent.
library;

import 'dart:convert';
import 'dart:io';

import '../../database/business_data.dart';
import '../../database/business_repository.dart';
import '../../models/workspace.dart';
import 'sync_file_plane.dart';
import 'sync_store.dart';

/// A managed workspace's files root: `<appData>/workspaces/<id>/files`.
///
/// The root ids come from the `workspace` business rows, exactly as the row face
/// publishes them, and a linked folder is excluded by the same predicate the
/// backup and the row face use ([isLinkedWorkspace]): its path is a fact about
/// *this* machine, so it can neither travel nor be advertised.
class WorkspaceFileRootSource implements SyncFileRootSource {
  WorkspaceFileRootSource({
    required this.businessRepository,
    required this.store,
    required this.rootOf,
  });

  final BusinessRepository businessRepository;
  final SyncStore store;

  /// Where one workspace's files live on this device.
  ///
  /// Injected rather than read from `AppDirectories` so a two-device test can
  /// host both peers in one process — the same seam `BlobPathResolver` and
  /// `SkillDirectorySync`'s root already provide. Production hands
  /// `AppDirectories.workspaceFilesDir`, which refuses an id that is not a
  /// single safe path segment.
  final Future<Directory> Function(String workspaceId) rootOf;

  /// The wire name of the workspace entity kind — the single authority lives on
  /// `BusinessEntityKind`.
  static String get wire => BusinessEntityKind.workspace.wireName;

  @override
  SyncFileRootKind get kind => SyncFileRootKind.workspace;

  /// Every managed workspace this device holds, in id order.
  ///
  /// [ledgerRoots] is ignored: a workspace is advertised for as long as its row
  /// exists, and an empty folder is a table with no files — which is a statement
  /// ("I hold none of them") the deletion rule needs, not an absence.
  @override
  Future<List<SyncFileRootCandidate>> roots(Set<String> ledgerRoots) async {
    final ids = await businessRepository.syncEntityIds(wire);
    if (ids.isEmpty) return const [];
    final rows = await businessRepository.syncReadEntityRows(wire, ids);
    final candidates = <SyncFileRootCandidate>[];
    for (final row in rows) {
      final payload = row['payload'];
      if (payload is! String) continue;
      if (isLinkedWorkspace(payload)) continue;
      final id = row['id'];
      if (id is! String || id.isEmpty) continue;
      candidates.add(
        SyncFileRootCandidate(
          id: id,
          name: _nameOf(payload, fallback: id),
        ),
      );
    }
    return candidates;
  }

  @override
  Future<Directory> resolveRoot(String rootId) => rootOf(rootId);

  @override
  Future<Set<String>> disabledIds() => store.readWorkspaceContentDisabled();

  @override
  Future<bool> setEnabled(String rootId, bool enabled) =>
      store.mutateWorkspaceContentDisabled((disabled) {
        if (enabled) return disabled.remove(rootId);
        return disabled.add(rootId);
      });

  /// The workspace's display name from its row payload, falling back to the id
  /// when the payload cannot be read: a half-written row must not blank the
  /// panel's row for it.
  static String _nameOf(String payload, {required String fallback}) {
    try {
      final workspace = Workspace.fromJson(
        jsonDecode(payload) as Map<String, dynamic>,
      );
      return workspace.name.isEmpty ? fallback : workspace.name;
    } catch (_) {
      return fallback;
    }
  }
}
