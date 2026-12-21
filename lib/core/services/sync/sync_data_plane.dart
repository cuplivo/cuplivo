import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../database/business_data.dart';
import '../../database/business_preferences.dart';
import '../../database/business_repository.dart';
import '../../database/chat_database_repository.dart';
import '../chat/chat_service.dart';
import '../recycle/recycle_service.dart';
import '../skills/skill_directory_sync.dart';
import 'blob_sync.dart';
import '../business_state_reloader.dart';
import 'sync_budget.dart';
import 'sync_family_registry.dart';
import 'sync_merge.dart';
import 'sync_models.dart';
import 'sync_file_plane.dart';
import 'sync_file_root_sources.dart';
import '../plugins/plugin_directory_sync.dart';
import '../plugins/plugin_folder_policy.dart';

/// Everything sync needs from the stores, in one place: manifest building,
/// subtree and business-row reading, transactional apply, and the reload tail
/// that makes applied rows visible without restarting the app (ADR-0003).
///
/// Both roles (initiator and responder) go through this class, which is what
/// guarantees the two sides plan against the same kind of inputs.
class SyncDataPlane {
  SyncDataPlane({
    required this.repository,
    required this.chatService,
    required this.businessRepository,
    this.businessPreferences,
    this.reloader,
    this.skillDirectories,
    this.pluginDirectories,
    this.filePlanes = const {},
    this.recycle,
    BlobFileHasher? fileHasher,
    this.blobPathResolver = defaultBlobPathResolver,
  }) : fileHasher = fileHasher ?? BlobFileHasher();

  final ChatDatabaseRepository repository;
  final ChatService chatService;
  final BusinessRepository businessRepository;

  /// Null only in tests that exercise conversations alone; sync writes to the
  /// business store without it, but the in-memory view cannot be refreshed and
  /// the restore fence cannot be observed.
  final BusinessPreferences? businessPreferences;

  /// Refreshes the in-memory business view and the providers that read it after
  /// a successful apply. Null in conversation-only tests.
  final BusinessStateReloader? reloader;

  /// Skill directory hashing, zip serving and atomic apply (slice 3). Null in
  /// conversation-only tests; skill bodies then hash as "missing", so a skill
  /// record still converges on its own but no body is transferred.
  final SkillDirectorySync? skillDirectories;

  /// Plugin folders, the same carriage as skill bodies one kind over: a
  /// plugin's record says it exists, its folder hash says which folder it is.
  /// Null in tests with no plugin support, where records still converge and
  /// no folder ever moves.
  final PluginDirectorySync? pluginDirectories;

  /// The file planes this build attached, one per root kind: the folder behind a
  /// workspace row (slice 18), and later the outputs folder behind a
  /// conversation. A kind that is absent moves no files at all — the records
  /// still travel — which is what a conversation-only test constructs.
  final Map<SyncFileRootKind, SyncFilePlane> filePlanes;

  /// The device-local recycle bin, when the app attached one. A skill's body
  /// travels into it together with the record a peer's deletion removes, so that
  /// deletion is undoable (ADR-0016); null in a harness with no bin, where the
  /// body is deleted and the row is staged on its own.
  final RecycleService? recycle;

  /// Content hashing for file blobs, memoised per (path, length, mtime).
  final BlobFileHasher fileHasher;

  /// URI → local file mapping for file blobs. Production is the sandbox
  /// resolver; a two-device test process injects one root per side.
  final BlobPathResolver blobPathResolver;

  /// Wire name of the skill entity kind — the single authority for it lives on
  /// `BusinessEntityKind`.
  static String get skillWire => BusinessEntityKind.skill.wireName;

  /// Wire name of the plugin entity kind, same single authority.
  static String get pluginWire => BusinessEntityKind.plugin.wireName;

  /// The two families this class still reads by name: the preference rows, which
  /// travel beside the entity map rather than inside it, and the part rows, which
  /// are what a landed asset reference hangs off.
  static final SyncFamily _preferenceFamily = syncFamilyOfTable(
    'preference_rows',
  );
  static final SyncFamily _messagePartFamily = syncFamilyOfTable(
    'message_part_rows',
  );
  static final SyncFamily _messageFamily = syncFamilyOfTable('message_rows');

  /// Sentinel directory hash for a skill whose body this device does not have.
  /// It is a legal digest value, so it rides the ordinary combined digest and
  /// makes "record without body" compare unequal to any real directory hash.
  static const String missingSkillBody = 'missing';

  int get schemaVersion => repository.syncSchemaVersion;

  /// The covered business rows this device holds without offering because no
  /// user has written them — factory state (`provider_rows` today).
  ///
  /// The manifest omits exactly these rows and the hello announces exactly
  /// these keys (`SyncHello.heldNotOffered`): a row missing from a manifest is
  /// otherwise the same statement as a row this device deleted, and the peer
  /// would remove its own copy. The set is read from the business store on every
  /// session rather than cached: a user edit must be able to start offering a
  /// row without a restart.
  Future<Set<String>> withheldBusinessKeys() =>
      businessRepository.syncWithheldBusinessKeys();

  /// Conversation, entity and preference state of this device, as a manifest.
  ///
  /// [withheldKeys] are the business keys this device holds without offering —
  /// the user's own choices (`SyncStore.readLocalOnlyKeys`) and the factory
  /// rows no user has written ([withheldBusinessKeys]). Their rows are left out
  /// of the manifest, so they can neither be requested by a peer nor planned
  /// into a send. The hello announces them separately, in `localOnly` and
  /// `heldNotOffered`: the first is bilateral, the second only tells the peer
  /// not to read the absence as a deletion.
  Future<SyncManifest> buildManifest({
    Set<String> withheldKeys = const {},
  }) async {
    final refs = await repository.syncConversationRefs();
    // One query per travelling family, composed into each conversation's
    // identity. Which families, and what each contributes, is the registration's
    // answer — so a family that starts travelling enters the digest without this
    // method naming it.
    final contributions = <String, Map<String, String>>{};
    final messageCounts = <String, int>{};
    for (final family in syncedConversationFamilies) {
      if (family.isSubtreeRoot ||
          family.identity == SyncIdentityContribution.none) {
        continue;
      }
      for (final input in await repository.syncFamilyDigestInputs(family)) {
        (contributions[input.conversationId] ??= {})[family.name] =
            input.digestInput;
        if (family == _messageFamily) {
          messageCounts[input.conversationId] = input.rowCount;
        }
      }
    }
    final entityRefs = await businessRepository.syncEntityRefs(
      skipKeys: withheldKeys,
    );
    final preferenceRefs = await businessRepository.syncPreferenceRefs();
    // A skill's manifest digest combines its record payload with its directory
    // hash: the record clock does not track content edits, so the directory
    // hash is the only thing that can make a body edit visible to the plan.
    final skillIds = {
      for (final ref in entityRefs)
        if (ref.kindWire == skillWire) ref.id,
    };
    final pluginIds = {
      for (final ref in entityRefs)
        if (ref.kindWire == pluginWire) ref.id,
    };
    final dirHashes = await _directoryHashes(skillIds);
    final pluginDirHashes = await _pluginDirectoryHashes(pluginIds);
    final entities = <String, Map<String, SyncManifestEntry>>{};
    for (final ref in entityRefs) {
      // A folder edit does not move the record's clock, so the folder hash is
      // the only thing that can make it visible to the plan — for a skill
      // body and a plugin folder alike, through the one predicate the
      // checkpoint composes with.
      final diskHash = !digestCoversDirectory(ref.kindWire)
          ? null
          : (ref.kindWire == pluginWire
                    ? pluginDirHashes[ref.id]
                    : dirHashes[ref.id]) ??
                missingSkillBody;
      final digest = diskHash == null
          ? ref.digest
          : combineSkillDigest(ref.digest, diskHash);
      (entities[ref.kindWire] ??=
          <String, SyncManifestEntry>{})[ref.id] = SyncManifestEntry(
        updatedAtUs: ref.updatedAtUs,
        // Unused for business rows: they have no sub-rows to count.
        messageCount: 0,
        digest: digest,
      );
    }
    return SyncManifest(
      {
        for (final ref in refs)
          ref.conversationId: SyncManifestEntry(
            updatedAtUs: ref.updatedAtUs,
            messageCount: messageCounts[ref.conversationId] ?? 0,
            digest: composeConversationDigest(
              contributions[ref.conversationId] ?? const {},
            ),
          ),
      },
      entities: entities,
      preferences: {
        for (final ref in preferenceRefs)
          // The hold is one rule for every business key, entities and synced
          // preferences alike: a key this device withholds is not in the
          // manifest, and the hello says why. Filtering only the entity face
          // would leave the manifest claiming a preference this device keeps.
          if (!withheldKeys.contains(
            syncBusinessKey(kSyncPreferenceWire, ref.key),
          ))
            ref.key: SyncManifestEntry(
              updatedAtUs: ref.updatedAtUs,
              messageCount: 0,
              digest: ref.digest,
            ),
      },
    );
  }

