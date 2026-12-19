import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../storage/private_file_modes.dart';
import 'sync_identity.dart';
import 'sync_models.dart';
import 'sync_transport.dart';

/// File-backed persistence for sync state, all under the app's `sync/`
/// directory (outside the backup face — peer state and checkpoints are
/// device-local by definition):
///
/// - `identity.json`          — owned by [SyncDeviceIdentity]
/// - `peers/<deviceId>.json`  — per-peer secret, display info, tailcat address
/// - `checkpoints/<deviceId>.json.gz` — per-peer checkpoint, including the
///   workspace file ledger the content plan reads (slice 18)
/// - `workspaces.json`        — which workspaces this device syncs files for
/// - `local-only.json`        — rows this device holds without offering them
/// - `epoch.json`             — this device's data epoch (see [readDataEpoch])
class SyncStore {
  SyncStore(this.root);

  final Directory root;

  Directory get _peersDir =>
      Directory('${root.path}${Platform.pathSeparator}peers');
  Directory get _checkpointsDir =>
      Directory('${root.path}${Platform.pathSeparator}checkpoints');

  /// Creates the tree this store owns and makes it private.
  ///
  /// Every path under [root] holds device-local state, and the peer records
  /// hold the bearer secret that authenticates the pairing: 0700 directories
  /// and 0600 files, on POSIX, with Windows inheriting the Application Support
  /// ACL (see [PrivateFileModes]).
  ///
  /// The repair is part of the start, not a one-off migration: a tree an
  /// earlier build wrote is 0755/0644, and those files stay readable until
  /// something rewrites them. One walk of this small tree is cheaper than that
  /// window, and it also covers the identity files this store does not own.
  ///
  /// The modes are best effort and the creation is not: a sync directory on a
  /// root-owned, CIFS or exFAT volume can refuse `chmod` while being perfectly
  /// writable, and a standing write that threw there would disable sync instead
  /// of narrowing one exposure. A directory that cannot be *created* still
  /// throws, because sync genuinely cannot work without it.
  Future<void> ensureDirectories() async {
    await PrivateFileModes.tryEnsurePrivateDirectory(root.path);
    await _peersDir.create(recursive: true);
    await _checkpointsDir.create(recursive: true);
    await _blobCacheDir.create(recursive: true);
    await _repairFileModes();
  }

