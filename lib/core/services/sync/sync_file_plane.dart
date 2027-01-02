import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../utils/workspace_paths.dart';
import '../recycle/recycle_service.dart';
import 'sync_limits.dart';
import 'sync_merge.dart';
import 'sync_models.dart';
import 'sync_store.dart';
import 'workspace_content_index.dart';
import 'workspace_path_key.dart';

/// One root a [SyncFileRootSource] says exists on this device, before it is
/// resolved and walked.
class SyncFileRootCandidate {
  const SyncFileRootCandidate({required this.id, this.name});

  /// The root's identity inside its kind: a workspace id, or a
  /// `Conversation.fileSessionId`.
  final String id;

  /// The label a panel shows for it, when the kind has one.
  final String? name;
}

/// How one landed file's bytes are reconciled with the version already at that
/// path, when the kind has a content rule for it.
///
/// Returns the text to write, or null when the two versions cannot be merged as
/// text (an unparseable pair, a binary file) — the caller then falls back to
/// replacing the file with the incoming version, exactly as a path with no rule
/// behaves.
typedef SyncFileContentMerge =
    String? Function({
      required String local,
      required String remote,
      required bool remoteIsNewer,
    });

/// What one root kind contributes to the file plane: which roots exist here, how
/// a root id becomes a directory, and whether the user has switched any of them
/// off.
///
/// The plane owns every rule about *what happens* to a root's files; a source
/// only answers "which roots, and where". That split is what lets the workspace,
/// the session-outputs and the plugin-folder roots share one plan, one landing
/// path and one ledger, and it is also the security boundary: a root id off the
/// wire never becomes a path except through [resolveRoot], which each kind
/// implements with its own gate (a single safe segment plus a local record).
///
/// A source *extends* this class rather than implementing it, so a new hook has
/// one default here instead of an arm in every kind.
abstract class SyncFileRootSource {
  SyncFileRootKind get kind;

  /// The roots this session must consider. [includeRoots] names the ones the
  /// pairing last agreed on (a root just emptied has to stay advertised, so the
  /// peer's deletion of it is visible rather than read as "no opinion") and the
  /// ones the peer advertised (a device that holds none of a root's files still
  /// has to accept them into it).
  Future<List<SyncFileRootCandidate>> roots(Set<String> includeRoots);

  /// The directory one root's files live in, or a throw when this device may
  /// not resolve it — an id that is not a single safe segment, or one with no
  /// local record behind it.
  Future<Directory> resolveRoot(String rootId);

  /// The roots the user has switched content sync off for. Only a kind with a
  /// per-root switch returns anything here; the plane treats the set as a
  /// refusal to share the root, in either direction.
  Future<Set<String>> disabledIds();

  /// Changes that switch and answers whether the stored choice changed. A kind
  /// without a switch answers false — nothing changed, because there is nothing
  /// to change.
  Future<bool> setEnabled(String rootId, bool enabled);

  /// Whether this kind's files can be staged in the recycle bin.
  ///
  /// Every kind that can stage says so, and the bin owns one restore path per
  /// kind: a workspace file goes back into its workspace's folder, a conversation
  /// output into its file session's `outputs/`. A kind that could not be put back
  /// would leave an entry in the bin that can never be restored, so a new kind
  /// answers this only once the bin has learned it.
  bool get stagesIntoRecycle;

  /// Root-relative posix paths this kind never carries, on top of the walk's own
  /// rules (scratch, dependencies, OS droppings). One entry prunes a file, or a
  /// whole directory and everything under it.
  ///
  /// This is a *kind's* exclusion, not a general one: the plane's walk is shared
  /// by kinds that hold user files, and a name that is bookkeeping for one of
  /// them (a plugin's `.install.json`) is a user's file in another.
  Set<String> get excludedPaths => const {};

  /// Which of the walk's shared prune rules this kind inherits.
  ///
  /// A workspace takes all of them. A plugin folder takes
  /// [SyncFilePrunePolicy.unreproducibleOnly]: its `dist/` and `node_modules/`
  /// may be exactly what it runs, so build output rides, while a
  /// version-control store (whose history is not a file tree, would take the
  /// root past the file cap and then sync nothing) still does not.
  SyncFilePrunePolicy get prune => SyncFilePrunePolicy.workspace;

  /// Whether an **empty table** for one of this kind's roots is a statement at
  /// all — "I hold none of these files" — or proves nothing.
  ///
  /// True is the default because that is what makes a peer's deletion visible:
  /// a root both sides share, advertised with no files, means the peer deleted
  /// them.
  ///
  /// A kind whose root exists before its files do answers **false**. A plugin
  /// folder is created by resolving the root, so an installed row with no files
  /// — a row that arrived before its files, a restored database, a folder an OS
  /// cleaner emptied — would otherwise tell the peer to delete the only copy of
  /// `plugin.json` and `data/`, into no bin. For such a kind an empty table is
  /// read as silence: nothing is deleted on its word, and this device offers
  /// what it has instead.
  ///
  /// The declaration has two directions, because both are the same claim ("my
  /// emptiness is not evidence"): a peer's empty table for such a root is
  /// silence, and *this* device's own empty root is not a deletion the peer has
  /// to carry out — its files are accepted, which is what refills it. Per-path
  /// absence inside a **non-empty** root is unaffected in both directions: that
  /// is still a deletion, and it is the case the file face exists for.
  bool get emptyRootMeansNothing => false;

  /// The content rules one root of this kind declares, or null when every path
  /// in it is plain last-write-wins.
  ///
  /// Read once per root per walk, because it answers two questions that have to
  /// agree: whether the *plan* must exchange both versions
  /// ([WorkspaceFileAction.mergeBoth]) and what to merge with when the bytes
  /// land. One read also keeps a landing from racing a manifest a sibling
  /// landing is replacing in the same walk.
  Future<SyncFileMergePolicy?> mergePolicyFor(String rootId) async => null;
}

/// The content-merge rules one root declares: for each path, whether the two
/// versions are merged rather than chosen between, and how.
///
/// The plane owns the mechanism (both-send, then merge on landing); a kind owns
/// the rules, because they are declared in its own data — for a plugin folder,
/// `plugin.json`'s `sync.merge`. A root with no policy merges nothing and every
/// path in it stays last-write-wins.
class SyncFileMergePolicy {
  const SyncFileMergePolicy(this.rules);

  final List<SyncFileMergeRule> rules;

  /// Whether [relPath] is reconciled by merging. This is the plan's
  /// `mergeable` predicate: a non-null merger is exactly the flag.
  bool mergeable(String relPath) => ruleFor(relPath) != null;

  /// The rule that applies to [relPath], first match wins, or null.
  SyncFileMergeRule? ruleFor(String relPath) {
    for (final rule in rules) {
      if (rule.matches(relPath)) return rule;
    }
    return null;
  }
}

/// One path pattern of a [SyncFileMergePolicy] and the merger it selects.
class SyncFileMergeRule {
  const SyncFileMergeRule({required this.matches, required this.merge});

  /// Whether this rule governs [relPath].
  final bool Function(String relPath) matches;

  /// The merge itself: the text to write, or null when the pair cannot be
  /// merged as text (the caller then replaces the file with the incoming
  /// version, exactly as a path with no rule behaves).
  final SyncFileContentMerge merge;
}

/// Fetches one file from the peer into [destination]. Returns the bytes
/// written. Null (or a throw) means "nothing landed"; the caller keeps the
/// ledger entry and retries next session.
typedef SyncFileFetcher =
    Future<int> Function(String rootId, String relPath, File destination);

/// One file root as this device holds it, with its content index.
///
/// Built by [SyncFilePlane.snapshots] and reused for everything one session does
/// with that kind's content — advertising, planning, serving — so a session
/// walks each root once (per side) instead of once per question.
class SyncFileRootSnapshot {
  const SyncFileRootSnapshot({
    required this.kind,
    required this.id,
    required this.name,
    required this.root,
    required this.enabled,
    required this.index,
  });

  /// The kind this root belongs to; the plane that built it serves only this
  /// kind, and the wire table it feeds is the one that carries it.
  final SyncFileRootKind kind;

  final String id;
  final String name;

  /// Where this root's files live on this device, or null when even that could
  /// not be resolved (an unwritable app data directory, a full disk, an id the
  /// source refuses). Null is not "empty": the folder cannot be enumerated at
  /// all, which is why [shared] is false — and the root is still reported,
  /// because the panel has to be able to say "this one is not syncing".
  final Directory? root;

  /// Whether this device is willing to sync files for it (the panel's switch).
  final bool enabled;

  final WorkspaceContentIndex index;

  /// Whether this root's files may be advertised at all. Every condition is
  /// device-local and every one is a refusal to share: the folder could not be
  /// resolved or the walk could not read all of it (a table missing a file would
  /// tell the peer to delete that file), the user turned it off, or it is over
  /// the caps.
  bool get shared =>
      root != null && enabled && !index.truncated && !index.incomplete;
}

/// What one session's file work for one kind did, from this device's own point
/// of view: what it fetched, what it deleted, what it lost and what it could not
/// apply.
class SyncFileOutcome {
  const SyncFileOutcome({
    this.ledger = const {},
    this.filesLanded = 0,
    this.bytesLanded = 0,
    this.filesRemoved = 0,
    this.filesReplaced = 0,
    this.filesMerged = 0,
    this.filesMissing = 0,
    this.unlanded = const {},
    this.replacedUnlanded = const {},
    this.rootsOmitted = 0,
    this.rootsSwitchedOff = 0,
    this.rootsOverCap = 0,
    this.rootsUnreadable = 0,
    this.landedRoots = const {},
  });

  /// The per-peer ledger for the next checkpoint — this kind's table in
  /// [SyncCheckpoint.workspaceFiles] or [SyncCheckpoint.sessionFiles].
  final Map<String, Map<String, SyncAgreedFile>> ledger;

  final int filesLanded;
  final int bytesLanded;

  /// Local files deleted because the peer deleted them.
  final int filesRemoved;

  /// Local files whose own edit the peer's newer version replaced.
  final int filesReplaced;

  /// Local files that landed as a *merge* of both versions — the other side's
  /// records kept, this side's kept, and the stamp normalised so both devices
  /// agree on it. Counted apart from [filesReplaced] because a merge loses
  /// nothing: a card that called it a replacement would report data loss where
  /// there was none.
  final int filesMerged;

  /// Files this device wanted but could not apply — a fetch that failed, or a
  /// deletion the filesystem refused. Both stay owed and are retried.
  final int filesMissing;

  /// The fetch-planned files behind [filesMissing], by root and path, with the
  /// version the peer advertised for each.
  ///
  /// Keyed by the peer's advertised spelling, not by the canonical key: this
  /// map becomes the request set the initiator answers, and a request has to
  /// name the peer's real file (`publish`/`serve` are keyed by that spelling).
  ///
  /// This is what the push acknowledgement asks the initiator to push instead
  /// (slice 23). It is the *only* set of pairs this device will accept a write
  /// for: a request can name nothing that was not advertised in the push that
  /// produced it, and the bytes that arrive must match the stamp named here.
  final Map<String, Map<String, WorkspaceFileStamp>> unlanded;

