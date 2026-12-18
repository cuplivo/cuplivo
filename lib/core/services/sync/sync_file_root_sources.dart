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

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../utils/app_directories.dart';
import '../../database/business_data.dart';
import '../../database/business_repository.dart';
import '../../models/workspace.dart';
import 'sync_file_plane.dart';
import 'sync_models.dart';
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
  /// [includeRoots] is ignored: a workspace is advertised for as long as its row
  /// exists, and an empty folder is a table with no files — which is a statement
  /// ("I hold none of them") the deletion rule needs, not an absence.
  @override
  Future<List<SyncFileRootCandidate>> roots(Set<String> includeRoots) async {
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

  /// The bin's file entries are workspace files: it resolves a restore into the
  /// workspace's own folder. A workspace root is therefore the one kind it can
  /// take today.
  @override
  bool get stagesIntoRecycle => true;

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

/// One conversation's outputs directory:
/// `<appData>/sessions/<fileSessionId>/outputs`.
///
/// The root id is a `Conversation.fileSessionId`, which is the conversation id
/// for an ordinary chat and the *parent's* id for a subagent that shares its
/// parent's files (`shareParentFiles`). Both facts matter here:
///
/// * it is a single path segment before it can be a path — a wire id is checked
///   before anything is joined, and the app's own `AppDirectories.sessionDir`
///   refuses one that is not;
/// * the directory is resolved through a *local conversation* that resolves to
///   that session, never from the raw wire id, so a peer cannot make this device
///   create a directory for a conversation it does not have.
///
/// Root enumeration is driven by the local conversations too, deduplicated by
/// file session: a subagent and its parent share one root, so they advertise one
/// table and one file, not two.
class SessionOutputFileRootSource implements SyncFileRootSource {
  SessionOutputFileRootSource({
    required this.owners,
    required this.owns,
    required this.sessionsRoot,
    required this.sessionRoot,
  });

  /// Every file session some local conversation resolves to, deduplicated.
  Future<Set<String>> Function() owners;

  /// Whether one id is a file session a local conversation resolves to.
  Future<bool> Function(String fileSessionId) owns;

  /// `<appData>/sessions` — the enumeration base, which must not create a
  /// session directory for a conversation that is not there.
  Future<Directory> Function() sessionsRoot;

  /// `<appData>/sessions/<fileSessionId>`, which creates the session's
  /// `attachments/` and `outputs/` on first use and refuses an unsafe segment.
  Future<Directory> Function(String fileSessionId) sessionRoot;

  @override
  SyncFileRootKind get kind => SyncFileRootKind.sessionOutputs;

  /// A root is enumerated when its local `outputs/` holds something, when the
  /// pairing still has an agreement about it, or when the peer advertised it —
  /// and only ever for a file session some conversation on this device resolves
  /// to.
  ///
  /// The ledger half is what lets a deletion converge: a conversation whose
  /// outputs this device has just emptied would otherwise vanish from the table,
  /// the peer would read that absence as "no opinion", and its copies would stay
  /// forever. The peer half is the receiving direction: this device holds none
  /// of the root's files yet, and its own table for it has to exist for them to
  /// land. A root none of the three names is not enumerated at all, so a device
  /// with thousands of conversations does not put a thousand empty tables on the
  /// wire.
  @override
  Future<List<SyncFileRootCandidate>> roots(Set<String> includeRoots) async {
    final ids = (await owners()).toList()..sort();
    if (ids.isEmpty) return const [];
    final base = await sessionsRoot();
    final candidates = <SyncFileRootCandidate>[];
    for (final id in ids) {
      if (!isSafePathSegment(id)) {
        // A conversation id is ours to choose, but it also arrives from the wire
        // and from a backup. One that is not a single safe segment names no
        // directory this device would build, so it is skipped — and named, so
        // the omission is diagnosable rather than silent.
        debugPrint(
          'sync ${kind.wire}: skipping a file session id that is not a single '
          'path segment: ${id.replaceAll(RegExp(r'[^\x20-\x7e]'), '?')}',
        );
        continue;
      }
      final outputs = Directory(p.join(base.path, id, 'outputs'));
      if (await _holdsFiles(outputs) || includeRoots.contains(id)) {
        candidates.add(SyncFileRootCandidate(id: id));
      }
    }
    return candidates;
  }

  @override
  Future<Directory> resolveRoot(String rootId) async {
    if (!isSafePathSegment(rootId)) {
      throw ArgumentError.value(
        rootId,
        'rootId',
        'not a single safe path segment',
      );
    }
    if (!await owns(rootId)) {
      throw StateError(
        'no local conversation resolves to file session $rootId',
      );
    }
    final session = await sessionRoot(rootId);
    return Directory(p.join(session.path, 'outputs'));
  }

  /// Outputs have no switch: they follow their conversation, and deleting the
  /// conversation is the only way to stop sharing them.
  @override
  Future<Set<String>> disabledIds() async => const {};

  @override
  Future<bool> setEnabled(String rootId, bool enabled) async => false;

  /// The bin cannot restore a conversation output yet: its file entries carry a
  /// workspace and restore into the workspace's folder, so an entry for an
  /// output would be one the user could never put back. A losing output is
  /// deleted and counted instead (see the field's own contract).
  @override
  bool get stagesIntoRecycle => false;

  /// Whether the directory holds anything at all. A stat-only question — the
  /// walk that decides *what* rides is the plane's.
  static Future<bool> _holdsFiles(Directory directory) async {
    try {
      if (!await directory.exists()) return false;
      await for (final _ in directory.list(followLinks: false)) {
        return true;
      }
      return false;
    } on FileSystemException {
      return false;
    }
  }
}
