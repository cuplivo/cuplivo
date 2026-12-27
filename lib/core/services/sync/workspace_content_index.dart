import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../skills/skill_body_policy.dart';
import 'sync_limits.dart';
import 'sync_models.dart';
import 'workspace_path_key.dart';

/// How many individual issues a single [WorkspaceContentIndex] retains for logs
/// and UI inspection. Exact totals remain in [WorkspaceContentIndex.readErrorCount]
/// and [WorkspaceContentIndex.caseCollisionCount].
const int kMaxRecordedWorkspaceContentIssues = 20;

/// Why a workspace's content index is incomplete and therefore withheld from
/// sync for this session.
enum WorkspaceContentIssueKind {
  /// The workspace's files root directory could not be resolved.
  rootUnavailable,

  /// A directory could not be listed (`FileSystemException`).
  directoryUnreadable,

  /// A file's metadata could not be read (`FileSystemException`).
  fileUnreadable,

  /// Two distinct paths under the root fold to the same canonical
  /// case-insensitive key ([workspacePathKey]).
  caseCollision,
}

/// One concrete reason a [WorkspaceContentIndex] was marked incomplete.
///
/// Stored in structured form so the panel and logs can distinguish a
/// case-folding collision from a real filesystem read failure, and tell the
/// user which paths blocked syncing.
class WorkspaceContentIssue {
  const WorkspaceContentIssue({
    required this.kind,
    required this.path,
    this.otherPath,
    this.detail,
  });

  final WorkspaceContentIssueKind kind;

  /// Root-relative posix path (`.` for the workspace root directory itself, or
  /// empty when [kind] is [WorkspaceContentIssueKind.rootUnavailable]).
  final String path;

  /// The colliding spelling already indexed when [kind] is
  /// [WorkspaceContentIssueKind.caseCollision].
  final String? otherPath;

  /// Compact OS/error summary when [kind] is a filesystem or root error.
  final String? detail;

  /// Human-readable one-line summary for logs and copyable diagnostics.
  String describe() {
    switch (kind) {
      case WorkspaceContentIssueKind.caseCollision:
        final first = otherPath;
        if (first != null && first.isNotEmpty) return '"$first" ↔ "$path"';
        return path;
      case WorkspaceContentIssueKind.rootUnavailable:
        final text = detail;
        return text == null || text.isEmpty ? 'root unavailable' : text;
      case WorkspaceContentIssueKind.directoryUnreadable:
      case WorkspaceContentIssueKind.fileUnreadable:
        final text = detail;
        if (text == null || text.isEmpty) return path;
        return '$path ($text)';
    }
  }
}

/// The content index of one managed workspace: every file that rides, as
/// canonical path key → (size, mtime), with the on-disk spelling beside it.
///
/// Deliberately stat-only. A workspace can hold gigabytes, and sync has to
/// answer "did anything change here?" without reading a byte: the size and the
/// mtime of each file are the whole change detector (ADR-0003 slice 18), which
/// is what keeps planning proportional to the file *count* rather than to the
/// bytes on disk. The price is the documented limit: an edit that keeps both
/// the size and the mtime (within the filesystem's own granularity) is
/// invisible.
class WorkspaceContentIndex {
  const WorkspaceContentIndex(
    this.files, {
    this.paths = const {},
    required this.totalBytes,
    this.truncated = false,
    this.incomplete = false,
    this.issues = const [],
    this.caseCollisionCount = 0,
    this.readErrorCount = 0,
  });

  /// Canonical path key ([workspacePathKey]) → version stamp, posix separators
  /// throughout. Empty for a workspace that holds nothing that rides.
  ///
  /// Keyed by the fold rather than by the spelling on disk because the same
  /// file can be advertised to the peer under either spelling: `bank/c001.md`
  /// here and `bank/C001.md` there are one plan, not two (#1161). Nothing that
  /// touches the disk may use this key as a path — [paths] holds the spelling
  /// that names the real file.
  final Map<String, WorkspaceFileStamp> files;

  /// Canonical path key → the spelling the file actually has on this disk.
  ///
  /// The wire keeps casing (`tablesOf` advertises the file under this spelling,
  /// and a request names the peer's real file), while the plan and the ledger
  /// stay on [files]' keys. A hand-built index that has no spellings (a test's
  /// empty one) falls back to the key itself.
  final Map<String, String> paths;

  /// Sum of the indexed files' sizes. A lower bound when [truncated].
  final int totalBytes;