  /// One conversation as a wire subtree, or null when it no longer exists.
  ///
  /// Every family in [syncedConversationFamilies] is read, and nothing else is:
  /// what a subtree carries is the registration's answer, so a family that
  /// starts travelling is read here without touching this method.
  Future<SyncSubtreePayload?> readSubtree(String conversationId) async {
    final conversation = await repository.syncReadWireConversationRow(
      conversationId,
    );
    if (conversation == null) return null;
    final families = <String, List<Map<String, dynamic>>>{};
    for (final family in syncedConversationFamilies) {
      if (family.isSubtreeRoot) continue;
      families[family.name] = await repository.syncReadFamilyRows(
        family,
        conversationId,
      );
    }
    final messageFamily = syncFamilyOfTable('message_rows');
    return SyncSubtreePayload(
      conversation: conversation,
      families: families,
      // A whole-conversation payload still has to name the sender's id set: the
      // receiver's deletion oracle reads it, and a payload that carried none
      // would read as "the sender holds nothing" — the one statement that
      // deletes every row.
      ids: [
        for (final row in families[messageFamily.name] ?? const [])
          row['id'] as String,
      ],
    );
  }

  /// How many message rows one database round trip fetches while a page is
  /// being filled. Small enough that a page of huge rows still stops near its
  /// budget, large enough that an ordinary conversation is one query.
  static const int _kMessageChunk = 256;

  static bool _isPagedFamily(SyncFamily family) =>
      family.table == 'message_rows' || family.table == 'message_part_rows';

  /// One page of [conversationId]'s subtree, or null when it no longer exists.
  ///
  /// A conversation crosses in as many pages as its size needs. [after] is the
  /// last message id the peer is confirmed to hold, and the page stops once its
  /// rows reach [rowBudget] bytes — a page is measured, never guessed, so no
  /// single body approaches the receiving side's cap.
  ///
  /// The page that finds no more messages is the **last** one, and it carries
  /// three things the others must not: every message id this device holds
  /// ([SyncSubtreePayload.ids], the incoming set the receiver's deletion oracle
  /// reads), the families that hang off a message revision (a document naming a
  /// message the peer does not have yet is silently dropped by the apply's
  /// foreign-key gate), and the rows a keyset cursor cannot see — a message
  /// written during the transfer can sort *below* [after], so [sentIds] (what
  /// earlier pages of this same transfer were confirmed to carry) is subtracted
  /// from what the device holds and the difference rides here.
  Future<({SyncSubtreePayload payload, String? nextAfter, int overflow})?>
  readSubtreePage(
    String conversationId, {
    required String? after,
    required int rowBudget,
    required int pageBytes,
    Set<String> sentIds = const {},
  }) async {
    final conversation = await repository.syncReadWireConversationRow(
      conversationId,
    );
    if (conversation == null) return null;

    // Page 0 carries everything that hangs off the conversation alone. The
    // families that hang off a message revision cannot ride here: a document
    // naming a message the peer does not have yet is dropped by the apply's
    // foreign-key gate, silently, and the page that carried it proves nothing.
    final shared = <String, List<Map<String, dynamic>>>{};
    var fixed = wireBytesOf(conversation);
    if (after == null) {
      for (final family in syncedConversationFamilies) {
        if (family.isSubtreeRoot || _isPagedFamily(family)) continue;
        if (family.messageRevisionColumn != null) continue;
        final rows = await repository.syncReadFamilyRows(
          family,
          conversationId,
        );
        if (rows.isEmpty) continue;
        shared[family.name] = rows;
        for (final row in rows) {
          fixed += wireBytesOf(row) + 1;
        }
      }
    }

    final prefix = <Map<String, dynamic>>[];
    String? cursor = after;
    var more = false;
    while (true) {
      final chunk = await repository.syncReadMessageChunk(
        conversationId,
        after: cursor,
        limit: _kMessageChunk,
      );
      if (chunk.isEmpty) break;
      // The prose lives in the parts, and it is most of a page: a fill that
      // counts the rows alone loads four to five times the budget, and the
      // trim then removes what should never have been read — encoding the
      // lot once to measure it. Reading each chunk's parts here is one query
      // per chunk and makes the page end where the budget does.
      final chunkParts = await repository.syncReadPartRowsByIds(
        conversationId,
        [for (final row in chunk) row['id'] as String],
      );
      final partBytes = <String, int>{};
      for (final part in chunkParts) {
        final id = part['revision_id'] as String;
        partBytes[id] = (partBytes[id] ?? 0) + wireBytesOf(part) + 1;
      }
      for (final row in chunk) {
        final bytes =
            wireBytesOf(row) + 1 + (partBytes[row['id'] as String] ?? 0);
        if (prefix.isNotEmpty && fixed + bytes > rowBudget) {
          more = true;
          break;
        }
        prefix.add(row);
        fixed += bytes;
        cursor = row['id'] as String;
      }
      if (more || chunk.length < _kMessageChunk) break;
    }

    // The rows an earlier page of this transfer stepped over: a message written
    // while it ran sorts below the cursor and would be skipped by every page. It
    // rides the last page, and is named in that page's id set.
    var ids = <String>[];
    final revisions = <String, List<Map<String, dynamic>>>{};
    var rest = const <Map<String, dynamic>>[];
    if (!more) {
      ids = await repository.syncReadMessageIds(conversationId);
      final carried = {
        ...sentIds,
        for (final row in prefix) row['id'] as String,
      };
      final late = [
        for (final id in ids)
          if (!carried.contains(id)) id,
      ];
      if (late.isNotEmpty) {
        rest = await repository.syncReadMessagesByIds(conversationId, late);
      }
      for (final family in syncedConversationFamilies) {
        if (family.isSubtreeRoot || _isPagedFamily(family)) continue;
        if (family.messageRevisionColumn == null) continue;
        final rows = await repository.syncReadFamilyRows(
          family,
          conversationId,
        );
        if (rows.isEmpty) continue;
        revisions[family.name] = rows;
      }
    }

    // Parts come in the two shapes the rows do, and neither reader covers both:
    // one contiguous interval for the page's own run, and a lookup by id for the
    // rows a cursor stepped over. A page that read them by interval alone would
    // lose *every* part it has whenever a late row rode along — that row sorts
    // below the page, so the interval from its first id to its last covers
    // nothing at all.
    final partsByRevision = <String, List<Map<String, dynamic>>>{};
    void collect(Iterable<Map<String, dynamic>> parts) {
      for (final part in parts) {
        final revision = part['revision_id'];
        if (revision is! String) continue;
        (partsByRevision[revision] ??= <Map<String, dynamic>>[]).add(part);
      }
    }

    if (prefix.isNotEmpty) {
      collect(
        await repository.syncReadPartRowsBetween(
          conversationId,
          prefix.first['id'] as String,
          prefix.last['id'] as String,
        ),
      );
    }
    if (rest.isNotEmpty) {
      collect(
        await repository.syncReadPartRowsByIds(conversationId, [
          for (final row in rest) row['id'] as String,
        ]),
      );
    }

    // One entry per message with its parts and its exact wire cost, so the trim
    // below is arithmetic rather than another round trip: a page that has to
    // drop a row must not re-read the database, still less re-encode the page,
    // to find out what that row cost.
    final entries = <({Map<String, dynamic> row, int cost})>[];
    for (final row in [...prefix, ...rest]) {
      final id = row['id'] as String;
      var cost = wireBytesOf(row) + 1;
      for (final part
          in partsByRevision[id] ?? const <Map<String, dynamic>>[]) {
        cost += wireBytesOf(part) + 1;
      }
      entries.add((row: row, cost: cost));
    }

    final messageFamily = syncFamilyOfTable('message_rows');
    final partFamily = syncFamilyOfTable('message_part_rows');

    SyncSubtreePayload payloadFor(bool last) {
      final parts = <Map<String, dynamic>>[
        for (final entry in entries)
          ...?partsByRevision[entry.row['id'] as String],
      ];
      return SyncSubtreePayload(
        conversation: conversation,
        families: {
          ...shared,
          if (last) ...revisions,
          if (entries.isNotEmpty)
            messageFamily.name: [for (final entry in entries) entry.row],
          if (parts.isNotEmpty) partFamily.name: parts,
        },
        more: !last,
        ids: last ? ids : const [],
      );
    }

    var last = !more;
    // Measured once, then kept exact by arithmetic: the page's static part — the
    // root row, the family keys, the revision families and the id footer — is the
    // same whatever rows are kept, so a trim can subtract a row's cost without
    // re-encoding the page. Guessing that static part instead of measuring it is
    // what made a page four times smaller than its budget.
    var total = conversationWireBytes(payloadFor(last));
    var overflow = 0;
    while (true) {
      if (total <= pageBytes) break;
      // A last page is not special: when it cannot fit, it becomes an ordinary
      // one and the page after it finishes the job — but only while there is a
      // row left to carry. A page that says "more" with nothing in it hands back
      // no cursor, and the sender would re-read the same page for ever.
      if (last && entries.isNotEmpty) {
        last = false;
        total = conversationWireBytes(payloadFor(false));
        if (total <= pageBytes) break;
      }
      if (entries.length <= 1) {
        overflow = total - pageBytes;
        break;
      }
      total -= entries.removeLast().cost;
    }
    // Belt to the loop's braces: a page that is not last must carry a row.
    if (!last && entries.isEmpty) {
      last = true;
      overflow = total - pageBytes;
      if (overflow < 0) overflow = 0;
    }

    final payload = payloadFor(last);
    // The cursor names the last id of the *ascending* run this page carried —
    // carried, not read: the trim removes from the end of the run, and a
    // cursor past the removed rows steps over them, so they can only come
    // back as the next page's late set. A late row sorts below the resume
    // point by definition, so it never decides the cursor either.
    final keptPrefix = entries.length < prefix.length
        ? entries.length
        : prefix.length;
    final cursorLast = keptPrefix == 0
        ? after
        : prefix[keptPrefix - 1]['id'] as String;
    return (
      payload: payload,
      nextAfter: last ? null : cursorLast,
      overflow: overflow,
    );
  }

