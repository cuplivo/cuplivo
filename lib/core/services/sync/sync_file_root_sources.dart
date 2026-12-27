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
import '../plugins/plugin_data_merge.dart';
import '../plugins/plugin_folder_policy.dart';
import '../plugins/plugin_manifest.dart';
import 'sync_file_plane.dart';
import 'sync_models.dart';
import 'sync_store.dart';
import 'workspace_content_index.dart';

/// A managed workspace's files root: `<appData>/workspaces/<id>/files`.
///
/// The root ids come from the `workspace` business rows, exactly as the row face
/// publishes them, and a linked folder is excluded by the same predicate the
/// backup and the row face use ([isLinkedWorkspace]): its path is a fact about
/// *this* machine, so it can neither travel nor be advertised.
class WorkspaceFileRootSource extends SyncFileRootSource {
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

  /// Yes: the bin's workspace-file kind resolves a restore into the workspace's
  /// own folder, which is the root this source resolves.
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
class SessionOutputFileRootSource extends SyncFileRootSource {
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
  ///
  /// The *cost* is the sessions tree, not the library: one listing of
  /// `<appData>/sessions/` names every root that could hold files, and the owner
  /// set — one query — says which of them this device may speak for. Asking each
  /// conversation whether its directory exists and is non-empty was O(all
  /// conversations) of `stat` + `list` per snapshot, and a session takes four
  /// snapshots.
  @override
  Future<List<SyncFileRootCandidate>> roots(Set<String> includeRoots) async {
    final ownerIds = await owners();
    if (ownerIds.isEmpty) return const [];
    final ids = ownerIds.toList()..sort();
    final held = await _rootsHoldingFiles(ownerIds);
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
      if (held.contains(id) || includeRoots.contains(id)) {
        candidates.add(SyncFileRootCandidate(id: id));
      }
    }
    return candidates;
  }