  /// The caps aborted the walk, so [files] and [totalBytes] are lower bounds
  /// and the workspace is not shared at all — a partial transfer is worse than
  /// none: it would install a fraction of a tree the user believes is whole.
  final bool truncated;

  /// Something under the root could not be read (a directory that refused to
  /// list, a file that refused to stat), or two of its paths fold to one key
  /// (a genuinely case-sensitive tree holding both `A.md` and `a.md`), so this
  /// index is not a table the peer may act on.
  ///
  /// An incomplete index must never be shared, and that is a data-safety rule
  /// rather than a courtesy: a table missing a file says "I do not have this",
  /// which is exactly what makes the peer delete its own copy. A file that
  /// could not be read is indistinguishable from a deleted one in a table, so
  /// the whole workspace sits this session out — nothing is deleted on either
  /// side, and the next session (with the directory readable again) resumes
  /// normal service. A key collision is the same refusal for the same reason:
  /// advertising one of the two spellings tells the peer the other was deleted,
  /// and advertising both is a table one end cannot resolve to one file.
  final bool incomplete;

  /// Up to [kMaxRecordedWorkspaceContentIssues] concrete issues explaining why
  /// [incomplete] is true.
  final List<WorkspaceContentIssue> issues;

  /// Total case-folding path collisions found during this walk.
  final int caseCollisionCount;

  /// Total root/directory/file read failures found during this walk.
  final int readErrorCount;

  bool get hasCaseCollision => caseCollisionCount > 0;

  /// Whether at least one non-collision read failure occurred (or [incomplete]
  /// was constructed without structured issue counts).
  bool get hasReadError =>
      readErrorCount > 0 || (incomplete && caseCollisionCount == 0);

  int get totalIssueCount => caseCollisionCount + readErrorCount;

  int get omittedIssueCount {
    final omitted = totalIssueCount - issues.length;
    return omitted > 0 ? omitted : 0;
  }

  bool get isEmpty => files.isEmpty;
}

/// Version-control stores: their history is the interesting part, it is not a
/// file tree, and nothing on either device can reproduce it. Pruning them from
/// the ride is right; a workspace *deletion* must not take them with it, which
/// is the one thing this set separates from [workspaceDirectoryCarries] (see
/// `WorkspaceContentSync.holdsUnagreedContent`).
const Set<String> _unreproducibleDirectoryNames = {
  '.git',
  '.svn',
  '.hg',
  '.jj',
};

/// Dependency, build and cache output — reproducible from the manifest and
/// orders of magnitude larger than the sources — and editor/OS scratch. Pruned
/// from the ride for the same reason the OS files below are: they hold nothing
/// a partner could not regenerate, so they do not pin a folder either.
const Set<String> _regenerableDirectoryNames = {
  'node_modules',
  '.venv',
  'venv',
  '.tox',
  '__pycache__',
  '.dart_tool',
  '.pub-cache',
  'build',
  'dist',
  'target',
  'out',
  '.next',
  '.nuxt',
  '.gradle',
  '.terraform',
  'pods',
  '.idea',
  '.vscode',
  '.cache',
};

/// Directory names that never ride: the union of the two sets above.
///
/// Which of them apply is [SyncFilePrunePolicy]: a workspace prunes the union, a
/// plugin folder prunes only the stores nothing could reproduce.
///
/// Pruned by name at every depth, compared case-insensitively because a
/// case-insensitive filesystem would otherwise hand back `Node_Modules` for a
/// rule written against `node_modules`.
const Set<String> _prunedDirectoryNames = {
  ..._unreproducibleDirectoryNames,
  ..._regenerableDirectoryNames,
};

/// Which of the walk's shared prune rules a root kind inherits.
///
/// The split is the point: a *workspace* prunes reproducible output as well
/// (dependency trees, build directories, editor caches), because those are
/// orders of magnitude larger than the sources and can be regenerated. A
/// *plugin folder* is code — its `dist/` may be the entry and its
/// `node_modules/` what it runs — so it prunes only the stores nothing could
/// reproduce (version-control histories) and the OS bookkeeping files
/// ([_prunedFileNames]). Neither policy lets this plane's own scratch ride.
enum SyncFilePrunePolicy {
  /// Everything a workspace prunes: version-control stores, build and cache
  /// output, and OS droppings.
  workspace,

  /// Only the unreproducible stores and the OS droppings; build output and
  /// dependency trees ride.
  unreproducibleOnly,
}

/// File names that never ride: the bookkeeping files Explorer and Finder drop
/// into every directory they touch. Two identical trees would otherwise differ
/// by them on every session.
const Set<String> _prunedFileNames = {
  '.ds_store',
  'thumbs.db',
  'desktop.ini',
  '.localized',
};

