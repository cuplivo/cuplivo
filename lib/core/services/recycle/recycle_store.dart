import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../utils/app_directories.dart';

/// What a bin entry holds — and, with it, where its snapshot travels.
///
/// Small row sets (`businessEntity`, `preference`) keep their tables inside
/// `entry.json` itself, so a losing settings row or memory entry is exactly one
/// file. The three shapes that can be large travel beside it: a conversation
/// subtree as `body.json`, a workspace file's or a conversation output's bytes as
/// `body`, and a skill's or a plugin's whole folder as `body.d` — the last two
/// *moved*, never re-encoded, because a rename keeps the bytes, the mtimes and
/// the tree in O(1) where a copy is O(size).
enum RecycleEntryType {
  conversation('conversation'),
  businessEntity('businessEntity'),
  preference('preference'),
  workspaceFile('workspaceFile'),
  sessionOutput('sessionOutput'),
  skillBody('skillBody'),

  /// An installed plugin's code folder, staged when an update replaces a copy
  /// the package did not write, when the user uninstalls it, and when a peer's
  /// row deletion removes it. The plugin id is [RecycleEntry.key], so nothing
  /// ever has to read it out of a folder name.
  pluginFolder('pluginFolder');

  const RecycleEntryType(this.wire);

  final String wire;

  RecycleBodyKind get bodyKind => switch (this) {
    RecycleEntryType.conversation => RecycleBodyKind.jsonFile,
    RecycleEntryType.workspaceFile ||
    RecycleEntryType.sessionOutput => RecycleBodyKind.byteFile,
    RecycleEntryType.skillBody ||
    RecycleEntryType.pluginFolder => RecycleBodyKind.directory,
    RecycleEntryType.businessEntity ||
    RecycleEntryType.preference => RecycleBodyKind.inline,
  };

  static RecycleEntryType? fromWire(Object? wire) {
    for (final type in values) {
      if (type.wire == wire) return type;
    }
    return null;
  }
}

/// Where an entry's snapshot actually lives on disk.
enum RecycleBodyKind {
  /// The tables are a field of `entry.json`.
  inline('inline'),

  /// The tables are `body.json` beside the entry.
  jsonFile('json'),

  /// The body is the moved file itself (`body`).
  byteFile('file'),

  /// The body is the moved directory itself (`body.d`) — a whole tree, with its
  /// files and their mtimes exactly as they were. The entry's rows still inline
  /// in `entry.json`: a skill's record travels with the body it belongs to, so
  /// restoring one cannot install a row whose directory is missing.
  directory('dir');

  const RecycleBodyKind(this.wire);

  final String wire;

  static RecycleBodyKind? fromWire(Object? wire) {
    for (final kind in values) {
      if (kind.wire == wire) return kind;
    }
    return null;
  }
}

/// Who removed the thing a bin entry preserves.
enum RecycleOrigin {
  /// A delete this device performed (its own UI, or a cascade it ran).
  local('local'),

  /// A change that arrived over sync.
  remote('remote');

  const RecycleOrigin(this.wire);

  final String wire;

  static RecycleOrigin? fromWire(Object? wire) {
    for (final origin in values) {
      if (origin.wire == wire) return origin;
    }
    return null;
  }
}

/// Why the thing is in the bin.
enum RecycleReason {
  /// It was deleted.
  deleted('deleted'),

  /// It was still present, but a last-write-wins comparison replaced its
  /// content with a peer's newer version.
  overwritten('overwritten');

  const RecycleReason(this.wire);

  final String wire;

  static RecycleReason? fromWire(Object? wire) {
    for (final reason in values) {
      if (reason.wire == wire) return reason;
    }
    return null;
  }
}

/// One deletion event, when a single act removed several rows.
///
/// Deleting an assistant removes its conversations too, and each of those is
/// staged under its own key: an entry's body is one key's data and restoring it
/// goes through the one per-key path (`skippedExisting`, asset filtering, the
/// tombstone, retiring the key's older entries). The group is how the list can
/// still say they went together, and it is a fact about *the deletion* rather
/// than a claim over another entry's data — which is why an entry restored on
/// its own needs no bookkeeping here.
///
/// Only a local cascade stamps it. A peer's equivalent arrives as independent
/// plan items with nothing on the wire saying they were one act.
class RecycleGroup {
  const RecycleGroup({required this.id, required this.label});

  final String id;

  /// What the user did, in their words: the assistant's name.
  final String label;

  static RecycleGroup? fromJson(Object? decoded) {
    if (decoded is! Map) return null;
    final id = decoded['id'];
    final label = decoded['label'];
    if (id is! String || id.isEmpty || label is! String) return null;
    return RecycleGroup(id: id, label: label);
  }
}

/// One staged item, as `entry.json` records it.
///
/// The snapshot's tables are deliberately absent: the bin list reads this
/// metadata only, so it never pays for a multi-megabyte conversation subtree.
class RecycleEntry {
  const RecycleEntry({
    required this.id,
    required this.type,
    required this.origin,
    required this.reason,
    required this.key,
    required this.title,
    required this.deletedAt,
    required this.sizeBytes,
    required this.bodyKind,
    this.kindWire,
    this.workspaceId,
    this.sessionId,
    this.relPath,
    this.mtimeMs,
    this.group,
    this.pluginVersion,
  });

  /// The entry directory's name, which is also its age sort key.
  final String id;
  final RecycleEntryType type;
  final RecycleOrigin origin;
  final RecycleReason reason;

  /// Identity inside [type]: a conversation id, entity id, preference key, or
  /// `ownerId\u0000relPath` — a workspace's id or a file session's id followed by
  /// the file's path inside that root. Restoring one entry retires every entry
  /// that shares it, so a repeated delete cannot leave two live rows competing.
  final String key;
  final String title;
  final DateTime deletedAt;
  final int sizeBytes;
  final RecycleBodyKind bodyKind;

