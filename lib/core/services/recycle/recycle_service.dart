import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../database/app_database.dart';
import '../../database/business_data.dart';
import '../../database/chat_database_repository.dart';
import '../../database/composer_draft_store.dart';
import '../../database/conversation_owned_kinds.dart';
import '../../database/schema_columns.dart';
import '../../models/conversation.dart';
import '../../../utils/app_directories.dart';
import '../../../utils/workspace_paths.dart';
import '../plugins/plugin_install_record.dart';
import '../plugins/plugin_folder_policy.dart';
import '../skills/skill_body_policy.dart';
import '../sync/sync_family_registry.dart';
import '../sync/sync_merge.dart';
import 'recycle_store.dart';

export 'recycle_store.dart';

/// What happened to one restore attempt.
enum RecycleRestoreOutcome {
  /// The rows are back, and the entries that staged them are retired.
  restored,

  /// The entry's identity is present again, so a restore would have to replace
  /// whatever is there now rather than bring something back. For a conversation
  /// that would either merge two histories or overwrite one; for a business row
  /// or a preference the live row is not the version this entry lost to; for a
  /// workspace file the path is occupied. Nothing is written.
  skippedExisting,

  /// The staged body is gone or no longer parses.
  unreadable,

  /// A workspace file whose workspace is gone, so there is no folder to put it
  /// back into. Refused rather than recreated: a directory no `workspace_rows`
  /// row describes is one the app never lists and the next sync round removes
  /// as an orphan, so recreating it would only lose the file a second time.
  workspaceGone,

  /// A conversation document whose conversation is gone — or a conversation
  /// output whose conversation is. A document is keyed by the conversation's id
  /// and `extension_entity_rows` has no foreign key to `conversation_rows`, so
  /// writing one back after the delete would leave a row no screen can reach —
  /// the state [conversationDeletedKinds] exists to prevent. An output's folder
  /// is described by that row too, and a directory no row lists is one nothing
  /// opens. The entry is kept rather than consumed: restoring the conversation
  /// brings its documents with it, and this entry is restorable again after.
  conversationGone,

  /// This build cannot restore that kind of entry.
  unsupported,

  /// The entry is a plugin's code folder, and a restore would put code back
  /// that runs with the capabilities its manifest declares. Restoring one goes
  /// through the plugin consent card, and a caller that has not shown it gets
  /// this instead of an unreviewed, enabled plugin.
  consentRequired,

  /// The write itself failed; the entry is untouched and can be retried.
  failed,
}

/// What a delete's transaction captured, for
/// [RecycleService.stageCapturedConversation]: the subtree still encoded, plus
/// the two facts the caller decided rather than read.
///
/// A record instead of six parameters, and no store type in it: the capture
/// crosses the transaction boundary, so what travels has to be inert.
typedef RecycleConversationCapture = ({
  String id,
  String subtree,
  RecycleOrigin origin,
  RecycleGroup? group,
});

/// What one per-type restore did, and the entry it staged as a *result*.
///
/// [keepEntryId] is the version a restore displaced: an `overwritten` row the
/// restore put back replaces the live row, and the live row goes into the bin so
/// the act stays reversible. It is the one entry the retire step must not delete
/// — the restore produced it, it is not one of the entries the restore retired.
typedef _RestoreResult = ({RecycleRestoreOutcome outcome, String? keepEntryId});

/// The recycle bin's one policy point: what gets staged, and what a restore
/// writes back.
///
/// It exists so the two halves of the feature cannot drift: a staged
/// conversation is read from exactly the tables a restore writes to, and a
/// staged row keeps the clock a restore has to reason about. Callers on the
/// deletion and merge paths only stage; the bin page only lists and restores.
///
/// Every staging call is best effort by contract. A bin that cannot be written
/// logs and returns: it is a safety net under a delete the user asked for, not
/// a condition of it.
final class RecycleService {
  RecycleService(
    this._database, {
    RecycleStore? store,
    Future<Directory> Function(String workspaceId)? workspaceRoot,
    Future<Directory> Function()? skillsRoot,
    Future<Directory> Function()? pluginsRoot,
    Future<Directory> Function(String sessionId)? sessionOutputsRoot,
  }) : _store = store ?? RecycleStore(),
       // ignore: prefer_initializing_formals
       _workspaceRoot = workspaceRoot,
       // ignore: prefer_initializing_formals
       _skillsRoot = skillsRoot,
       // ignore: prefer_initializing_formals
       _pluginsRoot = pluginsRoot,
       _sessionOutputsRoot =
           sessionOutputsRoot ?? AppDirectories.sessionOutputsDir;

  /// Where one managed workspace's files live, or null when this build has no
  /// workspace content plane wired.
  ///
  /// Injected for the reason the sync side injects it — a test hosts both peers
  /// in one process — and so this service never learns how the app lays its data
  /// directory out. Null makes a file restore [unsupported] rather than guessing
  /// a path.
  final Future<Directory> Function(String workspaceId)? _workspaceRoot;

  /// Where the skill bodies live (`<appData>/skills`), or null when this build
  /// has no skill plane wired.
  ///
  /// Injected for the same two reasons as [_workspaceRoot]. Null makes a body
  /// staging return null (the caller falls back to its own delete) and a body
  /// restore [unsupported], rather than guessing a path.
  final Future<Directory> Function()? _skillsRoot;

  /// Where the installed plugin folders live (`<appData>/plugins`), or null when
  /// this build has no plugin plane wired.
  ///
  /// Injected for the same reasons as [_skillsRoot]. Only a restore needs it —
  /// staging is handed the folder it preserves — and a null resolver makes that
  /// restore [RecycleRestoreOutcome.unsupported] rather than guessing a path.
  final Future<Directory> Function()? _pluginsRoot;

  /// Where one file session's outputs live,
  /// `<appData>/sessions/<sessionId>/outputs`.
  ///
  /// Injected for the same reason as [_workspaceRoot] and [_skillsRoot] — a test
  /// hosts a sessions tree of its own — and defaulted to the app's own layout
  /// because outputs always exist for a conversation that does: unlike the two
  /// above there is no build without this plane.
  final Future<Directory> Function(String sessionId) _sessionOutputsRoot;

  /// Tables a conversation snapshot recovers, each with the column that ties its
  /// rows to the conversation — and, for a table that hosts more than one kind
  /// of row, the kinds that pick out this conversation's own.
  ///
  /// This list is the whole of a conversation snapshot: a table that is not here
  /// is not recovered. Its extension kinds are the conversation's documents plus
  /// its unsent draft ([conversationCapturedKinds]); the conversation's delete
  /// removes the documents plus the one kind this list leaves out on purpose
  /// ([conversationDeletedKinds], [conversationUnrecoverableKinds]). The three
  /// sets derive from the sync registration, so the two exceptions are named
  /// there rather than being a difference nobody wrote down: the draft has its
  /// own delete path (its row is composer state, not part of the conversation),
  /// and a compression task is a stream that is happening now, not history a user
  /// could want back — the same line ADR-0016 draws for `generation_run_rows`.
  static final List<({String table, String column, Set<String>? kinds})>
  _conversationTables = [
    (table: 'conversation_rows', column: 'id', kinds: null),
    (
      table: 'conversation_mcp_server_rows',
      column: 'conversation_id',
      kinds: null,
    ),
    (table: 'message_rows', column: 'conversation_id', kinds: null),
    (table: 'message_part_rows', column: 'conversation_id', kinds: null),
    (table: 'provider_artifact_rows', column: 'conversation_id', kinds: null),
    (table: 'message_prompt_rows', column: 'conversation_id', kinds: null),
    (table: 'message_asset_rows', column: 'conversation_id', kinds: null),
    (
      table: 'extension_entity_rows',
      column: 'id',
      kinds: conversationCapturedKinds,
    ),
  ];

  final AppDatabase _database;
  final RecycleStore _store;
  final Set<Future<void>> _pending = <Future<void>>{};