  /// The serve keys inside [unlanded] whose plan action was
  /// [WorkspaceFileAction.peerWins] — a local edit this session means to
  /// replace, and could not.
  ///
  /// It has to travel with the request rather than be re-derived when the bytes
  /// arrive: the push landing is where the replacement actually happens, and
  /// `peerWins` promises the user it is "counted, never silent". Without this,
  /// the one case the fallback exists for — the conflict that had to travel the
  /// other way — would be the one the card did not mention.
  final Set<String> replacedUnlanded;

  /// Roots this device shared no content for, and why it could not: turned off,
  /// over the caps, or dropped by the advertised-table cap at the moment the
  /// tables were built (that last one is counted by the caller, which is where
  /// the drop happens).
  final int rootsOmitted;

  /// The reasons behind [rootsOmitted], one counter each, because "a root did
  /// not take part" without the reason is the silence this face exists against:
  /// a truncated walk syncs nothing at all (an index over the cap is never
  /// advertised), an unreadable one does the same, and only the last is what the
  /// user chose.
  final int rootsSwitchedOff;

  /// Roots whose walk hit [kMaxWorkspaceFiles]: the index is truncated, so no
  /// table may be advertised for them and they move nothing.
  final int rootsOverCap;

  /// Roots whose folder — or one file inside it — could not be read: the index
  /// is incomplete, and an incomplete table would tell the peer to delete what
  /// it could not see.
  final int rootsUnreadable;

  /// The roots at least one file landed in this session — which for a plugin
  /// folder is the id of a plugin whose code or data changed under an open page.
  /// One set for every kind, so the caller decides what a landed root means.
  final Set<String> landedRoots;
}

/// The session-summary fragment naming a kind's roots that took no part, and
/// why — or null when every root was shared.
///
/// A root that is not shared plans nothing in either direction, and the peer
/// reads its absence as "not shared" and plans nothing too: the two devices
/// agree, nothing moves, and a session that moved nothing reads as "up to
/// date". That is the silence this line exists against, and it names the *kind*
/// because the reason alone would not say which folder stopped syncing.
///
/// [droppedByTableCap] is counted by the caller, where the advertised tables are
/// built: a root can be shareable and still dropped to stay inside the table's
/// own cap.
String? omittedRootsSummary({
  required String kind,
  required int switchedOff,
  required int overCap,
  required int unreadable,
  required int droppedByTableCap,
}) {
  final total = switchedOff + overCap + unreadable + droppedByTableCap;
  if (total == 0) return null;
  final reasons = <String>[
    if (overCap > 0) 'over the file cap: $overCap',
    if (unreadable > 0) 'unreadable: $unreadable',
    if (switchedOff > 0) 'switched off: $switchedOff',
    if (droppedByTableCap > 0) 'over the table cap: $droppedByTableCap',
  ];
  return '$kind roots not syncing $total (${reasons.join(', ')})';
}

/// What one rule-matched landing concluded for a file.
///
/// [refused] is "nothing was written and nothing may be": this device's copy
/// could not be read or rewritten, so the caller records a miss and retries next
/// session instead of letting the incoming bytes win by default. [kept] is a
/// judgement — the incoming version lost, or this device already held the union —
/// with nothing owed.
class _MergeLanding {
  const _MergeLanding.wrote(
    this.stamp, {
    required this.decided,
    required this.merged,
  }) : kept = false,
       refused = false;

  const _MergeLanding.kept(this.stamp)
    : decided = WorkspaceFileAction.iWin,
      merged = false,
      kept = true,
      refused = false;

  const _MergeLanding.refused()
    : stamp = null,
      decided = WorkspaceFileAction.none,
      merged = false,
      kept = false,
      refused = true;

  final WorkspaceFileStamp? stamp;
  final WorkspaceFileAction decided;
  final bool merged;
  final bool kept;
  final bool refused;
}

/// The *file* plane for sync: one implementation for every file root kind.
///
/// The row side of a workspace or a conversation is an ordinary record; this is
/// the folder behind it, moved file by file. A kind ([SyncFileRootKind]) says
/// what the roots *are* and where their bytes live ([SyncFileRootSource]); every
/// decision about whether a file travels is made here, once, for all kinds.
///
/// Three properties shape everything here:
///
/// * **Planning is stat-only.** A root's content is described by
///   path → (size, mtime) and nothing else; no byte is read to decide what
///   changed, and no hash is computed. The walk aborts the moment the caps are
///   passed, so a root that will not be transferred is never walked far.
/// * **Only *both* sides' sharing is enough.** A root one side did not advertise
///   is not planned at all — not pulled, not deleted. That is what keeps "turned
///   off here" and "over the caps there" from reading as "the other device
///   deleted these files".
/// * **A ledger entry only ever advances on demonstrated agreement.** An entry
///   that is missing is conservative in both directions, which is why the send
///   side never advances one: it cannot know whether the peer's fetch landed, and
///   claiming it did would turn the peer's next silence into a deletion.
class SyncFilePlane {
  SyncFilePlane({
    required this.source,
    required this.store,
    this.recycle,
    this.maxFiles = kMaxWorkspaceFiles,
    this.maxLedgerEntries = kMaxWorkspaceLedgerEntries,
  });

  /// The one kind this plane moves files for, and the only thing that decides
  /// which roots exist and how a root id becomes a directory.
  final SyncFileRootSource source;

  /// The sync store: file transfers are staged into its scratch directory, which
  /// is the one place this plane writes outside a root.
  final SyncStore store;

  /// The recycle bin this plane may stage into: null when the app attached none,
  /// and null for a root kind the bin cannot restore.
  RecycleService? get _bin => source.stagesIntoRecycle ? recycle : null;

  /// The device-local recycle bin, when the app attached one.
  ///
  /// A file this round replaces or removes is staged here first: the version at
  /// that path is the only copy this device has of it, and a losing
  /// last-write-wins comparison is exactly the loss the bin exists for
  /// (ADR-0016). Null in every harness that has no bin, which is why both call
  /// sites fall back to the plain delete.
  final RecycleService? recycle;

  /// The per-root file cap, as a parameter only so a test can prove the abort
  /// without creating two thousand files. Production never passes it.
  ///
  /// There is no byte cap beside it: files cross one at a time, staged and
  /// renamed, so a large root costs a long transfer rather than a refusal.
  final int maxFiles;

  /// The advertised-table and ledger cap, a parameter for the same reason: the
  /// drop only happens past twenty thousand file entries, and what a test has to
  /// prove is that a dropped root is *named* rather than silently unsynced.
  final int maxLedgerEntries;

  SyncFileRootKind get kind => source.kind;

  /// What this device served, per peer and per file, for the table it last
  /// published to that peer. The route resolves a request through this map and
  /// nowhere else: a request never supplies a path that has not been walked and
  /// advertised first.
  ///
  /// Each plane keeps its own map, and the route asks the plane its `kind`
  /// names, so a workspace path and a session-output path that spell the same
  /// string are two entries rather than one.
  final Map<String, Map<String, _ServedFile>> _served = {};

  // ---- this device's own content ----

  /// Every root this device holds of this plane's kind, indexed.
  ///
  /// [includeRoots] is the roots this session must consider besides the ones
  /// that hold something: what the pairing last agreed for the kind (so a root
  /// this device has just emptied keeps being advertised rather than read as
  /// "no opinion") and the roots the peer advertised (so a device that holds
  /// none of a root's files can still receive them into its own outputs).
  ///
  /// The index is built off the calling isolate (see [indexWorkspaceContent]),
  /// and a root whose directory cannot be read is still reported: the panel has
  /// to be able to say "this one is not syncing" rather than silently omit it.
  Future<List<SyncFileRootSnapshot>> snapshots({
    Set<String> includeRoots = const {},
  }) async {
    final disabled = await source.disabledIds();
    final candidates = await source.roots(includeRoots);
    final snapshots = <SyncFileRootSnapshot>[];
    for (final candidate in candidates) {
      final id = candidate.id;
      // A root that cannot be resolved is reported, not dropped: the walk
      // cannot enumerate it, so the index says it is incomplete — which is the
      // same refusal to share a partial tree that an unreadable directory gets,
      // and it is what lets the panel say "this one is not syncing" instead of
      // omitting it entirely.
      final resolved = await _resolveRootOrError(id);
      final root = resolved.root;
      final index = root == null
          ? WorkspaceContentIndex(
              const <String, WorkspaceFileStamp>{},
              totalBytes: 0,
              incomplete: true,
              issues: [
                WorkspaceContentIssue(
                  kind: WorkspaceContentIssueKind.rootUnavailable,
                  path: '',
                  detail: resolved.error,
                ),
              ],
              readErrorCount: 1,
            )
          : await indexWorkspaceContent(
              root.path,
              maxFiles: maxFiles,
              excluded: source.excludedPaths,
              prune: source.prune,
            );
      if (index.incomplete) {
        _logIncompleteIndex(id, index);
      }
      snapshots.add(
        SyncFileRootSnapshot(
          kind: kind,
          id: id,
          name: candidate.name ?? id,
          root: root,
          enabled: !disabled.contains(id),
          index: index,
        ),
      );
    }
    return snapshots;
  }

  /// The file tables this device advertises to a peer, and how many shared
  /// roots the session cap dropped.
  ///
  /// The total is bounded ([kMaxWorkspaceLedgerEntries]) by dropping whole
  /// roots, deterministically by id. A dropped root is advertised as "not
  /// shared", which the peer reads as "no opinion" — the same treatment an
  /// over-cap root gets, and for the same reason. The count comes back with the
  /// tables because that is the only place the drop is known: a shared root this
  /// session advertises nothing for is a root the user believes is syncing and
  /// that no card would otherwise mention (see `SyncPeerReport.rootsOmitted`).
  ({SyncWorkspaceFileTables tables, int droppedRoots}) tablesOf(
    List<SyncFileRootSnapshot> snapshots,
  ) {
    final shareable = [
      for (final snapshot in snapshots)
        if (snapshot.shared) snapshot,
    ]..sort((a, b) => a.id.compareTo(b.id));
    final tables = <String, SyncWorkspaceFileTable>{};
    var entries = 0;
    var dropped = 0;
    for (final snapshot in shareable) {
      if (entries + snapshot.index.files.length > maxLedgerEntries) {
        dropped++;
        continue;
      }
      entries += snapshot.index.files.length;
      // The wire keeps casing: the peer names its fetch with the spelling this
      // device advertised, and that spelling is the file's real name on disk.
      // The folded key is an identity between devices, never a path.
      tables[snapshot.id] = {
        for (final entry in snapshot.index.files.entries)
          snapshot.index.paths[entry.key] ?? entry.key: entry.value,
      };
    }
    return (tables: tables, droppedRoots: dropped);
  }

  /// Forgets what this device advertised to [peerDeviceId].
  ///
  /// Called when the session that published the table ends, and when the peer is
  /// unpaired. The table is a *session's* promise — "inside this session, these
  /// files are what I said I hold" — and a promise outliving the session that
  /// made it is what let a file be served to a later request on the strength of
  /// a walk taken before the user switched the workspace off.
  void clearServed(String peerDeviceId) {
    _served.remove(peerDeviceId);
  }