  /// Whether a generation is writing to this conversation right now. Such a
  /// conversation is neither sent nor applied in this round; its checkpoint
  /// entry is left untouched so the next session retries it.
  Future<bool> isStreaming(String conversationId) =>
      repository.syncConversationIsStreaming(conversationId);

  /// The checkpoint entry for a conversation whose local state already equals
  /// the peer's post-session state (nothing to send, or we are the sender).
  Future<SyncCheckpointConversation?> checkpointFromLocal(
    String conversationId,
  ) async {
    final conversation = await repository.syncReadConversationRow(
      conversationId,
    );
    if (conversation == null) return null;
    return buildCheckpointConversation(
      conversationRow: conversation,
      messageRows: await repository.syncReadMessageRows(conversationId),
      digest: await repository.syncConversationDigest(conversationId),
    );
  }

  /// Applies incoming subtrees one conversation at a time, then reloads the
  /// chat caches once. Returns per-conversation outcomes keyed by id so the
  /// caller can advance checkpoints precisely (deferred conversations keep
  /// their previous entry).
  ///
  /// The conversations the peer sent ride along with the reload: they are what
  /// tells an open window to rebuild, instead of leaving the user reading
  /// pre-sync content until they switch conversations and back. "The peer sent
  /// it" is the trigger rather than "a counter moved", because the counters
  /// cannot express every change the user sees — a subtree that only carries
  /// parts or asset references for a revision already here, and a repaired
  /// message order (which has its own flag for exactly this reason), both
  /// change what is rendered while every counter stays at zero. A deferred
  /// conversation stays out: its apply wrote nothing locally.
  Future<Map<String, SyncSubtreeApplyOutcome>> applySubtrees(
    List<SyncSubtreePayload> subtrees, {
    required String myDeviceId,
    required String peerDeviceId,
    required Map<String, Map<String, int>> checkpointRowsByConversation,
    bool composeDigest = true,
    bool Function()? cancelled,
  }) async {
    final outcomes = <String, SyncSubtreeApplyOutcome>{};
    final touched = <String>{};
    for (final subtree in subtrees) {
      // Between conversations, never inside one: each apply is its own
      // transaction, and a cancellation that landed in the middle of one would
      // leave a conversation half-written — worse than finishing it.
      if (cancelled?.call() ?? false) break;
      final conversationId = subtree.conversation['id'] as String;
      final outcome = await repository.syncApplySubtree(
        payload: subtree,
        myDeviceId: myDeviceId,
        peerDeviceId: peerDeviceId,
        checkpointRows:
            checkpointRowsByConversation[conversationId] ?? const {},
        composeDigest: composeDigest,
      );
      outcomes[conversationId] = outcome;
      if (!outcome.deferred) touched.add(conversationId);
    }
    if (touched.isNotEmpty) {
      await chatService.reloadAfterExternalChange(
        touchedConversations: touched,
      );
    }
    return outcomes;
  }

  /// Deletes a conversation the peer deleted. Returns false when the deletion
  /// yielded to a running generation and must be retried next session.
  Future<bool> deleteConversation(String conversationId) =>
      repository.syncApplyPeerDeletion(conversationId);

  /// Re-reads chat caches after this device deleted conversations (or applied
  /// subtrees) outside the normal UI write path.
  Future<void> reload() => chatService.reloadAfterExternalChange();

  // ---- business rows (entities + preferences, slice 2) ----

  /// Whether a restore currently holds the business write fence. Applying
  /// business rows then defers: the session keeps its previous checkpoint
  /// entries and retries next time, rather than writing over a restore.
  bool get businessWritesBlocked =>
      businessPreferences?.writesBlockedForRestore ?? false;