  /// Reads the whole subtree of a conversation that is about to be deleted,
  /// still encoded, for [stageCapturedConversation].
  ///
  /// Called from inside the delete's transaction, before the row goes, so what
  /// is captured is what the cascade is about to remove — that is the whole
  /// reason the query cannot be moved out. It is also the *only* part that has
  /// to be there: this method awaits one statement and returns a string, and the
  /// caller stages it after the transaction returns. Decoding its JSON into row
  /// maps and encoding the bin entry are work proportional to the conversation
  /// (measured at ~11 ms/MB), so neither belongs on a path the user is waiting
  /// on with a write transaction open.
  ///
  /// Null when the id owns no conversation row: there is nothing to preserve.
  Future<RecycleConversationCapture?> captureConversationDeletion(
    String conversationId, {
    required RecycleOrigin origin,
    RecycleGroup? group,
  }) async {
    if (conversationId.isEmpty) return null;
    try {
      final subtree = await _readConversationSubtree(conversationId);
      if (subtree == null) return null;
      return (
        id: conversationId,
        subtree: subtree,
        origin: origin,
        group: group,
      );
    } catch (error) {
      debugPrint(
        'recycle: capturing conversation $conversationId failed: $error',
      );
      return null;
    }
  }

  /// Stages a capture [captureConversationDeletion] took inside the delete's
  /// transaction.
  ///
  /// The caller runs this *after* that transaction has committed, and the write
  /// is [detached][_detach] on top of that, so neither the decode nor the
  /// encode nor the filesystem is on the delete's path. The pair is one
  /// operation in two halves; the delete funnel
  /// (`ChatDatabaseRepository.deleteConversation`) is its only caller, which is
  /// what keeps the halves together.
  void stageCapturedConversation(RecycleConversationCapture capture) {
    _detach(() async {
      final tables = _decodeConversationSubtree(capture.subtree);
      // No conversation row means there is nothing this id owns to preserve.
      if (tables == null) return;
      final title = tables['conversation_rows']!.first['title'];
      await _store.stageRows(
        type: RecycleEntryType.conversation,
        origin: capture.origin,
        reason: RecycleReason.deleted,
        key: capture.id,
        title: title is String ? title : '',
        tables: tables,
        group: capture.group,
      );
    });
  }

  /// Stages one business entity row — an assistant, provider, world book,
  /// memory entry, or any other user-managed row of its kind.
  Future<void> stageEntityRow(
    BusinessEntityKind kind,
    String id, {
    required RecycleOrigin origin,
    required RecycleReason reason,
    RecycleGroup? group,
  }) async {
    if (id.isEmpty) return;
    try {
      final rows = await _entityRows(kind, id);
      if (rows.isEmpty) return;
      final row = rows.first;
      final payload = row['payload'];
      _detach(
        () => _store.stageRows(
          type: RecycleEntryType.businessEntity,
          origin: origin,
          reason: reason,
          key: id,
          title: payload is String ? _entityTitle(payload, id) : id,
          kindWire: kind.wireName,
          tables: {
            kind.tableName: [row],
          },
          group: group,
        ),
      );
    } catch (error) {
      debugPrint('recycle: staging ${kind.wireName} $id failed: $error');
    }
  }

  /// Stages one row of `extension_entity_rows` by its kind.
  ///
  /// The conversation documents — the compression history, the image-context
  /// switches, the compression settings — are rows of that table whose kinds are
  /// not [BusinessEntityKind] members, so [stageEntityRow] cannot name them. The
  /// entry is the same shape; the kind travels as the wire name, and
  /// [_restoreEntity] resolves it through the registered conversation families
  /// rather than trusting whatever a bin file carries.
  ///
  /// [title] is the conversation's own title when the caller has it: none of these
  /// payloads carries a name, so without it three documents replaced in one
  /// conversation would sit in the bin as three rows with the same UUID title.
  Future<void> stageExtensionRow(
    String kind,
    String id, {
    required RecycleOrigin origin,
    required RecycleReason reason,
    String? title,
    RecycleGroup? group,
  }) async {
    if (id.isEmpty) return;
    try {
      final rows = await _database
          .customSelect(
            'SELECT * FROM extension_entity_rows WHERE kind = ? AND id = ?;',
            variables: <Variable<Object>>[
              Variable<String>(kind),
              Variable<String>(id),
            ],
          )
          .get();
      if (rows.isEmpty) return;
      final row = Map<String, Object?>.from(rows.first.data);
      final payload = row['payload'];
      _detach(
        () => _store.stageRows(
          type: RecycleEntryType.businessEntity,
          origin: origin,
          reason: reason,
          key: id,
          title: title ?? (payload is String ? _entityTitle(payload, id) : id),
          kindWire: kind,
          tables: {
            'extension_entity_rows': [row],
          },
          group: group,
        ),
      );
    } catch (error) {
      debugPrint('recycle: staging $kind $id failed: $error');
    }
  }

  /// Stages one synced preference row.
  Future<void> stagePreferenceRow(
    String key, {
    required RecycleOrigin origin,
    required RecycleReason reason,
    RecycleGroup? group,
  }) async {
    if (key.isEmpty) return;
    try {
      final row = await _database
          .customSelect(
            'SELECT * FROM preference_rows WHERE key = ?;',
            variables: <Variable<Object>>[Variable<String>(key)],
          )
          .getSingleOrNull();
      if (row == null) return;
      _detach(
        () => _store.stageRows(
          type: RecycleEntryType.preference,
          origin: origin,
          reason: reason,
          key: key,
          title: key,
          tables: {
            'preference_rows': [Map<String, Object?>.from(row.data)],
          },
          group: group,
        ),
      );
    } catch (error) {
      debugPrint('recycle: staging preference $key failed: $error');
    }
  }

  /// Stages one workspace file a sync round is about to replace or remove.
  ///
  /// Awaited, unlike the row paths, and for a mechanical reason rather than a
  /// stylistic one: staging a file *moves* it out of the workspace, so the
  /// caller's own rename or delete cannot proceed until the old version is
  /// safely on the bin's side. Null means the move failed — an unwritable bin,
  /// a described-but-unreadable file — which is the caller's cue to fall back to
  /// its ordinary delete instead of assuming the file is preserved.
  Future<RecycleEntry?> stageWorkspaceFile({
    required String workspaceId,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
  }) async {
    final staged = await _stageWorkspaceFile(
      workspaceId: workspaceId,
      relPath: relPath,
      source: source,
      origin: origin,
      reason: reason,
    );
    // This path is awaited rather than detached, so nothing else will notice
    // that the burst ended, and the caller is already paying for a file move:
    // one scan for the whole burst is the price of the caps holding.
    await _sweepWhenSettled();
    return staged;
  }

  /// The move alone: no sweep, and a failure turned into null.
  ///
  /// Split out for the one caller that has to write something *after* the move
  /// and before the sweep — a restore, whose own entry the sweep may evict.
  Future<RecycleEntry?> _stageWorkspaceFile({
    required String workspaceId,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
  }) async {
    if (workspaceId.isEmpty || relPath.isEmpty) return null;
    try {
      return await _store.stageFile(
        workspaceId: workspaceId,
        relPath: relPath,
        source: source,
        origin: origin,
        reason: reason,
        title: relPath,
      );
    } catch (error) {
      debugPrint(
        'recycle: staging the workspace file "$relPath" failed: $error',
      );
      return null;
    }
  }

  /// Stages one conversation output a sync round is about to replace or remove.
  ///
  /// Awaited, and with the same null-on-failure contract as
  /// [stageWorkspaceFile], for the same mechanical reason: staging *moves* the
  /// file out of the session's `outputs/`, so the caller's rename or delete
  /// cannot proceed until the old version is on the bin's side.
  ///
  /// [sessionId] is the file session the file lives under — a conversation id,
  /// or the parent's id for a subagent that shares its parent's files — which is
  /// also what a restore resolves its directory from.
  Future<RecycleEntry?> stageSessionOutput({
    required String sessionId,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
  }) async {
    final staged = await _stageSessionOutput(
      sessionId: sessionId,
      relPath: relPath,
      source: source,
      origin: origin,
      reason: reason,
    );
    // Awaited, like the workspace-file path: this path is awaited rather than
    // detached, so nothing else will notice the burst ended.
    await _sweepWhenSettled();
    return staged;
  }

  /// The move alone: no sweep, for the one caller that has to write something
  /// *after* the move and before the sweep — a restore, whose own entry the
  /// sweep may evict.
  Future<RecycleEntry?> _stageSessionOutput({
    required String sessionId,
    required String relPath,
    required File source,
    required RecycleOrigin origin,
    required RecycleReason reason,
  }) async {
    if (sessionId.isEmpty || relPath.isEmpty) return null;
    try {
      return await _store.stageSessionOutput(
        sessionId: sessionId,
        relPath: relPath,
        source: source,
        origin: origin,
        reason: reason,
        title: relPath,
      );
    } catch (error) {
      debugPrint(
        'recycle: staging the conversation output "$relPath" of '
        '$sessionId failed: $error',
      );
      return null;
    }
  }