  /// Publishes [snapshots] as the set this device will serve to
  /// [peerDeviceId] until the next publish. Called before the beat in which
  /// that peer may fetch, so a file the peer decides it needs is always one
  /// this device just advertised.
  void publish(String peerDeviceId, List<SyncFileRootSnapshot> snapshots) {
    final served = <String, _ServedFile>{};
    for (final snapshot in snapshots) {
      final root = snapshot.root;
      if (root == null || !snapshot.shared) continue;
      for (final entry in snapshot.index.files.entries) {
        final relPath = snapshot.index.paths[entry.key] ?? entry.key;
        served[serveKey(snapshot.id, relPath)] = _ServedFile(
          file: File(p.joinAll([root.path, ...p.posix.split(relPath)])),
          stamp: entry.value,
        );
      }
    }
    _served[peerDeviceId] = served;
  }

  /// The file behind one advertised `(root, path)`, or null when this device
  /// never advertised it — or advertised a version the file no longer is.
  ///
  /// The stamp check is the whole integrity story of this route: the bytes a
  /// peer receives are the bytes whose size and mtime it was told, or they are
  /// nothing. A file edited between the walk and the fetch is therefore a miss
  /// rather than a mislabelled transfer (the peer retries next session, when
  /// the new stamp has been advertised).
  Future<File?> serve({
    required String peerDeviceId,
    required String rootId,
    required String relPath,
  }) async {
    final served = _served[peerDeviceId]?[serveKey(rootId, relPath)];
    if (served == null) return null;
    try {
      final stat = await served.file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      if (stat.size != served.stamp.size) return null;
      if (stat.modified.millisecondsSinceEpoch != served.stamp.mtimeMs) {
        return null;
      }
      return served.file;
    } catch (error) {
      debugPrint('sync ${kind.wire}: serving $rootId/$relPath failed: $error');
      return null;
    }
  }

  // ---- one session's transfers ----

  /// Plans and applies this device's half of the file exchange for one kind.
  ///
  /// [mine] must be this device's snapshots as they stand for the session, and
  /// [peerTables] the tables the peer advertised for the same kind. A root
  /// either side did not share produces no work at all.
  ///
  /// [allowDeletes] is false when the peer's database was bulk-replaced since
  /// the last session (a restore): its absences then prove nothing, so a file
  /// that is missing there is re-offered rather than deleted here — the file
  /// face of the same rule the row plan already applies.
  ///
  /// [onProgress] is the walk's per-file frame: called before each planned file
  /// is attempted and again once it is settled, with how many of the walk's
  /// files are done and how many bytes have landed here. A first sync of a
  /// media-heavy workspace is thousands of files and can outlast the session's
  /// stall window; without a frame per file, that stretch is indistinguishable
  /// from a wedged beat and a sweep kills the session mid-landing.
  ///
  /// Frames interleave: a root's fetches run through a pool
  /// ([kMaxFileTransfersInFlight]), so a frame for one file can arrive while
  /// another transfer is in flight. `done` still advances exactly once per
  /// settled step — a failure included — and the total is the whole walk's
  /// denominator from the first frame.
  Future<SyncFileOutcome> applyIncoming({
    required String myDeviceId,
    required String peerDeviceId,
    required List<SyncFileRootSnapshot> mine,
    required SyncWorkspaceFileTables peerTables,
    required Map<String, Map<String, SyncAgreedFile>> ledger,
    required bool allowDeletes,
    SyncFileFetcher? fetch,
    bool Function()? cancelled,
    void Function(int done, int total, int bytes)? onProgress,
  }) async {
    final processed = <String, Map<String, SyncAgreedFile>>{};
    var filesLanded = 0;
    var bytesLanded = 0;
    var filesRemoved = 0;
    var filesReplaced = 0;
    var filesMerged = 0;
    var filesMissing = 0;
    // Two counters, because one root is one entry in `rootsOmitted` and the
    // reason counters must not add to it: [switchedOffAtWalk] is the walk's own
    // photograph (`!shared`), which the total loop below already counts;
    // [switchedOffBySource] is a root that *was* shareable and whose switch the
    // source reported off, which the loop cannot see.
    var switchedOffAtWalk = 0;
    var switchedOffBySource = 0;
    var overCap = 0;
    var unreadable = 0;
    final unlanded = <String, Map<String, WorkspaceFileStamp>>{};
    final replacedUnlanded = <String>{};
    final landedRoots = <String>{};

    // The plans first, all of them. A frame's denominator has to be the work
    // this walk will attempt; discovered per workspace, it would grow under the
    // user as the walk moved on. Planning reads the snapshot, the peer's table
    // and the ledger — nothing it writes — so the split changes no decision.
    final walks = <_FileRootWalk>[];
    for (final snapshot in mine) {
      // One file is one commit (stage, then a rename), so this is the boundary a
      // cancelled beat may stop on. What is left unplanned stays in the ledger
      // exactly as it was: an un-attempted file is not an agreement, and the
      // next session plans it again.
      if (cancelled?.call() ?? false) break;
      final peerTable = peerTables[snapshot.id];
      // Not both sides sharing it: nothing here is this device's business.
      // There is deliberately no "the peer shares it, so I must too" branch —
      // a workspace this device is not sharing is one whose files must not
      // move in either direction.
      if (peerTable == null || !snapshot.shared) {
        // A root this device cannot advertise moves nothing, in either
        // direction — and saying so is the difference between "there was
        // nothing to do" and "this folder is not syncing at all". The reason is
        // recorded, not just the fact: an over-cap walk and an unreadable one
        // both look like "the switch is on" from the outside.
        if (!snapshot.shared) {
          if (!snapshot.enabled) {
            switchedOffAtWalk++;
          } else if (snapshot.root == null || snapshot.index.incomplete) {
            unreadable++;
          } else {
            overCap++;
          }
        }
        continue;
      }
      // The switch is read here because the frame's denominator must not count
      // a workspace this walk will not touch, and read *again* at the
      // workspace's turn below for a flip that lands while an earlier
      // workspace's files are moving. `shared` is the walk's photograph of the
      // switch, and the switch is the one part of that state a user can move
      // while the session is open — so a workspace turned off moves nothing, in
      // either direction, and its ledger entry is left where it was (the `live`
      // carry below keeps it) so turning it back on resumes from the same place
      // instead of re-downloading the lot.
      //
      // One read per root is the choke point, not one per file:
      // [acceptPushed] re-reads it for a file arriving over the other direction,
      // and `SyncDataPlane.deleteBusinessRow` for the folder a peer-driven row
      // deletion would take. Those are the only writes this face performs, and
      // all three ask the same question from the source.
      if ((await source.disabledIds()).contains(snapshot.id)) {
        switchedOffBySource++;
        continue;
      }
      // Both the peer's table and the ledger may still be keyed by a spelling
      // (the wire carries the reality on each disk; a checkpoint written before
      // the identity existed carries the spelling of the day). Folding both
      // onto [workspacePathKey] is what makes one NTFS file one plan — and the
      // fold of the peer's table can *refuse* the root, when the peer itself
      // advertised two spellings of one file.
      final peerFiles = _foldPeerTable(snapshot.id, peerTable);
      if (peerFiles == null) continue;
      final baseline = _foldLedger(
        ledger[snapshot.id] ?? const <String, SyncAgreedFile>{},
        snapshot.index.paths,
      );
      // The root's content rules, read once: the same answer decides what the
      // plan does with a conflict and how a landing reconciles two versions.
      final policy = await source.mergePolicyFor(snapshot.id);
      // A rule is authored in the plugin's own words, so it is matched against
      // the *spellings* the two disks hold, never the case-folded identity the
      // plan and the ledger are keyed by: a rule written `data/Ledger/**` names
      // a real path, and the canonical key would have lower-cased it away.
      // Both spellings count, for the same reason the fold exists — two devices
      // spelling one file differently must reach one verdict, and each side's
      // plan sees the same pair of spellings.
      bool mergeablePath(String path) {
        if (policy == null) return false;
        final local = snapshot.index.paths[path];
        final peer = peerFiles.paths[path];
        return (local != null && policy.mergeable(local)) ||
            (peer != null && policy.mergeable(peer));
      }

      // An empty table from a kind whose root exists before its files is not a
      // statement: nothing may be deleted on its word.
      final silent = source.emptyRootMeansNothing && peerFiles.files.isEmpty;
      // The mirror image, same declaration: this device's own root holding no
      // files is not a deletion for the peer to carry out either — it is a
      // folder waiting to be refilled, so every file the peer advertises is
      // accepted instead of being read as "we both deleted it".
      final ownSilent =
          source.emptyRootMeansNothing &&
          snapshot.index.files.isEmpty &&
          peerFiles.files.isNotEmpty;
      walks.add(
        _FileRootWalk(
          snapshot: snapshot,
          peerTable: peerFiles.files,
          baseline: baseline,
          policy: policy,
          ownRootIsSilent: ownSilent,
          plan: planWorkspaceContent(
            mine: snapshot.index.files,
            localSpellings: snapshot.index.paths,
            peers: peerFiles.files,
            peerSpellings: peerFiles.paths,
            baseline: baseline,
            mergeable: policy == null ? null : mergeablePath,
            peerRootIsSilent: silent,
            ownRootIsSilent: ownSilent,
            myDeviceId: myDeviceId,
            peerDeviceId: peerDeviceId,
          ),
        ),
      );
    }

    // A root the peer advertises and this device does not hold is never planned:
    // there is no local workspace or conversation behind it, so landing anything
    // would create a directory the user cannot see (and, for a session root,
    // one that could never be opened). Named for the log, because the peer reads
    // this device as "synced" and the omission is otherwise invisible here.
    for (final id in peerTables.keys) {
      if (mine.any((snapshot) => snapshot.id == id)) continue;
      debugPrint(
        'sync ${kind.wire} $id: the peer advertises this root and this device '
        'has no local record for it; nothing lands here',
      );
    }

    // One step is one transfer this device owes: a landing the peer's version
    // earns (a fetch, or a both-ways merge), or a deletion it authorised. The
    // planner's other verdicts are this device's business already and move no
    // bytes, so they are not steps and the frame never counts them as done.
    //
    // Written out case by case, with no `_` arm: a new verdict that nobody has
    // decided about has to fail to compile here rather than be silently
    // treated as "no work".
    bool isStep(WorkspaceFilePlan item) => switch (item.action) {
      WorkspaceFileAction.peerSends ||
      WorkspaceFileAction.peerWins ||
      WorkspaceFileAction.mergeBoth => true,
      WorkspaceFileAction.iDelete => allowDeletes,
      WorkspaceFileAction.none ||
      WorkspaceFileAction.iSend ||
      WorkspaceFileAction.iWin ||
      WorkspaceFileAction.peerDeletes ||
      WorkspaceFileAction.bothDeleted => false,
    };
    // The pool carries only the fetches. A deletion is not concurrent-safe with
    // its siblings (it prunes the directories it emptied) and stays serial.
    bool isTransfer(WorkspaceFilePlan item) => switch (item.action) {
      WorkspaceFileAction.peerSends ||
      WorkspaceFileAction.peerWins ||
      WorkspaceFileAction.mergeBoth => true,
      WorkspaceFileAction.none ||
      WorkspaceFileAction.iSend ||
      WorkspaceFileAction.iWin ||
      WorkspaceFileAction.peerDeletes ||
      WorkspaceFileAction.iDelete ||
      WorkspaceFileAction.bothDeleted => false,
    };
    var total = 0;
    for (final walk in walks) {
      for (final item in walk.plan) {
        if (isStep(item)) total++;
      }
    }
    var done = 0;
    var movedBytes = 0;
    void publishProgress() {
      if (total == 0) return;
      onProgress?.call(done, total, movedBytes);
    }

    for (final walk in walks) {
      final snapshot = walk.snapshot;
      // A root turned off while an earlier one's files were moving must still
      // move nothing: the plan was fixed before the walk started, so the switch
      // is asked again here, at the root's own turn.
      if ((await source.disabledIds()).contains(snapshot.id)) {
        switchedOffBySource++;
        continue;
      }
      final peerTable = walk.peerTable;
      final baseline = walk.baseline;
      final plan = walk.plan;
      final landed = <String, WorkspaceFileStamp>{};
      final deleted = <String>{};
      // The files whose landing *merged* the two versions will hold the same
      // stamp on both devices once the peer merges too, so their ledger entry is
      // `(merged, merged)` rather than `(mine, peer)`: that is what makes the
      // next session read them as agreed instead of as a conflict to re-decide.
      final merged = <String>{};

      // The planned fetches of this root run through a small worker pool: the
      // peer's read lane already answers concurrent requests, so awaiting one
      // file at a time made the relay's round trip the cost of the walk rather
      // than the bytes. One root at a time — a root's deletions must not race
      // the landings of the root beside it.
      await _forEachConcurrent(
        [
          for (final item in plan)
            if (isTransfer(item)) item,
        ],
        concurrency: kMaxFileTransfersInFlight,
        cancelled: cancelled,
        task: (item) async {
          final advertised = peerTable[item.path];
          if (advertised == null) {
            // The planner named a path its own table does not hold: there is
            // nothing to fetch, but the step was planned and the frame's
            // denominator already counted it.
            done++;
            publishProgress();
            return;
          }
          // The attempt frame, published *before* the transfer: this is the
          // stretch that can take minutes, and a frame only after the landing
          // is too late for a sweep that polls while the bytes cross.
          publishProgress();
          // Two spellings, two jobs: the fetch names the peer's real file (the
          // wire is the reality on its disk), the landing names this device's
          // real file (the one already here, or the peer's spelling when there
          // is none). They are the same plan entry, never two.
          final peerPath = item.peerPath ?? item.path;
          final landedFile = await _fetchOne(
            snapshot: snapshot,
            relPath: item.path,
            peerPath: peerPath,
            localPath: item.localPath,
            advertised: advertised,
            fetch: fetch,
            agreed: baseline[item.path],
            policy: walk.policy,
            ownRootIsSilent: walk.ownRootIsSilent,
            myDeviceId: myDeviceId,
            peerDeviceId: peerDeviceId,
          );
          if (landedFile == null) {
            filesMissing++;
            // A fetch that did not happen is the one kind of miss a push can
            // repair, so it is recorded with the version to ask for. A delete
            // the filesystem refused is not: nothing the peer holds would fix
            // it, so it stays a plain miss and is retried here next session.
            //
            // Keyed by the peer's spelling: this map becomes the request set
            // the initiator answers, and `serve` is keyed by the spelling the
            // initiator advertised.
            (unlanded[snapshot.id] ??= {})[peerPath] = advertised;
            // The replacement `peerWins` promises to count has not happened
            // yet — it happens if and when the push lands, and this is the
            // only place that knows the action was `peerWins`. A `mergeBoth`
            // that could not land loses nothing locally, so it is not a
            // replacement: it stays a plain unlanded fetch, retried next
            // session (with the peer's copy this time, since the peer merged).
            if (item.action == WorkspaceFileAction.peerWins) {
              replacedUnlanded.add(serveKey(snapshot.id, peerPath));
            }
          } else if (landedFile.kept) {
            // Fetched, judged, and not written: a path declared mergeable whose
            // two documents cannot be merged by record, where this device's
            // version won the ordinary verdict. Nothing landed here and nothing
            // is owed — the peer adopts this device's version on its own side of
            // the same both-ways exchange, and the next plan is `none`.
          } else {
            landed[item.path] = landedFile.stamp;
            landedRoots.add(snapshot.id);
            if (landedFile.merged) merged.add(item.path);
            filesLanded++;
            bytesLanded += landedFile.stamp.size;
            movedBytes += landedFile.stamp.size;
            // Two different outcomes, counted from what the write *did*:
            //
            // * a merge keeps both sides' content, so nothing was replaced —
            //   not even when the plan said `peerWins` (the re-read can discover
            //   a conflict, and a mergeable path then merges instead of losing);
            // * anything else that lands on the peer's version replaced this
            //   device's edit, and both `peerWins` and a `mergeBoth` whose rule
            //   could not merge these documents promise that is counted.
            if (landedFile.merged) {
              filesMerged++;
            } else if (landedFile.decided == WorkspaceFileAction.peerWins ||
                landedFile.decided == WorkspaceFileAction.mergeBoth) {
              filesReplaced++;
            }
          }
          // The settled frame: a failure counts too — the walk moved past
          // this file, and the next one is where the transfer continues.
          done++;
          publishProgress();
        },
      );

      // Deletions stay one at a time, and only after every landing of this
      // root has settled: each one prunes the directories it emptied, and a
      // prune beside a landing would take the folder a file is being written
      // into.
      for (final item in plan) {
        if (item.action != WorkspaceFileAction.iDelete) continue;
        if (!allowDeletes) continue;
        // The same boundary a fetch respects: a stopped walk schedules no
        // further work and leaves the rest of the ledger as it was.
        if (cancelled?.call() ?? false) break;
        publishProgress();
        if (await _deleteOne(
          snapshot,
          relPath: item.path,
          localPath: item.localPath,
          agreed: baseline[item.path],
          myDeviceId: myDeviceId,
          peerDeviceId: peerDeviceId,
        )) {
          deleted.add(item.path);
          landedRoots.add(snapshot.id);
          filesRemoved++;
        } else {
          filesMissing++;
        }
        done++;
        publishProgress();
      }
      processed[snapshot.id] = advanceWorkspaceBaseline(
        mine: snapshot.index.files,
        peers: peerTable,
        baseline: baseline,
        plan: plan,
        landed: landed,
        deleted: deleted,
        merged: merged,
      );
    }

    // Entries are kept only for workspaces that still exist on one of the two
    // sides this session. Neither side sharing a workspace and this device no
    // longer holding its row means it is gone: keeping its file entries would
    // grow the checkpoint for the life of the pairing with nothing to describe.
    final live = <String>{
      for (final snapshot in mine) snapshot.id,
      ...peerTables.keys,
    };
    final localSpellings = <String, Map<String, String>>{
      for (final snapshot in mine) snapshot.id: snapshot.index.paths,
    };
    final next = <String, Map<String, SyncAgreedFile>>{};
    for (final id in live) {
      // A workspace this walk did not process keeps its ledger, but not its
      // spelling: what this build writes is canonical even for the entries it
      // only carries forward.
      final current =
          processed[id] ??
          _foldLedger(
            ledger[id] ?? const <String, SyncAgreedFile>{},
            localSpellings[id] ?? const <String, String>{},
          );
      if (current.isNotEmpty) next[id] = current;
    }

    // One root, one entry. The loop below owns the `!shared` half (every reason
    // the walk can name for itself: switched off, unreadable, over the cap) and
    // the source's own refusals are added once; the per-reason counters are for
    // the sentence, never for the sum.
    var omitted = switchedOffBySource;
    for (final snapshot in mine) {
      if (!snapshot.shared) omitted++;
    }
    return SyncFileOutcome(
      ledger: capWorkspaceLedger(next, maxEntries: maxLedgerEntries),
      filesLanded: filesLanded,
      bytesLanded: bytesLanded,
      filesRemoved: filesRemoved,
      filesReplaced: filesReplaced,
      filesMerged: filesMerged,
      filesMissing: filesMissing,
      unlanded: unlanded,
      replacedUnlanded: replacedUnlanded,
      rootsOmitted: omitted,
      rootsSwitchedOff: switchedOffAtWalk + switchedOffBySource,
      rootsOverCap: overCap,
      rootsUnreadable: unreadable,
      landedRoots: landedRoots,
    );
  }