  /// The named rows, ready to travel, together with the identity of every row
  /// actually included: a row deleted between planning and reading is in
  /// neither, so the caller can tell what was truly sent.
  ///
  /// [skipKeys] are the **manual** holds on one of the two devices: a row the
  /// user chose to keep. The plan already leaves them out of the outgoing set,
  /// and the fetch request can name anything the peer likes, so this is the one
  /// gate that answers the request itself: what this machine keeps does not
  /// leave because a peer asked for it by name. Factory-held rows do not need
  /// this gate — the repository never serves one (`syncReadEntityRows`), and a
  /// row this device withholds as factory is one it may still be given.
  Future<({SyncBusinessPayload payload, Set<String> keys})> readBusinessRows({
    required Map<String, Set<String>> entityIds,
    required Set<String> preferenceKeys,
    Set<String> skipKeys = const {},
  }) async {
    final entities = <String, List<Map<String, dynamic>>>{};
    final keys = <String>{};
    for (final entry in entityIds.entries) {
      if (entry.value.isEmpty) continue;
      final idColumn = _entityIdColumn(entry.key);
      if (idColumn == null) continue;
      final wanted = skipKeys.isEmpty
          ? entry.value
          : {
              for (final id in entry.value)
                if (!skipKeys.contains(syncBusinessKey(entry.key, id))) id,
            };
      if (wanted.isEmpty) continue;
      final rows = await businessRepository.syncReadEntityRows(
        entry.key,
        wanted,
      );
      if (rows.isEmpty) continue;
      entities[entry.key] = rows;
      for (final row in rows) {
        final id = row[idColumn];
        if (id is String) keys.add(syncBusinessKey(entry.key, id));
      }
    }
    final wantedPreferences = skipKeys.isEmpty
        ? preferenceKeys
        : {
            for (final key in preferenceKeys)
              if (!skipKeys.contains(syncBusinessKey(kSyncPreferenceWire, key)))
                key,
          };
    final preferences = await businessRepository.syncReadPreferenceRows(
      wantedPreferences,
    );
    for (final row in preferences) {
      final key = row['key'];
      if (key is String) keys.add(syncBusinessKey(kSyncPreferenceWire, key));
    }
    return (
      payload: SyncBusinessPayload(
        entities: entities,
        preferences: preferences,
      ),
      keys: keys,
    );
  }

  /// The identities carried by an incoming payload.
  Set<String> businessKeysOf(SyncBusinessPayload payload) {
    final keys = <String>{};
    for (final entry in payload.entities.entries) {
      final idColumn = _entityIdColumn(entry.key);
      if (idColumn == null) continue;
      for (final row in entry.value) {
        final id = row[idColumn];
        if (id is String) keys.add(syncBusinessKey(entry.key, id));
      }
    }
    for (final row in payload.preferences) {
      final key = row['key'];
      if (key is String) keys.add(syncBusinessKey(kSyncPreferenceWire, key));
    }
    return keys;
  }

  /// The primary-key column of a wire kind, or null when this build does not
  /// sync that kind — business or Create.
  static String? _entityIdColumn(String kindWire) =>
      BusinessRepository.syncedEntityIdColumn(kindWire);

  /// Applies an incoming business payload, then refreshes the in-memory view
  /// and the providers that read it — once, and only when something changed.
  ///
  /// [skipKeys] filters the payload first: a **manually** held key — one the
  /// user chose to keep on one of the two devices — is never written here. The
  /// plan already keeps such rows out of both directions, so this is the
  /// boundary that holds the promise on its own. A factory-held row is not in
  /// this set: it is only send-side withheld, and the repository's apply makes
  /// it lose the comparison so the peer's real row replaces it (#1152).
  Future<SyncBusinessApplyOutcome> applyBusiness(
    SyncBusinessPayload payload, {
    required String myDeviceId,
    required String peerDeviceId,
    Set<String> skipKeys = const {},
  }) async {
    if (businessWritesBlocked) {
      return SyncBusinessApplyOutcome.deferredOutcome;
    }
    final applicable = withoutWithheldRows(payload, skipKeys);
    if (applicable.entities.isEmpty && applicable.preferences.isEmpty) {
      return SyncBusinessApplyOutcome.nothing;
    }
    Future<SyncBusinessApplyOutcome> write() =>
        businessRepository.syncApplyBusinessRows(
          entities: applicable.entities,
          preferences: applicable.preferences,
          myDeviceId: myDeviceId,
          peerDeviceId: peerDeviceId,
        );
    // Writes ride the same queue as local entity edits, so a provider's
    // whole-list rewrite cannot interleave with an apply in the middle.
    final preferences = businessPreferences;
    final outcome = preferences == null
        ? await write()
        : await preferences.serializeExternalWrite(write);
    if (outcome.deferred) return outcome;
    if (outcome.changed) await reloadBusiness();
    return outcome;
  }

  /// Deletes one business row the peer no longer has. A skill's body goes with
  /// its record — a row-less directory would be resurrected as a fresh record by
  /// the skills rescan, and a directory-less row installs a broken skill — and
  /// the pair goes into the recycle bin as **one** entry, so that deletion is
  /// undoable on this device (ADR-0016). A
  /// *managed workspace's* folder goes with its record for the same two
  /// reasons — a directory-less workspace looks empty in the app, and a
  /// row-less folder is invisible there while sitting on the disk.
  ///
  /// **Except when the user has switched content sync off for that workspace.**
  /// The switch promises that this device's files are its own, and a peer-driven
  /// deletion is exactly the case that promise has to cover: the row goes (it is
  /// gone on the peer, and a row that stayed would be re-advertised and come
  /// back), the folder stays, and the outcome says so ([folderKept]) so the
  /// session report can name it. Deleting it would make "off" mean "protected
  /// only from transfers, and removed when the peer tidies up", which is not
  /// what the switch says anywhere it is explained.
  ///
  /// The delete rides the same serialized write queue as applies and local
  /// entity edits (ADR-0003): a provider's whole-list read-modify-write must
  /// not interleave with a sync deletion either, or it re-inserts the row the
  /// checkpoint entry already dropped.
  Future<BusinessRowDeleteOutcome> deleteBusinessRow(
    String kindWire,
    String id, {

    /// What this pairing last agreed for the workspace's files, when the row is
    /// a workspace. Carried from the checkpoint the session read at its start.
    Map<String, SyncAgreedFile> agreedFiles = const {},
  }) async {
    Future<BusinessRowDeleteOutcome> delete() async {
      if (kindWire == kSyncPreferenceWire) {
        return BusinessRowDeleteOutcome(
          removed: await businessRepository.syncDeletePreference(id),
        );
      }
      // Read before the delete: the row is what says whether the folder is
      // Cuplivo's to remove (a linked workspace's is the user's own).
      final managesFolder =
          kindWire == WorkspaceFileRootSource.wire &&
          await _isManagedWorkspace(id);
      // A skill's body leaves this device with its record, in **one** entry: a
      // row staged on its own restores into a skill with no directory, which is
      // what a peer's deletion used to produce. The body moves first, because
      // the entry that preserves it carries the row — so the row must not also
      // be staged on its own that way.
      final preservedBody = kindWire != skillWire
          ? null
          : await recycle?.stageSkillBody(
              skillId: id,
              origin: RecycleOrigin.remote,
              reason: RecycleReason.deleted,
            );
      // A plugin folder is the same shape one kind over: the record goes with
      // the code, or this device reinstalls a plugin it never asked to keep.
      // Without this branch the row went and the folder stayed, and the next
      // `catalog.scan()` put the plugin — and its row — straight back.
      final pluginFolder = kindWire == pluginWire
          ? pluginDirectories?.folderOf(id)
          : null;
      final pluginManifest = pluginFolder == null
          ? null
          : await readPluginManifest(pluginFolder);
      final preservedFolder = pluginFolder == null
          ? null
          : await recycle?.stagePluginFolder(
              pluginId: id,
              // The folder's own manifest names it and says which version the
              // code is; the record row is device-local bookkeeping, not that.
              name: pluginManifest?.displayName() ?? id,
              version: pluginManifest?.version ?? '',
              source: pluginFolder,
              origin: RecycleOrigin.remote,
              reason: RecycleReason.deleted,
              keepInPlace: pluginFolderKeepsInPlace,
            );
      final carriesRow = kindWire == skillWire || kindWire == pluginWire;
      final preserved = kindWire == skillWire ? preservedBody : preservedFolder;
      final removed = await businessRepository.syncDeleteEntity(
        kindWire,
        id,
        stageRow: !carriesRow || preserved == null,
      );
      if (!removed) return const BusinessRowDeleteOutcome(removed: false);
      if (kindWire == skillWire) {
        // The bin did not take the body (no bin wired, an unwritable directory):
        // the row is gone, so the directory has to go too, or the rescan
        // resurrects what was just deleted as a fresh import.
        if (preservedBody == null) {
          await skillDirectories?.deleteDirectory(id);
        }
      } else if (kindWire == pluginWire) {
        // The code has gone into the bin (or, when the bin refused, is dropped):
        // what stays is the plugin's own `data/`, exactly as a local uninstall
        // with "keep data" leaves it. Deleting the whole folder here would
        // destroy data the bin never promised to carry — the entry holds code
        // only — so the undo would restore a plugin whose user data vanished.
        if (pluginFolder != null) {
          try {
            await deletePluginCode(pluginFolder);
          } catch (error) {
            // A folder another process is holding must not abort the session:
            // the row is already gone, and the next scan is what notices a
            // folder that outlived it.
            debugPrint('sync: could not remove the code of plugin $id: $error');
          }
        }
      } else if (managesFolder) {
        final content = filePlane(SyncFileRootKind.workspace);
        final off =
            content != null && (await content.disabledRootIds()).contains(id);
        if (off) {
          return const BusinessRowDeleteOutcome(
            removed: true,
            folderKept: true,
          );
        }
        // The folder is about to go with `delete(recursive: true)`, which destroys
        // local files in bulk and leaves none of them in the bin. A file the two
        // sides never agreed on is an edit, and an edit beats a delete: the folder
        // stays, the row still goes (that is the peer's intent and, unlike a
        // refused row, it cannot make the session retry forever), and the report
        // names it. Same rule the file face applies per file — there is no
        // per-file pass here, because the peer shares no table for this workspace
        // to plan against.
        if (content != null &&
            await content.holdsUnagreedContent(id, agreedFiles)) {
          return const BusinessRowDeleteOutcome(
            removed: true,
            folderKept: true,
          );
        }
        await content?.deleteContent(id);
      }
      return const BusinessRowDeleteOutcome(removed: true);
    }

    final preferences = businessPreferences;
    return preferences == null
        ? await delete()
        : await preferences.serializeExternalWrite(delete);
  }