  /// Preserves one skill's body together with the record row that belongs to
  /// it, as **one** entry.
  ///
  /// Called at all three places a body leaves this device — the user's delete,
  /// a peer's delete, and the body a swap replaces — so "a skill is reversible"
  /// cannot be true of one path and false of another. It was false of two: a
  /// peer's delete staged the *row* and destroyed the directory, so the entry
  /// it left behind could only ever restore a skill with no body, and the user's
  /// own delete staged nothing at all.
  ///
  /// Awaited, like [stageWorkspaceFile] and for a mechanical reason: the body is
  /// *moved*, so the caller's delete or rename cannot proceed until the old
  /// version is on the bin's side. Null means the bin did not take it — no
  /// skills root, an unwritable bin, an id that is not a path segment — and the
  /// caller falls back to its ordinary delete.
  ///
  /// [source] is the directory to move; a swap passes the body it has already
  /// displaced (which still sits inside the skills root, under a scratch name).
  /// Everything else lets this method find the body itself, and "the body" means
  /// the live path **or** the parked copy a swap left behind: between a swap's
  /// two renames the live path is empty, and a delete in that window that looked
  /// only there staged nothing and left the last copy of the skill in the root.
  Future<RecycleEntry?> stageSkillBody({
    required String skillId,
    required RecycleOrigin origin,
    required RecycleReason reason,
    Directory? source,
  }) async {
    final staged = await _stageSkillBody(
      skillId: skillId,
      origin: origin,
      reason: reason,
      source: source,
    );
    // Awaited, like the workspace-file path: nothing else will notice that the
    // burst ended, and the caller is already paying for a directory move.
    await _sweepWhenSettled();
    return staged;
  }

  /// The move alone: no sweep, for the one caller that has to write something
  /// *after* it and before the sweep — a restore, whose own entry the sweep may
  /// evict.
  Future<RecycleEntry?> _stageSkillBody({
    required String skillId,
    required RecycleOrigin origin,
    required RecycleReason reason,
    Directory? source,
  }) async {
    if (skillId.isEmpty) return null;
    final resolver = _skillsRoot;
    if (resolver == null) return null;
    final Directory root;
    try {
      root = await resolver();
    } catch (error) {
      debugPrint('recycle: resolving the skills root failed: $error');
      return null;
    }
    final body = source ?? await liveOrParkedSkillBody(root, skillId);
    if (body == null) return null;
    try {
      final type = await FileSystemEntity.type(body.path, followLinks: false);
      if (type != FileSystemEntityType.directory) return null;
      // Read before the move: the row is what a restore puts back beside the
      // directory, and after the caller's delete there is nothing left to read.
      final rows = await _entityRows(BusinessEntityKind.skill, skillId);
      return await _store.stageSkillBody(
        skillId: skillId,
        source: body,
        tables: rows.isEmpty
            ? const <String, List<Map<String, Object?>>>{}
            : {BusinessEntityKind.skill.tableName: rows},
        origin: origin,
        reason: reason,
      );
    } catch (error) {
      debugPrint('recycle: staging the body of skill $skillId failed: $error');
      return null;
    }
  }

  /// Preserves one plugin's code folder together with the record row that
  /// belongs to it, as **one** entry.
  ///
  /// The one staging helper every plugin path calls — an update that replaces a
  /// copy the package did not write, the user's uninstall, the retired
  /// `<plugins>/.trash/` runs being adopted, a peer's row deletion, and a restore
  /// displacing the live code. One helper rather than four is what makes "an
  /// uninstalled plugin is reversible" true of every path or of none.
  ///
  /// [source] is the folder to move the code out of (the installed folder, or a
  /// trash run), and [keepInPlace] names what stays behind: `data/`, the sync
  /// stash, the install record. Awaited, like [stageSkillBody] and for the same
  /// mechanical reason — the children are *moved*, so the caller's own delete
  /// cannot proceed until the old version is on the bin's side. Null means the
  /// bin did not take it, and the caller falls back to its ordinary delete.
  Future<RecycleEntry?> stagePluginFolder({
    required String pluginId,
    required String name,
    required String version,
    required Directory source,
    required RecycleOrigin origin,
    required RecycleReason reason,
    Set<String> keepInPlace = const <String>{},
  }) async {
    final staged = await _stagePluginFolder(
      pluginId: pluginId,
      name: name,
      version: version,
      source: source,
      origin: origin,
      reason: reason,
      keepInPlace: keepInPlace,
    );
    // Awaited like the skill body's: nothing else will notice the burst ended,
    // and the caller is already paying for a directory move.
    await _sweepWhenSettled();
    return staged;
  }

  /// The move alone: no sweep, for the one caller that has to write something
  /// *after* it and before the sweep — a restore, whose own entry the sweep may
  /// evict.
  Future<RecycleEntry?> _stagePluginFolder({
    required String pluginId,
    required String name,
    required String version,
    required Directory source,
    required RecycleOrigin origin,
    required RecycleReason reason,
    Set<String> keepInPlace = const <String>{},
  }) async {
    if (pluginId.isEmpty) return null;
    try {
      // Read before the move: the row is what a restore puts back beside the
      // folder, and after the caller's delete there is nothing left to read.
      final rows = await _entityRows(BusinessEntityKind.plugin, pluginId);
      return await _store.stagePluginFolder(
        pluginId: pluginId,
        name: name,
        version: version,
        source: source,
        tables: rows.isEmpty
            ? const <String, List<Map<String, Object?>>>{}
            : {BusinessEntityKind.plugin.tableName: rows},
        origin: origin,
        reason: reason,
        keepInPlace: keepInPlace,
      );
    } catch (error) {
      debugPrint(
        'recycle: staging the folder of plugin $pluginId failed: $error',
      );
      return null;
    }
  }

  /// Waits for every bin write this service has started, and for the sweep those
  /// writes scheduled.
  ///
  /// Production never needs this — the writes are the bin's own business — but
  /// a test that asserts what the bin holds after an operation has to let that
  /// operation's net finish first. The sweep is part of the net: staging
  /// coalesces eviction instead of running it per entry, so a test that asserts
  /// the caps would otherwise read a bin that has not been swept yet.
  @visibleForTesting
  Future<void> settle() async {
    while (_pending.isNotEmpty || _sweeping != null) {
      await Future.wait<void>([
        ..._pending,
        if (_sweeping case final sweep?) sweep,
      ]);
    }
    await _store.settle();
  }

  /// Starts a bin write on the next event-loop turn, off the caller's stack.
  ///
  /// By the time this is called the rows are already captured, so the write
  /// touches nothing but the filesystem. Two things have to be true for a
  /// delete (or a first sync session's applies) to stay at database speed: the
  /// work must not be on the caller's path, and it must not hold the caller's
  /// transaction open. Invoking [write] here would do both — an `async` body
  /// runs synchronously up to its first `await`, and this closure's first
  /// statement is a `jsonDecode` proportional to the conversation — so the
  /// closure is scheduled instead of called, and it starts only after the
  /// caller's own turn (transaction included) has finished.
  void _detach(Future<void> Function() write) {
    final pending = Future<void>.delayed(Duration.zero, write).catchError((
      Object error,
      StackTrace stack,
    ) {
      debugPrint('recycle: a background write failed: $error');
    });
    _pending.add(pending);
    unawaited(
      pending.whenComplete(() {
        _pending.remove(pending);
        unawaited(_sweepWhenSettled());
      }),
    );
  }

  /// The sweep with the filesystem right now, so [settle] can wait for it.
  Future<void>? _sweeping;

  /// Runs the sweep staging asked for once the burst's last write has landed.
  ///
  /// A burst is what the service knows about: an assistant's cascade launches one
  /// write per conversation, so the bin's eviction waits for the last of them
  /// instead of scanning the whole bin once per entry. A single staged entry is a
  /// burst of one, and sweeps immediately.
  Future<void> _sweepWhenSettled() {
    if (_pending.isNotEmpty) return Future<void>.value(); // still writing
    final sweep = _store.sweepIfPending().whenComplete(() {
      _sweeping = null;
    });
    _sweeping = sweep;
    return sweep;
  }