  /// The business entity's sync wire kind, when [type] is
  /// [RecycleEntryType.businessEntity].
  final String? kindWire;

  /// Workspace file entries only.
  final String? workspaceId;

  /// Session-output entries only: the file session — a conversation id, which is
  /// the parent's id for a subagent that shares its parent's files — whose
  /// `outputs/` held the file.
  final String? sessionId;

  /// Byte-file entries only: the file's path inside its root.
  final String? relPath;
  final int? mtimeMs;

  /// Plugin-folder entries only: the version of the code the entry carries.
  ///
  /// The id is [key] and the display name is [title]; this is the third fact a
  /// restored folder would otherwise have to be guessed at, and a folder put back
  /// without it would read as "installed at some unknown version". Null when the
  /// staged manifest carried no usable version — an empty string is not a
  /// version, and a label with nothing beside it is worse than no label.
  final String? pluginVersion;

  /// The deletion event this entry belongs to, when it was not the only row the
  /// act removed.
  final RecycleGroup? group;

  static RecycleEntry? fromJson(Object? decoded, {required String id}) {
    if (decoded is! Map) return null;
    final type = RecycleEntryType.fromWire(decoded['type']);
    final origin = RecycleOrigin.fromWire(decoded['origin']);
    final reason = RecycleReason.fromWire(decoded['reason']);
    final key = decoded['key'];
    final title = decoded['title'];
    final deletedAtUs = decoded['deletedAtUs'];
    final sizeBytes = decoded['sizeBytes'];
    if (type == null ||
        origin == null ||
        reason == null ||
        key is! String ||
        key.isEmpty ||
        title is! String ||
        deletedAtUs is! int ||
        sizeBytes is! int) {
      return null;
    }
    return RecycleEntry(
      id: id,
      type: type,
      origin: origin,
      reason: reason,
      key: key,
      title: title,
      deletedAt: DateTime.fromMicrosecondsSinceEpoch(deletedAtUs, isUtc: true),
      sizeBytes: sizeBytes,
      bodyKind: RecycleBodyKind.fromWire(decoded['body']) ?? type.bodyKind,
      kindWire: decoded['kindWire'] is String
          ? decoded['kindWire'] as String
          : null,
      workspaceId: decoded['workspaceId'] is String
          ? decoded['workspaceId'] as String
          : null,
      sessionId: decoded['sessionId'] is String
          ? decoded['sessionId'] as String
          : null,
      relPath: decoded['relPath'] is String
          ? decoded['relPath'] as String
          : null,
      mtimeMs: decoded['mtimeMs'] is int ? decoded['mtimeMs'] as int : null,
      group: RecycleGroup.fromJson(decoded['group']),
      pluginVersion: switch (decoded['pluginVersion']) {
        final String version when version.trim().isNotEmpty => version,
        _ => null,
      },
    );
  }
}

/// The device-local recycle bin: `<appData>/recycle`.
///
/// It exists so two kinds of loss can be undone:
///
/// * a deletion — of a conversation, or of a user-managed row (an assistant,
///   a provider, a memory entry, a synced preference);
/// * a last-write-wins comparison whose local side lost the row.
///
/// Three properties are load-bearing and intentional:
///
/// * **No schema change.** Nothing here writes to `kelivo.db`, so the schema
///   version, the sync manifests, `BusinessSnapshot` and the backup archive are
///   all untouched. The bin is device-local by construction: no sync kind
///   enumerates it, no indexer walks it, and no backup entry names it — the
///   same standing as `<appData>/sync` (device identity and checkpoints).
/// * **Uncompressed and self-describing.** An entry is a directory holding an
///   `entry.json`; small row sets inline their tables there, and only the shapes
///   that can be large get a separate body. A conversation subtree is JSON,
///   exactly the column maps the database stores; a workspace file, a
///   conversation output, a skill's directory and a plugin's code folder are
///   moved, so the bytes, the mtimes and the tree are preserved rather than
///   re-encoded.
/// * **Best effort, never a veto.** Staging is called on the delete/apply path,
///   so it fails open: an unwritable bin logs and returns null, and the
///   deletion or the merge proceeds. The bin is a safety net, not a write
///   barrier.
class RecycleStore {
  RecycleStore({
    Future<Directory> Function()? directory,
    String Function(DateTime deletedAt)? entryId,
    this.retention = defaultRetention,
    this.maxBytes = defaultMaxBytes,
    this.maxEntries = defaultMaxEntries,
  }) : _directory = directory ?? AppDirectories.getRecycleDirectory,
       // ignore: prefer_initializing_formals
       _entryId = entryId ?? _defaultEntryId;

  /// Injected only to force a collision: the failure path of [stageFile] — the
  /// one where the entry cannot be published after its body was moved — has no
  /// other way to be reached from a test. Production never passes it.
  final String Function(DateTime deletedAt) _entryId;

  /// How long an entry stays restorable. Matches the conversation tombstone
  /// retention: past it, a device that was offline long enough to still need
  /// this entry is better served by a backup.
  static const Duration defaultRetention = Duration(days: 90);

  /// Bytes of staged snapshots kept in total. Conversations dominate this.
  static const int defaultMaxBytes = 256 << 20;

  /// Entries kept in total. A sync session can lose a whole list of rows
  /// (memories, settings) at once, and this is what bounds the file count.
  static const int defaultMaxEntries = 1000;

  final Duration retention;
  final int maxBytes;
  final int maxEntries;