  /// Lands one file the initiator pushed because this device could not fetch it
  /// (slice 23), and returns what the landing did — or null when the write may
  /// not happen.
  ///
  /// [kept] is true when the landing decided *not* to write: the bytes were
  /// judged (a rule-matched path whose two documents cannot be merged) and this
  /// device's own version won the ordinary verdict. Its stamp is then this
  /// device's file, not an arrival, and the caller must record nothing for it.
  ///
  /// [decided] and [merged] travel too, because a pushed landing can *replace* a
  /// local edit (a rule-matched pair that could not be merged, where the incoming
  /// version wins) and the caller is the only place that knows it: without them
  /// the receiver's report counted the arrival and not the loss.
  ///
  /// The caller has already checked that this pair is one this session asked
  /// for and that the size matches the request; what is left here is the switch
  /// and the four landing gates, which are deliberately the *same* ones a pull
  /// goes through ([land]): a file arriving by push is not a different kind of
  /// file, and two landing paths would be two places for a containment rule to
  /// drift.
  ///
  /// The switch is re-read here rather than trusted from the push beat: a root
  /// the user turns off mid-session must stop being written to, the same way it
  /// stops being served.
  Future<
    ({
      WorkspaceFileStamp stamp,
      WorkspaceFileAction decided,
      bool merged,
      bool kept,
    })?
  >
  acceptPushed({
    required String rootId,
    required String relPath,
    required File staged,
    required WorkspaceFileStamp advertised,
    required SyncAgreedFile? agreed,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    try {
      if ((await source.disabledIds()).contains(rootId)) {
        debugPrint(
          'sync ${kind.wire}: refusing a push for $rootId/$relPath: the '
          'switch is off',
        );
        return null;
      }
      final root = await _resolveRootOrNull(rootId);
      if (root == null) return null;
      // A push names the peer's spelling. Locate this device's spelling for the
      // same canonical key *before* landing, so the rename cannot case-rename a
      // file that is already here: on a case-insensitive volume `C001.md` and
      // `c001.md` are one file, and writing the other spelling would silently
      // change the name the user sees (#1161).
      final localPath = await _localSpelling(root, relPath);
      final outcome = await land(
        rootId: rootId,
        root: root,
        relPath: workspacePathKey(relPath),
        localPath: localPath,
        peerPath: relPath,
        staged: staged,
        advertised: advertised,
        agreed: agreed,
        // One read per pushed file, on the rare path where the reverse
        // direction did not work: a push has no walk to have read the root's
        // rules for it.
        policy: await source.mergePolicyFor(rootId),
        // A push names a file this device asked for; when none is here, this
        // kind's empty root is why the write is right rather than suspicious.
        ownRootIsSilent: source.emptyRootMeansNothing,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
      // `kept` is a verdict, not an arrival: the landing judged the pushed
      // version and kept this device's own (a rule-matched pair whose documents
      // cannot be merged, where this side's stamp is the newer one). Reporting
      // its stamp as an arrival would record an agreement that did not happen,
      // count a repaired push, and count bytes that were never written. The
      // verdict fields travel so a *replacement* is still counted as one.
      return outcome;
    } catch (error) {
      debugPrint(
        'sync ${kind.wire}: landing the pushed $rootId/$relPath failed: $error',
      );
      return null;
    }
  }

  /// The ledger after files the initiator *pushed* landed here (slice 23).
  ///
  /// The lander advances an entry; the sender never does, because it cannot
  /// know whether its bytes arrived — that is the rule
  /// [advanceWorkspaceBaseline] states for a fetch, and a push is the same
  /// event seen from the other side. Both stamps are exact: `mine` is the file
  /// that just landed on this disk, `peer` is the version the initiator
  /// advertised when it was asked for it.
  ///
  /// Called once, at the fetch beat, where this side finalises the checkpoint
  /// the push beat started: a pushed file arrives *after* the push beat ran, so
  /// merging here rather than there is what keeps one writer per ledger.
  ///
  /// Keys are folded ([workspacePathKey]): the push route names the file the way
  /// the initiator advertised it, and the checkpoint stores one entry per file
  /// whatever either side called it.
  Map<String, Map<String, SyncAgreedFile>> ledgerWithPushed(
    Map<String, Map<String, SyncAgreedFile>> ledger,
    Map<String, Map<String, SyncAgreedFile>> pushed,
  ) {
    if (pushed.isEmpty) return ledger;
    final next = <String, Map<String, SyncAgreedFile>>{
      for (final entry in ledger.entries)
        entry.key: {
          for (final file in entry.value.entries)
            workspacePathKey(file.key): file.value,
        },
    };
    for (final entry in pushed.entries) {
      final table = next.putIfAbsent(
        entry.key,
        () => <String, SyncAgreedFile>{},
      );
      // The push names the peer's spelling; the ledger names the one identity.
      // The pushed entry is the freshest agreement — the bytes just landed — so
      // it supersedes a carried entry for the same key.
      for (final file in entry.value.entries) {
        table[workspacePathKey(file.key)] = file.value;
      }
    }
    return capWorkspaceLedger(next, maxEntries: maxLedgerEntries);
  }

  /// Whether this workspace's folder holds anything the pairing never agreed on.
  ///
  /// The question a peer-driven deletion has to ask before taking a folder with
  /// `delete(recursive: true)` — the one write on this face that destroys local
  /// files in bulk and leaves nothing behind. A file that is not the version the
  /// two sides agreed is an edit (written here since, or never agreed at all),
  /// and an edit beats a delete here exactly as it does on the file face
  /// ([_deleteOne]) and on the row face.
  ///
  /// Conservatively true throughout: a folder whose walk could not complete, or
  /// that hit a cap, is not "agreed", because a partial read must never authorise
  /// a bulk removal. The bin cannot substitute for the guard — a staged workspace
  /// file is unrestorable once its row is gone
  /// (`RecycleRestoreOutcome.workspaceGone`), so preserving these files means not
  /// deleting them.
  Future<bool> holdsUnagreedContent(
    String rootId,
    Map<String, SyncAgreedFile> agreed,
  ) async {
    final root = await _resolveRootOrNull(rootId);
    if (root == null) return true;
    final rootPath = p.canonicalize(root.path);
    // The ledger is compared by the canonical identity; a checkpoint written
    // before it existed may still hold the other spelling. Folded once, before
    // the walk, because the walk's own spelling varies per file.
    final agreedByKey = _foldLedger(agreed, const {});
    try {
      // This asks the tree the *delete* would destroy, which is not the tree the
      // ledger is built from. The index prunes `.git`, `node_modules`, `build`,
      // `dist`, `target`, `.venv`, … and drops every link, because none of it
      // rides; `delete(recursive: true)` removes all of it. Walking the riding
      // files only would answer "nothing unagreed" about a folder whose `.git`
      // was never looked at — the exact content that cannot be reproduced.
      //
      // So the walk covers the whole tree, and what it meets is sorted three
      // ways:
      // - anything under a version-control store is content no partner can
      //   restore, so the folder stays ([workspaceDirectoryIrreproducible]);
      // - anything under a *regenerable* pruned directory (dependencies, build
      //   output, caches), under the sync plane's own scratch, or named like the
      //   OS scratch the index skips (`.DS_Store`, `Thumbs.db`) holds nothing
      //   worth keeping — the same reasoning that prunes it from the ride keeps
      //   it from pinning the folder, which otherwise made the whole guard fire
      //   for every code workspace and orphan the folder for good;
      // - everything else must be a riding file whose stamp is the agreed one.
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is Directory) continue; // its files are enumerated below it
        if (entity is! File) return true; // a link: never indexed, never agreed
        final rel = p
            .relative(entity.path, from: rootPath)
            .replaceAll('\\', '/');
        final segments = p.posix.split(rel);
        var underRegenerable = false;
        for (final segment in segments.take(segments.length - 1)) {
          if (workspaceDirectoryCarries(segment)) continue;
          if (workspaceDirectoryIrreproducible(segment)) return true;
          underRegenerable = true;
        }
        if (underRegenerable) continue;
        if (!workspaceFileCarries(segments.last)) continue;
        // One lookup here decides whether a file the peer never saw is about to
        // be destroyed with the folder, so it must not depend on how the name
        // was typed.
        final agreedFile = agreedByKey[workspacePathKey(rel)];
        if (agreedFile == null) return true;
        final stat = await entity.stat();
        if (agreedFile.mine !=
            WorkspaceFileStamp(
              size: stat.size,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
            )) {
          return true;
        }
      }
      return false;
    } catch (error) {
      debugPrint('sync ${kind.wire} $rootId: could not walk it: $error');
      return true;
    }
  }