  /// A conversation's whole subtree, read in **one** statement.
  ///
  /// SQLite builds the rows as JSON from the same schema-fact column lists the
  /// sync apply writes through, so the statement stays schema-owned instead of
  /// carrying a hand-written column list that can drift from it. One round trip
  /// is the point: this runs inside the deletion's transaction, and every
  /// `await` on that path is a turn the user's delete pays for.
  ///
  /// Returns the JSON as SQLite built it, still encoded:
  /// [_decodeConversationSubtree] turns it into row maps *outside* that
  /// transaction. Decoding used to happen here, which put work proportional to
  /// the whole conversation — a few tens of a millisecond per megabyte, measured
  /// — on the delete's own path.
  Future<String?> _readConversationSubtree(String conversationId) async {
    // Projections and variables are bound by position, so one loop builds both.
    // A second comprehension over the same list is exactly how a multi-kind
    // entry binds its neighbour's parameters into its own WHERE — the failure
    // that reads as "the capture came back empty" instead of raising.
    final projections = <String>[];
    final variables = <Variable<Object>>[];
    for (final entry in _conversationTables) {
      final kinds = entry.kinds ?? const <String>{};
      final columns = [
        for (final column in currentSchemaColumns[entry.table]!)
          "'$column', $column",
      ].join(', ');
      projections.add(
        "'${entry.table}', json((SELECT COALESCE(json_group_array("
        'json_object($columns)), json_array()) '
        'FROM ${entry.table} WHERE ${entry.column} = ?'
        '${kinds.isEmpty ? '' : ' AND kind IN (${List.filled(kinds.length, '?').join(', ')})'}))',
      );
      variables.add(Variable<String>(conversationId));
      variables.addAll(<Variable<Object>>[
        for (final kind in kinds) Variable<String>(kind),
      ]);
    }
    final row = await _database
        .customSelect(
          'SELECT json_object(${projections.join(', ')}) AS subtree;',
          variables: variables,
        )
        .getSingleOrNull();
    return row?.read<String>('subtree');
  }

  /// The staged tables of one captured subtree, or null when the capture holds
  /// no conversation row (nothing this id owns) or no longer parses.
  Map<String, List<Map<String, Object?>>>? _decodeConversationSubtree(
    String subtree,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(subtree);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final tables = <String, List<Map<String, Object?>>>{};
    for (final entry in _conversationTables) {
      final value = decoded[entry.table];
      if (value is! List) continue;
      final rows = <Map<String, Object?>>[
        for (final item in value)
          if (item is Map)
            item.map(
              (key, value) => MapEntry(key.toString(), value as Object?),
            ),
      ];
      if (rows.isNotEmpty) tables[entry.table] = rows;
    }
    return tables.containsKey('conversation_rows') ? tables : null;
  }

  /// Every staged entry, newest first, one per recovered identity.
  Future<List<RecycleEntry>> list() => _store.list();

  /// Bytes the bin currently holds.
  Future<int> totalBytes() => _store.totalBytes();

  /// Drops expired entries and evicts oldest-first until the caps hold.
  Future<int> evict() => _store.evict();

  /// Removes one entry for good.
  Future<void> purge(RecycleEntry entry) => _store.purge(entry);

  /// Empties the bin.
  Future<void> clear() => _store.clear();

  /// What one entry holds, for the detail view: the staged tables, or null when
  /// the body is unreadable (or is a moved file, which [bodyFile] serves).
  Future<Map<String, List<Map<String, Object?>>>?> readTables(
    RecycleEntry entry,
  ) => _store.readTables(entry);

  /// The moved file of a workspace-file entry, or null when it is gone.
  Future<File?> bodyFile(RecycleEntry entry) => _store.bodyFile(entry);

  /// The moved directory of a skill-body entry, or null when it is gone.
  Future<Directory?> bodyDirectory(RecycleEntry entry) =>
      _store.bodyDirectory(entry);

  /// Brings one entry back, and retires every entry that staged the same
  /// identity so a recovered row cannot also be recovered twice.
  ///
  /// A restore is a fresh local write: the rows it reinserts are stamped with
  /// the current clock where a clock decides the next comparison. Restoring the
  /// *old* clock would let the very version that won last time win again, and
  /// the recovered content would silently disappear at the next sync session.
  ///
  /// What a restore finds alive decides what it may do, and the two cases come
  /// from what the entry records rather than from a preference: an entry staged
  /// by a *deletion* is refused when its identity is back (the live row is not
  /// the version this entry lost to, so replacing it would discard content
  /// nothing asked to replace), while an entry staged by a *losing last-write-wins
  /// comparison* exists only to replace the live row and cannot be refused
  /// without making itself unrecoverable — restoring it puts the live version
  /// into the bin, so the act can be undone in turn.
  ///
  /// [pluginConsent] is the one kind that needs a caller to have asked
  /// something: a plugin folder is code, and putting it back enables code that
  /// runs with the capabilities its `plugin.json` declares. The bin page shows
  /// the plugin consent card and passes `true`; every other caller leaves it
  /// false and gets [RecycleRestoreOutcome.consentRequired] — never an
  /// unreviewed, enabled plugin.
  Future<RecycleRestoreOutcome> restore(
    RecycleEntry entry, {
    bool pluginConsent = false,
  }) async {
    try {
      final (:outcome, :keepEntryId) = switch (entry.type) {
        RecycleEntryType.conversation => await _restoreConversation(entry),
        RecycleEntryType.businessEntity => await _restoreEntity(entry),
        RecycleEntryType.preference => await _restorePreference(entry),
        RecycleEntryType.workspaceFile => await _restoreWorkspaceFile(entry),
        RecycleEntryType.sessionOutput => await _restoreSessionOutput(entry),
        RecycleEntryType.skillBody => await _restoreSkillBody(entry),
        RecycleEntryType.pluginFolder => await _restorePluginFolder(
          entry,
          consent: pluginConsent,
        ),
      };
      if (outcome == RecycleRestoreOutcome.restored) {
        if (entry.type == RecycleEntryType.pluginFolder) {
          // One plugin entry is one code tree, and two entries for one id are
          // two different versions — a sibling is not a second copy of this
          // record. Retire the entry that was restored, and nothing else.
          await _store.purge(entry);
        } else {
          await _store.purgeKey(
            entry.type,
            entry.key,
            kindWire: entry.kindWire,
            exceptId: keepEntryId,
          );
        }
      }
      return outcome;
    } catch (error, stack) {
      debugPrint('recycle: restoring ${entry.id} failed: $error\n$stack');
      return RecycleRestoreOutcome.failed;
    }
  }