  /// Whether the local row [id] is a workspace Cuplivo owns the directory of.
  Future<bool> _isManagedWorkspace(String id) async {
    final rows = await businessRepository.syncReadEntityRows(
      WorkspaceFileRootSource.wire,
      {id},
    );
    if (rows.isEmpty) return false;
    final payload = rows.first['payload'];
    return payload is String && !isLinkedWorkspace(payload);
  }

  /// Whether a kind's row digest combines the row with a **directory** hash: a
  /// skill's body, a plugin's folder.
  ///
  /// The three places that compose a digest must agree exactly —
  /// [buildManifest], [checkpointBusinessFromLocal] and [_businessEntryFromRow]
  /// — because the plan compares them: `mineDigest`, `peerDigest` and
  /// `checkpointDigest` are the same value read three ways. One of them leaving
  /// the folder out is not a smaller digest, it is a digest that can never equal
  /// the others, so "unchanged since the agreement" is never true: the
  /// deletion branch reads the peer's copy as an edit (`iSend`, not `iDelete`)
  /// and the deletion is applied on neither side. That is what a plugin's row
  /// did while only the manifest combined its folder — and it stayed that way
  /// after the re-stamping above was fixed, which is why the rule lives here.
  ///
  /// Reachable on purpose: the engine folds the folders a session advertises
  /// through it, so a kind this predicate does not name is a kind whose sent
  /// entry records [missingSkillBody] where its manifest records the real hash.
  static bool digestCoversDirectory(String kindWire) =>
      kindWire == skillWire || kindWire == pluginWire;

  /// The checkpoint entry for a business row whose local state is the state
  /// both sides now agree on, or null when the row does not exist here.
  ///
  /// This is the **action** face: it asks what is here *now*, which is the right
  /// question for a row nobody just sent — a `none` (nothing differs) or a row
  /// the peer sent and this device applied. A row this device *sent* is answered
  /// by [checkpointBusinessFromSent] instead, and the two are not
  /// interchangeable.
  ///
  /// [directoryHash] is the folder hash to compose with, when the caller has
  /// already read this session's batch ([readDirectoryHashesByKey]). Without it
  /// the folder is hashed here — one sweep per row, which is why a session that
  /// asks about many rows passes the batch in.
  Future<SyncCheckpointEntry?> checkpointBusinessFromLocal(
    String kindWire,
    String id, {
    String? directoryHash,
  }) async {
    if (kindWire == kSyncPreferenceWire) {
      final rows = await businessRepository.syncReadPreferenceRows({id});
      if (rows.isEmpty) return null;
      return _businessEntryFromRow(kindWire: kindWire, row: rows.first);
    }
    final rows = await businessRepository.syncReadEntityRows(kindWire, {id});
    if (rows.isEmpty) return null;
    if (!BusinessRepository.isSyncedEntityWire(kindWire)) return null;
    return _businessEntryFromRow(
      kindWire: kindWire,
      row: rows.first,
      directoryHash: digestCoversDirectory(kindWire)
          ? directoryHash ?? await _directoryHashOf(kindWire, id)
          : null,
    );
  }

  /// The folder hash [kindWire]'s digest covers for [id], or null for a kind
  /// with no directory. A folder this device does not have reads as
  /// [missingSkillBody], which is a legal digest value and compares unequal to
  /// any real folder.
  Future<String?> _directoryHashOf(String kindWire, String id) async =>
      (await readDirectoryHashesByKey({
        kindWire: {id},
      }))[syncBusinessKey(kindWire, id)];

  /// This device's folder hashes for [idsByKind], keyed by [syncBusinessKey].
  ///
  /// One read per kind per session instead of one per row: each of these
  /// sweeps the folder store (`_pluginDirectoryHashes`), so a session that
  /// planned a hundred plugin rows used to sweep a hundred times — twice over,
  /// once for a deletion guard and once for the entry it records. Kinds whose
  /// digest does not cover a directory are ignored.
  Future<Map<String, String>> readDirectoryHashesByKey(
    Map<String, Set<String>> idsByKind,
  ) async {
    final hashes = <String, String>{};
    for (final entry in idsByKind.entries) {
      if (!digestCoversDirectory(entry.key) || entry.value.isEmpty) continue;
      final folders = entry.key == pluginWire
          ? await _pluginDirectoryHashes(entry.value)
          : await _directoryHashes(entry.value);
      for (final id in entry.value) {
        hashes[syncBusinessKey(entry.key, id)] =
            folders[id] ?? missingSkillBody;
      }
    }
    return hashes;
  }

  /// Per-kind folder-hash tables folded into one map keyed by [syncBusinessKey]
  /// — what the checkpoint records for the rows a payload advertised. Kinds the
  /// predicate does not name are dropped, so the entry can never invent a
  /// digest for a kind whose manifest does not combine one.
  static Map<String, String> directoryHashesByKey(
    Map<String, Map<String, String>> hashesByKind,
  ) => {
    for (final kind in hashesByKind.entries)
      if (digestCoversDirectory(kind.key))
        for (final hash in kind.value.entries)
          syncBusinessKey(kind.key, hash.key): hash.value,
  };