  /// Deletes a managed workspace's files — what a workspace row deleted *by
  /// sync* owes the disk. The row is what the UI shows, so leaving the folder
  /// behind would make a deletion invisible in the app and very visible in a
  /// file manager.
  Future<void> deleteContent(String rootId) async {
    try {
      final root = await _resolveRootOrNull(rootId);
      if (root == null) return;
      if (await root.exists()) await root.delete(recursive: true);
      // The workspace's own directory holds nothing but that files root.
      final parent = root.parent;
      if (await parent.exists() && await parent.list().isEmpty) {
        await parent.delete();
      }
    } catch (error) {
      debugPrint(
        'sync ${kind.wire} $rootId: deleting its files failed: $error',
      );
    }
  }

  // ---- a kind's own switch ----

  Future<Set<String>> disabledRootIds() => source.disabledIds();

  /// Turns content sync for one root on or off. Returns whether the stored
  /// choice changed — and false for a kind with no switch, which is the honest
  /// answer ("nothing changed") rather than a refusal.
  ///
  /// The root's *record* is untouched by this either way: the record always
  /// travels, because a row this device stops publishing would be read by the
  /// peer as a deletion (see `planRowSync`'s `peerDeletes`). Only the files stop.
  ///
  /// Turning a root off also drops the table this device advertised for the peer
  /// that just synced it: a switch flipped mid-session must not leave the old
  /// advertisement servable.
  Future<bool> setEnabled(String rootId, bool enabled) async {
    if (rootId.isEmpty) return false;
    final changed = await source.setEnabled(rootId, enabled);
    if (changed && !enabled) {
      // The advertisement is per session, and this is the one caller that can
      // invalidate it while a session is still open.
      _served.clear();
    }
    return changed;
  }

  // ---- internals ----

  /// This root's files directory, or null when the source refused it (an id
  /// that is not a single safe segment, no local record behind it, an
  /// unwritable app data directory).
  Future<Directory?> _resolveRootOrNull(String id) async {
    final resolved = await _resolveRootOrError(id, logError: true);
    return resolved.root;
  }

  /// Like [_resolveRootOrNull], but returns the formatted error string so
  /// [snapshots] can attach it to the incomplete index's diagnostics.
  Future<({Directory? root, String? error})> _resolveRootOrError(
    String id, {
    bool logError = false,
  }) async {
    try {
      return (root: await source.resolveRoot(id), error: null);
    } catch (error) {
      final text = error.toString();
      if (logError) {
        debugPrint('sync ${kind.wire} $id: could not resolve its root: $text');
      }
      return (root: null, error: text);
    }
  }

  /// Logs one summary line on the calling isolate whenever a root's index is
  /// incomplete, so read errors and case collisions stay visible in logs.
  void _logIncompleteIndex(String id, WorkspaceContentIndex index) {
    final reasons = <String>[
      if (index.readErrorCount > 0) '${index.readErrorCount} unreadable',
      if (index.caseCollisionCount > 0)
        '${index.caseCollisionCount} case collision(s)',
    ];
    final sample = index.issues
        .take(5)
        .map((issue) => issue.describe())
        .join('; ');
    final suffix = sample.isEmpty ? '' : ': $sample';
    final reasonText = reasons.isEmpty ? 'incomplete' : reasons.join(', ');
    debugPrint(
      'sync ${kind.wire} $id: index incomplete ($reasonText); '
      'not sharing this session$suffix',
    );
  }

  /// The peer's advertised table for one workspace, folded onto the canonical
  /// path keys, or null when two advertised paths are one file.
  ///
  /// A table naming `A.md` and `a.md` cannot be acted on: they are one file on a
  /// case-insensitive volume, so planning both would chase one file twice and
  /// planning one would read the other as a deletion the peer never made. The
  /// entries are never merged — their stamps describe the same bytes and the
  /// merge would silently pick one — the root is skipped, and the pair is named
  /// for the log. This is the peer half of the local walk's `incomplete`.
  ({Map<String, WorkspaceFileStamp> files, Map<String, String> paths})?
  _foldPeerTable(String workspaceId, SyncWorkspaceFileTable table) {
    final files = <String, WorkspaceFileStamp>{};
    final paths = <String, String>{};
    for (final entry in table.entries) {
      final key = workspacePathKey(entry.key);
      final prior = paths[key];
      if (prior != null) {
        debugPrint(
          'sync ${kind.wire} $workspaceId: the peer advertises "$prior" and '
          '"${entry.key}", which are one path key on a case-insensitive '
          'filesystem; leaving that workspace alone this session',
        );
        return null;
      }
      files[key] = entry.value;
      paths[key] = entry.key;
    }
    return (files: files, paths: paths);
  }