  Future<_RestoreResult> _restoreConversation(RecycleEntry entry) async {
    final tables = await _store.readTables(entry);
    if (tables == null) return _not(RecycleRestoreOutcome.unreadable);
    final conversationId = entry.key;
    if (_singleRow(tables, 'conversation_rows') == null) {
      return _not(RecycleRestoreOutcome.unreadable);
    }
    return _database.transaction(() async {
      final existing = await _database
          .customSelect(
            'SELECT 1 FROM conversation_rows WHERE id = ?;',
            variables: <Variable<Object>>[Variable<String>(conversationId)],
          )
          .getSingleOrNull();
      if (existing != null) return _not(RecycleRestoreOutcome.skippedExisting);
      final now = DateTime.now().toUtc().microsecondsSinceEpoch;
      // A restore is a local write like any other, so it moves the clock sync
      // reads. It does **not** move the display clock: an undo is not activity,
      // and the row goes back into the list at the position and in the date
      // group it had before it was deleted. The row is gone locally (this is the
      // restore), so its own archived key is the floor: the next session must be
      // able to tell "written here since the agreement" from "untouched here",
      // or `copyWrittenSinceAgreement` reads the restore as the old deletion and
      // deletes the conversation again.
      final archivedRow = tables['conversation_rows']!.first;
      final archivedExtras = archivedRow['extras_json'];
      final archivedUpdatedAtUs =
          (archivedRow['updated_at'] as num?)?.toInt() ?? now;
      final restoredExtras = withSyncClock(
        archivedExtras,
        nextSyncClock(
          nowUs: now,
          currentUs: syncClockOf(archivedExtras),
          updatedAtUs: archivedUpdatedAtUs,
        ),
      );
      await _insertRow(
        'conversation_rows',
        archivedRow,
        conflictTarget: const ['id'],
        overrides: restoredExtras == null
            // The bag is not a JSON object, so there is no key to stamp and the
            // reader falls back to `updated_at`: this is the one restore that
            // still has to move the display clock to be visible to sync at all.
            ? <String, Object?>{'updated_at': now}
            // An archived conversation that is recovered from the bin must come
            // back as a normal one: keeping the archive stamp would leave it
            // hidden from the list and let the archive retention timer delete
            // the restored row again.
            : <String, Object?>{
                'extras_json': _withoutArchiveStamp(restoredExtras),
              },
      );
      for (final row in tables['message_rows'] ?? const []) {
        // A conversation deleted mid-stream leaves a streaming flag behind;
        // restoring it would strand the message with no writer on this device.
        await _insertRow(
          'message_rows',
          row,
          conflictTarget: const ['id'],
          overrides: const <String, Object?>{'is_streaming': 0},
        );
      }
      for (final row in tables['message_part_rows'] ?? const []) {
        // part_id is an autoincrement surrogate that a part inserted since the
        // deletion may already own. A part's real identity is (revision,
        // ordinal), so the surrogate is left to SQLite.
        await _insertRow(
          'message_part_rows',
          row,
          conflictTarget: const ['revision_id', 'ordinal'],
          omit: const <String>{'part_id'},
        );
      }
      for (final row in tables['provider_artifact_rows'] ?? const []) {
        await _insertRow(
          'provider_artifact_rows',
          row,
          conflictTarget: const ['revision_id', 'kind'],
        );
      }
      for (final row in tables['message_prompt_rows'] ?? const []) {
        await _insertRow(
          'message_prompt_rows',
          row,
          conflictTarget: const ['revision_id'],
        );
      }
      final assets = await _existingAssetIds(
        tables['message_asset_rows'] ?? const [],
      );
      for (final row in tables['message_asset_rows'] ?? const []) {
        // Asset rows and files are garbage-collected on their own schedule. A
        // reference whose asset is gone cannot be written back (the foreign key
        // refuses it) and would render as a broken attachment anyway.
        if (!assets.contains(row['asset_id'])) continue;
        await _insertRow(
          'message_asset_rows',
          row,
          conflictTarget: const ['revision_id', 'asset_id', 'kind'],
        );
      }
      for (final row in tables['conversation_mcp_server_rows'] ?? const []) {
        await _insertRow(
          'conversation_mcp_server_rows',
          row,
          conflictTarget: const ['conversation_id', 'server_id'],
        );
      }
      // A conversation's documents come back whole and with no gate in front of
      // them: they are part of what the user deleted, not state the composer is
      // in the middle of, so the draft rule below has nothing to say about them.
      // They are not pruned either — a document's payload names no attachments
      // the delete removed, and pruning is the draft's own problem.
      //
      // The test is the document list itself, not "anything that is not a
      // draft". The capture stages exactly [conversationCapturedKinds], and the
      // guard test pins that to these documents plus the draft, so the two cases
      // are exhaustive by construction — and a third category added to the
      // capture list is left out here rather than written back through the rule
      // that was meant for a document.
      final extensionRows =
          tables['extension_entity_rows'] ?? const <Map<String, Object?>>[];
      for (final row in extensionRows) {
        if (!conversationDocumentKinds.contains(row['kind'])) continue;
        await _insertRow(
          'extension_entity_rows',
          row,
          conflictTarget: const ['kind', 'id'],
        );
      }
      final drafts = [
        for (final row in extensionRows)
          if (row['kind'] == ComposerDraftStore.kind) row,
      ];
      if (drafts.isNotEmpty && !await _hasDraft(conversationId)) {
        // A draft that came back on its own wins: the composer is state the user
        // is in the middle of, and replacing what they have typed would be a
        // worse surprise than an older unsent message staying lost.
        for (final row in drafts) {
          await _insertRow(
            'extension_entity_rows',
            await _pruneDraftPaths(row),
            conflictTarget: const ['kind', 'id'],
          );
        }
      }
      // The local tombstone recorded the deletion this restore undoes, so it goes
      // with it. It is bookkeeping, not a signal: nothing on the sync path reads
      // tombstones — an announced deletion is derived from the checkpoint
      // (ADR-0003, protocol v8) — so removing the row is not what keeps the
      // conversation from being announced again. The restored row's clock is —
      // the one this restore stamps above, not the display clock the list reads.
      await _database.customStatement(
        'DELETE FROM tombstone_rows WHERE scope = ? AND entity_id = ?;',
        <Object?>[
          ChatDatabaseRepository.tombstoneScopeConversation,
          conversationId,
        ],
      );
      return _not(RecycleRestoreOutcome.restored);
    });
  }

  Future<_RestoreResult> _restoreEntity(RecycleEntry entry) async {
    final kind = _kindForWire(entry.kindWire);
    // A conversation document: an `extension_entity_rows` row whose kind is not
    // a business kind. The registry is the only authority on which kinds those
    // are, so a bin file cannot name a row the app never writes.
    final documentKind = kind == null
        ? _documentKindForWire(entry.kindWire)
        : null;
    if (kind == null && documentKind == null) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    final table = kind?.tableName ?? 'extension_entity_rows';
    final conflictTarget = kind == null
        ? const <String>['kind', 'id']
        : kind.extensionKind == null
        ? <String>[kind.idColumn]
        : const <String>['kind', 'id'];
    final rowKind = kind?.extensionKind ?? documentKind;
    final tables = await _store.readTables(entry);
    if (tables == null) return _not(RecycleRestoreOutcome.unreadable);
    final row = _singleRow(tables, table);
    if (row == null) return _not(RecycleRestoreOutcome.unreadable);
    // A document is a row *of* a conversation — its id is the conversation's, and
    // deleting the conversation deleted it. Nothing here recreates the parent, so
    // a document whose conversation is gone would be written into a table no
    // reader reaches it from. Refused, and the entry kept: restoring the
    // conversation restores its documents, which makes this entry moot.
    if (documentKind != null) {
      final conversation = await _database
          .customSelect(
            'SELECT 1 FROM conversation_rows WHERE id = ?;',
            variables: <Variable<Object>>[Variable<String>(entry.key)],
          )
          .getSingleOrNull();
      if (conversation == null) {
        return _not(RecycleRestoreOutcome.conversationGone);
      }
    }
    final now = DateTime.now().toUtc().microsecondsSinceEpoch;
    final live = <Map<String, Object?>>[];
    final skipped = await _database.transaction(() async {
      if (kind != null) {
        live.addAll(await _entityRows(kind, entry.key));
      } else {
        final rows = await _database
            .customSelect(
              'SELECT * FROM extension_entity_rows WHERE kind = ? AND id = ?;',
              variables: <Variable<Object>>[
                Variable<String>(documentKind!),
                Variable<String>(entry.key),
              ],
            )
            .get();
        live.addAll([
          for (final row in rows) Map<String, Object?>.from(row.data),
        ]);
      }
      // A row a *deletion* staged that exists again is not this entry's to
      // replace: nothing here is the version it lost to, so writing over it
      // would discard whatever is there now. The same refusal a conversation and
      // a workspace file get. A row a *losing comparison* staged is the other
      // case, and the only one where the live row is exactly what this entry
      // has to replace.
      if (live.isNotEmpty && entry.reason == RecycleReason.deleted) return true;
      await _insertRow(
        table,
        row,
        conflictTarget: conflictTarget,
        overrides: <String, Object?>{
          'updated_at': now,
          // An extension kind travels under its own kind value, never another:
          // the table's primary key is (kind, id).
          if (rowKind != null) 'kind': rowKind,
        },
      );
      return false;
    });
    if (skipped) return _not(RecycleRestoreOutcome.skippedExisting);
    if (live.isEmpty || live.first['payload'] == row['payload']) {
      // Nothing was displaced: a restore that wrote what was already there owes
      // the bin no second entry.
      return _not(RecycleRestoreOutcome.restored);
    }
    final displaced = live.first;
    final payload = displaced['payload'];
    final staged = await _store.stageRows(
      type: RecycleEntryType.businessEntity,
      origin: RecycleOrigin.local,
      reason: RecycleReason.overwritten,
      key: entry.key,
      title: payload is String ? _entityTitle(payload, entry.key) : entry.key,
      kindWire: kind?.wireName ?? documentKind,
      tables: {
        table: [displaced],
      },
    );
    return (outcome: RecycleRestoreOutcome.restored, keepEntryId: staged?.id);
  }