/// A name carrying the sync plane's scratch prefix is scratch, and the prefix
/// lives with the code that produces it (`isSyncScratchPrefix`). A workspace that
/// carried them would sync its own transfer debris back and forth.
///
/// Deliberately the **narrow** facet of that one constant, and not the skills
/// root's fuller recogniser: this walk runs over the user's own files, where a
/// name that merely *contains* the parked-body marker is a file
/// (`report.sync-old-v2.docx`) and pruning it would stop it syncing in either
/// direction, silently. Nothing here produces the parked spelling; the one
/// reader that has to see it is the skills root.
bool _isScratch(String name) => isSyncScratchPrefix(name);

/// Whether a directory named [name] carries its contents into sync.
bool workspaceDirectoryCarries(String name) {
  final lower = name.toLowerCase();
  if (_isScratch(lower)) return false;
  return !_prunedDirectoryNames.contains(lower);
}

/// Whether a directory named [name] holds content nothing can reproduce — a
/// version-control store. A folder that contains one keeps it: the ride prunes
/// it, so no partner has a copy, and a workspace deletion would destroy the only
/// one.
bool workspaceDirectoryIrreproducible(String name) =>
    _unreproducibleDirectoryNames.contains(name.toLowerCase());

/// Whether a file named [name] carries itself into sync.
bool workspaceFileCarries(String name) {
  final lower = name.toLowerCase();
  if (_isScratch(lower)) return false;
  return !_prunedFileNames.contains(lower);
}

/// Whether the walk must skip a directory named [name] under [prune].
///
/// The scratch prefix is skipped under both policies (it is this plane's own
/// debris), which is why this is not just `!workspaceDirectoryCarries` for the
/// unreproducible case.
bool _pruneDirectory(String name, SyncFilePrunePolicy prune) {
  final lower = name.toLowerCase();
  if (_isScratch(lower)) return true;
  return switch (prune) {
    SyncFilePrunePolicy.workspace => !workspaceDirectoryCarries(name),
    SyncFilePrunePolicy.unreproducibleOnly =>
      _unreproducibleDirectoryNames.contains(lower),
  };
}

/// Walks [rootPath] and stat-only indexes every file that rides, off the
/// calling isolate.
///
/// Off an isolate because a first sync indexes every workspace at once: a few
/// thousand `stat` calls are milliseconds of syscalls but they are *blocking*
/// syscalls, and doing them on the UI isolate would show up as a stalled frame
/// on the very screen that started the session.
///
/// The caps are parameters so a test can prove the abort with three files
/// instead of two thousand; production always takes the defaults.
///
/// [excluded] is the kind's own exclusion set (`SyncFileRootSource.excludedPaths`,
/// passed through by `SyncFilePlane.snapshots`): exact root-relative posix paths
/// that never ride. The plane's shared rules stay in this file; a kind's
/// bookkeeping is not one of them, because the same name is a user's file in
/// another kind.
///
/// [prune] selects the walk's shared rules: a workspace takes all of them, a
/// kind that ships code takes [SyncFilePrunePolicy.unreproducibleOnly] so
/// `dist/` and `node_modules/` still ride while a version-control store does
/// not. The sync scratch prefix is pruned either way: it is this plane's own
/// debris, and so are the OS bookkeeping files.
///
/// There is one cap now, and it counts files rather than bytes: the walk has to
/// stop somewhere (its cost is what a first sync spends before anything moves),
/// but the *size* of a workspace is not a reason to refuse it — files cross one
/// at a time, staged and renamed, with their own byte progress. A byte cap here
/// refused a workspace the transfer could have carried.
Future<WorkspaceContentIndex> indexWorkspaceContent(
  String rootPath, {
  int maxFiles = kMaxWorkspaceFiles,
  Set<String> excluded = const {},
  SyncFilePrunePolicy prune = SyncFilePrunePolicy.workspace,
}) => Isolate.run(
  () => indexWorkspaceContentSync(
    rootPath,
    maxFiles: maxFiles,
    excluded: excluded,
    prune: prune,
  ),
);