  /// The owned file sessions whose `outputs/` holds at least one entry, found
  /// with one listing of the sessions tree.
  ///
  /// A directory that is not there yet is not an error: this device may simply
  /// never have written an output for any conversation, which is the common
  /// case. A directory that cannot be listed is named and skipped — that one
  /// root will not ride this session, and the next session retries it.
  Future<Set<String>> _rootsHoldingFiles(Set<String> owners) async {
    final held = <String>{};
    final Directory base;
    try {
      base = await sessionsRoot();
    } on FileSystemException catch (error) {
      debugPrint('sync ${kind.wire}: no sessions tree yet: $error');
      return held;
    }
    try {
      await for (final entity in base.list(followLinks: false)) {
        // A link is never a root: its target is a fact about one machine's
        // filesystem, not a directory this device's conversations own.
        if (entity is! Directory) continue;
        final id = p.basename(entity.path);
        if (!owners.contains(id)) continue;
        if (await _holdsFiles(Directory(p.join(entity.path, 'outputs')))) {
          held.add(id);
        }
      }
    } on FileSystemException catch (error) {
      // A tree that vanished under us: what was read so far is still true, and
      // the roots it did not reach are simply not advertised this session.
      debugPrint('sync ${kind.wire}: listing the sessions tree failed: $error');
    }
    return held;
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

  /// Yes: the bin has a session-output kind of its own, keyed by this root id —
  /// the file session — and restores into `<appData>/sessions/<id>/outputs`. The
  /// root id is therefore exactly what the entry needs to record.
  @override
  bool get stagesIntoRecycle => true;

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

/// One installed plugin's folder: `<appData>/plugins/<id>`.
///
/// The root id is the plugin id, and the root is the folder the catalog installs
/// into — so the code, the manifest and the plugin's own `data/` all move over
/// the shared file plane instead of a zip per folder (protocol 16).
///
/// **A root absent from the table is not a deletion.** The plugin *row* carries
/// "this plugin was uninstalled", and that is the only signal allowed to mean
/// it: a device that has not scanned its disk yet, or that holds a plugin
/// local-only, must never turn its own silence into a peer's files being
/// removed. So this source advertises exactly the plugins this device holds a
/// row for, and nothing else — a plugin folder nobody has a row for (a leftover
/// `data/` after an uninstall) is not advertised at all.
///
/// The one exclusion set is the old plugin carrier's, unchanged: `.install.json`
/// is this device's own install baseline (a peer's copy would rewrite it and
/// make a locally edited plugin look pristine), `.superseded/` was that
/// carrier's stash of replaced files, and the plane's `.sync-*` scratch never
/// rides anywhere (the walk's own rule).
class PluginFolderRootSource extends SyncFileRootSource {
  PluginFolderRootSource({
    required this.businessRepository,
    required this.store,
    required this.rootOf,
  });

  final BusinessRepository businessRepository;
  final SyncStore store;

  /// Where one plugin's folder is on this device.
  ///
  /// Injected rather than read from `AppDirectories` so a two-device test can
  /// host both peers in one process — the same seam the workspace and session
  /// sources provide. Production hands `AppDirectories.pluginDir`.
  final Future<Directory> Function(String pluginId) rootOf;

  static String get wire => BusinessEntityKind.plugin.wireName;

  @override
  SyncFileRootKind get kind => SyncFileRootKind.pluginFolder;

  @override
  Set<String> get excludedPaths => const {
    pluginInstallRecordName,
    pluginSupersededDirName,
  };

  /// Unreproducible only: a plugin's folder is code, not user documents, so
  /// `dist/` and `node_modules/` may be exactly what it runs and must ride. A
  /// version-control store still does not — it is not a file tree, and a `.git`
  /// directory alone would take the root past the file cap, which makes the
  /// index truncated, which makes the root unshared, which syncs *nothing*.
  @override
  SyncFilePrunePolicy get prune => SyncFilePrunePolicy.unreproducibleOnly;

  /// Yes, and this is the one kind that needs it. The folder is created by
  /// resolving the root, so an installed row with no files is a state this
  /// device can be in while holding nothing that contradicts the peer: a row
  /// that arrived before its files, a restored database, or a folder an OS
  /// cleaner emptied. Advertising that as "I hold none of these files" asks the
  /// peer to delete the only copy of `plugin.json` and `data/` — into no bin,
  /// because a peer-driven folder delete preserves `data/` only when there is
  /// code to remove. So emptiness here is silence: nothing is deleted on its
  /// word, and this device offers what it has instead.
  @override
  bool get emptyRootMeansNothing => true;

  /// Every installed plugin this device is willing to share, in id order.
  ///
  /// [includeRoots] is ignored, and deliberately: the two other kinds use it for
  /// a root that has just gone *empty* but must stay advertised so the peer's
  /// deletion still lands. A plugin whose row is gone is an uninstall, which the
  /// row face carries — advertising a root for a folder with no row would be the
  /// resurrection this whole shape is built to prevent — and an *installed* row
  /// whose folder happens to be empty is not a deletion statement at all
  /// ([emptyRootMeansNothing]), so the "keep it advertised" half has nothing to
  /// add here: an installed root is advertised either way.
  @override
  Future<List<SyncFileRootCandidate>> roots(Set<String> includeRoots) async {
    final installed = await _installedIds();
    if (installed.isEmpty) return const [];
    final localOnly = await store.readLocalOnlyKeys();
    final ids = installed.toList()..sort();
    return [
      for (final id in ids)
        if (!localOnly.contains(syncBusinessKey(wire, id)))
          SyncFileRootCandidate(id: id),
    ];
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
    // The row is what makes a folder this device's plugin: a path built from an
    // id nothing here holds is a directory a peer would create and then write
    // into, which is exactly the "install without its record" state the next
    // scan adopts.
    if (!await _isInstalled(rootId)) {
      throw StateError('no plugin row here names $rootId');
    }
    return rootOf(rootId);
  }

  /// The rules this plugin declares in its own `plugin.json`, as the plane's
  /// policy — or null when it declares none (or the manifest cannot be read).
  ///
  /// Read once per root per walk rather than once per file: the plan needs the
  /// same answer as the landing (a mergeable path is exchanged both ways), and
  /// one read per landing would race a sibling landing that is replacing
  /// `plugin.json` under an update.
  ///
  /// Only `union` becomes a merge rule — `lww` *is* the plane's default, so it
  /// deliberately does not appear here. (There is no `additive` mode to handle:
  /// `PluginMergeMode` is `{lww, union}`.)
  ///
  /// A `union` rule whose two documents are not both arrays **answers null** —
  /// "cannot merge" — rather than letting `PluginDataMerge.merge`'s degraded
  /// whole-file copy pass for a merge: that copy drops one side of the file,
  /// and a landing may not claim an agreement it did not reach. The plane then
  /// takes its ordinary verdict (mtime, ties to the higher device id) and
  /// records the pair actually landed.
  @override
  Future<SyncFileMergePolicy?> mergePolicyFor(String rootId) async {
    try {
      final folder = await rootOf(rootId);
      final manifest = await readPluginManifest(folder);
      if (manifest == null) return null;
      final rules = [
        for (final rule in manifest.mergeRules)
          if (rule.mode == PluginMergeMode.union)
            SyncFileMergeRule(
              matches: rule.matches,
              merge:
                  ({
                    required String local,
                    required String remote,
                    required bool remoteIsNewer,
                  }) {
                    if (!PluginDataMerge.mergeable(local, remote)) return null;
                    return PluginDataMerge.merge(
                          rule: rule,
                          local: local,
                          remote: remote,
                          remoteIsNewer: remoteIsNewer,
                        )
                        as String?;
                  },
            ),
      ];
      if (rules.isEmpty) return null;
      return SyncFileMergePolicy(rules);
    } catch (error) {
      // An unreadable manifest is not a reason to refuse the landing: a plain
      // replace is what a path with no rule gets.
      debugPrint('sync ${kind.wire} $rootId: no merge policy: $error');
      return null;
    }
  }

  /// Plugins have no per-root content switch: the user's "keep this to this
  /// device" answer is the local-only hold, which removes the row *and* the root
  /// from the table ([roots]).
  @override
  Future<Set<String>> disabledIds() async => const {};

  @override
  Future<bool> setEnabled(String rootId, bool enabled) async => false;

  /// No: the bin's plugin entry is a whole *folder* (its code, with `data/` left
  /// in place) and its restore puts that folder back. A single file replaced
  /// inside a folder has no such entry to be restored from, so this kind does
  /// not stage and the plane replaces plainly.
  @override
  bool get stagesIntoRecycle => false;

  /// Every plugin id this device holds a row for.
  Future<Set<String>> _installedIds() async =>
      businessRepository.syncEntityIds(wire);

  Future<bool> _isInstalled(String id) async =>
      (await businessRepository.syncReadEntityRows(wire, {id})).isNotEmpty;
}