  /// A conversation-document kind the registry declares, or null.
  ///
  /// These are the kinds [stageExtensionRow] stages; the restore accepts only
  /// them, so a bin file naming any other extension kind stays unsupported
  /// rather than writing an arbitrary row into `extension_entity_rows`.
  static String? _documentKindForWire(String? wire) {
    if (wire == null) return null;
    for (final family in syncedConversationFamilies) {
      if (family.kind == wire) return wire;
    }
    return null;
  }

  Future<_RestoreResult> _restorePreference(RecycleEntry entry) async {
    final tables = await _store.readTables(entry);
    if (tables == null) return _not(RecycleRestoreOutcome.unreadable);
    final row = _singleRow(tables, 'preference_rows');
    if (row == null) return _not(RecycleRestoreOutcome.unreadable);
    final live = <Map<String, Object?>>[];
    final skipped = await _database.transaction(() async {
      final existing = await _database
          .customSelect(
            'SELECT * FROM preference_rows WHERE key = ?;',
            variables: <Variable<Object>>[Variable<String>(entry.key)],
          )
          .getSingleOrNull();
      if (existing != null) live.add(Map<String, Object?>.from(existing.data));
      // Same rule as [_restoreEntity]: a deleted row that is back is left alone.
      if (live.isNotEmpty && entry.reason == RecycleReason.deleted) return true;
      await _database.customStatement(
        'INSERT INTO preference_rows (key, value, updated_at) VALUES (?, ?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value, '
        'updated_at = excluded.updated_at;',
        <Object?>[
          row['key'],
          row['value'],
          DateTime.now().toUtc().microsecondsSinceEpoch,
        ],
      );
      return false;
    });
    if (skipped) return _not(RecycleRestoreOutcome.skippedExisting);
    if (live.isEmpty || live.first['value'] == row['value']) {
      return _not(RecycleRestoreOutcome.restored);
    }
    final staged = await _store.stageRows(
      type: RecycleEntryType.preference,
      origin: RecycleOrigin.local,
      reason: RecycleReason.overwritten,
      key: entry.key,
      title: entry.title,
      tables: {
        'preference_rows': [live.first],
      },
    );
    return (outcome: RecycleRestoreOutcome.restored, keepEntryId: staged?.id);
  }

  /// Puts one staged workspace file back inside its workspace.
  ///
  /// The same four gates a sync landing goes through, and the same functions —
  /// a restore is a file arriving at a path that came from the wire just as much
  /// as a fetch is, so two containment rules here would be one too many. What
  /// differs is the stamp: a restore is a *fresh local write*, so the mtime is
  /// the current clock. Keeping the staged (older) one would hand the file back
  /// to the very comparison that removed it, and the peer's next plan would
  /// delete it again.
  ///
  /// What it finds at the path decides what it may do, and [RecycleEntry.reason]
  /// says which case it is — decision 5's split, for a file. An entry staged by
  /// a *deletion* is refused when the path is occupied again: the file there is
  /// one this entry never lost to. An entry staged by a *losing comparison* is
  /// the one case that must overwrite, because the landing path is occupied by
  /// construction — the merge moved the old version out and then renamed the
  /// new one in — so refusing it would make the entry permanently
  /// unrestorable. The live version goes into the bin first, which is what makes
  /// the restore undoable in turn.
  Future<_RestoreResult> _restoreWorkspaceFile(RecycleEntry entry) async {
    final resolver = _workspaceRoot;
    final workspaceId = entry.workspaceId;
    final relPath = entry.relPath;
    if (resolver == null || workspaceId == null || relPath == null) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    if (!isSafeWorkspaceId(workspaceId)) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    // The row is what owns the folder. A file put back into a folder no row
    // describes is one the app never lists, and the next sync round removes it
    // as an orphan — restoring it would lose it again, more quietly. Asked
    // through [_entityRows] rather than by name, so the workspace kind's own
    // table and its extension filter are the one place they already are.
    if ((await _entityRows(
      BusinessEntityKind.workspace,
      workspaceId,
    )).isEmpty) {
      return _not(RecycleRestoreOutcome.workspaceGone);
    }
    final root = await resolver(workspaceId);
    final target = workspacePathWithin(root.path, relPath);
    if (target == null) return _not(RecycleRestoreOutcome.unsupported);
    final file = File(target);
    final source = await _store.bodyFile(entry);
    if (source == null) return _not(RecycleRestoreOutcome.unreadable);
    // Asked *before* the directory is created: `create(recursive: true)` follows
    // the symlinks of the ancestors it finds, so a directory in the tree that
    // points outside the workspace would otherwise already have redirected the
    // write by the time anything was checked.
    final existing = await nearestExistingAncestor(file.parent);
    if (!await isReallyInsideWorkspace(root, existing)) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    String? keepEntryId;
    if (await file.exists()) {
      if (entry.reason == RecycleReason.deleted) {
        return _not(RecycleRestoreOutcome.skippedExisting);
      }
      // Moved, not copied, and before a byte is written: the version at the path
      // is the only copy of itself, so a bin that cannot take it stops the
      // restore instead of being written over. The move is also what frees the
      // path.
      final displaced = await _stageWorkspaceFile(
        workspaceId: workspaceId,
        relPath: relPath,
        source: file,
        origin: RecycleOrigin.local,
        reason: RecycleReason.overwritten,
      );
      if (displaced == null) return _not(RecycleRestoreOutcome.failed);
      keepEntryId = displaced.id;
    }
    await file.parent.create(recursive: true);
    await source.copy(target);
    await file.setLastModified(DateTime.now());
    // After the bytes are back, not inside the staging: this sweep is what could
    // evict the very entry being restored, and it no longer has to be waited for
    // here — the caps hold a moment later either way.
    await _sweepWhenSettled();
    return (outcome: RecycleRestoreOutcome.restored, keepEntryId: keepEntryId);
  }

  /// Puts one staged conversation output back into its session's `outputs/`.
  ///
  /// The owner is a file session — a conversation id, or the parent's id for a
  /// subagent that shares its parent's files — and the row that describes it is
  /// a conversation. A file put back under a session no row names is one the app
  /// never lists, and the deletion that removed the conversation would only
  /// remove it again, so this refuses rather than recreating the folder.
  ///
  /// Everything after that is the workspace-file rule, asked of the same
  /// functions rather than re-spelled: the relative-path gate, the symlink
  /// containment check *before* anything is created, the fresh mtime (a restore
  /// is a local write, so it has to beat the comparison that removed it), and
  /// [RecycleEntry.reason]'s split — an entry staged by a *deletion* is refused
  /// when the path is occupied again, while one staged by a *losing comparison*
  /// replaces the live version and stages it first, so the restore is undoable in
  /// turn.
  Future<_RestoreResult> _restoreSessionOutput(RecycleEntry entry) async {
    final sessionId = entry.sessionId;
    final relPath = entry.relPath;
    if (sessionId == null || relPath == null) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    if (!isSafePathSegment(sessionId)) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    // The conversation is what owns the directory, and the check runs before the
    // resolver below creates anything: `AppDirectories.sessionOutputsDir` builds
    // the session's folder on the way to the outputs directory.
    final conversation = await _database
        .customSelect(
          'SELECT 1 FROM conversation_rows WHERE id = ?;',
          variables: <Variable<Object>>[Variable<String>(sessionId)],
        )
        .getSingleOrNull();
    if (conversation == null) {
      return _not(RecycleRestoreOutcome.conversationGone);
    }
    final Directory root;
    try {
      root = await _sessionOutputsRoot(sessionId);
    } catch (error) {
      debugPrint(
        'recycle: resolving the outputs root of $sessionId failed: $error',
      );
      return _not(RecycleRestoreOutcome.failed);
    }
    final target = workspacePathWithin(root.path, relPath);
    if (target == null) return _not(RecycleRestoreOutcome.unsupported);
    final file = File(target);
    final source = await _store.bodyFile(entry);
    if (source == null) return _not(RecycleRestoreOutcome.unreadable);
    // Asked *before* the directory is created, for the same reason the workspace
    // restore asks it: `create(recursive: true)` follows the links of the
    // ancestors it finds.
    final existing = await nearestExistingAncestor(file.parent);
    if (!await isReallyInsideWorkspace(root, existing)) {
      return _not(RecycleRestoreOutcome.unsupported);
    }
    String? keepEntryId;
    if (await file.exists()) {
      if (entry.reason == RecycleReason.deleted) {
        return _not(RecycleRestoreOutcome.skippedExisting);
      }
      // Moved, not copied, and before a byte is written: the version at the path
      // is the only copy of itself, so a bin that cannot take it stops the
      // restore instead of being written over.
      final displaced = await _stageSessionOutput(
        sessionId: sessionId,
        relPath: relPath,
        source: file,
        origin: RecycleOrigin.local,
        reason: RecycleReason.overwritten,
      );
      if (displaced == null) return _not(RecycleRestoreOutcome.failed);
      keepEntryId = displaced.id;
    }
    await file.parent.create(recursive: true);
    await source.copy(target);
    await file.setLastModified(DateTime.now());
    // After the bytes are back, not inside the staging: this sweep is what could
    // evict the very entry being restored.
    await _sweepWhenSettled();
    return (outcome: RecycleRestoreOutcome.restored, keepEntryId: keepEntryId);
  }