  static const String _entryFileName = 'entry.json';
  static const String _bodyFileName = 'body.json';
  static const String _fileBodyName = 'body';
  static const String _bodyDirName = 'body.d';
  static const String _stagingPrefix = '.tmp-';
  static const int _titleMaxLength = 200;

  final Future<Directory> Function() _directory;

  /// Staging directory names this process is still writing.
  ///
  /// A `.tmp-` directory found by a sweep is normally a crash leftover, but the
  /// writes are detached and a cascade launches several at once, so one write's
  /// eviction runs while its siblings are still filling their directories. Those
  /// are not leftovers and must survive the sweep; a directory left by a
  /// *previous* process is not in this set, so it is still reclaimed.
  final Set<String> _stagingNames = <String>{};

  /// Stages a row-shaped snapshot: a conversation subtree, one business entity
  /// row, or one synced preference row.
  ///
  /// Returns null when nothing was staged (an invalid key, or a filesystem that
  /// refused the write) — callers proceed with what they were doing either way.
  Future<RecycleEntry?> stageRows({
    required RecycleEntryType type,
    required RecycleOrigin origin,
    required RecycleReason reason,
    required String key,
    required String title,
    required Map<String, List<Map<String, Object?>>> tables,
    String? kindWire,
    RecycleGroup? group,
  }) async {
    // Only a row-shaped entry belongs on this path: a byte file and a directory
    // are *moved*, and have their own staging calls.
    if (type.bodyKind == RecycleBodyKind.byteFile || key.isEmpty) return null;
    final deletedAt = DateTime.now().toUtc();
    final id = _entryId(deletedAt);
    final bodyKind = type.bodyKind;
    final String entryJson;
    final String? bodyJson;
    final int sizeBytes;
    try {
      bodyJson = bodyKind == RecycleBodyKind.jsonFile
          ? jsonEncode(<String, Object?>{'tables': tables})
          : null;
      var encoded = jsonEncode(
        _envelope(
          id: id,
          type: type,
          bodyKind: bodyKind,
          origin: origin,
          reason: reason,
          key: key,
          title: title,
          kindWire: kindWire,
          deletedAt: deletedAt,
          sizeBytes: 0,
          tables: bodyKind == RecycleBodyKind.inline ? tables : null,
          group: group,
        ),
      );
      sizeBytes =
          _byteLength(encoded) + (bodyJson == null ? 0 : _byteLength(bodyJson));
      // Re-encoded with the real size so the list can report disk usage without
      // reading any body.
      encoded = jsonEncode(
        _envelope(
          id: id,
          type: type,
          bodyKind: bodyKind,
          origin: origin,
          reason: reason,
          key: key,
          title: title,
          kindWire: kindWire,
          deletedAt: deletedAt,
          sizeBytes: sizeBytes,
          tables: bodyKind == RecycleBodyKind.inline ? tables : null,
          group: group,
        ),
      );
      entryJson = encoded;
    } catch (error) {
      // A value this bin cannot encode must not fail the delete that staged it.
      debugPrint('recycle: encoding a ${type.wire} entry failed: $error');
      return null;
    }

    final staged = await _stage(
      id: id,
      entryJson: entryJson,
      bodyJson: bodyJson,
      moveSource: null,
    );
    if (!staged) return null;
    requestSweep(id);
    return _entry(
      id: id,
      type: type,
      bodyKind: bodyKind,
      origin: origin,
      reason: reason,
      key: key,
      title: title,
      kindWire: kindWire,
      deletedAt: deletedAt,
      sizeBytes: sizeBytes,
      group: group,
    );
  }

  /// Moves one workspace file into the bin, preserving its bytes and its mtime.
  ///
  /// Used by the workspace-file side of sync, which owns both the four gates
  /// that keep a landed path inside its workspace root and the decision of
  /// whether a replacement may proceed: this returns null when the move failed,
  /// so the caller can fall back to its ordinary delete rather than assume the
  /// file is safe.
  Future<RecycleEntry?> stageFile({
    required String workspaceId,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
    String? title,
    RecycleGroup? group,
  }) {
    if (workspaceId.isEmpty) return Future<RecycleEntry?>.value();
    return _stageByteFile(
      type: RecycleEntryType.workspaceFile,
      key: '$workspaceId\u0000$relPath',
      relPath: relPath,
      source: source,
      origin: origin,
      reason: reason,
      title: title ?? relPath,
      workspaceId: workspaceId,
      group: group,
    );
  }

  /// Moves one conversation output into the bin, the way [stageFile] moves a
  /// workspace file.
  ///
  /// The owner is a *file session* — a conversation id, or the parent's id for a
  /// subagent that shares its parent's files — so the entry records the session
  /// rather than a workspace, and restoring it resolves
  /// `<appData>/sessions/<sessionId>/outputs` instead of a workspace folder.
  Future<RecycleEntry?> stageSessionOutput({
    required String sessionId,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
    String? title,
    RecycleGroup? group,
  }) {
    if (sessionId.isEmpty) return Future<RecycleEntry?>.value();
    return _stageByteFile(
      type: RecycleEntryType.sessionOutput,
      key: '$sessionId\u0000$relPath',
      relPath: relPath,
      source: source,
      origin: origin,
      reason: reason,
      title: title ?? relPath,
      sessionId: sessionId,
      group: group,
    );
  }