  /// The checkpoint entry for a business row **as it was sent**, or null when
  /// [sent] does not carry it.
  ///
  /// The **evidence** face, and the reason it is a separate name is the whole of
  /// this slice. A checkpoint entry is a claim about what the *peer* holds, so
  /// it has to be read from the payload that crossed the wire. Re-reading the
  /// row instead records a write the user made while the session ran — between
  /// the read and the advance, which is the push beat's whole duration — as
  /// content the peer has seen. The peer never received it, and the damage is
  /// not merely a missed send: the next session plans `mine == checkpoint` and
  /// concludes the *peer* has newer content, so this device pulls the peer's
  /// stale row over the edit it never sent.
  ///
  /// The conversation face has read its checkpoint from the sent subtree since
  /// slice 1 for exactly this reason ([SyncEngine] passes `sentSubtrees`); the
  /// business face was the only violator.
  ///
  /// [directoryHash] is the skill body hash that travelled with the row. A
  /// skill sent with no hash advertised carried no body the peer agreed to,
  /// which is what [missingSkillBody] records.
  SyncCheckpointEntry? checkpointBusinessFromSent({
    required SyncBusinessPayload sent,
    required String kindWire,
    required String id,
    String? directoryHash,
  }) {
    final row = _sentRow(sent, kindWire, id);
    if (row == null) return null;
    return _businessEntryFromRow(
      kindWire: kindWire,
      row: row,
      // A skill's advertised hash is the one that travelled; a nil hash here
      // means nothing was advertised, not that the body is missing.
      directoryHash: directoryHash ?? missingSkillBody,
    );
  }

  /// The row [sent] carries for `(kindWire, id)`, or null when the payload does
  /// not include it — a row deleted between the manifest and the read.
  static Map<String, dynamic>? _sentRow(
    SyncBusinessPayload sent,
    String kindWire,
    String id,
  ) {
    if (kindWire == kSyncPreferenceWire) {
      for (final row in sent.preferences) {
        if (row['key'] == id) return row;
      }
      return null;
    }
    final idColumn = _entityIdColumn(kindWire);
    if (idColumn == null) return null;
    for (final row in sent.entities[kindWire] ?? const []) {
      if (row[idColumn] == id) return row;
    }
    return null;
  }

  /// One checkpoint entry from one wire row.
  ///
  /// The single place an entry is built for a business row, so both faces agree
  /// on what an entry *is* and differ only in which row they were handed. A
  /// shape this build cannot digest answers null, which leaves the caller's
  /// previous entry in place rather than inventing one.
  SyncCheckpointEntry? _businessEntryFromRow({
    required String kindWire,
    required Map<String, dynamic> row,
    String? directoryHash,
  }) {
    final clock = row['updated_at'];
    if (clock is! num) return null;
    final updatedAtUs = clock.toInt();
    if (kindWire == kSyncPreferenceWire) {
      final value = row['value'];
      if (value is! String) return null;
      return SyncCheckpointEntry(
        updatedAtUs: updatedAtUs,
        digest: businessContentDigest(value),
      );
    }
    final payload = row['payload'];
    final sortOrder = row['sort_order'];
    if (payload is! String || sortOrder is! num) return null;
    final payloadDigest = entityRowDigest(payload, sortOrder.toInt());
    if (!digestCoversDirectory(kindWire)) {
      return SyncCheckpointEntry(
        updatedAtUs: updatedAtUs,
        digest: payloadDigest,
      );
    }
    return SyncCheckpointEntry(
      updatedAtUs: updatedAtUs,
      digest: combineSkillDigest(
        payloadDigest,
        directoryHash ?? missingSkillBody,
      ),
    );
  }

  /// Refreshes the in-memory business view and every provider that reads it.
  /// One call per session that changed business state.
  ///
  /// [landedPluginFolders] are the folders this session installed: a page that
  /// is running one of them has to be dropped, because a runtime keeps the
  /// document it loaded.
  Future<void> reloadBusiness({
    Set<String> landedPluginFolders = const {},
  }) async {
    final active = reloader;
    if (active != null) {
      await active.reloadAll(landedPluginFolders: landedPluginFolders);
      return;
    }
    await businessPreferences?.reload();
  }

  // ---- file content, one plane per root kind ----

  /// The plane for one root kind, or null when this build attached none.
  SyncFilePlane? filePlane(SyncFileRootKind kind) => filePlanes[kind];

  /// This device's roots of [kind], with their content indexed (stat-only, off
  /// the UI isolate). [includeRoots] names the roots this session must consider
  /// besides the ones that hold files: what the pairing last agreed, and what
  /// the peer advertised.
  Future<List<SyncFileRootSnapshot>> fileSnapshots(
    SyncFileRootKind kind, {
    Set<String> includeRoots = const {},
  }) async =>
      await filePlane(kind)?.snapshots(includeRoots: includeRoots) ?? const [];

  /// The file tables to advertise for [snapshots] — one entry per root this
  /// device shares, none for the rest — and how many shared roots the session's
  /// table cap dropped. The count is what the report needs: a dropped root is
  /// advertised as "not shared", so the peer silently plans nothing for it.
  ({SyncWorkspaceFileTables tables, int droppedRoots}) fileTables(
    SyncFileRootKind kind,
    List<SyncFileRootSnapshot> snapshots,
  ) =>
      filePlane(kind)?.tablesOf(snapshots) ??
      (tables: const {}, droppedRoots: 0);

  /// Publishes [snapshots] as the files this device will serve [peerDeviceId]
  /// until the next publish — called before the beat in which that peer may
  /// fetch, so a file it decides it needs is one this device just advertised.
  void publishFiles(
    String peerDeviceId,
    SyncFileRootKind kind,
    List<SyncFileRootSnapshot> snapshots,
  ) => filePlane(kind)?.publish(peerDeviceId, snapshots);

  /// Drops the tables this device advertised to [peerDeviceId]: the session that
  /// published them is over, so nothing they promised may still be served.
  void clearFilePublication(String peerDeviceId) {
    for (final plane in filePlanes.values) {
      plane.clearServed(peerDeviceId);
    }
  }