  /// Puts one staged skill back: its directory under the skills root, and its
  /// record row beside it.
  ///
  /// Both halves, because either one alone is a broken skill: a directory with
  /// no row is adopted by the rescan as a brand-new import (with the settings
  /// gone), and a row with no directory installs nothing that opens.
  ///
  /// The record is written with the current clock, not the staged one, exactly
  /// as decision 5 requires of every other restore: the staged clock would hand
  /// the next session's comparison to the version that displaced this body, and
  /// the peer's newer body would be re-applied at once. What the restore finds
  /// decides what it may do, and [RecycleEntry.reason] says which case it is — a
  /// body staged by a **deletion** is refused when the skill is back, while a
  /// body staged by a **swap** is always looking at the body that replaced it,
  /// so that one must replace it, staging the live body into the bin first so
  /// the restore is undoable in turn.
  Future<_RestoreResult> _restoreSkillBody(RecycleEntry entry) async {
    final resolver = _skillsRoot;
    if (resolver == null) return _not(RecycleRestoreOutcome.unsupported);
    final Directory root;
    try {
      root = await resolver();
    } catch (error) {
      debugPrint('recycle: resolving the skills root failed: $error');
      return _not(RecycleRestoreOutcome.failed);
    }
    // The same rule an apply follows, asked of the same function: a body may
    // only be written where a body could have been installed.
    final target = skillBodyDirectory(root, entry.key);
    if (target == null) return _not(RecycleRestoreOutcome.unsupported);
    final body = await _store.bodyDirectory(entry);
    if (body == null) return _not(RecycleRestoreOutcome.unreadable);
    final tables = await _store.readTables(entry);
    String? keepEntryId;
    if (await target.exists()) {
      if (entry.reason == RecycleReason.deleted) {
        return _not(RecycleRestoreOutcome.skippedExisting);
      }
      // Moved, not copied, and before a byte is restored: the body at the path
      // is the only copy of itself, so a bin that cannot take it stops the
      // restore rather than being written over.
      final displaced = await _stageSkillBody(
        skillId: entry.key,
        origin: RecycleOrigin.local,
        reason: RecycleReason.overwritten,
      );
      if (displaced == null) return _not(RecycleRestoreOutcome.failed);
      keepEntryId = displaced.id;
    }
    await root.create(recursive: true);
    await body.rename(target.path);
    final row = tables == null
        ? null
        : _singleRow(tables, BusinessEntityKind.skill.tableName);
    if (row != null) {
      // A directory restored without its row is adopted by the rescan as a fresh
      // import — the settings, the enabled switch and the use count would all be
      // invented again. The entry carries the row for exactly this.
      await _insertRow(
        BusinessEntityKind.skill.tableName,
        row,
        conflictTarget: const <String>['kind', 'id'],
        overrides: <String, Object?>{
          'updated_at': DateTime.now().toUtc().microsecondsSinceEpoch,
          'kind': BusinessEntityKind.skill.extensionKind!,
        },
      );
    }
    // After the directory is back, not inside the staging: this sweep is what
    // could evict the very entry being restored.
    await _sweepWhenSettled();
    return (outcome: RecycleRestoreOutcome.restored, keepEntryId: keepEntryId);
  }

  /// Puts one staged plugin folder back under `<plugins>/<id>/`, with its record
  /// row beside it.
  ///
  /// A folder is code: put back and enabled, it runs with the capabilities its
  /// `plugin.json` declares. That is why [consent] is required and why this
  /// method refuses before touching anything — the bin page shows the plugin
  /// consent card and restores only after it is accepted. The check lives here,
  /// at the choke point, rather than in the page, so a second caller cannot
  /// restore code without it.
  ///
  /// The staged body holds code only — `data/` never moved — so it is merged
  /// into the folder name by name instead of replacing the folder: an
  /// uninstalled plugin keeps its data behind, and a restore must put the code
  /// back *around* it. What the restore finds decides what it may do, the same
  /// split every other kind follows: a folder staged by a **deletion** is
  /// refused when an installed plugin is back, while a folder staged by an
  /// **update** is looking at the code that replaced it, and replaces it in turn
  /// — staging the live version first, so that act is undoable too.
  Future<_RestoreResult> _restorePluginFolder(
    RecycleEntry entry, {
    required bool consent,
  }) async {
    if (!consent) return _not(RecycleRestoreOutcome.consentRequired);
    final resolver = _pluginsRoot;
    if (resolver == null) return _not(RecycleRestoreOutcome.unsupported);
    final Directory root;
    try {
      root = await resolver();
    } catch (error) {
      debugPrint('recycle: resolving the plugins root failed: $error');
      return _not(RecycleRestoreOutcome.failed);
    }
    final target = pluginFolderIn(root, entry.key);
    if (target == null) return _not(RecycleRestoreOutcome.unsupported);
    final body = await _store.bodyDirectory(entry);
    if (body == null) return _not(RecycleRestoreOutcome.unreadable);
    // A body without a manifest is not a folder this app could install: the
    // entry preserves the bytes, but putting them back would produce a folder
    // the scan skips, which is not a restore.
    if (!await File(p.join(body.path, pluginManifestName)).exists()) {
      return _not(RecycleRestoreOutcome.unreadable);
    }
    // "Occupied" is an *installed* plugin, not merely a directory: an uninstall
    // that kept the plugin's data leaves `<id>/data` behind, and that is exactly
    // the folder a restore is meant to put code back into.
    final occupied = await File(
      p.join(target.path, pluginManifestName),
    ).exists();
    if (occupied && entry.reason == RecycleReason.deleted) {
      return _not(RecycleRestoreOutcome.skippedExisting);
    }
    String? keepEntryId;
    if (occupied) {
      // The live folder is the version this entry was replaced by, and it is the
      // only copy of itself: a bin that cannot take it stops the restore rather
      // than being written over.
      final live = await readPluginManifest(target);
      final displaced = await _stagePluginFolder(
        pluginId: entry.key,
        name: live?.displayName() ?? entry.title,
        version: live?.version ?? entry.pluginVersion ?? '',
        source: target,
        origin: RecycleOrigin.local,
        reason: RecycleReason.overwritten,
        keepInPlace: pluginFolderKeepsInPlace,
      );
      if (displaced == null) return _not(RecycleRestoreOutcome.failed);
      keepEntryId = displaced.id;
    }
    try {
      await target.create(recursive: true);
      // Listed first: moving entries in while the platform's directory iterator
      // is still walking the body is how a Windows move skips a file.
      final children = await body.list(followLinks: false).toList();
      for (final child in children) {
        final destination = p.join(target.path, p.basename(child.path));
        await _removeBeforeRestore(destination);
        await child.rename(destination);
      }
      // Empty now; anything a failed move left in it stays there, so a retry
      // finishes the job instead of losing the rest.
      await body.delete(recursive: true);
    } catch (error) {
      debugPrint('recycle: restoring plugin ${entry.key} failed: $error');
      return _not(RecycleRestoreOutcome.failed);
    }
    // The install record describes the installation that is here now. Leaving
    // the displaced version's record behind made `installedVersion` name the
    // version that just left and `isModified` report an edit nobody made, so
    // this writes one from the manifest that was put back. The source is
    // `restored`, never `builtin`: a later update must stage this copy into the
    // bin rather than delete it in place as the package's own.
    await _recordRestoredPlugin(target, fallbackVersion: entry.pluginVersion);
    final tables = await _store.readTables(entry);
    final row = tables == null
        ? null
        : _singleRow(tables, BusinessEntityKind.plugin.tableName);
    if (row != null) {
      // A folder restored without its row is adopted by the next scan as a
      // brand-new import — no version, no capability grant, no sync row. The
      // entry carries the row for exactly this.
      await _insertRow(
        BusinessEntityKind.plugin.tableName,
        row,
        conflictTarget: const <String>['kind', 'id'],
        overrides: <String, Object?>{
          'updated_at': DateTime.now().toUtc().microsecondsSinceEpoch,
          'kind': BusinessEntityKind.plugin.extensionKind!,
        },
      );
    }
    // After the folder is back, not inside the staging: this sweep is what could
    // evict the very entry being restored.
    await _sweepWhenSettled();
    return (outcome: RecycleRestoreOutcome.restored, keepEntryId: keepEntryId);
  }