  /// The one move + envelope implementation behind [stageFile] and
  /// [stageSessionOutput]: they differ only in which owner field the entry
  /// carries and which type it names.
  Future<RecycleEntry?> _stageByteFile({
    required RecycleEntryType type,
    required String key,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
    required String title,
    String? workspaceId,
    String? sessionId,
    RecycleGroup? group,
  }) async {
    if (relPath.isEmpty) return null;
    final FileStat stat;
    try {
      stat = await source.stat();
    } catch (error) {
      debugPrint('recycle: cannot stat "${source.path}": $error');
      return null;
    }
    if (stat.type != FileSystemEntityType.file) return null;
    final deletedAt = DateTime.now().toUtc();
    final id = _entryId(deletedAt);
    final mtimeMs = stat.modified.millisecondsSinceEpoch;
    final String entryJson;
    final int sizeBytes;
    try {
      var encoded = jsonEncode(
        _envelope(
          id: id,
          type: type,
          bodyKind: RecycleBodyKind.byteFile,
          origin: origin,
          reason: reason,
          key: key,
          title: title,
          kindWire: null,
          deletedAt: deletedAt,
          sizeBytes: stat.size,
          tables: null,
          workspaceId: workspaceId,
          sessionId: sessionId,
          relPath: relPath,
          mtimeMs: mtimeMs,
          group: group,
        ),
      );
      sizeBytes = _byteLength(encoded) + stat.size;
      encoded = jsonEncode(
        _envelope(
          id: id,
          type: type,
          bodyKind: RecycleBodyKind.byteFile,
          origin: origin,
          reason: reason,
          key: key,
          title: title,
          kindWire: null,
          deletedAt: deletedAt,
          sizeBytes: sizeBytes,
          tables: null,
          workspaceId: workspaceId,
          sessionId: sessionId,
          relPath: relPath,
          mtimeMs: mtimeMs,
          group: group,
        ),
      );
      entryJson = encoded;
    } catch (error) {
      debugPrint('recycle: encoding a ${type.wire} entry failed: $error');
      return null;
    }
    final staged = await _stage(
      id: id,
      entryJson: entryJson,
      bodyJson: null,
      moveSource: source,
    );
    if (!staged) return null;
    requestSweep(id);
    return _entry(
      id: id,
      type: type,
      bodyKind: RecycleBodyKind.byteFile,
      origin: origin,
      reason: reason,
      key: key,
      title: title,
      kindWire: null,
      deletedAt: deletedAt,
      sizeBytes: sizeBytes,
      workspaceId: workspaceId,
      sessionId: sessionId,
      relPath: relPath,
      mtimeMs: mtimeMs,
      group: group,
    );
  }

  /// Moves a skill's whole directory into the bin, with the skill's record row
  /// inline, so the two halves restore together.
  ///
  /// The body is *moved*, like a workspace file and for the same reason: a
  /// rename keeps the tree, its bytes and its mtimes in O(1), where a copy is
  /// O(size) on a body that may be 200 MB. Returns null when the move failed, so
  /// the caller can fall back to its ordinary delete rather than assume the
  /// directory is safe — the same contract [stageFile] has, and the reason a bin
  /// that cannot be written never vetoes the deletion or the apply it observed.
  ///
  /// This is one entry rather than a row entry plus a body entry on purpose: a
  /// skill whose record came back without its directory is a broken skill, and a
  /// restore that could produce that state is not a restore.
  Future<RecycleEntry?> stageSkillBody({
    required String skillId,
    required Directory source,
    required Map<String, List<Map<String, Object?>>> tables,
    required RecycleOrigin origin,
    required RecycleReason reason,
    String? title,
  }) async {
    if (skillId.isEmpty) return null;
    final deletedAt = DateTime.now().toUtc();
    final id = _entryId(deletedAt);
    final sizeBytes = _directoryBytes(source);
    final resolvedTitle = title ?? skillId;
    final String entryJson;
    try {
      entryJson = jsonEncode(
        _envelope(
          id: id,
          type: RecycleEntryType.skillBody,
          bodyKind: RecycleBodyKind.directory,
          origin: origin,
          reason: reason,
          key: skillId,
          title: resolvedTitle,
          kindWire: null,
          deletedAt: deletedAt,
          sizeBytes: sizeBytes,
          tables: tables,
        ),
      );
    } catch (error) {
      debugPrint('recycle: encoding a skill body entry failed: $error');
      return null;
    }
    final staged = await _stage(
      id: id,
      entryJson: entryJson,
      bodyJson: null,
      moveSource: source,
    );
    if (!staged) return null;
    requestSweep(id);
    return _entry(
      id: id,
      type: RecycleEntryType.skillBody,
      bodyKind: RecycleBodyKind.directory,
      origin: origin,
      reason: reason,
      key: skillId,
      title: resolvedTitle,
      kindWire: null,
      deletedAt: deletedAt,
      sizeBytes: sizeBytes,
    );
  }