  /// A ledger folded onto canonical path keys, preferring the entry whose
  /// spelling is the one this device actually has.
  ///
  /// Checkpoints written before the identity existed are keyed by the spelling
  /// of the day, and one can hold both spellings of a single file. The local
  /// spelling names a file on this disk, so its entry is the version to compare
  /// against; without a match the lexicographically smaller spelling wins, so
  /// the choice never depends on map order.
  Map<String, SyncAgreedFile> _foldLedger(
    Map<String, SyncAgreedFile> ledger,
    Map<String, String> localSpellings,
  ) {
    final folded = <String, SyncAgreedFile>{};
    final spellings = <String, String>{};
    for (final entry in ledger.entries) {
      final key = workspacePathKey(entry.key);
      final existing = spellings[key];
      if (existing != null) {
        final local = localSpellings[key];
        final keep =
            entry.key == local ||
            (existing != local && entry.key.compareTo(existing) < 0);
        if (!keep) continue;
      }
      folded[key] = entry.value;
      spellings[key] = entry.key;
    }
    return folded;
  }

  /// The spelling this device's disk uses for the file the peer named
  /// [relPath], or null when no file with that canonical key exists here.
  ///
  /// Resolved segment by segment from the root, exploring every case-matching
  /// directory branch (exact match first, then case-folded matches in sorted
  /// order). Stopping at the first exact directory name misses `bank/b.md` when
  /// a sibling `Bank/` holds `a.md`, which would make a push create a colliding
  /// `Bank/b.md` on a case-sensitive volume. Only a push needs this: a fetch
  /// carries the spelling this device's own walk recorded
  /// (`WorkspaceFilePlan.localPath`).
  Future<String?> _localSpelling(Directory root, String relPath) async {
    final segments = p.posix.split(relPath);
    if (segments.isEmpty) return null;
    final budget = _SpellingSearchBudget(256);
    return _resolveLocalSpelling(root.path, segments, 0, const [], budget);
  }

  Future<String?> _resolveLocalSpelling(
    String current,
    List<String> segments,
    int depth,
    List<String> resolved,
    _SpellingSearchBudget budget,
  ) async {
    if (budget.remaining <= 0) return null;
    budget.remaining--;
    final segment = segments[depth];
    final foldedTarget = workspacePathKey(segment);
    final List<FileSystemEntity> entries;
    try {
      entries = await Directory(current).list(followLinks: false).toList();
    } catch (_) {
      return null;
    }
    if (depth == segments.length - 1) {
      String? exactFile;
      String? exactOther;
      final foldedFiles = <String>[];
      final foldedOthers = <String>[];
      for (final entry in entries) {
        final name = p.basename(entry.path);
        final isFile = entry is File;
        if (name == segment) {
          if (isFile) {
            exactFile = name;
            break;
          }
          exactOther ??= name;
        } else if (workspacePathKey(name) == foldedTarget) {
          if (isFile) {
            foldedFiles.add(name);
          } else {
            foldedOthers.add(name);
          }
        }
      }
      final match =
          exactFile ??
          (foldedFiles.isEmpty ? null : (foldedFiles..sort()).first) ??
          exactOther ??
          (foldedOthers.isEmpty ? null : (foldedOthers..sort()).first);
      if (match == null) return null;
      return [...resolved, match].join('/');
    }
    String? exactDir;
    final foldedDirs = <String>[];
    for (final entry in entries) {
      // Never descend into symlinks or files at intermediate segments.
      if (entry is! Directory) continue;
      final name = p.basename(entry.path);
      if (name == segment) {
        exactDir = name;
      } else if (workspacePathKey(name) == foldedTarget) {
        foldedDirs.add(name);
      }
    }
    foldedDirs.sort();
    final candidates = [if (exactDir != null) exactDir, ...foldedDirs];
    for (final candidate in candidates) {
      final found = await _resolveLocalSpelling(
        p.join(current, candidate),
        segments,
        depth + 1,
        [...resolved, candidate],
        budget,
      );
      if (found != null) return found;
    }
    return null;
  }