  /// Writes the install record that belongs to the folder now at [target].
  ///
  /// Best effort by the same contract every other bin write follows: the folder
  /// is already back, and a record that could not be written is a stale label,
  /// not a failed restore — the next install rewrites it.
  static Future<void> _recordRestoredPlugin(
    Directory target, {
    String? fallbackVersion,
  }) async {
    try {
      final manifest = await readPluginManifest(target);
      final version = manifest?.version ?? fallbackVersion ?? '';
      if (version.trim().isEmpty) return;
      final hash = await PluginInstallRecord.codeHashOf(target);
      if (hash == null) return;
      await PluginInstallRecord.write(
        target,
        PluginInstallRecord(
          source: 'restored',
          version: version,
          installedAt: DateTime.now().toUtc(),
          codeHash: hash,
        ),
      );
    } catch (error) {
      debugPrint(
        'recycle: writing ${target.path}/.install.json failed: $error',
      );
    }
  }

  /// Removes whatever occupies [path] before a restored child is moved onto it,
  /// and does nothing when nothing is there.
  static Future<void> _removeBeforeRestore(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type == FileSystemEntityType.link) {
      await Link(path).delete();
    } else {
      await File(path).delete();
    }
  }

  /// Whether the conversation already has a composer draft, so a restore leaves
  /// it alone.
  Future<bool> _hasDraft(String conversationId) async {
    final row = await _database
        .customSelect(
          'SELECT 1 FROM extension_entity_rows WHERE kind = ? AND id = ?;',
          variables: <Variable<Object>>[
            const Variable<String>(ComposerDraftStore.kind),
            Variable<String>(conversationId),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  /// One staged draft row with the attachment paths that still resolve.
  ///
  /// A conversation's delete empties the draft's private attachment directory on
  /// its way out, so the files behind `images` and `documents` are gone by the
  /// time anything is restored: a chip pointing at one would come back as a
  /// broken attachment. The row is otherwise written exactly as staged — the
  /// text, the selection, the citation — and a row with nothing to drop comes
  /// back untouched.
  Future<Map<String, Object?>> _pruneDraftPaths(
    Map<String, Object?> row,
  ) async {
    final payload = row['payload'];
    if (payload is! String) return row;
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return row;
    }
    if (decoded is! Map) return row;
    var dropped = false;
    for (final mode in const ['compose', 'edit', 'pending']) {
      final input = decoded[mode];
      if (input is! Map) continue;
      for (final field in const ['images', 'documents']) {
        final items = input[field];
        if (items is! List) continue;
        final kept = <Object?>[];
        for (final item in items) {
          final path = item is Map ? item['path'] : null;
          if (path is! String || await _fileExists(path)) {
            kept.add(item);
          } else {
            dropped = true;
          }
        }
        if (kept.length != items.length) input[field] = kept;
      }
    }
    return dropped ? {...row, 'payload': jsonEncode(decoded)} : row;
  }

  static Future<bool> _fileExists(String path) async {
    try {
      return await File(path).exists();
    } catch (_) {
      // A path the filesystem refuses to even be asked about is one this restore
      // cannot point at.
      return false;
    }
  }

  Future<List<Map<String, Object?>>> _entityRows(
    BusinessEntityKind kind,
    String id,
  ) async {
    final rows = await _database
        .customSelect(
          'SELECT * FROM ${kind.tableName} WHERE ${kind.idColumn} = ?'
          '${kind.extensionKind == null ? '' : ' AND kind = ?'};',
          variables: <Variable<Object>>[
            Variable<String>(id),
            if (kind.extensionKind != null)
              Variable<String>(kind.extensionKind!),
          ],
        )
        .get();
    return [for (final row in rows) Map<String, Object?>.from(row.data)];
  }

  Future<Set<String>> _existingAssetIds(List<Map<String, Object?>> rows) async {
    final wanted = <String>{
      for (final row in rows)
        if (row['asset_id'] is String) row['asset_id']! as String,
    };
    if (wanted.isEmpty) return const <String>{};
    final placeholders = List.filled(wanted.length, '?').join(', ');
    final found = await _database
        .customSelect(
          'SELECT id FROM asset_rows WHERE id IN ($placeholders);',
          variables: <Variable<Object>>[
            for (final id in wanted) Variable<String>(id),
          ],
        )
        .get();
    return {for (final row in found) row.read<String>('id')};
  }

  /// The conversation extras with the archive stamp removed, so a recovered
  /// conversation is listed and scheduled like any other conversation.
  static Object? _withoutArchiveStamp(Object? extrasJson) {
    if (extrasJson is! String) return extrasJson;
    final Object? decoded;
    try {
      decoded = jsonDecode(extrasJson);
    } on FormatException {
      return extrasJson;
    }
    if (decoded is! Map<String, dynamic>) return extrasJson;
    if (!decoded.containsKey(Conversation.archiveKey)) return extrasJson;
    decoded.remove(Conversation.archiveKey);
    return jsonEncode(decoded);
  }

  /// Writes one snapshot row through the schema-column allowlist — the same
  /// discipline the sync apply uses, so a bin file can never steer SQL. Columns
  /// the row does not carry (a snapshot written by an older build) take their
  /// schema default.
  Future<void> _insertRow(
    String table,
    Map<String, Object?> row, {
    required List<String> conflictTarget,
    Map<String, Object?> overrides = const <String, Object?>{},
    Set<String> omit = const <String>{},
  }) async {
    final allowed = currentSchemaColumns[table];
    if (allowed == null) throw StateError('recycle_unknown_table:$table');
    final effective = <String, Object?>{
      for (final column in allowed)
        if (!omit.contains(column))
          if (overrides.containsKey(column) || row.containsKey(column))
            column: overrides.containsKey(column)
                ? overrides[column]
                : row[column],
    };
    for (final target in conflictTarget) {
      if (!effective.containsKey(target)) {
        throw StateError('recycle_missing_key:$table');
      }
    }
    final updates = <String>[
      for (final column in effective.keys)
        if (!conflictTarget.contains(column)) '$column = excluded.$column',
    ];
    final conflict = conflictTarget.join(', ');
    await _database.customStatement(
      'INSERT INTO $table (${effective.keys.join(', ')}) '
      'VALUES (${List.filled(effective.length, '?').join(', ')}) '
      'ON CONFLICT($conflict) DO '
      '${updates.isEmpty ? 'NOTHING' : 'UPDATE SET ${updates.join(', ')}'};',
      effective.values.toList(growable: false),
    );
  }

  /// A result that staged nothing: the restore refused, or wrote over content
  /// that was not there to displace.
  static _RestoreResult _not(RecycleRestoreOutcome outcome) =>
      (outcome: outcome, keepEntryId: null);

  static Map<String, Object?>? _singleRow(
    Map<String, List<Map<String, Object?>>> tables,
    String table,
  ) {
    final rows = tables[table];
    if (rows == null || rows.isEmpty) return null;
    return rows.first;
  }

  /// The wire name behind an entity kind, including kinds this build does not
  /// sync: an entry staged by a build that did sync them stays restorable.
  static BusinessEntityKind? _kindForWire(String? wire) {
    if (wire == null) return null;
    for (final kind in BusinessEntityKind.values) {
      if (kind.wireName == wire) return kind;
    }
    return null;
  }

  /// A label for the bin list, from the row's own payload. Falls back to the id:
  /// the bin has no l10n of its own, and an id is still an honest handle.
  static String _entityTitle(String payload, String id) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) {
        for (final field in const ['name', 'title', 'label', 'key', 'id']) {
          final value = decoded[field];
          if (value is String && value.trim().isNotEmpty) return value;
        }
      }
    } catch (_) {
      // A payload that does not parse is not a reason to lose the row.
    }
    return id;
  }
}