/// The walk itself, synchronous so it can run inside an isolate. Returns as
/// soon as the cap is passed — the point is to never walk a tree that will not
/// be transferred anyway.
WorkspaceContentIndex indexWorkspaceContentSync(
  String rootPath, {
  int maxFiles = kMaxWorkspaceFiles,
  Set<String> excluded = const {},
  SyncFilePrunePolicy prune = SyncFilePrunePolicy.workspace,
}) {
  final files = <String, WorkspaceFileStamp>{};
  final paths = <String, String>{};
  final issues = <WorkspaceContentIssue>[];
  var totalBytes = 0;
  var incomplete = false;
  var caseCollisionCount = 0;
  var readErrorCount = 0;
  void recordIssue(WorkspaceContentIssue issue) {
    if (issues.length < kMaxRecordedWorkspaceContentIssues) {
      issues.add(issue);
    }
  }

  final stack = <String>[rootPath];
  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    final List<FileSystemEntity> children;
    try {
      children = Directory(current).listSync(followLinks: false);
    } on FileSystemException catch (error) {
      // A directory that vanished (or that this process may not read) is not a
      // reason to abandon the rest of the workspace: its files simply do not
      // ride this session, exactly as if they had been deleted. What it *is* is
      // a reason to stop trusting this index as complete — see
      // [WorkspaceContentIndex.incomplete].
      final rel = current == rootPath
          ? '.'
          : p.relative(current, from: rootPath).replaceAll('\\', '/');
      readErrorCount++;
      recordIssue(
        WorkspaceContentIssue(
          kind: WorkspaceContentIssueKind.directoryUnreadable,
          path: rel,
          detail: _formatFsError(error),
        ),
      );
      incomplete = true;
      continue;
    }
    for (final entity in children) {
      final name = p.basename(entity.path);
      if (excluded.isNotEmpty) {
        // A kind's own bookkeeping, by exact root-relative path: one entry
        // prunes a file or a directory (and, for a directory, its whole
        // subtree, because the branch below never pushes it).
        final rel = p
            .relative(entity.path, from: rootPath)
            .replaceAll('\\', '/');
        if (excluded.contains(rel)) continue;
      }
      if (entity is Directory) {
        if (_pruneDirectory(name, prune)) continue;
        stack.add(entity.path);
        continue;
      }
      // A link is neither a file nor a directory to this walk: symlinks never
      // ride, on either side (a link's target is a fact about one machine's
      // filesystem, and following them can walk out of the workspace).
      if (entity is! File) continue;
      if (!workspaceFileCarries(name)) continue;
      final FileStat stat;
      try {
        stat = entity.statSync();
      } on FileSystemException catch (error) {
        final rel = p
            .relative(entity.path, from: rootPath)
            .replaceAll('\\', '/');
        readErrorCount++;
        recordIssue(
          WorkspaceContentIssue(
            kind: WorkspaceContentIssueKind.fileUnreadable,
            path: rel,
            detail: _formatFsError(error),
          ),
        );
        incomplete = true;
        continue;
      }
      final rel = p.relative(entity.path, from: rootPath).replaceAll('\\', '/');
      final key = workspacePathKey(rel);
      final prior = paths[key];
      if (prior != null && prior != rel) {
        // Two real paths in one tree that a case-insensitive volume would call
        // one file. There is no correct table to advertise — see
        // [WorkspaceContentIndex.incomplete] — so the root sits the session out
        // and the colliding pair is recorded for the caller to log and show.
        caseCollisionCount++;
        recordIssue(
          WorkspaceContentIssue(
            kind: WorkspaceContentIssueKind.caseCollision,
            path: rel,
            otherPath: prior,
          ),
        );
        incomplete = true;
        continue;
      }
      files[key] = WorkspaceFileStamp(
        size: stat.size,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
      );
      paths[key] = rel;
      totalBytes += stat.size;
      if (files.length > maxFiles) {
        return WorkspaceContentIndex(
          files,
          paths: paths,
          totalBytes: totalBytes,
          truncated: true,
          incomplete: incomplete,
          issues: List.unmodifiable(issues),
          caseCollisionCount: caseCollisionCount,
          readErrorCount: readErrorCount,
        );
      }
    }
  }
  return WorkspaceContentIndex(
    files,
    paths: paths,
    totalBytes: totalBytes,
    incomplete: incomplete,
    issues: List.unmodifiable(issues),
    caseCollisionCount: caseCollisionCount,
    readErrorCount: readErrorCount,
  );
}

String _formatFsError(FileSystemException error) {
  final os = error.osError;
  final base = error.message.trim();
  if (os == null) return base;
  final osMessage = os.message.trim();
  final osPart = osMessage.isEmpty
      ? 'errno ${os.errorCode}'
      : '$osMessage (${os.errorCode})';
  if (base.isEmpty) return osPart;
  return '$base: $osPart';
}