  /// Makes every existing directory 0700 and every file 0600, best effort.
  ///
  /// A path that cannot be restricted — a read-only mount, a filesystem without
  /// POSIX modes, a file held open by another process — is logged at debug and
  /// left alone: refusing to start sync because a mode repair failed would
  /// trade a local-read exposure for a disabled feature.
  Future<void> _repairFileModes() async {
    try {
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is Directory) {
          await PrivateFileModes.tryRestrictDirectory(entity);
        } else if (entity is File) {
          await PrivateFileModes.tryRestrictFile(entity);
        }
      }
    } on FileSystemException catch (error) {
      debugPrint(
        'sync store: could not repair file modes: ${error.runtimeType}',
      );
    }
  }

  // ---- blob transfer scratch space ----

  Directory get _blobCacheDir =>
      Directory('${root.path}${Platform.pathSeparator}blob-cache');

  /// A fresh empty file for one incoming blob. The caller deletes it after
  /// applying (or failing); nothing here is durable state.
  Future<File> newBlobTempFile() async {
    await _blobCacheDir.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final file = File(
      '${_blobCacheDir.path}${Platform.pathSeparator}in-$stamp-$_tempCounter.bin',
    );
    _tempCounter++;
    return file;
  }

  static int _tempCounter = 0;

  /// Drops transfer scratch space left behind by a previous run.
  Future<void> clearBlobCache() async {
    if (!await _blobCacheDir.exists()) return;
    try {
      await _blobCacheDir.delete(recursive: true);
    } catch (error) {
      debugPrint('sync store: could not clear blob cache: $error');
    }
  }

  // ---- peers ----

  /// Every peer record on this device, ordered by display name.
  ///
  /// The listing is also the existence check: a peers directory that is gone
  /// (never created, cleared by the user, deleted by a test's teardown, or
  /// removed before the listing opens) is not an error. `list()` answers
  /// `PathNotFoundException` for it, and whatever this walk already read stays
  /// in the list. Letting the failure escape is what must not happen: the
  /// engine's own state callback refreshes this list, so a throw here surfaces
  /// as an *unhandled* async error, and it lands on whatever test (or frame)
  /// happens to be running when it does.
  ///
  /// There is deliberately no `exists()` pre-check: it would be a second read
  /// of a directory that can disappear before the listing opens, which is
  /// exactly the window this catches.
  Future<List<SyncPeerRecord>> listPeers() async {
    final records = <SyncPeerRecord>[];
    try {
      await for (final entity in _peersDir.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        try {
          final record = SyncPeerRecord.tryFromJson(
            jsonDecode(await entity.readAsString()) as Map<String, dynamic>,
          );
          if (record != null) {
            records.add(record);
          } else {
            debugPrint(
              'sync store: skipping a peer file this transport cannot reach',
            );
          }
        } catch (error) {
          debugPrint(
            'sync store: skipping an unreadable peer file: '
            '${error.runtimeType}',
          );
        }
      }
    } on FileSystemException catch (error) {
      debugPrint(
        'sync store: skipping the rest of a peer listing: '
        '${error.runtimeType}',
      );
    }
    records.sort((a, b) => a.displayName.compareTo(b.displayName));
    return records;
  }

  Future<SyncPeerRecord?> findPeer(String deviceId) => readPeer(deviceId);

  /// The one place a peer id becomes a path. A pairing answer is remote input,
  /// so an id that is not the 64-hex shape must never escape the peers
  /// directory — and a record whose id has another shape cannot be keyed in the
  /// first place.
  File _peerFile(String deviceId) {
    if (!isSyncDeviceId(deviceId)) {
      throw ArgumentError.value(deviceId, 'deviceId', 'not a sync device id');
    }
    return File('${_peersDir.path}${Platform.pathSeparator}$deviceId.json');
  }

  /// Reads one peer record. The file name *is* the deviceId, so this is a
  /// single-file read. It retries once: [savePeer] publishes through a rename,
  /// which on Windows needs the target removed first, so a reader can still
  /// catch the file mid-swap.
  ///
  /// An id that is not the record shape names no peer here. A lookup is how the
  /// server asks "is this caller paired?", and its answer for an unknown value
  /// is null, not an exception; the shape check also keeps `../` from becoming
  /// a read outside the peers directory.
  Future<SyncPeerRecord?> readPeer(String deviceId) async {
    if (!isSyncDeviceId(deviceId)) return null;
    final file = _peerFile(deviceId);
    for (var attempt = 0; attempt < 2; attempt++) {
      if (!await file.exists()) return null;
      try {
        final text = await file.readAsString();
        if (text.trim().isEmpty) {
          throw const FormatException('peer file is momentarily empty');
        }
        final record = SyncPeerRecord.tryFromJson(
          jsonDecode(text) as Map<String, dynamic>,
        );
        if (record == null) {
          // A record written before the tailcat takeover (or one this build
          // cannot reach) is treated as absent rather than read as a peer with
          // no address: the pairing has to be made again.
          debugPrint(
            'sync store: peer $deviceId has no usable tailcat address',
          );
          return null;
        }
        return record;
      } catch (error) {
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          continue;
        }
        debugPrint(
          'sync store: skipping an unreadable peer file: '
          '${error.runtimeType}',
        );
        return null;
      }
    }
    return null;
  }

  /// Writes one peer record whole — the record's *origin*: a pairing answer is
  /// where a record begins, and it replaces whatever was there.
  ///
  /// Every other writer merges through [mutatePeer] instead, so the fields it
  /// did not mean to touch are not overwritten from a copy it read earlier.
  ///
  /// It takes the record's place in the write chain like every other writer:
  /// "the record's origin" does not make it safe to run beside a session that is
  /// mutating that record — a pairing and a session for the same device are
  /// milliseconds apart exactly when a re-pair happens mid-sync, and the whole
  /// record this writes is one read earlier than the session's section. Both
  /// would then write the same temporary file, and the loser's rename is what
  /// Windows refuses (`PathAccessException`, errno 32), leaving the *old* secret
  /// on disk while memory holds the new one — the peer answers 401 after the
  /// next launch, and the panel still calls it paired.
  Future<void> savePeer(SyncPeerRecord peer) {
    return _serializePeerWrite(peer.deviceId, () => _writePeerWhole(peer));
  }

  /// One pending write per peer record, whatever its kind: a [savePeer], a
  /// [mutatePeer] section or a [deletePeer]. Also what makes [_writeAtomic]'s
  /// single temporary path safe — two writers of one record never overlap.
  final Map<String, Future<void>> _peerWrites = {};

  /// Runs [body] after every earlier write of the same record, and keeps the
  /// chain alive across a failure: one throw must not cancel every later write.
  Future<T> _serializePeerWrite<T>(String deviceId, Future<T> Function() body) {
    final previous = _peerWrites[deviceId] ?? Future<void>.value();
    final write = previous.then((_) => body());
    _peerWrites[deviceId] = write.then((_) {}, onError: (_) {});
    return write;
  }

  /// The record write itself, without taking the chain — so [mutatePeer] can
  /// call it from inside its own section rather than deadlocking on it.
  Future<void> _writePeerWhole(SyncPeerRecord peer) async {
    final file = _peerFile(peer.deviceId);
    await _writeAtomic(file, utf8.encode(jsonEncode(peer.toJson())));
  }

  /// Serialized read-modify-write of one peer record, and the **only** merge
  /// path: a whole-record write from a copy read earlier is how a session's own
  /// outcome was lost.
  ///
  /// The record is read *inside* the section, so a mutation applies to what is on
  /// disk now. A session holds its peer object for its whole length, while every
  /// mid-session state change makes the provider re-read the list from disk — so
  /// the post-session probe write used to save a *pre-session* snapshot of the
  /// record over the `lastSyncedAt`/`lastReport`/promoted endpoint the session
  /// had just written, and the card came back saying "Never synced".
  ///
  /// [mutate] returns whether anything changed; nothing is written when it
  /// returns false, so a no-op does not rewrite the file nor the "last measured"
  /// stamps it did not touch. It runs synchronously, so the section never spans
  /// an await and two mutations cannot interleave inside it.
  ///
  /// Returns the record as written, or null when this device holds none for
  /// [deviceId] — an absent record is not created here (see [savePeer]).
  Future<SyncPeerRecord?> mutatePeer(
    String deviceId,
    bool Function(SyncPeerRecord peer) mutate,
  ) {
    return _serializePeerWrite(deviceId, () async {
      final peer = await readPeer(deviceId);
      if (peer == null) return null;
      if (!mutate(peer)) return peer;
      // The write itself, not [savePeer]: that would queue behind this section
      // and wait for a chain link that only completes when this returns.
      await _writePeerWhole(peer);
      return peer;
    });
  }

  /// Writes through a temporary file in the same directory, so a concurrent
  /// reader sees either the previous contents or the complete new ones — never
  /// the empty file a truncating write exposes.
  ///
  /// This is the store's **one** write primitive: the peer records, the
  /// checkpoints, the epoch and the two preference files all reach it, so the
  /// guarantees below are stated once. It also creates the directory the file
  /// lives in. Each writer used to create it first, and that was a second read
  /// of a path that can disappear before the write — the exact window the
  /// dropped-write rule covers — plus a failure of its own. A directory that is
  /// gone when the write runs is not brought back here; see below.
  ///
  /// A path that disappeared under the write is **dropped, not thrown**. The
  /// temporary file or the directory holding it can be gone by the time the
  /// rename runs (a test's teardown deleting its temporary tree, a user
  /// clearing the app data directory, a cleanup job). The rename then answers
  /// [PathNotFoundException] — the SDK's own mapping of ENOENT on POSIX and
  /// ERROR_FILE_NOT_FOUND / ERROR_PATH_NOT_FOUND on Windows — and no retry can
  /// make the path reappear. Something on the engine side eventually does this
  /// write from a fire-and-forget tail (`SyncEngine._endBeat` → the cancelled
  /// session's report), where a throw becomes an *unhandled* async error
  /// reported against whatever frame or test runs next; that is the CI failure
  /// this rule exists for. One debug line is the record of the drop.
  ///
  /// The catch is exactly [PathNotFoundException], never [FileSystemException]
  /// at large: a real write failure still reaches the caller, which is the only
  /// place that knows what it means. A permission or share refusal arrives as
  /// [PathAccessException] (EACCES / EPERM / Windows errno 32) and a full disk
  /// as a plain [FileSystemException] (ENOSPC); both rethrow out of here
  /// untouched, so a disk that fills up is not mistaken for a directory the
  /// user cleared.
  Future<void> _writeAtomic(File file, List<int> bytes) async {
    final temp = File('${file.path}.tmp');
    try {
      await file.parent.create(recursive: true);
      await temp.writeAsBytes(bytes, flush: true);
      // Before the rename, never after: the record's final name must not exist
      // at the mode a plain write leaves. Best effort, deliberately: a volume
      // that refuses chmod (a root-owned tree, CIFS, exFAT) must still get its
      // peer record and checkpoint written, or one narrowed exposure would
      // become a sync that cannot keep state at all. A write whose tree vanished
      // under it is still the dropped write below — the refusal is logged and
      // the rename then answers [PathNotFoundException].
      await PrivateFileModes.tryRestrictFile(temp);
      try {
        await temp.rename(file.path);
      } on PathNotFoundException {
        // The temporary file (or the directory holding it) is already gone;
        // the Windows retry below exists for a *target* that exists, and
        // re-running the rename can only throw this same exception again.
        rethrow;
      } on FileSystemException {
        // Windows refuses to rename onto an existing file, hence the removal.
        await _deleteWithSharingRetry(file);
        await temp.rename(file.path);
      }
    } on PathNotFoundException catch (error) {
      debugPrint(
        'sync store: dropped a write whose path is gone: ${error.path}',
      );
    }
  }

  /// Waits out a Windows reader holding [file] instead of failing the remove.
  ///
  /// Windows refuses to delete a file another handle has open
  /// (`PathAccessException`, errno 32 `ERROR_SHARING_VIOLATION`, or 33
  /// `ERROR_LOCK_VIOLATION`), and a rename onto a reader-held target first
  /// answers errno 5 and then hits the same removal refusal. The per-peer
  /// chain orders writers, not readers: a panel refresh or a probe finishing
  /// its read can legitimately hold the record while a revocation deletes it.
  ///
  /// Only the sharing refusal retries, and the wait is bounded; another
  /// failure reaches the caller immediately. A missing path is not an error —
  /// absence is what the caller asked for.
  static const _sharingWaitsMs = [50, 100, 200, 400, 800, 1600, 3200, 6400];

  static Future<void> _deleteWithSharingRetry(File file) async {
    for (var attempt = 0; ; attempt++) {
      try {
        await file.delete();
        return;
      } on PathNotFoundException {
        return;
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        final retryable = Platform.isWindows && (code == 32 || code == 33);
        if (!retryable || attempt >= _sharingWaitsMs.length) rethrow;
        await Future<void>.delayed(
          Duration(milliseconds: _sharingWaitsMs[attempt]),
        );
      }
    }
  }

  /// Forgets one peer entirely — its record and its checkpoint.
  ///
  /// In the record's chain: a revocation that lands beside a session writing
  /// that record used to leave the file behind (delete then re-create), which is
  /// a peer the panel no longer lists and the store still authenticates.
  ///
  /// The two removals wait out a reader holding either file (see
  /// [_deleteWithSharingRetry]): the chain orders writers, and a reader is not
  /// one.
  Future<void> deletePeer(String deviceId) {
    return _serializePeerWrite(deviceId, () async {
      await _deleteWithSharingRetry(_peerFile(deviceId));
      await _deleteWithSharingRetry(_checkpointFile(deviceId));
    });
  }

  // ---- checkpoints ----

  Future<SyncCheckpoint> loadCheckpoint(String deviceId) async {
    final file = _checkpointFile(deviceId);
    if (!await file.exists()) return SyncCheckpoint.empty;
    try {
      final decoded = gzip.decode(await file.readAsBytes());
      return SyncCheckpoint.fromJson(
        jsonDecode(utf8.decode(decoded)) as Map<String, dynamic>,
      );
    } catch (error) {
      debugPrint('sync store: unreadable checkpoint for $deviceId: $error');
      return SyncCheckpoint.empty;
    }
  }

  /// The pair a sync session plans from, read in the one order that keeps
  /// [saveCheckpointUnlessReplaced] honest.
  ///
  /// The epoch is read **before** the checkpoint, and the order is the guard. A
  /// replacement sweeps the checkpoints and then bumps the epoch
  /// ([resetForBulkReplacement]); a session that reads the other way round —
  /// checkpoint first, epoch second — holds pre-reset entries and the post-reset
  /// epoch whenever a whole replacement fits between its two reads. The closing
  /// save then compares equal, writes the dropped entries back, and one session
  /// later the peer deletes rows nobody deleted.
  ///
  /// Read this way the window closes from both ends: a replacement that starts
  /// after the epoch read bumps the epoch again before the save, which then
  /// skips; one that finished before it is already in the checkpoint this reads
  /// next. Callers get one method instead of two files to read in the right
  /// order, because the wrong order fails silently.
  Future<({SyncCheckpoint previous, int epoch})> loadSession(
    String deviceId,
  ) async {
    final epoch = await readDataEpoch();
    return (previous: await loadCheckpoint(deviceId), epoch: epoch);
  }

  Future<void> saveCheckpoint(String deviceId, SyncCheckpoint checkpoint) =>
      _writeCheckpoint(deviceId, checkpoint);

  /// [saveCheckpoint], unless a bulk replacement landed since [epochAtHello].
  ///
  /// A replacement bumps the data epoch at the same moment it rewrites the
  /// checkpoints, so a different epoch means the file was reset *after* this
  /// session read its `previous`: saving now would put the replaced rows back,
  /// and one session later the peer would be told to delete rows nobody deleted —
  /// the hazard the reset exists to prevent. Nothing is written then; the next
  /// session plans from the checkpoint the replacement left, which costs one
  /// re-scan and never loses a row.
  ///
  /// The alternative — a lock held across the session — would make a restore wait
  /// on a network round trip, and this is the same guarantee without one.
  Future<void> saveCheckpointUnlessReplaced(
    String deviceId, {
    required int epochAtHello,
    required SyncCheckpoint checkpoint,
  }) async {
    if (await readDataEpoch() != epochAtHello) {
      debugPrint(
        'sync store: kept the reset checkpoint for $deviceId: a bulk replacement '
        'landed while the session was running',
      );
      return;
    }
    await _writeCheckpoint(deviceId, checkpoint);
  }

  /// The one writer, so "who may write this file" is decided in this class only.
  Future<void> _writeCheckpoint(
    String deviceId,
    SyncCheckpoint checkpoint,
  ) async {
    final bytes = gzip.encode(utf8.encode(jsonEncode(checkpoint.toJson())));
    await _writeAtomic(_checkpointFile(deviceId), bytes);
  }

  File _checkpointFile(String deviceId) =>
      File('${_checkpointsDir.path}${Platform.pathSeparator}$deviceId.json.gz');

  // ---- data epoch ----

  /// This device's data epoch: a counter bumped whenever the local database is
  /// bulk-replaced outside the sync write path — a backup restore, an overwrite
  /// import. The checkpoint's whole premise is that "the peer lacks a row"
  /// means "the peer deleted it"; a bulk replacement breaks exactly that
  /// premise, because every row it dropped is an absence that was never a
  /// deletion, and the peer would delete its own copies to match. Advertising
  /// the epoch in the hello lets the peer see the replacement and re-converge
  /// from "nothing shared" instead, while a device that merely lost an
  /// unconfirmed transfer (no checkpoint entry, no epoch change) still reads as
  /// "never delivered".
  Future<int> readDataEpoch() async {
    final file = _epochFile;
    if (!await file.exists()) return 0;
    try {
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return (json['epoch'] as num?)?.toInt() ?? 0;
    } catch (error) {
      debugPrint('sync store: unreadable data epoch: $error');
      return 0;
    }
  }

  Future<void> writeDataEpoch(int epoch) async {
    await _writeAtomic(_epochFile, utf8.encode(jsonEncode({'epoch': epoch})));
  }

  /// Drops every per-peer checkpoint — what a bulk replacement owes this
  /// device's own bookkeeping. Entries describe state the peer demonstrably
  /// held; after a replacement they describe a history this device no longer
  /// has.
  Future<void> resetCheckpoints() async {
    if (!await _checkpointsDir.exists()) return;
    try {
      await _checkpointsDir.delete(recursive: true);
    } catch (error) {
      debugPrint('sync store: could not reset checkpoints: $error');
    }
  }

  /// The bulk-replacement hook, callable where no engine exists yet: the
  /// restore cutover runs at startup, before any provider is built. Resets the
  /// checkpoints and bumps the epoch so paired devices re-converge from
  /// "nothing shared" rather than reading the lost rows as deletions. Idempotent
  /// enough to repeat after an interrupted cutover: a second bump only makes
  /// the next session re-converge once more.
  static Future<void> resetForBulkReplacement(Directory root) async {
    final store = SyncStore(root);
    await store.resetCheckpoints();
    await store.writeDataEpoch(await store.readDataEpoch() + 1);
  }

  /// The same hook for a replacement that only replaces *rows*.
  ///
  /// A settings-only overwrite replaces the business row face and the
  /// directories anchored on it — skills, workspaces — and touches no
  /// conversation at all. So the row entries describe rows this device no longer
  /// has and must go, while the conversation entries describe conversations
  /// nobody replaced and must stay.
  ///
  /// The second half is not bookkeeping. A conversation this device deleted but
  /// has not announced is *derived* from its own checkpoint entry
  /// (`SyncEngine._deletionsToAnnounce` walks `checkpoint.conversations`), so
  /// dropping the entry drops the announcement, and the next session reads the
  /// peer's copy as the only one left and downloads the deleted chat back.
  /// Deleting a chat and then restoring a settings-only backup would therefore
  /// resurrect it on the next round.
  ///
  /// [resetForBulkReplacement] has no such half to protect: a replaced database
  /// replaces the conversations too, which is why these are two hooks rather
  /// than one switch. A caller that restored chats owes that hook, not this one
  /// — [DataSync] decides which, in one place.
  static Future<void> resetRowFaceForBulkReplacement(Directory root) async {
    final store = SyncStore(root);
    await store._dropRowEntriesKeepingConversations();
    await store.writeDataEpoch(await store.readDataEpoch() + 1);
  }

  /// Clears every per-peer checkpoint's row half, in place.
  ///
  /// Rewritten one file at a time rather than deleted, so each entry that
  /// survives keeps its own identity: the peer's epoch, the conversations, the
  /// blobs still owed, and the *conversations* this device could not apply last
  /// session. `unappliedBusiness` goes with the row entries it belongs to.
  Future<void> _dropRowEntriesKeepingConversations() async {
    if (!await _checkpointsDir.exists()) return;
    final List<FileSystemEntity> files;
    try {
      files = await _checkpointsDir.list().toList();
    } catch (error) {
      debugPrint('sync store: could not list checkpoints: $error');
      return;
    }
    for (final file in files) {
      if (file is! File) continue;
      final deviceId = _checkpointDeviceId(file);
      if (deviceId == null) continue;
      final previous = await loadCheckpoint(deviceId);
      try {
        await saveCheckpoint(
          deviceId,
          SyncCheckpoint(
            previous.conversations,
            pendingBlobs: previous.pendingBlobs,
            unappliedConversations: previous.unappliedConversations,
            peerEpoch: previous.peerEpoch,
          ),
        );
      } catch (error) {
        debugPrint(
          'sync store: could not clear the row entries of $deviceId: $error',
        );
      }
    }
  }

  /// The device id a checkpoint file names, or null for anything else in the
  /// directory.
  static String? _checkpointDeviceId(File file) {
    const suffix = '.json.gz';
    final name = file.uri.pathSegments.last;
    if (!name.endsWith(suffix)) return null;
    final deviceId = name.substring(0, name.length - suffix.length);
    return deviceId.isEmpty ? null : deviceId;
  }

  File get _epochFile =>
      File('${root.path}${Platform.pathSeparator}epoch.json');

  // ---- workspace content toggles ----

  /// The workspaces this device does **not** sync files for (ADR-0003 slice
  /// 18), by id.
  ///
  /// Stored as the disabled set rather than as a full map of choices so that
  /// "on" is the absence of an entry: a workspace the user just created syncs
  /// without anything having to write a preference for it, which is the
  /// default the feature promises. Device-local by definition — it says what
  /// *this* machine is willing to upload, so it rides neither the sync wire nor
  /// a backup.
  ///
  /// A file this device cannot read is read as "nothing disabled": the switch
  /// is a convenience, and refusing to sync anything because a preferences file
  /// was truncated would be the worse failure.
  Future<Set<String>> readWorkspaceContentDisabled() async {
    final file = _workspaceSettingsFile;
    if (!await file.exists()) return const {};
    try {
      final json = jsonDecode(await file.readAsString());
      if (json is! Map) return const {};
      final raw = json['disabled'];
      if (raw is! List) return const {};
      return {
        for (final id in raw)
          if (id is String && id.isNotEmpty) id,
      };
    } catch (error) {
      debugPrint('sync store: unreadable workspace settings: $error');
      return const {};
    }
  }

  /// Reads, edits and writes the disabled set as one indivisible step, and
  /// reports whether [mutate] changed anything.
  ///
  /// The *only* way a caller may change one workspace's choice. The set lives in
  /// a single file whose value is the whole answer, so a read-modify-write that
  /// two callers perform concurrently loses one of them: in a single isolate
  /// both reads complete before either write, and the last writer's set is
  /// simply missing the other's id — a switch that flips back on its own the
  /// next time the file is read, with nothing in the logs to say why.
  ///
  /// [mutate] returns whether it changed the set; false means nothing is
  /// written and the file is left exactly as it was.
  Future<bool> mutateWorkspaceContentDisabled(
    bool Function(Set<String> current) mutate,
  ) => _serializeWorkspaceSettings(() async {
    final current = {...await readWorkspaceContentDisabled()};
    if (!mutate(current)) return false;
    await _writeWorkspaceDisabledNow(current);
    return true;
  });

  /// The write itself, without the queue: only the serialized callers above may
  /// use it, or the serialization they exist for is re-entered.
  Future<void> _writeWorkspaceDisabledNow(Set<String> workspaceIds) async {
    final ids = workspaceIds.where((id) => id.isNotEmpty).toList()..sort();
    await _writeAtomic(
      _workspaceSettingsFile,
      utf8.encode(jsonEncode({'disabled': ids})),
    );
  }

  /// Chains [action] behind every earlier workspace-settings write.
  ///
  /// The tail of the chain swallows errors so one failed write cannot wedge
  /// every later toggle; the caller still sees its own failure through the
  /// future this returns.
  Future<T> _serializeWorkspaceSettings<T>(Future<T> Function() action) {
    final result = _workspaceSettingsQueue.then((_) => action());
    _workspaceSettingsQueue = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _workspaceSettingsQueue = Future<void>.value();

  File get _workspaceSettingsFile =>
      File('${root.path}${Platform.pathSeparator}workspaces.json');

  // ---- rows this device keeps to itself ----

  /// The business keys (`syncBusinessKey`) this device holds but does not offer
  /// to a peer.
  ///
  /// The third device-local fact beside the peer records and the workspace
  /// toggles: a row the user decided belongs to this machine — an MCP server
  /// whose stdio command only exists here — is *withheld* rather than deleted.
  /// Withholding is a state the peer has to be told about, because the plan
  /// reads "missing from the peer's manifest" as "the peer deleted it": that is
  /// what [SyncHello.localOnly] announces, and it is the whole reason this set
  /// is not simply a filter on the way out.
  ///
  /// A key naming a row that no longer exists is **kept, not swept**: the row
  /// may come back from the recycle bin, and a server deleted and then restored
  /// has to come back still withheld. Nothing reads a key that names no row, so
  /// a leftover costs one string in this file and never a decision.
  ///
  /// An unreadable file reads as "nothing withheld", the same reading the
  /// workspace toggles take: refusing to sync *anything* because a preferences
  /// file was truncated would be the worse failure. The `exists()` probe is
  /// inside the try for the same reason — a permissions error can throw there,
  /// and a hello must not fail because one file could not be looked at.
  Future<Set<String>> readLocalOnlyKeys() async {
    final file = _localOnlyFile;
    try {
      if (!await file.exists()) return const {};
      final json = jsonDecode(await file.readAsString());
      if (json is! Map) return const {};
      final raw = json['keys'];
      if (raw is! List) return const {};
      return {
        for (final key in raw)
          if (key is String && key.isNotEmpty) key,
      };
    } catch (error) {
      debugPrint('sync store: unreadable local-only keys: $error');
      return const {};
    }
  }

  /// Reads, edits and writes the set as one indivisible step, and reports
  /// whether [mutate] changed anything.
  ///
  /// The only way a caller may change one row's choice, for the reason
  /// [mutateWorkspaceContentDisabled] exists: the whole answer lives in one
  /// file, so two concurrent read-modify-writes lose one of them — and the
  /// loss here is a server that quietly starts syncing again on the next read,
  /// which is the exact defect the switch was added to fix.
  Future<bool> mutateLocalOnlyKeys(bool Function(Set<String> current) mutate) =>
      _serializeLocalOnly(() async {
        final current = {...await readLocalOnlyKeys()};
        if (!mutate(current)) return false;
        await _writeLocalOnlyNow(current);
        return true;
      });

  Future<void> _writeLocalOnlyNow(Set<String> keys) async {
    final sorted = keys.where((key) => key.isNotEmpty).toList()..sort();
    await _writeAtomic(
      _localOnlyFile,
      utf8.encode(jsonEncode({'keys': sorted})),
    );
  }

  /// Chains [action] behind every earlier write of this file. The tail swallows
  /// errors so one failed write cannot wedge every later toggle; the caller
  /// still sees its own failure through the future this returns.
  Future<T> _serializeLocalOnly<T>(Future<T> Function() action) {
    final result = _localOnlyQueue.then((_) => action());
    _localOnlyQueue = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _localOnlyQueue = Future<void>.value();

  File get _localOnlyFile =>
      File('${root.path}${Platform.pathSeparator}local-only.json');
}

/// One paired device: everything sync needs to reach it, prove the pairing and
/// draw its card.
///
/// The device is identified by [deviceId], which is what peer records,
/// checkpoints, manifests and the merge tie-break key on. The connection is a
/// single tailcat [address]: one address per device is the whole memory now —
/// the LAN (device, network) endpoint set and its management UI were deleted
/// with that transport (ADR-0022). The address is a capability, so it is never
/// logged, shown on the card or put into a report; only the pairing dialog
/// reveals it.
///
/// The record deliberately stores no path or latency. Those are live facts the
/// presence probe measures each tick and the provider hands to the card; a
/// stored figure would age into a lie the card cannot tell apart from a fresh
/// one.
class SyncPeerRecord {
  final String deviceId;

  /// The per-peer secret minted at pairing. Every `/sync/*` request presents
  /// it; a re-pair rotates it.
  final String secret;

  /// The tailcat address text of the peer. Secret.
  final String address;

  /// The name the peer reported for itself.
  String name;

  /// The name this device's user gave it, or null when [name] is its title.
  String? customName;

  final String platform;

  /// When a session last succeeded in either direction.
  DateTime? lastSyncedAt;

  SyncPeerReport? lastReport;

  SyncPeerRecord({
    required this.deviceId,
    required this.secret,
    required this.address,
    required this.name,
    this.customName,
    required this.platform,
    this.lastSyncedAt,
    this.lastReport,
  });

  String get displayName {
    final custom = customName?.trim();
    return custom == null || custom.isEmpty ? name : custom;
  }

  /// Whether [value] is this peer's address, for the places that must compare
  /// one without putting it into a message.
  bool hasAddress(String value) => address == value;

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'secret': secret,
    'address': address,
    'name': name,
    if (customName != null) 'customName': customName,
    'platform': platform,
    if (lastSyncedAt != null)
      'lastSyncedAtMs': lastSyncedAt!.millisecondsSinceEpoch,
    if (lastReport != null) 'lastReport': lastReport!.toJson(),
  };

  /// Reads a record. A file written before the tailcat takeover has no
  /// [address] — it described a pairing — and is refused by returning null:
  /// every peer must re-pair, and a record this device cannot reach must not sit
  /// on the panel looking paired.
  static SyncPeerRecord? tryFromJson(Map<String, dynamic> json) {
    final deviceId = json['deviceId'];
    final secret = json['secret'];
    final address = json['address'];
    if (deviceId is! String ||
        !_deviceIdPattern.hasMatch(deviceId) ||
        secret is! String ||
        secret.isEmpty ||
        address is! String ||
        !looksLikeTailcatAddress(address) ||
        !_addressIsExactTailcatAddress(address)) {
      return null;
    }
    final lastSyncedMs = json['lastSyncedAtMs'] as num?;
    final report = json['lastReport'];
    return SyncPeerRecord(
      deviceId: deviceId,
      secret: secret,
      address: address,
      name: (json['name'] as String?) ?? deviceId.substring(0, 8),
      customName: ((json['customName'] as String?) ?? '').trim().isEmpty
          ? null
          : (json['customName'] as String).trim(),
      platform: (json['platform'] as String?) ?? '',
      lastSyncedAt: lastSyncedMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastSyncedMs.toInt()),
      lastReport: report is Map
          ? SyncPeerReport.fromJson(report.cast<String, dynamic>())
          : null,
    );
  }

  static final RegExp _deviceIdPattern = RegExp(r'^[0-9a-f]{64}$');

  /// The stored address must be exactly the normalized form: two spellings of
  /// one address would create two records' worth of confusion about which one
  /// is being dialed.
  static bool _addressIsExactTailcatAddress(String value) =>
      value == normalizeTailcatAddress(value) && looksLikeTailcatAddress(value);
}