  /// Moves a plugin's code folder into the bin, with its record row inline, so
  /// the folder and the row restore together.
  ///
  /// [keepInPlace] is the names of the top-level entries that are **not** code
  /// and must not travel: a plugin's own `data/`, the sync stash beside it, and
  /// the install record, which describes this device's installation rather than
  /// the plugin. They stay exactly where they are, and everything else is moved
  /// — so an update leaves the user's data behind in place, and a restore puts
  /// the code back around it.
  ///
  /// The body is a moved directory like a skill's, and for the same reason: the
  /// tree, its bytes and its mtimes survive in O(1). Returns null when the move
  /// failed — or when [keepInPlace] left nothing to preserve, which is not a
  /// plugin this bin could restore — so the caller falls back to its own delete
  /// rather than assuming the folder is safe.
  Future<RecycleEntry?> stagePluginFolder({
    required String pluginId,
    required String name,
    required String version,
    required Directory source,
    required Map<String, List<Map<String, Object?>>> tables,
    required RecycleOrigin origin,
    required RecycleReason reason,
    Set<String> keepInPlace = const <String>{},
  }) async {
    if (pluginId.isEmpty) return null;
    final deletedAt = DateTime.now().toUtc();
    final id = _entryId(deletedAt);
    final sizeBytes = _stagedBytes(source, keepInPlace);
    final title = name.trim().isEmpty ? pluginId : name;
    // An unreadable manifest leaves the version unknown, and an empty string is
    // not a version: it would render as a label with nothing after it.
    final recordedVersion = version.trim().isEmpty ? null : version;
    final String entryJson;
    try {
      entryJson = jsonEncode(
        _envelope(
          id: id,
          type: RecycleEntryType.pluginFolder,
          bodyKind: RecycleBodyKind.directory,
          origin: origin,
          reason: reason,
          key: pluginId,
          title: title,
          kindWire: null,
          deletedAt: deletedAt,
          sizeBytes: sizeBytes,
          tables: tables,
          pluginVersion: recordedVersion,
        ),
      );
    } catch (error) {
      debugPrint('recycle: encoding a plugin folder entry failed: $error');
      return null;
    }
    final staged = await _stage(
      id: id,
      entryJson: entryJson,
      bodyJson: null,
      moveSource: source,
      keepInPlace: keepInPlace,
    );
    if (!staged) return null;
    requestSweep(id);
    return _entry(
      id: id,
      type: RecycleEntryType.pluginFolder,
      bodyKind: RecycleBodyKind.directory,
      origin: origin,
      reason: reason,
      key: pluginId,
      title: title,
      kindWire: null,
      deletedAt: deletedAt,
      sizeBytes: sizeBytes,
      pluginVersion: recordedVersion,
    );
  }

  /// Every staged entry, newest first.
  ///
  /// Entries that stage the *same record* collapse to the newest one: a row
  /// deleted twice, or a merge that lost the same row in two sessions, must not
  /// appear as two recoverable items that would then fight over one row.
  ///
  /// The record is (type, key, kind), not (type, key). A conversation document is
  /// keyed by its conversation's id, so the three documents of one conversation
  /// share a key while being three different rows: collapsing them hid two of
  /// them from the list, and restoring the visible one purged the others' only
  /// copies. `kindWire` is the discriminator the restore itself already uses to
  /// pick the row it writes.
  ///
  /// A plugin folder is the one type that does not collapse at all: two entries
  /// for one id are two *different code trees* (1.0 and 2.0 replaced in turn),
  /// not two copies of one record, and the entry's id is already unique per
  /// staged tree. Collapsing them would hide every version but the newest and
  /// make restoring the visible one destroy the others' only bytes.
  ///
  /// Unreadable directories are left for [evict] to reclaim, so listing stays
  /// read-only.
  Future<List<RecycleEntry>> list() async {
    final scan = await _scan();
    final newest = <String, RecycleEntry>{};
    for (final entry in scan.entries) {
      final dedupeKey = entry.type == RecycleEntryType.pluginFolder
          ? '${entry.type.wire}\u0000${entry.id}'
          : '${entry.type.wire}\u0000${entry.key}\u0000${entry.kindWire ?? ''}';
      final existing = newest[dedupeKey];
      if (existing == null || entry.deletedAt.isAfter(existing.deletedAt)) {
        newest[dedupeKey] = entry;
      }
    }
    final entries = newest.values.toList()
      ..sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    return entries;
  }