  /// Plans and applies this device's half of one session's file exchange for
  /// one kind: what to fetch from the peer, what to delete here because the peer
  /// deleted it, and the ledger that records what both sides now hold.
  ///
  /// [allowDeletes] is false when the peer's database was bulk-replaced since
  /// the last session (a restore): its absences then prove nothing, so a file it
  /// lacks is re-offered rather than deleted here — the file face of the same
  /// rule the row plan applies.
  ///
  /// [onProgress] is the walk's per-file frame, forwarded to the plane: a long
  /// walk that publishes nothing is indistinguishable from a wedged session, and
  /// the sweep would drop it mid-landing.
  Future<SyncFileOutcome> applyFiles({
    required SyncFileRootKind kind,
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
    final content = filePlane(kind);
    // No plane for this kind (conversation-only tests, or a build without the
    // feature): the ledger is carried through untouched rather than emptied, so
    // a build without the feature cannot make a build with it forget what it
    // knew.
    if (content == null) return SyncFileOutcome(ledger: ledger);
    return content.applyIncoming(
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
      mine: mine,
      peerTables: peerTables,
      ledger: ledger,
      allowDeletes: allowDeletes,
      fetch: fetch,
      cancelled: cancelled,
      onProgress: onProgress,
    );
  }

  // ---- blobs (slice 3) ----

  /// Directory hashes of every skill this device has a record for — the
  /// current baseline for skill-content planning.
  Future<Map<String, String>> skillDirHashes() async {
    final ids = await businessRepository.syncEntityIds(skillWire);
    return _directoryHashes(ids);
  }

  /// Folder hashes for [ids], or an empty map when this device has no plugin
  /// support (conversation-only tests).
  Future<Map<String, String>> _pluginDirectoryHashes(Set<String> ids) async {
    final dirs = pluginDirectories;
    if (dirs == null || ids.isEmpty) return const {};
    await dirs.sweep();
    return dirs.hashesOf(ids);
  }

  /// Every installed plugin's folder hash — the manifest's plugin table.
  Future<Map<String, String>> pluginDirHashes() async {
    final ids = await businessRepository.syncEntityIds(pluginWire);
    return _pluginDirectoryHashes(ids);
  }

  /// Extracts a received plugin zip and merges it into the installed folder.
  ///
  /// False means the folder is **not** the advertised one afterwards, so the
  /// blob did not converge. The merge decides per file — a local copy that is
  /// newer wins — so it can legitimately leave this device holding a folder that
  /// is not the advertised one, and answering "landed" there told the engine a
  /// transfer had happened: the blob stayed out of `pendingBlobs`, the run
  /// counted as landed, and the row recorded this device's own folder as the
  /// agreement while the peer's manifest advertised another hash. Two digests
  /// that can never agree is the state where a deletion on either side reads as
  /// an edit, so a folder that is not the advertised one has to be a retry.
  Future<bool> applyPluginBlob({
    required String pluginId,
    required String dirHash,
    required File zip,
  }) async {
    final dirs = pluginDirectories;
    if (dirs == null) return false;
    final current = await dirs.hashOf(pluginId);
    // Already this content: nothing to do, and re-extracting would rewrite the
    // folder for no reason.
    if (current == dirHash) return true;
    // No whole-folder verdict: the file's own mtime decides, per file, inside
    // `applyZip`. The flag is now only the union merge's fallback for a
    // record that carries no clock of its own.
    await dirs.applyZip(pluginId, await zip.readAsBytes(), remoteIsNewer: true);
    return await dirs.hashOf(pluginId) == dirHash;
  }

  /// The zip for one plugin when its folder still hashes to [dirHash]; null
  /// when it moved on since the manifest was published.
  Future<File?> pluginBlobForHash({
    required String pluginId,
    required String dirHash,
  }) async {
    final dirs = pluginDirectories;
    if (dirs == null) return null;
    return dirs.zipToCache(pluginId: pluginId, dirHash: dirHash);
  }

  /// The zip for whichever local plugin currently hashes to [contentHash],
  /// after a restart cleared the published set.
  Future<File?> pluginBlobForContentHash(String contentHash) async {
    final dirs = pluginDirectories;
    if (dirs == null) return null;
    for (final entry in (await pluginDirHashes()).entries) {
      if (entry.value == contentHash) {
        return dirs.zipToCache(pluginId: entry.key, dirHash: contentHash);
      }
    }
    return null;
  }

  /// The blob manifest for exactly the rows about to travel: every
  /// `kelivo-file` URI they reference that this device can serve, plus one
  /// directory entry per skill record being sent.
  Future<List<SyncBlobEntry>> buildBlobManifest({
    required List<SyncSubtreePayload> subtrees,
    required SyncBusinessPayload business,
  }) async {
    final uris = <String>{};
    for (final subtree in subtrees) {
      for (final family in syncedConversationFamilies) {
        uris.addAll(
          kelivoFileUrisInRows(
            subtree.rowsOf(family),
            columns: family.blobColumns,
          ),
        );
      }
    }
    for (final family in syncedBusinessFamilies) {
      final rows = family == _preferenceFamily
          ? business.preferences
          : (business.entities[family.kind ?? family.table] ?? const []);
      uris.addAll(kelivoFileUrisInRows(rows, columns: family.blobColumns));
    }
    final files = await buildFileBlobEntries(
      uris,
      fileHasher,
      resolve: blobPathResolver,
    );
    if (files.missing.isNotEmpty) {
      // The sender's own window already shows these files as unavailable; what
      // this line adds is that the reference travelled and the bytes did not,
      // with the URIs — so a missing blob is a fact in the log rather than a
      // file the peer never asked for. The card's `blobsMissing` is the
      // receiver's half of the same story.
      debugPrint(
        'sync blob: ${files.missing.length} referenced files cannot be served '
        'here: ${files.missing.take(5).join(', ')}',
      );
    }
    final entries = <SyncBlobEntry>[...files.entries];
    // One directory entry per skill record being sent: the receiver verifies
    // its re-hash against this value before swapping the directory in.
    final sentSkillIds = {
      for (final row in business.entities[skillWire] ?? const [])
        if (row['id'] is String) row['id'] as String,
    };
    final sentPluginIds = {
      for (final row in business.entities[pluginWire] ?? const [])
        if (row['id'] is String) row['id'] as String,
    };
    if (sentPluginIds.isNotEmpty && pluginDirectories != null) {
      final hashes = await _pluginDirectoryHashes(sentPluginIds);
      for (final entry in hashes.entries) {
        entries.add(
          SyncBlobEntry(
            kind: SyncBlobEntry.kindPluginDir,
            key: entry.key,
            contentHash: entry.value,
          ),
        );
      }
    }
    if (sentSkillIds.isNotEmpty && skillDirectories != null) {
      final hashes = await _directoryHashes(sentSkillIds);
      for (final entry in hashes.entries) {
        entries.add(
          SyncBlobEntry(
            kind: SyncBlobEntry.kindSkillDir,
            key: entry.key,
            contentHash: entry.value,
          ),
        );
      }
    }
    return entries;
  }

  /// The plugin folders this device must still fetch from the peer's manifest.
  ///
  /// The peer advertises one `plugin-dir` entry per plugin it is sending; a
  /// folder this device already holds at that hash needs nothing. Unlike a
  /// skill body there is no adoption arc — [PluginDirectorySync.applyZip] merges
  /// the peer's copy into the local one, so "fetch it" is always safe.
  Future<List<SyncBlobEntry>> neededPluginBlobs(
    List<SyncBlobEntry> entries,
  ) async {
    final dirs = pluginDirectories;
    if (dirs == null) return const [];
    final needed = <SyncBlobEntry>[];
    for (final entry in entries) {
      if (entry.kind != SyncBlobEntry.kindPluginDir) continue;
      final mine = await dirs.hashOf(entry.key);
      if (mine == entry.contentHash) continue;
      needed.add(entry);
    }
    return needed;
  }

  /// Plugin folders the peer advertises whose content this device does not
  /// hold.
  ///
  /// The manifest carries a plugin table (id → folder hash) rather than blob
  /// entries, so this is where "the peer has a folder I do not" becomes a
  /// request. Only ids the peer also has a row for are wanted: a hash with no
  /// record is a folder whose plugin the peer has already removed, and pulling
  /// it would install something nobody owns.
  Future<List<SyncBlobEntry>> missingPluginDirs(
    Map<String, String> peerHashes, {
    required Set<String> peerPluginIds,
  }) async {
    final dirs = pluginDirectories;
    if (dirs == null || peerHashes.isEmpty) return const [];
    final wanted = <SyncBlobEntry>[];
    for (final entry in peerHashes.entries) {
      if (!peerPluginIds.contains(entry.key)) continue;
      final mine = await dirs.hashOf(entry.key);
      if (mine == entry.value) continue;
      wanted.add(
        SyncBlobEntry(
          kind: SyncBlobEntry.kindPluginDir,
          key: entry.key,
          contentHash: entry.value,
        ),
      );
    }
    return wanted;
  }

  /// Which of the peer's file entries this device must still fetch.
  Future<List<SyncBlobEntry>> neededFileBlobs(List<SyncBlobEntry> entries) =>
      neededFileBlobEntries(entries, fileHasher, resolve: blobPathResolver);

  /// Removes rows whose **body did not converge** from an incoming business
  /// payload: a skill whose directory never arrived and a plugin whose folder is
  /// not the advertised one ([deferredBodies], keyed by wire kind).
  ///
  /// The two kinds carry the same compound unit, so they get the same rule. A
  /// row without its body is not the peer's plugin: it names code that cannot
  /// run, its manifest digest advertises a folder this device does not hold, and
  /// — the reason this is a refusal and not a cosmetic filter — a `peerSends`
  /// plan would then read the peer's surviving copy as newer than an agreement
  /// that never existed, so a deletion here came back while the holder deleted
  /// its only copy. The blob stays in `pendingBlobs` and is retried; the row
  /// arrives on the session that lands it.
  SyncBusinessPayload withoutDeferredBodies(
    SyncBusinessPayload payload,
    Map<String, Set<String>> deferredBodies,
  ) {
    final kinds = {
      for (final entry in deferredBodies.entries)
        if (entry.value.isNotEmpty && digestCoversDirectory(entry.key))
          entry.key: entry.value,
    };
    if (kinds.isEmpty) return payload;
    final entities = <String, List<Map<String, dynamic>>>{};
    for (final pending in payload.entities.entries) {
      final ids = kinds[pending.key];
      if (ids == null) {
        entities[pending.key] = pending.value;
        continue;
      }
      final kept = [
        for (final row in pending.value)
          if (!ids.contains(row['id'])) row,
      ];
      if (kept.isNotEmpty) entities[pending.key] = kept;
    }
    return SyncBusinessPayload(
      entities: entities,
      preferences: payload.preferences,
    );
  }

  /// Removes the rows named by [skipKeys] — the keys held on one of the two
  /// devices without being offered — from an incoming business payload.
  ///
  /// A kind this build does not sync has no id column here, and its rows are
  /// kept: the repository drops them on its own rules, and guessing at an id
  /// column would be worse than passing them through.
  SyncBusinessPayload withoutWithheldRows(
    SyncBusinessPayload payload,
    Set<String> skipKeys,
  ) {
    if (skipKeys.isEmpty) return payload;
    final entities = <String, List<Map<String, dynamic>>>{};
    for (final entry in payload.entities.entries) {
      final idColumn = _entityIdColumn(entry.key);
      final kept = [
        for (final row in entry.value)
          if (idColumn == null ||
              row[idColumn] is! String ||
              !skipKeys.contains(
                syncBusinessKey(entry.key, row[idColumn] as String),
              ))
            row,
      ];
      if (kept.isNotEmpty) entities[entry.key] = kept;
    }
    final preferences = [
      for (final row in payload.preferences)
        if (row['key'] is! String ||
            !skipKeys.contains(
              syncBusinessKey(kSyncPreferenceWire, row['key'] as String),
            ))
          row,
    ];
    return SyncBusinessPayload(entities: entities, preferences: preferences);
  }

  /// Registers the file blobs a peer advertised for the revisions its push
  /// actually applied, so the asset registry owns them (GC protection and
  /// future dedupe). The registry is what makes the fetched file a first-class
  /// local asset rather than an orphan next to a message.
  ///
  /// Registration is scoped to [SyncSubtreeApplyOutcome.appliedRevisionIds]:
  /// the wire parts of a row the local copy beat describe references this
  /// device does not hold (replacing the set with them would unlink the
  /// winner's own attachments), and a revision that never landed here (a
  /// deferred conversation, a resolved version-group loser) would dangle
  /// against the revision foreign key and abort the session.
  ///
  /// Keyed off the advertised manifest rather than what landed: a blob whose
  /// pull failed still gets its reference now, so the retry that lands it in a
  /// later session — one that carries no subtree for this conversation — is
  /// already protected.
  ///
  /// Writing a reference is itself a change the chat window renders (a file
  /// that had none now resolves), and the message row it hangs off does not
  /// move, so the touched conversations are published the same way
  /// [applySubtrees] publishes its own.
  Future<void> registerLandedAssets({
    required List<SyncSubtreePayload> subtrees,
    required Map<String, SyncSubtreeApplyOutcome> outcomes,
    required Map<String, SyncBlobEntry> advertisedByUri,
  }) async {
    final allowed = {
      for (final entry in advertisedByUri.entries)
        if (entry.value.kind == SyncBlobEntry.kindFile &&
            isAllowedFileBlobUri(entry.key))
          entry.key: entry.value,
    };
    if (allowed.isEmpty) return;
    final touched = <String>{};
    for (final subtree in subtrees) {
      final conversationId = subtree.conversation['id'];
      if (conversationId is! String) continue;
      final revisions = outcomes[conversationId]?.appliedRevisionIds;
      if (revisions == null || revisions.isEmpty) continue;
      final byRevision = <String, List<({String uri, String kind})>>{};
      for (final part in subtree.rowsOf(_messagePartFamily)) {
        final revisionId = part['revision_id'];
        final payload = part['payload'];
        if (revisionId is! String || payload is! String) continue;
        if (!revisions.contains(revisionId)) continue;
        final kind = (part['kind'] as String?) ?? 'file';
        for (final uri in kelivoFileUrisInRows([
          <String, dynamic>{'payload': payload},
        ])) {
          if (!allowed.containsKey(uri)) continue;
          byRevision.putIfAbsent(revisionId, () => []).add((
            uri: uri,
            kind: kind,
          ));
        }
      }
      for (final entry in byRevision.entries) {
        await repository.replaceMessageAssetReferences(
          conversationId: conversationId,
          revisionId: entry.key,
          assets: [
            for (final item in entry.value)
              MessageAssetRegistration(
                assetId: 'asset_${allowed[item.uri]!.contentHash}',
                contentHash: allowed[item.uri]!.contentHash,
                path: item.uri,
                byteSize: allowed[item.uri]!.byteSize,
                kind: item.kind,
              ),
          ],
        );
        touched.add(conversationId);
      }
    }
    if (touched.isNotEmpty) {
      await chatService.reloadAfterExternalChange(
        touchedConversations: touched,
      );
    }
  }

  /// Directory hashes for [ids], or an empty map when this device has no skill
  /// body support (conversation-only tests).
  Future<Map<String, String>> _directoryHashes(Set<String> ids) async {
    final dirs = skillDirectories;
    if (dirs == null || ids.isEmpty) return const {};
    await dirs.ensureRoot();
    return dirs.hashesOf(ids);
  }

  /// Extracts a received skill zip into a staging directory, verifies the
  /// re-hash and swaps it in. False means nothing was installed.
  Future<bool> applySkillBlob({
    required String skillId,
    required String dirHash,
    required File zip,
  }) async {
    final dirs = skillDirectories;
    if (dirs == null) return false;
    return dirs.applyZip(skillId: skillId, dirHash: dirHash, zip: zip);
  }

  /// The zip for one named skill, when its current directory hash still equals
  /// [dirHash]; null otherwise (it changed since the manifest was published).
  Future<File?> skillBlobForHash({
    required String skillId,
    required String dirHash,
  }) async {
    final dirs = skillDirectories;
    if (dirs == null) return null;
    final current = await dirs.hashOf(skillId);
    if (current == null || current != dirHash) return null;
    return dirs.zipToCache(skillId: skillId, dirHash: dirHash);
  }

  /// The zip for whichever local skill currently hashes to [contentHash] —
  /// what serves a blob pending from an earlier session, after a restart
  /// cleared the in-memory published set.
  Future<File?> skillBlobForContentHash(String contentHash) async {
    final dirs = skillDirectories;
    if (dirs == null) return null;
    final hashes = await skillDirHashes();
    for (final entry in hashes.entries) {
      if (entry.value == contentHash) {
        return dirs.zipToCache(skillId: entry.key, dirHash: contentHash);
      }
    }
    return null;
  }

  /// The file behind a content hash in the asset registry, or null when this
  /// device never registered that content.
  Future<File?> assetFileForContentHash(String contentHash) async {
    final path = await repository.assetPathForContentHash(contentHash);
    if (path == null) return null;
    final resolved = blobPathResolver(path);
    if (resolved == null) return null;
    final file = File(resolved);
    return await file.exists() ? file : null;
  }

  /// Drops the served-zip cache (reproducible from the live skill bodies).
  Future<void> clearSkillBlobCache() =>
      skillDirectories?.clearBlobCache() ?? Future<void>.value();
}

/// What one peer-driven business-row deletion did.
///
/// Three facts, not a bool, because two of them are independent: the *row* is
/// what the checkpoint advance and the manifest care about, and the *folder* is
/// what the user's switch cares about. A deletion that removed the row and left
/// the folder is a success on one face and a deliberate no-op on the other, and
/// the session report is the only place that can say so.
class BusinessRowDeleteOutcome {
  const BusinessRowDeleteOutcome({
    required this.removed,
    this.folderKept = false,
  });

  /// The row is gone locally (so the checkpoint may advance past it).
  final bool removed;

  /// The row was a managed workspace's, the user had content sync switched off
  /// for it, and its folder was therefore left on disk.
  final bool folderKept;
}