  /// The plan's verdict for one path, decided again from the file as it stands
  /// right now.
  ///
  /// The plan for a workspace was computed from the walk; a landing or a
  /// deletion happens later, after a fetch, a push and an apply. Two thirds of
  /// what that verdict rests on travel with it — the version the peer
  /// advertised, and the ledger entry saying what the two sides last agreed —
  /// and only the file on disk is the thing that can move underneath. So it is
  /// read here and the same planner is asked about the same path.
  ///
  /// All three views are keyed by the canonical identity ([workspacePathKey]),
  /// never by a spelling: a spelling would make the planner see the local file
  /// and the peer's file as two entries (each "the only side that has it"), and
  /// the verdict would be `iWin` where it should be `peerSends`/`peerWins`/
  /// `none`. That spurious `iWin` is what refuses every landing in #1161.
  ///
  /// Both callers ask a question about a *class* of answers rather than about
  /// one action, because the class is what the write means: a landing is right
  /// when the peer's version is still the one to adopt (`peerSends` or
  /// `peerWins` — a local edit that loses the conflict is still adopted, and a
  /// local revert to the agreed version is adopted too; `mergeBoth` is the same
  /// class, because what lands is the union rather than either side), and a
  /// deletion is right only while the file is still the one both sides agreed
  /// on. [mergeable] is the kind's rule for the path, so the re-plan reaches the
  /// same verdict the walk did.
  Future<WorkspaceFileAction> _planAgain({
    required String relPath,
    required File target,
    required WorkspaceFileStamp? advertised,
    required SyncAgreedFile? agreed,
    required bool mergeable,
    required bool ownRootIsSilent,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    final mine = await _stampOf(target);
    final key = workspacePathKey(relPath);
    return planWorkspaceContent(
      mine: mine == null ? const {} : {key: mine},
      peers: advertised == null ? const {} : {key: advertised},
      baseline: agreed == null ? const {} : {key: agreed},
      mergeable: mergeable ? (path) => true : null,
      // The same silence the plan had: with no local file, this device's root
      // being empty is what made the landing right in the first place.
      ownRootIsSilent: ownRootIsSilent,
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
    ).first.action;
  }

  /// The stamp of [file] as it stands, or null when no file is there.
  ///
  /// Read the way the walk reads it (size and milliseconds below), so a file
  /// nobody touched produces exactly the stamp the walk did and the comparison
  /// is exact rather than approximate.
  static Future<WorkspaceFileStamp?> _stampOf(File file) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return null;
      final stat = await file.stat();
      return WorkspaceFileStamp(
        size: stat.size,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
      );
    } catch (error) {
      debugPrint('sync workspace: could not read ${file.path}: $error');
      return null;
    }
  }

  /// Runs [task] over [items] with at most [concurrency] of them in flight, and
  /// returns once everything that started has settled.
  ///
  /// [cancelled] is asked *before each new item is taken*: a transfer already
  /// running finishes, because a fetched file is mid-write and there is nothing
  /// to interrupt, but nothing new starts once the user has stopped the
  /// session. An error from [task] is the caller's to contain — the fetch path
  /// turns its own failures into a miss — and a throw from one item does not
  /// cancel the others; `Future.wait` still lets them settle before the error
  /// surfaces.
  Future<void> _forEachConcurrent<T>(
    List<T> items, {
    required int concurrency,
    required Future<void> Function(T item) task,
    bool Function()? cancelled,
  }) async {
    // One lane is the floor: a cap of zero would silently do no work at all.
    final lanes = concurrency < 1 ? 1 : concurrency;
    var next = 0;
    Future<void> worker() async {
      while (next < items.length) {
        if (cancelled?.call() ?? false) return;
        final item = items[next++];
        await task(item);
      }
    }

    await Future.wait([
      for (var i = 0; i < lanes && i < items.length; i++) worker(),
    ]);
  }

  Future<
    ({
      WorkspaceFileStamp stamp,
      WorkspaceFileAction decided,
      bool merged,
      bool kept,
    })?
  >
  _fetchOne({
    required SyncFileRootSnapshot snapshot,
    required String relPath,
    required String peerPath,
    required String? localPath,
    required WorkspaceFileStamp advertised,
    required SyncFileFetcher? fetch,
    required SyncAgreedFile? agreed,
    required SyncFileMergePolicy? policy,
    required bool ownRootIsSilent,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    final fetcher = fetch;
    final root = snapshot.root;
    if (fetcher == null) {
      // No connection to the peer at all. Worth a line: without it, a session
      // whose whole file direction was unreachable reads exactly like a peer
      // that refused every file.
      debugPrint(
        'sync ${kind.wire} ${snapshot.id}/$relPath: the peer could not be '
        'dialled back, so nothing can be fetched from it',
      );
      return null;
    }
    if (root == null) return null;
    File? temp;
    try {
      temp = await store.newBlobTempFile();
      // The fetcher names the peer's file, by the spelling the peer advertised.
      await fetcher(snapshot.id, peerPath, temp);
      return await land(
        rootId: snapshot.id,
        root: root,
        relPath: relPath,
        localPath: localPath,
        peerPath: peerPath,
        staged: temp,
        advertised: advertised,
        agreed: agreed,
        policy: policy,
        ownRootIsSilent: ownRootIsSilent,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
    } catch (error) {
      debugPrint(
        'sync ${kind.wire} file ${snapshot.id}/$relPath failed: $error',
      );
      return null;
    } finally {
      try {
        if (temp != null && await temp.exists()) await temp.delete();
      } catch (_) {}
    }
  }

  /// Moves a staged file into one root, or returns null when it may not go
  /// there. The one landing path: a fetched file and a pushed one differ only
  /// in which side asked for the transfer, and every root kind uses it.
  ///
  /// The target is named by this device's spelling of the file, never by the
  /// canonical key and never by the peer's spelling when a file is already
  /// here: [relPath] is the identity the plan and the guard speak, [localPath]
  /// is the spelling the walk recorded (it always wins — a rename onto any other
  /// spelling would be a case-only rename of a file that already exists), and
  /// [peerPath] is what to create when this device has no file at that identity.
  ///
  /// Four gates, in order: the path must be a legal root-relative one, it must
  /// join to a target inside the root, the directory it lands in must *really*
  /// be inside the root (a symlinked directory in the tree would otherwise
  /// redirect the write out of it), and the landed size must be the advertised
  /// one. The mtime is then set from the peer's, best effort: it is what the
  /// user sees in a file manager, and a filesystem that rounds it does not break
  /// convergence because the ledger remembers both sides' stamps.
  Future<
    ({
      WorkspaceFileStamp stamp,
      WorkspaceFileAction decided,
      bool merged,
      bool kept,
    })?
  >
  land({
    required String rootId,
    required Directory root,
    required String relPath,
    required String peerPath,
    String? localPath,
    required File staged,
    required WorkspaceFileStamp advertised,
    required SyncAgreedFile? agreed,
    required SyncFileMergePolicy? policy,
    required bool ownRootIsSilent,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    final targetRel = localPath ?? peerPath;
    final target = workspacePathWithin(root.path, targetRel);
    if (target == null) {
      debugPrint('sync ${kind.wire}: refusing an unsafe path "$targetRel"');
      return null;
    }
    final file = File(target);
    try {
      // The premise, re-read at the point of the write. The plan said the peer's
      // version is the one to adopt about a file that has since been written
      // here, so the write is refused: nothing is staged, nothing is binned —
      // nothing replaced this file — and the peer's version is owed again next
      // session, where the plan will have caught up and say `iSend` instead.
      final again = await _planAgain(
        relPath: relPath,
        target: file,
        advertised: advertised,
        agreed: agreed,
        // Matched against the spellings, never the canonical key — see the
        // plan's own predicate. The peer's spelling counts too: the two ends of
        // one file may not agree on case, and the rule is the author's words.
        mergeable:
            policy != null &&
            (policy.mergeable(targetRel) || policy.mergeable(peerPath)),
        ownRootIsSilent: ownRootIsSilent,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
      if (again != WorkspaceFileAction.peerSends &&
          again != WorkspaceFileAction.peerWins &&
          again != WorkspaceFileAction.mergeBoth) {
        debugPrint(
          'sync ${kind.wire}: refusing to land "$targetRel" (plan path '
          '"$relPath"): '
          'it was written here '
          'since the plan was computed',
        );
        return null;
      }
      // Containment is verified *before* anything is created: `create` follows
      // a symlinked ancestor, so creating first and checking afterwards would
      // already have made the directory on the far side of the link.
      final existing = await nearestExistingAncestor(file.parent);
      if (!await isReallyInsideWorkspace(root, existing)) {
        debugPrint('sync workspace: refusing "$targetRel": it leaves the root');
        return null;
      }
      await file.parent.create(recursive: true);
      // Verified *before* the destination is touched. The version already at this
      // path is, at this moment, the only copy this device has of the file — a
      // refusal that had already deleted it left the path empty, and the next
      // session re-fetches a file this device never lost. What the rename would
      // publish is the staged file, so that is what is checked.
      final stagedLength = await staged.length();
      if (stagedLength != advertised.size) {
        // The bytes are not the version that was advertised: a file edited while
        // it streamed. Nothing here can tell which byte is which, so the transfer
        // is refused and the next session re-fetches it.
        debugPrint(
          'sync workspace: refusing to land "$targetRel": $stagedLength bytes '
          'staged, ${advertised.size} advertised',
        );
        return null;
      }
      // A mergeable file takes the *union* of the two versions rather than the
      // peer's copy. The stamp it lands with is normalised so both devices
      // compute the same one, which is what lets `mine == peers` end the
      // conflict instead of re-deciding it every session. This runs for every
      // landing on a mergeable path, not only for `mergeBoth`: a one-sided edit
      // is merged too, so an append never needs a conflict to be merged.
      final mergedLanding = await _mergeLanding(
        rootId: rootId,
        relPath: relPath,
        targetRel: targetRel,
        target: file,
        staged: staged,
        advertised: advertised,
        // The rule that governs this file's *spelling*; the peer's spelling is
        // the fallback for a pair whose two disks disagree on case.
        rule:
            policy?.ruleFor(targetRel) ??
            (peerPath == targetRel ? null : policy?.ruleFor(peerPath)),
        decided: again,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
      if (mergedLanding != null) {
        // A refusal is a miss, not a landing: nothing was written, and the
        // incoming bytes must not be adopted on the strength of a reading that
        // failed.
        if (mergedLanding.refused) return null;
        return (
          stamp: mergedLanding.stamp!,
          decided: mergedLanding.decided,
          merged: mergedLanding.merged,
          kept: mergedLanding.kept,
        );
      }
      if (await file.exists()) {
        // Staging *moves* the version at this path into the bin, which both
        // keeps it and frees the path — so the rename below needs no delete at
        // all. It runs only here, after every gate and the size check: a landing
        // that is refused must not leave a copy of a file nothing replaced.
        //
        // The fallback below is for the staging that did not move anything (an
        // unwritable bin, a file another process holds): the file is still at
        // the path, and the rename needs it gone. When the move *did* happen but
        // neither the entry nor the put-back did, there is nothing left to
        // delete — the path is already free — so the `exists()` check is what
        // keeps the two cases apart rather than a second guess about the failure.
        final preserved = await _stagePreserved(
          rootId: rootId,
          relPath: targetRel,
          source: file,
          reason: RecycleReason.overwritten,
        );
        if (preserved == null && await file.exists()) await file.delete();
      }
      final landed = await staged.rename(target);
      try {
        await landed.setLastModified(
          DateTime.fromMillisecondsSinceEpoch(advertised.mtimeMs),
        );
      } catch (error) {
        debugPrint('sync workspace: could not stamp "$targetRel": $error');
      }
      final stat = await landed.stat();
      if (stat.size != advertised.size) {
        // Belt to the check above: something wrote this path between the rename
        // and the stat. The bytes that landed are not the version asked for, so
        // they are removed rather than left as a half-advertised file.
        await _deleteQuietly(landed);
        return null;
      }
      return (
        stamp: WorkspaceFileStamp(
          size: stat.size,
          mtimeMs: stat.modified.millisecondsSinceEpoch,
        ),
        // What the write *did*, not what the walk planned: a file edited while
        // the session ran is a conflict the re-read discovered, and `peerWins`
        // promises the user it is counted. The caller counts from this.
        decided: again,
        merged: false,
        kept: false,
      );
    } catch (error) {
      debugPrint('sync workspace: landing "$targetRel" failed: $error');
      return null;
    }
  }

  /// Lands the *union* of the version already here and the version that arrived,
  /// when this kind declares a content rule for the path — or null when it does
  /// not, and the caller replaces the file with the incoming bytes.
  ///
  /// This is the one thing the file plane does that the row plane does not: a
  /// file's version is a stamp, and a stamp cannot express "both sides' records,
  /// merged". A plugin's `data/ledger/**` is exactly that document — two devices
  /// appending to one ledger — so the *kind* supplies the rule
  /// ([SyncFileRootSource.mergePolicyFor], which reads it from `plugin.json`) and
  /// the plane supplies the mechanism.
  ///
  /// The normalised mtime is the whole trick. The merged bytes differ from both
  /// versions, so the two devices would otherwise never agree on a stamp and
  /// would re-decide the conflict every session. A merge that *changes* the bytes
  /// is stamped `max(local mtime, peer mtime) + 1`, and the two devices compute
  /// the same value from the same pair, so each side that has merged holds *the
  /// same file, with the same stamp*: the plan's `mine == peers -> none` arm then
  /// ends it for good, and the ledger entry the caller records is
  /// `(merged, merged)`.
  ///
  /// Why `+ 1` and not the plain max: the max is a stamp one of the *inputs*
  /// already had, so a peer whose own landing failed would sit at exactly that
  /// stamp with its old bytes, and the plan would read `mine == peers` and never
  /// retry. A stamp no input had cannot be produced by a device that has not
  /// merged, which is what makes "merged" distinguishable from "unconfirmed".
  /// This is **not** a precedence rule: both sides always exchange (the plan
  /// answers `mergeBoth`), and the `+1` never wins a last-write-wins conflict — it
  /// only marks a result as new.
  ///
  /// Two cases deliberately do *not* add a tick, because in both the stamp the
  /// other device holds is already the truthful one: the incoming copy already
  /// *is* the union (the peer merged first, or always held it), so it is adopted
  /// at its own stamp; and two sides that already hold the same bytes settle on
  /// plain `max`. Without the first, two sequential merges would each add a tick
  /// and never meet.
  ///
  /// Two known limits of the trick, neither handled: a filesystem whose mtime
  /// granularity is coarser than 1 ms can round `max + 1` back to `max`, and the
  /// landing then reports `merged: false` (the claim guard below does not lie) —
  /// on such a volume the stall the `+1` prevents can still occur. And the value
  /// is not reserved: another device could already hold a *different* document at
  /// that mtime, which a `(size, mtime)` stamp cannot tell apart.
  ///
  /// [decided] is the verdict the re-plan reached, carried through so the
  /// replacement of a local edit is still counted as one (`peerWins`).
  /// What a rule-matched landing concluded. `null` (returned by
  /// [_mergeLanding] itself) still means "take the ordinary replace path"; these
  /// are the three answers a merge can give.
  Future<_MergeLanding?> _mergeLanding({
    required String rootId,
    required String relPath,
    required String targetRel,
    required File target,
    required File staged,
    required WorkspaceFileStamp advertised,
    required SyncFileMergeRule? rule,
    required WorkspaceFileAction decided,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    if (rule == null) return null;
    final merge = rule.merge;
    final FileStat localStat;
    try {
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.file) {
        // Nothing local to protect: the caller's replace is exactly right.
        return null;
      }
      localStat = await target.stat();
    } catch (error) {
      // The path claims to be a file and cannot be inspected. Adopting the peer's
      // copy on a *failed reading* is how an older version overwrites a newer one
      // — the one thing this landing may not do by accident. Refuse instead: the
      // caller counts a miss and the next session tries again.
      debugPrint('sync ${kind.wire}: could not read "$relPath": $error');
      return const _MergeLanding.refused();
    }
    final localStamp = WorkspaceFileStamp(
      size: localStat.size,
      mtimeMs: localStat.modified.millisecondsSinceEpoch,
    );
    // The plane's ordinary verdict for this pair, computed whether or not a merge
    // is possible: it is the merger's fallback argument, and it decides every
    // case the merge cannot.
    final incomingWins = peerWorkspaceFileWins(
      mine: localStamp,
      peers: advertised,
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
    );
    // The answer for a pair this landing cannot merge — and the *only* way a
    // failed merge may end: the ordinary verdict, never a default adoption of the
    // peer's copy.
    _MergeLanding? degraded() =>
        incomingWins ? null : _MergeLanding.kept(localStamp);

    final List<int> localBytes;
    final List<int> remoteBytes;
    try {
      localBytes = await target.readAsBytes();
      remoteBytes = await staged.readAsBytes();
    } catch (error) {
      debugPrint('sync ${kind.wire}: could not compare "$relPath": $error');
      return degraded();
    }

    if (_sameBytes(localBytes, remoteBytes)) {
      // The two devices already hold the same bytes; only their clocks differ.
      // Each landing used to normalise to the *other's* stamp, which swapped the
      // two mtimes every session rather than settling them. Both sides compute
      // `max(local, peer)` from the same pair, and the plain max is right here
      // (no `+1`): the bytes are already identical on both sides, so the claim is
      // true of either stamp and neither side may move to a value the other does
      // not compute.
      return _normalisedLanding(
        target: target,
        relPath: relPath,
        mtimeMs: localStamp.mtimeMs > advertised.mtimeMs
            ? localStamp.mtimeMs
            : advertised.mtimeMs,
        decided: decided,
      );
    }

    final String localText;
    final String remoteText;
    try {
      localText = utf8.decode(localBytes);
      remoteText = utf8.decode(remoteBytes);
    } on FormatException {
      // Binary or corrupt bytes: not a document a rule can merge. A decode
      // failure is "cannot merge", not an error to swallow — swallowing it here
      // used to fall through to the caller's replace without the verdict, which
      // is exactly how the older copy overwrote the newer one.
      return degraded();
    }
    final mergedText = merge(
      local: localText,
      remote: remoteText,
      remoteIsNewer: incomingWins,
    );
    if (mergedText == null) {
      // A rule over a document that is not made of records (a `union` rule over
      // an object, or a side that is not JSON at all): the ordinary verdict
      // decides, exactly as it would have without the rule. When this device's
      // version wins nothing is written — the peer adopts ours on its own side of
      // the same both-ways exchange — and no agreement is claimed. When the
      // incoming version wins the caller's replace runs and counts a replacement.
      return degraded();
    }
    if (mergedText == localText) {
      // A no-op merge: this device already holds the union and the peer does not.
      // Nothing to write — and, crucially, nothing to claim: normalising the
      // clock here would hand *our* bytes the peer's stamp, and the next plan
      // would read `mine == peers` and strand the union on this device forever.
      return _MergeLanding.kept(localStamp);
    }
    // The peer's copy already *is* the union (it merged first, or it always held
    // it): adopting its bytes at its own stamp is exactly true — the peer holds
    // these bytes at `advertised` — so no `+1` is needed, and it is what keeps
    // two sequential merges converging instead of each adding a tick to the
    // clock. Nothing is lost: the union contains this device's records.
    final adoptIncoming = mergedText == remoteText;
    try {
      // The version about to be replaced is the only copy this device has of it,
      // so it is staged first — the same rule every other replacement on this
      // face follows.
      final preserved = await _stagePreserved(
        rootId: rootId,
        relPath: targetRel,
        source: target,
        reason: RecycleReason.overwritten,
      );
      // The staging *moves* the file it keeps, which is what frees the path for
      // the rename. When it moved nothing the file is still there, and the rename
      // needs it gone.
      if (preserved == null && await target.exists()) await target.delete();
      final temp = await store.newBlobTempFile();
      try {
        await temp.writeAsString(mergedText, flush: true);
        await temp.rename(target.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
      // `max + 1` for a genuinely new document — deliberately: the plain max is a
      // stamp one of the inputs already had, so a peer whose own landing failed
      // would hold its old bytes at exactly that stamp and the next plan would
      // read `mine == peers` and never retry. A stamp no input had cannot be
      // produced by a device that has not merged — see the doc comment on
      // [_mergeLanding]. When the peer's copy already is the union, its own stamp
      // is used instead (see [adoptIncoming]).
      return await _normalisedLanding(
        target: target,
        relPath: relPath,
        mtimeMs: adoptIncoming
            ? advertised.mtimeMs
            : (localStat.modified.millisecondsSinceEpoch > advertised.mtimeMs
                      ? localStat.modified.millisecondsSinceEpoch
                      : advertised.mtimeMs) +
                  1,
        decided: decided,
      );
    } catch (error) {
      // A write that failed may have already moved the old version into the bin.
      // Falling through to the caller's replace would put the *peer's* bytes
      // there instead of the merge this landing intended, so the file is left
      // alone and counted as owed.
      debugPrint('sync ${kind.wire}: writing the merge of "$relPath": $error');
      return const _MergeLanding.refused();
    }
  }

  /// Stamps [target] with the normalised mtime both devices will compute, and
  /// reports whether the claim that stamp backs — "the peer holds these bytes at
  /// this mtime" — actually holds.
  ///
  /// [mtimeMs] is `max(local, peer) + 1` for a merge that changed the bytes and
  /// plain `max(local, peer)` when the two sides already held the same bytes; the
  /// callers say why. Only a landing whose mtime really is that value may claim
  /// it. A filesystem that refused the timestamp leaves the ordinary
  /// `(mine, peer)` entry behind instead, which is conservative rather than a
  /// claim nothing supports.
  Future<_MergeLanding> _normalisedLanding({
    required File target,
    required String relPath,
    required int mtimeMs,
    required WorkspaceFileAction decided,
  }) async {
    var normalised = false;
    try {
      await target.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(mtimeMs),
      );
      normalised = true;
    } catch (error) {
      debugPrint('sync ${kind.wire}: could not stamp "$relPath": $error');
    }
    final stat = await target.stat();
    return _MergeLanding.wrote(
      WorkspaceFileStamp(
        size: stat.size,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
      ),
      decided: decided,
      merged: normalised && stat.modified.millisecondsSinceEpoch == mtimeMs,
    );
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Stages the version at a root's path into the bin, whatever the kind.
  ///
  /// The one choke point for both kinds: the bin has one restore path per kind,
  /// and each names its owner differently — a workspace file by its workspace
  /// id, a conversation output by its file session (the root id in both cases).
  /// A second copy of this switch at the two call sites is exactly the drift the
  /// extraction exists to prevent: a kind added to one call site and not the
  /// other would delete what it should have preserved on one path only.
  ///
  /// Null when the bin is not attached or the kind does not stage (see
  /// [SyncFileRootSource.stagesIntoRecycle]), and null when the move failed —
  /// the caller's cue to fall back to its ordinary delete.
  Future<RecycleEntry?> _stagePreserved({
    required String rootId,
    required String relPath,
    required File source,
    required RecycleReason reason,
  }) {
    final bin = _bin;
    if (bin == null) return Future<RecycleEntry?>.value();
    return switch (kind) {
      SyncFileRootKind.workspace => bin.stageWorkspaceFile(
        workspaceId: rootId,
        relPath: relPath,
        source: source,
        origin: RecycleOrigin.remote,
        reason: reason,
      ),
      SyncFileRootKind.sessionOutputs => bin.stageSessionOutput(
        sessionId: rootId,
        relPath: relPath,
        source: source,
        origin: RecycleOrigin.remote,
        reason: reason,
      ),
      // Unreachable: a plugin folder answers [stagesIntoRecycle] false, so
      // [_bin] is null and this never runs. The bin's plugin entry is a whole
      // *folder* (code, `data/` left in place) with no per-file restore path, so
      // a single file replaced inside one has nothing to be put back into.
      SyncFileRootKind.pluginFolder => Future<RecycleEntry?>.value(),
    };
  }

  Future<bool> _deleteOne(
    SyncFileRootSnapshot snapshot, {
    required String relPath,
    required String? localPath,
    required SyncAgreedFile? agreed,
    required String myDeviceId,
    required String peerDeviceId,
  }) async {
    final root = snapshot.root;
    if (root == null) return false;
    final targetRel = localPath ?? relPath;
    final target = workspacePathWithin(root.path, targetRel);
    if (target == null) return false;
    try {
      final type = await FileSystemEntity.type(target, followLinks: false);
      if (type == FileSystemEntityType.notFound) return true;
      // A directory where the peer had a file is not this device's to remove:
      // it may be a real folder the user made since, and deleting it would
      // take its contents with it.
      if (type != FileSystemEntityType.file) return false;
      // The premise, re-read at the point of the removal: the peer deleted the
      // version both sides agreed on, and this device still holds exactly that.
      // A file written here since is an edit, and an edit beats a delete — it
      // stays, nothing is binned (nothing is being removed), the deletion is
      // owed again next session, and this counts as a miss rather than a
      // removal.
      final again = await _planAgain(
        relPath: relPath,
        target: File(target),
        // The peer has no version of this path: that absence is what made the
        // plan a deletion.
        advertised: null,
        agreed: agreed,
        // A deletion is about absence; a content rule cannot turn it into a
        // merge, and passing the flag here would let one try. The silent-root
        // declaration does not reach a deletion either: a root that is not
        // empty is not silent.
        mergeable: false,
        ownRootIsSilent: false,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
      );
      if (again != WorkspaceFileAction.iDelete) {
        debugPrint(
          'sync workspace: refusing to delete "$targetRel" (plan path '
          '"$relPath"): it was written here '
          'since the plan was computed',
        );
        return false;
      }
      // The peer removed this file and its bytes are about to leave the disk:
      // staged first for the same reason a replacement is, and awaited rather
      // than detached, because the move has to finish before this session
      // records the path as deleted. A staging that moved nothing still deletes —
      // the removal is what the peer asked for, and refusing it would only
      // re-offer the same file next session — and a staging that moved the file
      // but could not publish an entry hands it back, so the `exists()` check is
      // what says whether there is anything left to remove.
      final preserved = await _stagePreserved(
        rootId: snapshot.id,
        relPath: targetRel,
        source: File(target),
        reason: RecycleReason.deleted,
      );
      if (preserved == null && await File(target).exists()) {
        await File(target).delete();
      }
      await _pruneEmptyParents(root, File(target).parent);
      return true;
    } catch (error) {
      debugPrint('sync workspace: deleting "$targetRel" failed: $error');
      return false;
    }
  }

  /// Removes the directories a deletion emptied, up to (but never including)
  /// the workspace root. Best effort: an empty directory left behind is
  /// cosmetic, and failing the delete over it would be worse.
  Future<void> _pruneEmptyParents(Directory root, Directory from) async {
    final rootPath = p.canonicalize(root.path);
    var current = from;
    while (p.canonicalize(current.path) != rootPath) {
      try {
        if (!p.isWithin(rootPath, p.canonicalize(current.path))) return;
        if (!await current.exists()) break;
        final children = await current.list(followLinks: false).toList();
        if (children.isNotEmpty) return;
        await current.delete();
      } catch (_) {
        return;
      }
      final parent = current.parent;
      if (p.equals(parent.path, current.path)) return;
      current = parent;
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// The identity of one `(kind, root, path)` inside this class's served table
  /// and inside the engine's per-session upload requests. One authority because
  /// the two must agree exactly: a key that differed by a byte would make a
  /// requested file unwritable.
  ///
  /// The kind is part of the key because two kinds can spell the same root id
  /// and path (an impossible workspace id is still a legal session id), and a
  /// shared key would serve one root's file to the other root's request.
  String serveKey(String rootId, String relPath) =>
      '${kind.wire}\u0000$rootId\u0000$relPath';
}

/// One root's planned work, fixed before the walk starts.
///
/// The plan is what the progress denominator counts, so it is computed for
/// every root first and executed second: a plan discovered per root would make
/// the frame's total grow while the walk is already moving bytes.
class _FileRootWalk {
  const _FileRootWalk({
    required this.snapshot,
    required this.peerTable,
    required this.baseline,
    required this.policy,
    required this.ownRootIsSilent,
    required this.plan,
  });

  final SyncFileRootSnapshot snapshot;
  final Map<String, WorkspaceFileStamp> peerTable;
  final Map<String, SyncAgreedFile> baseline;

  /// The root's content rules, read once before the plan and carried to every
  /// landing of this walk.
  final SyncFileMergePolicy? policy;

  /// Whether this device's own root held no files when the plan was made; a
  /// landing's re-plan needs it for the same reason the plan did.
  final bool ownRootIsSilent;

  final List<WorkspaceFilePlan> plan;
}

/// One file this device advertised to one peer, with the stamp it advertised.
class _ServedFile {
  const _ServedFile({required this.file, required this.stamp});

  final File file;
  final WorkspaceFileStamp stamp;
}

/// Bounds directory visits during [_localSpelling]'s case-folded lookup.
class _SpellingSearchBudget {
  _SpellingSearchBudget(this.remaining);

  int remaining;
}