  /// The staged tables of one entry, or null when its body is unreadable.
  Future<Map<String, List<Map<String, Object?>>>?> readTables(
    RecycleEntry entry,
  ) async {
    if (entry.bodyKind == RecycleBodyKind.byteFile) return null;
    final directory = await _entryDirectory(entry.id);
    final file = entry.bodyKind == RecycleBodyKind.jsonFile
        ? File(p.join(directory.path, _bodyFileName))
        : File(p.join(directory.path, _entryFileName));
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final tables = decoded['tables'];
      if (tables is! Map) return null;
      return {
        for (final table in tables.entries)
          if (table.value is List)
            table.key.toString(): <Map<String, Object?>>[
              for (final row in table.value as List)
                if (row is Map)
                  row.map(
                    (key, value) => MapEntry(key.toString(), value as Object?),
                  ),
            ],
      };
    } catch (error) {
      debugPrint('recycle: reading entry ${entry.id} failed: $error');
      return null;
    }
  }

  /// The moved file of a byte-file entry — a workspace file or a conversation
  /// output — or null when it is not there any more.
  Future<File?> bodyFile(RecycleEntry entry) async {
    if (entry.bodyKind != RecycleBodyKind.byteFile) return null;
    final directory = await _entryDirectory(entry.id);
    final file = File(p.join(directory.path, _fileBodyName));
    return await file.exists() ? file : null;
  }

  /// The moved directory of a [RecycleBodyKind.directory] entry — a skill's body
  /// or a plugin's code folder — or null when it is not there any more.
  Future<Directory?> bodyDirectory(RecycleEntry entry) async {
    if (entry.bodyKind != RecycleBodyKind.directory) return null;
    final directory = await _entryDirectory(entry.id);
    final body = Directory(p.join(directory.path, _bodyDirName));
    return await body.exists() ? body : null;
  }

  /// Removes one entry directory.
  Future<void> purge(RecycleEntry entry) async {
    final directory = await _entryDirectory(entry.id);
    await _deleteQuietly(directory);
  }

  /// Removes every entry that staged the same record as ([type], [key],
  /// [kindWire]) — what a restore owes the bin, so a recovered row cannot also
  /// be restored again into a second copy.
  ///
  /// [kindWire] is required for the same reason [list] counts it: it is part of
  /// the record's identity, and a conversation's three documents share its id, so
  /// a purge that matched on (type, key) alone would delete the staged copies of
  /// the documents the restore did not touch. A kind-less entry (a conversation, a
  /// skill body) passes the null its own entries carry.
  ///
  /// A plugin folder never comes through here: its entries do not share a record
  /// (each is one code tree), and a restore retires the one entry it restored
  /// with [purge] instead.
  ///
  /// [exceptId] keeps one entry: a restore that replaced a live row stages the
  /// version it displaced, and that entry is the *result* of the restore rather
  /// than one of the entries it retires.
  Future<int> purgeKey(
    RecycleEntryType type,
    String key, {
    required String? kindWire,
    String? exceptId,
  }) async {
    final scan = await _scan();
    var removed = 0;
    for (final entry in scan.entries) {
      if (entry.type != type ||
          entry.key != key ||
          entry.kindWire != kindWire ||
          entry.id == exceptId) {
        continue;
      }
      await purge(entry);
      removed++;
    }
    return removed;
  }

  /// Empties the bin.
  Future<void> clear() async {
    final root = await _directory();
    if (!await root.exists()) return;
    final scan = await _scan();
    for (final entry in scan.entries) {
      await purge(entry);
    }
    for (final orphan in scan.orphans) {
      await _deleteQuietly(Directory(p.join(root.path, orphan)));
    }
  }

  /// Drops expired entries and evicts oldest-first until both caps hold.
  ///
  /// [keepId] is never evicted: the entry just staged is the one the user's
  /// action produced, and a cap that instantly deleted it would make the
  /// newest deletion the one thing the bin cannot show. It still counts toward
  /// the caps, so a bin that is over budget by exactly one oversized entry does
  /// not thrash.
  ///
  /// Staging does not call this directly — see [_scheduleSweep]. A caller that
  /// wants the caps enforced *now* (the bin page opening) still can.
  Future<int> evict({String? keepId, DateTime? now}) async {
    final root = await _directory();
    if (!await root.exists()) return 0;
    final scan = await _scan();
    var removed = 0;
    for (final orphan in scan.orphans) {
      await _deleteQuietly(Directory(p.join(root.path, orphan)));
      removed++;
    }
    final cutoff = (now ?? DateTime.now().toUtc()).subtract(retention);
    final ordered = scan.entries.toList()
      ..sort((a, b) => a.deletedAt.compareTo(b.deletedAt));
    var bytes = ordered.fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
    var count = ordered.length;
    for (final entry in ordered) {
      final expired = entry.deletedAt.isBefore(cutoff);
      final overBudget = bytes > maxBytes || count > maxEntries;
      if (!expired && !overBudget) continue;
      if (entry.id == keepId) continue;
      await purge(entry);
      bytes -= entry.sizeBytes;
      count--;
      removed++;
    }
    return removed;
  }

  /// Whether a staged entry is waiting for the next sweep, so a burst costs one.
  ///
  /// A cascade stages one entry per conversation, and eviction starts with a
  /// [`_scan`] that reads and parses every entry in the bin — so sweeping per
  /// entry made a burst O(entries × bin size): measured at ~90 ms per entry into
  /// an empty bin and ~190 ms into one holding ~220 entries. Staging therefore
  /// only *asks* for a sweep ([requestSweep]); `RecycleService` runs it when its
  /// last detached write lands, which is one scan per burst. The caps hold a
  /// moment after the burst rather than after each write, the same "eventually"
  /// [RecycleService.settle] already documents for the writes themselves.
  bool _sweepPending = false;

  /// The newest entry of the burst in flight: the one eviction must not take.
  String? _sweepKeepId;

  /// Sweeps seen, so a test can prove a burst costs one rather than one each.
  @visibleForTesting
  int scanCount = 0;

  /// Notes that [keepId] needs a sweep soon. Cheap by design: no I/O, no timer.
  void requestSweep(String keepId) {
    _sweepPending = true;
    _sweepKeepId = keepId;
  }

  /// Runs the sweep [requestSweep] asked for, if one is waiting.
  Future<void> sweepIfPending() async {
    if (!_sweepPending) return;
    _sweepPending = false;
    final keepId = _sweepKeepId;
    _sweepKeepId = null;
    try {
      await evict(keepId: keepId);
    } catch (error) {
      debugPrint('recycle: a sweep failed: $error');
    }
  }

  /// Runs a pending sweep now and waits for it.
  ///
  /// Production never calls this — eviction is the bin's own business — but a
  /// test that asserts the caps after staging has to let the coalesced sweep
  /// land first. [RecycleService.settle] chains it for the same reason it
  /// awaits the writes.
  Future<void> settle() => sweepIfPending();

  /// Bytes the bin currently holds, as the entries report themselves.
  Future<int> totalBytes() async {
    final scan = await _scan();
    return scan.entries.fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
  }

  static String _defaultEntryId(DateTime deletedAt) =>
      '${deletedAt.microsecondsSinceEpoch}-${const Uuid().v4().substring(0, 8)}';

  static int _byteLength(String value) => utf8.encode(value).length;

  /// Bytes a directory tree holds, for the list's size column.
  ///
  /// Stat-only and best effort: a tree this walk cannot enter reports what it
  /// managed to count rather than failing the staging that was preserving it.
  /// A skill body may reach 200 MB, which is why the bin's ceiling is a budget
  /// and not a promise — an entry over it is still staged, and eviction is what
  /// makes room.
  static int _directoryBytes(Directory source) {
    var total = 0;
    final stack = <String>[source.path];
    while (stack.isNotEmpty) {
      final current = stack.removeLast();
      try {
        for (final entity in Directory(current).listSync(followLinks: false)) {
          if (entity is Directory) {
            stack.add(entity.path);
          } else if (entity is File) {
            total += entity.statSync().size;
          }
        }
      } catch (error) {
        debugPrint('recycle: could not measure ${source.path}: $error');
      }
    }
    return total;
  }

  /// Bytes the child entries [keepInPlace] does not exclude, which are the ones
  /// a plugin entry actually carries: a plugin's `data/` is not part of the
  /// staged body, and counting it would spend the bin's byte budget on bytes the
  /// entry does not hold.
  static int _stagedBytes(Directory source, Set<String> keepInPlace) {
    var total = 0;
    try {
      for (final entity in source.listSync(followLinks: false)) {
        if (keepInPlace.contains(p.basename(entity.path))) continue;
        total += entity is Directory
            ? _directoryBytes(entity)
            : entity is File
            ? entity.statSync().size
            : 0;
      }
    } catch (error) {
      debugPrint('recycle: could not measure ${source.path}: $error');
    }
    return total;
  }

  static Map<String, Object?> _envelope({
    required String id,
    required RecycleEntryType type,
    required RecycleBodyKind bodyKind,
    required RecycleOrigin origin,
    required RecycleReason reason,
    required String key,
    required String title,
    required String? kindWire,
    required DateTime deletedAt,
    required int sizeBytes,
    required Map<String, List<Map<String, Object?>>>? tables,
    String? workspaceId,
    String? sessionId,
    String? relPath,
    int? mtimeMs,
    RecycleGroup? group,
    String? pluginVersion,
  }) => <String, Object?>{
    'v': 1,
    'type': type.wire,
    'body': bodyKind.wire,
    'origin': origin.wire,
    'reason': reason.wire,
    'key': key,
    'title': title.length > _titleMaxLength
        ? title.substring(0, _titleMaxLength)
        : title,
    if (kindWire != null) 'kindWire': kindWire,
    'deletedAtUs': deletedAt.microsecondsSinceEpoch,
    'sizeBytes': sizeBytes,
    if (workspaceId != null) 'workspaceId': workspaceId,
    if (sessionId != null) 'sessionId': sessionId,
    if (relPath != null) 'relPath': relPath,
    if (mtimeMs != null) 'mtimeMs': mtimeMs,
    if (pluginVersion != null) 'pluginVersion': pluginVersion,
    if (group != null)
      'group': <String, Object?>{
        'id': group.id,
        'label': group.label.length > _titleMaxLength
            ? group.label.substring(0, _titleMaxLength)
            : group.label,
      },
    if (tables != null) 'tables': tables,
  };

  static RecycleEntry _entry({
    required String id,
    required RecycleEntryType type,
    required RecycleBodyKind bodyKind,
    required RecycleOrigin origin,
    required RecycleReason reason,
    required String key,
    required String title,
    required String? kindWire,
    required DateTime deletedAt,
    required int sizeBytes,
    String? workspaceId,
    String? sessionId,
    String? relPath,
    int? mtimeMs,
    RecycleGroup? group,
    String? pluginVersion,
  }) => RecycleEntry(
    id: id,
    type: type,
    origin: origin,
    reason: reason,
    key: key,
    title: title,
    deletedAt: deletedAt,
    sizeBytes: sizeBytes,
    bodyKind: bodyKind,
    kindWire: kindWire,
    workspaceId: workspaceId,
    sessionId: sessionId,
    relPath: relPath,
    mtimeMs: mtimeMs,
    group: group,
    pluginVersion: pluginVersion,
  );

  /// Writes one entry directory atomically: the whole entry is built under a
  /// `.tmp-` name and renamed into place, so a reader never sees a half-written
  /// entry and a crash leaves only an orphan the next [evict] reclaims.
  ///
  /// [moveSource] is the file or the whole directory the entry preserves, and it
  /// is *moved* rather than copied. A failure after it was moved hands it back
  /// before the staging directory is discarded. That ordering is the whole
  /// contract of the return value: `false` means "not preserved", and the caller
  /// answers it by doing its own delete — so a bin that deleted the body on its
  /// way out would turn the caller's fallback into a no-op over data that is
  /// already gone.
  ///
  /// [keepInPlace] narrows a directory move to the child entries it does not
  /// name — a plugin's `data/`, its sync stash and its install record stay where
  /// they are — and every child that did move is handed back on failure, in
  /// reverse, for the same reason the whole directory is. It is empty for every
  /// other caller, whose body is the whole folder.
  Future<bool> _stage({
    required String id,
    required String entryJson,
    required String? bodyJson,
    required FileSystemEntity? moveSource,
    Set<String> keepInPlace = const <String>{},
  }) async {
    final root = await _directory();
    final staging = Directory(p.join(root.path, '$_stagingPrefix$id'));
    final bodyPath = p.join(
      staging.path,
      moveSource is Directory ? _bodyDirName : _fileBodyName,
    );
    // Each child (or the whole source) that moved, with where it landed, so the
    // failure path can put back exactly what it took.
    final moved = <({FileSystemEntity source, String target})>[];
    // Registered before the directory exists and cleared once it is renamed, so
    // a sweep running in between cannot mistake this write for a crash leftover.
    // Staging is concurrent by design — an assistant's cascade launches one
    // write per conversation and each write runs its own eviction — so without
    // this a sweep would reap the sibling writes in flight and lose entries the
    // bin was asked to keep.
    _stagingNames.add('$_stagingPrefix$id');
    try {
      await root.create(recursive: true);
      await staging.create();
      await File(
        p.join(staging.path, _entryFileName),
      ).writeAsString(entryJson, flush: true);
      if (bodyJson != null) {
        await File(
          p.join(staging.path, _bodyFileName),
        ).writeAsString(bodyJson, flush: true);
      }
      if (moveSource != null) {
        if (keepInPlace.isEmpty || moveSource is! Directory) {
          await _moveInto(moveSource, bodyPath);
          moved.add((source: moveSource, target: bodyPath));
        } else {
          await Directory(bodyPath).create();
          // Listed first: moving entries out while the platform's directory
          // iterator is still walking it is how a Windows move skips a file.
          final children = await moveSource.list(followLinks: false).toList();
          for (final child in children) {
            if (keepInPlace.contains(p.basename(child.path))) continue;
            final target = p.join(bodyPath, p.basename(child.path));
            await _moveInto(child, target);
            moved.add((source: child, target: target));
          }
          if (moved.isEmpty) {
            // Nothing here is code the entry could restore: the caller's own
            // delete is the right answer, and an empty entry would only be one
            // more thing to read.
            await _deleteQuietly(staging);
            return false;
          }
        }
      }
      await staging.rename(p.join(root.path, id));
      return true;
    } catch (error) {
      debugPrint('recycle: staging $id failed: $error');
      if (moved.isEmpty) {
        await _deleteQuietly(staging);
        return false;
      }
      var handedBack = true;
      for (final item in moved.reversed) {
        if (!await _putBack(await _entityAt(item.target), item.source)) {
          handedBack = false;
        }
      }
      if (handedBack) {
        await _deleteQuietly(staging);
      }
      // A failed put-back leaves the staging directory alone: the bytes are
      // still in it, and the next sweep is a later chance to *clean it up* (that
      // is all `evict` does with a `.tmp-` directory — reclaim the space). It is
      // not a second attempt at restoring the file; deleting it here, on this
      // path, as the side effect of a failure, is what must not happen.
      return false;
    } finally {
      _stagingNames.remove('$_stagingPrefix$id');
    }
  }

  /// The staged entity at [path] as the type it is, for a put-back.
  ///
  /// A rollback moves what it moved, and `_moveInto` decides whether a rename
  /// failure may fall back to a copy by looking at the entity's type — a
  /// directory and a symlink must not be handed back as a `File`.
  static Future<FileSystemEntity> _entityAt(String path) async =>
      switch (await FileSystemEntity.type(path, followLinks: false)) {
        FileSystemEntityType.directory => Directory(path),
        FileSystemEntityType.link => Link(path),
        _ => File(path),
      };

  /// Moves a staged body back to [target], reporting whether it landed there.
  static Future<bool> _putBack(
    FileSystemEntity staged,
    FileSystemEntity target,
  ) async {
    try {
      await _moveInto(staged, target.path);
      return true;
    } catch (error) {
      debugPrint(
        'recycle: could not hand ${target.path} back, left in '
        '${staged.path}: $error',
      );
      return false;
    }
  }

  /// Moves [source] into the bin, falling back to copy-then-delete when the two
  /// paths are on different volumes (a rename cannot cross one).
  ///
  /// A failed copy leaves the source untouched and the staging directory is
  /// discarded, so the caller's file is never lost by trying to preserve it. A
  /// directory gets no copy fallback: the bin and the skills root are both under
  /// the app data directory, so the rename cannot cross a volume, and a
  /// recursive copy here would be a second, unbounded implementation of the
  /// move for a case that cannot happen.
  static Future<void> _moveInto(FileSystemEntity source, String target) async {
    try {
      await source.rename(target);
      return;
    } on FileSystemException {
      // Different volume, or a platform that refuses the rename: copy instead.
      if (source is! File) rethrow;
    }
    await source.copy(target);
    await source.delete();
  }

  Future<Directory> _entryDirectory(String id) async {
    final root = await _directory();
    return Directory(p.join(root.path, id));
  }

  /// Every readable entry plus the directory names that are not one.
  ///
  /// Orphans are the `.tmp-` directories a crash left behind and directories
  /// whose `entry.json` is absent or no longer parses. Neither can be restored,
  /// so only [evict] removes them.
  ///
  /// A directory that exists but could not be *read* right now — a sharing
  /// violation, a file another process is holding — is deliberately neither: a
  /// failed read is not a verdict that the entry is unusable, and reaping it
  /// here would turn a transient lock into a permanent loss of the one copy the
  /// bin holds. It stays, and the next pass reads it.
  Future<({List<RecycleEntry> entries, List<String> orphans})> _scan() async {
    scanCount++;
    final root = await _directory();
    if (!await root.exists()) {
      return (entries: const <RecycleEntry>[], orphans: const <String>[]);
    }
    final entries = <RecycleEntry>[];
    final orphans = <String>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith(_stagingPrefix)) {
        // A write in this process still owns it: not an orphan, and not yet an
        // entry either.
        if (_stagingNames.contains(name)) continue;
        orphans.add(name);
        continue;
      }
      final file = File(p.join(entity.path, _entryFileName));
      final String raw;
      try {
        raw = await file.readAsString();
      } on PathNotFoundException {
        // Nothing readable there at all: the entry cannot be one.
        orphans.add(name);
        continue;
      } on FileSystemException catch (error) {
        debugPrint('recycle: entry $name could not be read: $error');
        continue;
      }
      final entry = RecycleEntry.fromJson(_tryDecode(raw), id: name);
      if (entry == null) {
        // Readable bytes that do not describe an entry: damaged, not locked.
        debugPrint('recycle: entry $name is damaged and will be reclaimed');
        orphans.add(name);
        continue;
      }
      entries.add(entry);
    }
    return (entries: entries, orphans: orphans);
  }

  static Object? _tryDecode(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _deleteQuietly(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } on PathNotFoundException {
      // Gone between the check and the delete: this is a sweep (an orphan, a
      // staging directory) racing the write that renamed it away, and "already
      // gone" is the end state the call wanted. Reporting it as a failure would
      // send someone hunting a non-bug.
    } catch (error) {
      debugPrint('recycle: deleting ${entity.path} failed: $error');
    }
  }
}
