import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import 'sync_family_registry.dart';
import 'sync_limits.dart';
import 'workspace_path_key.dart';

/// Wire vocabulary for sync slice 1 (ADR-0003).
///
/// Everything on the wire is JSON built from plain maps. Conversation subtrees
/// are exchanged as *raw database row maps* — column name to JSON value — not
/// domain models, so the payload shape is owned by the schema, and the
/// symmetric version gate (equal schema versions only) makes unknown-column
/// handling a non-question. DateTime columns travel as microseconds-since-epoch
/// integers (`*Us` suffix), matching `MicrosecondDateTimeConverter`.

/// Version of the sync wire protocol itself. Both peers must agree; unknown
/// means refuse. Bump when a message shape changes in a way old builds cannot
/// parse safely.
///
/// v2: the hello manifest and the session batch gained the business sections
/// (entity rows by table name + synced preference rows); v1 peers are refused
/// at hello instead of parsing a manifest they cannot understand.
///
/// v3: blob carriage (slice 3). The session batch gained an asset manifest and
/// the skill directory hashes; hello gained the initiator's listen port so the
/// responder can pull blobs back. A v2 peer would apply rows whose blobs it
/// never received — the exact broken-skill case the record holdback guards —
/// so v2 peers are refused at hello too.
///
/// v4: clock readings (slice 5). Hello gained `clockUs` so each side can flag
/// a divergent wall clock; the reading is informational (sync proceeds, only
/// the report warns), but a v3 peer would silently never warn, so it is
/// refused rather than half-spoken to. This revision also adds the
/// `/sync/revoke` route (unpair propagation).
///
/// v5: workspace records. The `workspace` entity kind is no longer excluded
/// wholesale — managed workspaces ride the ordinary business sections, and only
/// *linked* folders stay behind, filtered per row. A v4 peer ignores a kind it
/// does not sync, so it would never answer for those rows: its manifest would
/// look like "the peer deleted every workspace", and a session against it would
/// silently half-sync instead of refusing. The shape of the messages did not
/// change, so nothing else has to.
///
/// v6: the files a responder cannot pull (slice 23). The push acknowledgement
/// gained `workspaceRequests` and `/sync/wsfile` gained a write verb, so a
/// responder that cannot dial the initiator back asks for the files it planned
/// and did not land, and the initiator pushes them over the connection it
/// already holds. A v5 peer reads that request list as "nothing owed" and has
/// no reverse connection to fetch over either, so a whole workspace's files
/// would silently never move in that direction while both reports claimed
/// success. Refused at hello like every other shape change.
///
/// v7: the blobs a responder cannot pull (slice 24). The same acknowledgement
/// gained `blobRequests` and the blob route gained a write verb, so the
/// attachment, avatar, font and skill-body plane gets the fallback slice 23
/// gave the workspace plane. A v6 peer would read the blob list as "nothing
/// owed" and had no reverse connection to fetch over either, so an undiallable
/// peer's images would keep failing while both reports claimed success.
///
/// v10: the hello announces the rows this device holds but does not offer
/// ([SyncHello.localOnly]), as `syncBusinessKey` strings.
///
/// Withholding is not a send-side filter. The plan reads "missing from the
/// peer's manifest" as "the peer deleted it", so a row this device keeps to
/// itself is, to the peer, indistinguishable from a row this device deleted —
/// the peer would put its own copy in the recycle bin and do it again every
/// session. The key list is what tells the two apart, and it has to arrive with
/// the hello: both sides plan before a single row moves.
///
/// A v9 peer would read this device's silence as a deletion, which is the
/// defect this version exists to fix, so the shape is refused at hello like
/// every other one. (Protocol 9 never shipped — 4.7.0 is protocol 8 — so this
/// costs no second upgrade window: a 4.7.0 device is already refused by the
/// equality gate.)
///
/// v9: the conversation's own families (the projection). The subtree now carries
/// the compression history, the image-context switches, the compression
/// configuration and the provider artifacts — the four families that hung off a
/// conversation and travelled nowhere — and a conversation's identity is
/// composed from every travelling family instead of from its messages alone.
///
/// A v8 peer cannot be half-spoken to. It would ignore the four sections, so its
/// apply would leave a document it never received as this device's local version;
/// and because it computes the identity from message rows alone, the two sides
/// would disagree about the digest of *every* conversation for good — each would
/// re-send, every session, and neither could converge. Refused at hello like
/// every other shape change.
///
/// v8: the deletion announcement carries the conversation row's clock beside the
/// digest ([SyncAnnouncedDeletion]). v8's digest was computed from the message
/// rows alone, so it could not see a row write that left every message untouched
/// — which is exactly what a restore from the recycle bin is: the messages come
/// back byte-identical and the row is written back, so only a row clock can tell
/// the restored copy from the deleted one. Without the clock,
/// the announcing peer deletes the restored conversation again at the next
/// session. (v9 composes the digest from every travelling family, so a document
/// write is visible there; the clock stays, because a rename is still a row write
/// that moves no family's content.) A v7 peer would read the pair as a digest
/// string (`toString`), match nothing, and silently stop honouring announced
/// deletions, so this is refused at hello like every other shape change.
///
/// v11 pages a conversation instead of omitting it. A subtree now says whether
/// more pages of the same conversation follow, and its last page names every
/// message id the sender holds — the list the receiver's deletion oracle reads,
/// because the rows its own pages did not carry must not be read as deletions. A
/// v10 peer would read one page as the whole conversation and delete every row
/// the other pages carried, which is why this is a refusal and not a field a
/// reader may ignore.
/// v12 deletes the LAN connection layer: the hello no longer advertises a
/// listener port or candidate network addresses, because every session now
/// crosses a tailcat tunnel to the one address the pairing stored. A v11 peer
/// would read the missing fields as a peer that cannot be dialled back and would
/// fall back to the push path forever, and its own hello would name addresses
/// this device must not use; both ends move together, so this is refused like
/// every other shape change.
///
/// v13 splits the hello's one "held" list into two, because the two kinds of
/// withheld row have opposite halves. `localOnly` stays the user's own choice —
/// a row this device keeps to itself, neither offered nor accepted — while the
/// new `heldNotOffered` names the rows no user has written yet (factory state,
/// #1152): this device does not offer them, but it does accept the peer's copy,
/// and the peer must not read their absence as a deletion. A v12 peer reads
/// `heldNotOffered` as nothing, announces its own factory rows in `localOnly`
/// instead, and would then plan every one of them `none` — a fresh device would
/// keep its placeholders and never inherit the peer's providers — so this is
/// refused at hello like every other shape change.
///
/// v14: session outputs (#1160). The second file root kind rides the same plane
/// as a workspace: `SyncDeltaBatch` gained `sessionFiles`, a table keyed by
/// `Conversation.fileSessionId` with exactly the shape `workspaceFiles` has, and
/// the file route became `/sync/file` with a `kind` discriminator so one route
/// serves both roots. (The table rides the batch, like `workspaceFiles`: the
/// hello only *plans* with manifests, and a hello copy nobody reads would be a
/// second write-only field to keep in step.)
///
/// A v13 peer would read a conversation's outputs as files nobody shares: it
/// advertises no `sessionFiles`, this device plans nothing for them, and its
/// `/sync/wsfile` route would answer a `kind`-carrying request as an unknown
/// body — a whole file face silently never moving while both reports claimed
/// success. Refused at hello like every other shape change.
///
/// v16: plugin folders move onto the file plane (Cuplivo). A plugin's folder is
/// the third file root kind ([SyncFileRootKind.pluginFolder]) instead of a
/// `plugin-dir` blob: its files travel one at a time over `/sync/file`, its
/// tables ride `SyncDeltaBatch.pluginFiles`, and its ledger lives in
/// `SyncCheckpoint.pluginFiles`. The `plugin-dir` blob kind and the
/// `pluginHashes` tables are gone, and a plugin row is a plain row again (its
/// digest no longer covers the folder).
///
/// A v15 peer would see no `pluginFiles` table, plan nothing for the folders,
/// and never speak the `plugin-folder` root kind: this device's files would sit
/// still while both reports claimed success, and its own `pluginHashes` would be
/// ignored here. Both ends move together, so this is refused at hello like every
/// other shape change.
///
/// v17: routed models and key groups (Cuplivo on Kelivo v1.3.11). A provider
/// row now carries `balanceMode` and `keyGroups`; a model spec override carries
/// `apiProtocol` and `keyGroupId`, and `ModelPricing` gained a time `schedule`.
/// These live in the synced `providers` row family, so a v16 peer would decode
/// the row without them and write its own copy back on a later edit, silently
/// dropping the other device's routing. Both ends move together: the hello
/// handler refuses a v16 peer instead of half-speaking to it.
///
/// v18: authenticated WebSocket session at `GET /sync/hello` inside the tailcat
/// tunnel carrying sequenced `hello`, `push` and `fetch` binary frames. Pairing,
/// revocation, presence probes and streaming file/blob transfers keep their HTTP
/// routes inside the same tunnel. A v17 HTTP hello caller is refused so both
/// ends upgrade together.
const int kSyncProtocolVersion = 18;

/// Wall-clock divergence (milliseconds) beyond which a session report carries
/// a clock-skew warning. Kerberos-style tolerance: below it, LWW comparisons
/// stay honest for any realistic edit rhythm; above it, timestamps start
/// lying systematically and the user should fix a device clock. Hardcoded on
/// purpose — it is a health threshold, not a preference.
const int kClockSkewWarnMs = 5 * 60 * 1000;

/// Wire name of the preference "kind" inside business manifests and payloads.
/// Entity kinds travel under their stable table name, which can never collide
/// with this sentinel (they all end in `_rows`).
const String kSyncPreferenceWire = '__preference__';

/// Stable identity of one business row across manifests, plans and checkpoints:
/// its kind plus its row id (or preference key). The separator cannot occur in
/// a table name or a preference key.
String syncBusinessKey(String kindWire, String id) => '$kindWire\u0000$id';

/// A conversation's identity inside a sync manifest: the row's `updated_at`
/// (µs), its message count, and a digest over every message id with its
/// coalesced mutation time (`COALESCE(updated_at, timestamp)`). The digest
/// changes on insert, edit *and* delete, which is what makes manifest
/// comparison sufficient to detect divergence without shipping rows.
///
/// The same entry shape describes business rows (entities and preferences):
/// `u` is the row's `updated_at`, `d` a content hash of the payload/value
/// (which catches "same clock, different content"), and `c` is unused (0).
class SyncManifestEntry {
  final int updatedAtUs;
  final int messageCount;
  final String digest;

  const SyncManifestEntry({
    required this.updatedAtUs,
    required this.messageCount,
    required this.digest,
  });

  Map<String, dynamic> toJson() => {
    'u': updatedAtUs,
    'c': messageCount,
    'd': digest,
  };

  static SyncManifestEntry fromJson(Map<String, dynamic> json) =>
      SyncManifestEntry(
        updatedAtUs: (json['u'] as num).toInt(),
        messageCount: (json['c'] as num).toInt(),
        digest: json['d'] as String,
      );

  @override
  bool operator ==(Object other) =>
      other is SyncManifestEntry &&
      other.updatedAtUs == updatedAtUs &&
      other.messageCount == messageCount &&
      other.digest == digest;

  @override
  int get hashCode => Object.hash(updatedAtUs, messageCount, digest);
}

/// One peer's whole conversation state, sent in hello. Slice 2 added the
/// business sections: entity rows by wire kind (table name) and the synced
/// preference keys; a v1 manifest simply has neither map present.
class SyncManifest {
  final Map<String, SyncManifestEntry> conversations;
  final Map<String, Map<String, SyncManifestEntry>> entities;
  final Map<String, SyncManifestEntry> preferences;

  const SyncManifest(
    this.conversations, {
    this.entities = const {},
    this.preferences = const {},
  });

  Map<String, dynamic> toJson() => {
    'conversations': conversations.map(
      (id, entry) => MapEntry(id, entry.toJson()),
    ),
    'entities': entities.map(
      (kind, rows) =>
          MapEntry(kind, rows.map((id, entry) => MapEntry(id, entry.toJson()))),
    ),
    'preferences': preferences.map(
      (key, entry) => MapEntry(key, entry.toJson()),
    ),
  };

  static SyncManifest fromJson(Map<String, dynamic> json) => SyncManifest(
    _flatEntries(json['conversations']),
    entities: _nestedEntries(json['entities']),
    preferences: _flatEntries(json['preferences']),
  );

  static Map<String, SyncManifestEntry> _flatEntries(Object? raw) => {
    if (raw is Map)
      for (final entry in raw.entries)
        entry.key: SyncManifestEntry.fromJson(
          (entry.value as Map).cast<String, dynamic>(),
        ),
  };

  static Map<String, Map<String, SyncManifestEntry>> _nestedEntries(
    Object? raw,
  ) => {
    if (raw is Map)
      for (final kind in raw.entries) kind.key: _flatEntries(kind.value),
  };
}

/// The digest input one family's rows contribute, in the rule the registration
/// gives for that family.
///
/// This is the Dart half of the identity: the manifest composes the same inputs
/// in one SQL aggregate per family (a manifest must not materialise a row per
/// message), and `sync_family_registry_test.dart` holds the two readers equal on
/// a fixture. One rule, two readers, one test — rather than two rules that drift.
String syncFamilyDigestInput(
  SyncFamily family,
  Iterable<Map<String, dynamic>> rows,
) {
  switch (family.identity) {
    case SyncIdentityContribution.none:
    case SyncIdentityContribution.conversationClock:
      return '';
    case SyncIdentityContribution.rowClocks:
      final clock = family.clockColumn!;
      final fallback = family.fallbackClockColumn;
      final lines = <String>[
        for (final row in rows)
          '${family.identityColumns.map((column) => row[column]).join(':')}'
              ':${row[clock] ?? (fallback == null ? null : row[fallback]) ?? 0}',
      ]..sort();
      return lines.join('\n');
    case SyncIdentityContribution.rowValues:
      final lines = <String>[
        for (final row in rows)
          family.identityColumns.map((column) => row[column]).join(':'),
      ]..sort();
      return lines.join('\n');
  }
}

/// The identity contributions a payload's own rows make, per family.
///
/// The sender's checkpoint is built from *this*, never from a re-read: a row
/// written while the session is in flight was never sent, and a checkpoint that
/// claimed the peer had it would make the next merge read the peer's silence as
/// a deletion.
Map<String, String> identityContributionsOf(SyncSubtreePayload payload) => {
  for (final family in syncedConversationFamilies)
    if (!family.isSubtreeRoot &&
        family.identity != SyncIdentityContribution.none)
      family.name: syncFamilyDigestInput(family, payload.rowsOf(family)),
};

/// A conversation's identity: every synced family's contribution, one block per
/// family, blocks ordered by family name.
///
/// The family name is in the text on purpose. Without it, a conversation whose
/// last message was deleted and whose last part was added could compose the same
/// lines — the digest would answer "unchanged" for a change it cannot see.
///
/// The identity is a *set* of lines, so the composer sorts them. The two
/// readers produce a block differently — the manifest path from one SQL
/// aggregate (`group_concat` over an ordered subquery), the checkpoint path by
/// sorting in Dart — and only the second is a guarantee. Sorting where the set
/// becomes a string means neither reader can be the reason the two disagree,
/// which would leave a settled conversation looking changed forever.
String composeConversationDigest(Map<String, String> contributions) {
  final names =
      contributions.keys
          .where((name) => contributions[name]!.isNotEmpty)
          .toList()
        ..sort();
  if (names.isEmpty) return emptyConversationDigest;
  return crypto.sha256
      .convert(
        utf8.encode(
          [
            for (final name in names)
              '$name\n${(contributions[name]!.split('\n')..sort()).join('\n')}',
          ].join('\n'),
        ),
      )
      .toString();
}

/// Digest of an already-sorted, newline-joined digest input. The repository
/// produces that text in one grouped query (`id:coalescedUpdatedAtUs` lines),
/// so manifest building never materialises a row per message.
String digestFromSortedLines(String sortedLines) =>
    crypto.sha256.convert(utf8.encode(sortedLines)).toString();

/// The digest input for an empty conversation (no message rows).
final String emptyConversationDigest = digestFromSortedLines('');

/// One file's version identity inside a workspace: its size and its mtime in
/// milliseconds. Sync compares this pair and nothing else — planning never
/// reads a byte of a workspace file (ADR-0003 slice 18), which is what lets a
/// gigabyte workspace be planned in the time it takes to `stat` its files.
class WorkspaceFileStamp {
  final int size;
  final int mtimeMs;

  const WorkspaceFileStamp({required this.size, required this.mtimeMs});

  /// `[size, mtimeMs]` — an array rather than an object: a workspace table is
  /// thousands of these and the field names would be most of the bytes.
  List<int> toJson() => [size, mtimeMs];

  /// Lenient: a malformed entry is dropped by the caller rather than failing
  /// the whole session (a peer's table is data, not a contract).
  static WorkspaceFileStamp? tryParse(Object? raw) {
    if (raw is! List || raw.length < 2) return null;
    final size = raw[0];
    final mtime = raw[1];
    if (size is! num || mtime is! num) return null;
    return WorkspaceFileStamp(size: size.toInt(), mtimeMs: mtime.toInt());
  }

  @override
  bool operator ==(Object other) =>
      other is WorkspaceFileStamp &&
      other.size == size &&
      other.mtimeMs == mtimeMs;

  @override
  int get hashCode => Object.hash(size, mtimeMs);

  @override
  String toString() => '${size}B@${mtimeMs}ms';
}

/// What this device and one peer last demonstrably agreed a file's version is,
/// from each side's own point of view.
///
/// Two stamps rather than one because the two devices' mtimes for the same
/// bytes need not be identical — a filesystem with coarse mtime granularity
/// rounds whatever the receiver sets, and the receiver cannot make the
/// sender's filesystem agree. Storing both keeps "we already agree" an exact
/// test instead of a tolerance, and an entry that is *absent* is always read
/// conservatively (the file is offered or fetched again, never deleted).
class SyncAgreedFile {
  final WorkspaceFileStamp mine;
  final WorkspaceFileStamp peer;

  const SyncAgreedFile(this.mine, this.peer);

  List<int> toJson() => [mine.size, mine.mtimeMs, peer.size, peer.mtimeMs];

  static SyncAgreedFile? tryParse(Object? raw) {
    if (raw is! List || raw.length < 4) return null;
    final values = <int>[];
    for (final value in raw.take(4)) {
      if (value is! num) return null;
      values.add(value.toInt());
    }
    return SyncAgreedFile(
      WorkspaceFileStamp(size: values[0], mtimeMs: values[1]),
      WorkspaceFileStamp(size: values[2], mtimeMs: values[3]),
    );
  }
}

/// Which file root a plane moves files for.
///
/// A root kind is a *wire* fact — the peer names it on the file route and each
/// checkpoint keeps one table per kind — while everything that decides whether
/// a file travels (the walk, the plan, the landing gates, the ledger, the caps)
/// is the same implementation for every kind. Adding a kind is adding a root
/// source and a wire table, never a second copy of the plan.
enum SyncFileRootKind {
  /// A managed workspace's `files/` directory.
  workspace('workspace'),

  /// One conversation's `sessions/<fileSessionId>/outputs/` directory — the
  /// files its tools produced, which is what a `kelivo://chat/outputs/…` link
  /// resolves to.
  sessionOutputs('session-outputs'),

  /// One installed plugin's `<appData>/plugins/<id>/` directory — its code and
  /// its own `data/`, minus the bookkeeping the plugin carrier never shared
  /// (`.install.json`, `.superseded/`, the plane's own `.sync-*` scratch).
  pluginFolder('plugin-folder');

  const SyncFileRootKind(this.wire);

  /// The name that travels on the wire, in the file route's `kind` field.
  final String wire;

  static SyncFileRootKind? tryParse(Object? raw) {
    for (final kind in SyncFileRootKind.values) {
      if (kind.wire == raw) return kind;
    }
    return null;
  }
}

/// One root's file table on the wire: relative path → version stamp.
///
/// A root *absent* from a batch's table map is one this device does not share
/// content for (turned off, over the caps, linked, unknown here, or — for a
/// session — holding nothing the pairing ever agreed on); a root present with
/// an empty table is one this device shares and holds no files for. The two
/// mean opposite things to the deletion rule — absence is "no opinion",
/// emptiness is "nothing" — so the distinction is part of the shape rather
/// than a convention.
typedef SyncWorkspaceFileTable = Map<String, WorkspaceFileStamp>;

/// Every root's file table in one direction, by root id: a workspace id for
/// `workspaceFiles`, a `Conversation.fileSessionId` for `sessionFiles`, a plugin
/// id for `pluginFiles`.
typedef SyncWorkspaceFileTables = Map<String, SyncWorkspaceFileTable>;

/// One file a responder planned to fetch, could not land, and is asking the
/// initiator to push instead (slice 23).
///
/// [kind] and [rootId] name the root the file belongs to: the file route is one
/// route for every root kind, and a request that did not say which would have
/// to guess which plane may serve it.
///
/// [stamp] is the version the *initiator* advertised in its push, so a request
/// can only ever name a version this device has already been offered — the
/// request set is the write authorization on the receiving side, and the bytes
/// that arrive must match the stamp that was asked for.
class SyncFileRequest {
  final SyncFileRootKind kind;
  final String rootId;
  final String relPath;
  final WorkspaceFileStamp stamp;

  const SyncFileRequest({
    required this.kind,
    required this.rootId,
    required this.relPath,
    required this.stamp,
  });

  Map<String, dynamic> toJson() => {
    'kind': kind.wire,
    'root': rootId,
    'path': relPath,
    'stamp': stamp.toJson(),
  };

  /// Lenient, like every other peer-supplied shape: one malformed entry is
  /// dropped rather than failing the session, and a dropped one only means a
  /// file stays owed to the next session. An unknown kind is malformed: no
  /// plane here could act on it.
  static SyncFileRequest? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final kind = SyncFileRootKind.tryParse(raw['kind']);
    final rootId = raw['root'];
    final relPath = raw['path'];
    final stamp = WorkspaceFileStamp.tryParse(raw['stamp']);
    if (kind == null ||
        rootId is! String ||
        rootId.isEmpty ||
        relPath is! String ||
        relPath.isEmpty ||
        stamp == null) {
      return null;
    }
    return SyncFileRequest(
      kind: kind,
      rootId: rootId,
      relPath: relPath,
      stamp: stamp,
    );
  }
}

/// One conversation the announcing device deleted, as its hello states it.
///
/// [digest] is the state both sides last agreed on, and [updatedAtUs] is the
/// conversation row's clock at that moment. Both halves are needed: the digest
/// is computed from the *message* rows, so it cannot see a row write that left
/// every message untouched — a restore from the recycle bin is exactly that,
/// writing the row back with `now()` and the messages back byte-identical. The
/// receiver treats a copy whose digest matches but whose row clock is newer as
/// something it wrote since, and an edit beats a delete (the same rule the plan
/// table's equal-digest branch applies).
///
/// [updatedAtUs] is null only when the announcement came off the wire without
/// one, which a v8 pair never does: the version gate refuses a v7 peer, and this
/// stays parseable so that refusal is a gate verdict rather than a parse error.
class SyncAnnouncedDeletion {
  const SyncAnnouncedDeletion({required this.digest, this.updatedAtUs});

  final String digest;
  final int? updatedAtUs;

  /// `[digest, clock]`, the compact shape [WorkspaceFileStamp] uses too.
  List<Object?> toJson() => [digest, if (updatedAtUs != null) updatedAtUs];

  /// Lenient: a bare string is a digest with no clock (the v7 shape), and
  /// anything that is not a list or a string is not an announcement.
  static SyncAnnouncedDeletion? tryParse(Object? raw) {
    if (raw is String) return SyncAnnouncedDeletion(digest: raw);
    if (raw is! List || raw.isEmpty) return null;
    final digest = raw.first;
    if (digest is! String) return null;
    return SyncAnnouncedDeletion(
      digest: digest,
      updatedAtUs: raw.length > 1 && raw[1] is num
          ? (raw[1] as num).toInt()
          : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SyncAnnouncedDeletion &&
      other.digest == digest &&
      other.updatedAtUs == updatedAtUs;

  @override
  int get hashCode => Object.hash(digest, updatedAtUs);

  @override
  String toString() => 'SyncAnnouncedDeletion($digest @ $updatedAtUs)';
}

/// Hello request/response body. The initiator sends its manifest with hello;
/// the responder answers with its own, so one round trip is enough to plan
/// both directions.
class SyncHello {
  final int protocolVersion;
  final int schemaVersion;
  final String deviceId;
  final String deviceName;
  final String platform;
  final SyncManifest manifest;

  /// This device's wall clock when the hello was built, in µs since epoch —
  /// the same unit row clocks use, so the peer can flag divergence (slice 5).
  /// Purely informational: sync proceeds regardless; only the report warns.
  /// Parsed leniently (null when absent) so a truncated body degrades to "no
  /// reading" rather than a parse error.
  final int? clockUs;

  /// Conversations this device could not apply last session (a generation was
  /// writing there), so the peer must assume its copy never arrived and send
  /// it again rather than read this device's silence as a deletion. Carried on
  /// both hellos: whichever side plans next needs it.
  final List<String> unappliedConversations;

  /// Whether this device's business apply was deferred last session (a restore
  /// held the write fence). A peer must then treat every row this device lacks
  /// as "never delivered", not as deleted here.
  final bool unappliedBusiness;

  /// This device's data epoch: bumped whenever the local database is
  /// bulk-replaced (a restore, an overwrite import). A peer that last synced
  /// under a different epoch must treat everything it lacks here as "never
  /// delivered" rather than "deleted here", because a replacement's dropped
  /// rows were never deletions.
  final int epoch;

  /// The business keys (`syncBusinessKey`) this device holds but does not
  /// offer because the user chose to keep them here — an MCP server whose
  /// command exists only on this machine.
  ///
  /// This set is **bilateral**: both sides plan it `none`, so it is neither
  /// offered nor accepted. The peer must neither read the absence as a deletion
  /// nor write its own version over it — the copy is the user's, on this
  /// machine. Factory rows a user has not written are *not* this: they are sent
  /// side only and travel in [heldNotOffered], because the peer's real row may
  /// replace them.
  ///
  /// The plan cannot tell a withheld row from a deleted one: both are absent
  /// from a manifest. Without this list the peer plans `peerDeletes` for the
  /// key and removes its own copy, then does it again every session — the
  /// defect that makes "keep this server here" a protocol change rather than a
  /// filter. Both sides skip an announced key: this device because it will not
  /// send the row, the peer because it must neither read the absence as a
  /// deletion nor write its own version over it.
  ///
  /// Absent from the JSON when empty, the shape [epoch] already uses: a pair
  /// that withholds nothing pays no bytes for the mechanism.
  final List<String> localOnly;

  /// The business keys of rows no user has written yet that this device holds
  /// and does not offer — factory state, such as the provider placeholders a
  /// first launch seeds (#1152).
  ///
  /// Unlike [localOnly] this is **send side only**. This device omits the rows
  /// from its manifest and a peer must not read that absence as a deletion, but
  /// it may still write the peer's version over them: the fact behind the set is
  /// device-local (the receiver cannot know whether a row it is offered is the
  /// user's choice), so the only safe rule is "never offer mine, always accept
  /// theirs". The apply's LWW gives them up against a real row on the clock, and
  /// the plan never reads the key as deleted in either direction.
  ///
  /// Absent from the JSON when empty, the same shape [localOnly] uses.
  final List<String> heldNotOffered;

  /// Conversations this device shared with the peer and no longer holds — a
  /// deletion the peer has not confirmed yet — with the digest *and the row
  /// clock* both sides last agreed on. A deletion is otherwise inferred from the
  /// peer's absence, which cannot be told apart from "the peer never received
  /// it": this list says which of the two it is, and the pair lets the receiver
  /// keep a copy it wrote since (`edit beats delete`), exactly as the plan table
  /// does — the clock is what makes a restore from the recycle bin count as one.
  ///
  /// Derived from the checkpoint rather than a separate table, so an entry
  /// survives exactly as long as the peer has not caught up.
  final Map<String, SyncAnnouncedDeletion> deletedConversations;

  const SyncHello({
    required this.protocolVersion,
    required this.schemaVersion,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.manifest,
    this.clockUs,
    this.unappliedConversations = const [],
    this.unappliedBusiness = false,
    this.deletedConversations = const {},
    this.epoch = 0,
    this.localOnly = const [],
    this.heldNotOffered = const [],
  });

  Map<String, dynamic> toJson() => {
    'protocolVersion': protocolVersion,
    'schemaVersion': schemaVersion,
    'deviceId': deviceId,
    'deviceName': deviceName,
    'platform': platform,
    'manifest': manifest.toJson(),
    if (clockUs != null) 'clockUs': clockUs,
    if (unappliedConversations.isNotEmpty) 'unapplied': unappliedConversations,
    if (unappliedBusiness) 'unappliedBusiness': true,
    if (deletedConversations.isNotEmpty)
      'deleted': {
        for (final entry in deletedConversations.entries)
          entry.key: entry.value.toJson(),
      },
    if (epoch != 0) 'epoch': epoch,
    if (localOnly.isNotEmpty) 'localOnly': localOnly,
    if (heldNotOffered.isNotEmpty) 'heldNotOffered': heldNotOffered,
  };

  static SyncHello fromJson(Map<String, dynamic> json) => SyncHello(
    protocolVersion: (json['protocolVersion'] as num).toInt(),
    schemaVersion: (json['schemaVersion'] as num).toInt(),
    deviceId: json['deviceId'] as String,
    deviceName: (json['deviceName'] as String?) ?? '',
    platform: (json['platform'] as String?) ?? '',
    manifest: SyncManifest.fromJson(
      (json['manifest'] as Map).cast<String, dynamic>(),
    ),
    clockUs: (json['clockUs'] as num?)?.toInt(),
    unappliedConversations: [
      for (final id in (json['unapplied'] as List? ?? const [])) id.toString(),
    ],
    unappliedBusiness: json['unappliedBusiness'] == true,
    deletedConversations: {
      for (final entry
          in ((json['deleted'] as Map?)?.cast<String, dynamic>() ??
                  const <String, dynamic>{})
              .entries)
        if (SyncAnnouncedDeletion.tryParse(entry.value) case final deletion?)
          entry.key: deletion,
    },
    epoch: (json['epoch'] as num?)?.toInt() ?? 0,
    localOnly: [
      for (final key in (json['localOnly'] as List? ?? const []))
        if (key is String && key.isNotEmpty) key,
    ],
    heldNotOffered: [
      for (final key in (json['heldNotOffered'] as List? ?? const []))
        if (key is String && key.isNotEmpty) key,
    ],
  );
}

/// Why a session cannot proceed. Wire values are stable strings.
enum SyncRefusalReason {
  /// Peer's database schema is newer than ours (symmetric version gate).
  peerSchemaNewer('peer_schema_newer'),

  /// Peer's wire protocol is unknown to us.
  protocolUnknown('protocol_unknown'),

  /// Device is not paired: this listener holds no per-peer secret for the
  /// caller's deviceId.
  notPaired('not_paired'),

  /// The hello's body identity is not the authenticated caller. The pairing
  /// secret authenticates exactly one device id; a body naming another paired
  /// device must not build a session under that device's name.
  identityMismatch('identity_mismatch'),

  /// A session for this pair is already running on the answering side, in
  /// either role: one session per pair at a time. The refused round is retried
  /// by the next trigger — a launch, a resume, or the manual button.
  busy('busy'),

  /// This round yielded to the peer's own session with this device, and that
  /// session is the one that runs. Not a failure of the peer and not a
  /// refusal *by* it: the round is recorded nowhere, because the pair's real
  /// outcome arrives from the answered side. A round that had not heard the
  /// peer's hello yet when the peer's hello arrived is the one that yields —
  /// when only one direction is reachable, refusing it instead left both devices
  /// failing forever while the reachable direction sat idle.
  superseded('superseded');

  final String wire;
  const SyncRefusalReason(this.wire);

  static SyncRefusalReason? tryParse(String? raw) => switch (raw) {
    'peer_schema_newer' => peerSchemaNewer,
    'protocol_unknown' => protocolUnknown,
    'not_paired' => notPaired,
    'identity_mismatch' => identityMismatch,
    'busy' => busy,
    'superseded' => superseded,
    _ => null,
  };
}

/// A hello that ended in a refusal instead of a session.
class SyncHelloRefusal {
  final SyncRefusalReason reason;
  final String message;

  const SyncHelloRefusal(this.reason, this.message);

  Map<String, dynamic> toJson() => {'reason': reason.wire, 'message': message};

  static SyncHelloRefusal fromJson(Map<String, dynamic> json) =>
      SyncHelloRefusal(
        SyncRefusalReason.tryParse(json['reason'] as String?) ??
            SyncRefusalReason.protocolUnknown,
        (json['message'] as String?) ?? '',
      );
}

/// Why a session failed when it was not a refusal. Structured rather than a
/// rendered string for the same reason as [SyncRefusalReason]: the panel
/// localizes it, and a raw exception — which can carry a capability-shaped
/// string — never reaches the card or a snackbar.
enum SyncFailureReason {
  /// The peer could not be reached through its tunnel: the relay or the path
  /// failed, the peer is off, or its address no longer resolves.
  unreachable('unreachable'),

  /// A beat stopped answering mid-session.
  timeout('timeout'),

  /// The peer answered, and answered with a failure of its own.
  peerError('peer_error'),

  /// Anything else: a database error, a corrupt payload, a bug.
  internal('internal');

  final String wire;
  const SyncFailureReason(this.wire);

  static SyncFailureReason? tryParse(String? raw) => switch (raw) {
    'unreachable' => unreachable,
    'timeout' => timeout,
    'peer_error' => peerError,
    'internal' => internal,
    _ => null,
  };
}

/// Why a kind's roots took no part in a session — the "why" half of an omission
/// count, so the card can say which folder stopped syncing and what stopped it.
///
/// The wire values are what the ARB message selects on, so the row is one
/// localized sentence built from the count and this reason rather than a
/// fragment glued to a translated noun.
enum SyncRootsOmittedReason {
  /// A root's walk hit the file cap. An index over the cap is truncated, and a
  /// truncated table would tell the peer that everything past it was deleted —
  /// so the root is not advertised at all.
  overCap('overCap'),

  /// The advertised tables had to drop the root to stay inside their own cap.
  /// Still owed, still silent unless it is named.
  tableCap('tableCap'),

  /// The folder, or a file inside it, could not be read: the index is
  /// incomplete, and an incomplete table would read as a deletion.
  unreadable('unreadable'),

  /// The user turned the root's file sync off.
  switchedOff('switchedOff'),

  /// More than one of the above on the same kind, so the row cannot single one
  /// out.
  several('several');

  final String wire;
  const SyncRootsOmittedReason(this.wire);

  static SyncRootsOmittedReason? tryParse(String? raw) => switch (raw) {
    'overCap' => overCap,
    'tableCap' => tableCap,
    'unreadable' => unreadable,
    'switchedOff' => switchedOff,
    'several' => several,
    _ => null,
  };
}

/// The last session's outcome as stored on a peer record. Structured rather
/// than a rendered summary so the panel can localize it — the engine's own
/// `summary` is machine text built for logs.
class SyncPeerReport {
  final bool success;

  /// Whether the user stopped the session (see `SyncSessionReport.cancelled`).
  /// Not a failure: the confirmed half was kept and the rest retries.
  final bool cancelled;

  final int sent;
  final int received;
  final int upsertedMessages;
  final int deletedMessages;
  final int deletedConversations;

  /// Deletions this device planned and then did not execute, because the local
  /// copy had changed since the plan was computed.
  ///
  /// An edit beats a delete, and that rule is applied twice: once at the walk
  /// that planned the deletion, and again at the moment the deletion would run.
  /// This counts the times the second answer was different. It exists because
  /// nothing else on the card would: the row is still here, and "still here" is
  /// indistinguishable from "there was nothing to delete". The file face has
  /// carried the same fact as `workspaceFilesMissing` since slice 18, and
  /// `workspaceFoldersKept` set the precedent for a rare protection earning its
  /// own number.
  final int deletedBlocked;
  final int deferred;

  /// Business rows exchanged in either direction (entities + preferences).
  final int entityRows;
  final int preferenceRows;

  /// Blobs exchanged in either direction (slice 3): files landed, total bytes,
  /// skills whose directory body converged, skills where this device's content
  /// lost the deterministic conflict rule, and blobs that could not be fetched.
  final int blobsMoved;
  final int blobBytes;
  final int skillsUpdated;
  final int skillConflicts;
  final int blobsMissing;

  /// Workspace content in either direction (slice 18): files this device
  /// landed, the bytes they carried, files it deleted because the peer deleted
  /// them, its own edits the peer's version replaced, and files it wanted but
  /// could not fetch (they stay owed and are retried next session).
  ///
  /// A file this device *pushed* counts here too (slice 23): what the figure
  /// answers is "what did this session move for me", and the side that pushed a
  /// file is the side that watched it arrive — the asset-cache rule is what
  /// decides which side that is, not which direction the bytes travelled. What
  /// is *not* counted is a file the peer moved on its own account: that lands in
  /// the peer's report, and inventing a "sent" figure this device cannot see
  /// would be a claim it cannot make.
  final int workspaceFiles;
  final int workspaceBytes;
  final int workspaceFilesRemoved;
  final int workspaceConflicts;
  final int workspaceFilesMissing;

  /// Workspace *folders* this device deliberately did not remove after the peer
  /// deleted the workspace's row — because the user had switched content sync off
  /// for it, or because the folder holds a file the two sides never agreed on (an
  /// edit written here, which the folder-wide delete would otherwise destroy with
  /// none of it in the bin). Counted so the protection is visible rather than
  /// inferred: the row really is gone, and the folder really is still on disk, and
  /// the only place that can say so is this report.
  final int workspaceFoldersKept;

  /// Workspaces this device shared no content for this session: turned off, or
  /// over the file cap. Counted because silence about a workspace the
  /// user believes is syncing is the one failure mode this face must never
  /// have.
  final int workspacesOmitted;

  /// Why those workspaces took no part — over the file cap, over the table cap,
  /// unreadable, or switched off. Carried so the card's row can say it: a count
  /// without a reason reads as a bug in the sync panel rather than as a switch
  /// the user can flip.
  final SyncRootsOmittedReason? workspacesOmittedReason;

  /// Plugin folders this device shared no content for this session, and why —
  /// the plugin face of [workspacesOmitted]. A plugin root over the file cap (a
  /// shipped `.git/`, a huge `node_modules/`) advertises nothing, so it plans
  /// nothing and moves nothing, and without these two fields the card called it
  /// "Up to date" while it synced nothing, forever.
  final int pluginRootsOmitted;
  final SyncRootsOmittedReason? pluginRootsOmittedReason;

  /// Conversation output roots that shared no content, and why — the third file
  /// kind, whose roots have no switch: only the caps and an unreadable folder can
  /// leave one out, and none of them is a "miss" (`sessionFilesMissing` is a file
  /// this device wanted and could not apply; an unadvertised root is not that).
  final int sessionRootsOmitted;
  final SyncRootsOmittedReason? sessionRootsOmittedReason;

  /// Conversation outputs (#1160) in either direction, the same three numbers
  /// the workspace face has carried since slice 18: files this device landed or
  /// pushed, files it wanted and could not apply, and files the peer asked for
  /// that this session could not deliver. A separate face on the card because a
  /// conversation's outputs and a workspace's files are different promises to
  /// the user, even though one plane moves both.
  final int sessionFiles;
  final int sessionFilesMissing;
  final int sessionFilesPushed;

  /// Plugin folders, the third root kind the file plane serves: files this
  /// device moved (landed here, or pushed to the peer), the bytes they carried,
  /// and the four outcomes a card must never leave silent — a deletion, a
  /// merge, a replacement and a file that could not be applied.
  ///
  /// Protocol 15 carried these as blobs; protocol 16 moved them onto the file
  /// plane, and without these fields a session that installed or updated a
  /// plugin reported "up to date" to a card that prints nothing else.
  final int pluginFiles;
  final int pluginBytes;
  final int pluginFilesRemoved;
  final int pluginFilesMerged;
  final int pluginFilesReplaced;
  final int pluginFilesMissing;

  /// Plugin *rows* this device removed because the peer uninstalled the plugin.
  /// A whole-plugin uninstall is a row deletion: the uninstalling side stops
  /// advertising the folder, so the file plane has no files to count, and
  /// without this the card said "Up to date" for a session that removed one.
  final int pluginsRemoved;

  /// Files the peer asked for and this session could not deliver, per kind. Owed,
  /// not lost — the peer keeps the entry unadvanced and asks again — but a push
  /// that quietly did nothing must not read as a session that sent everything.
  final int pluginPushFailed;
  final int sessionPushFailed;

  /// Files the peer asked for and this session could not deliver, split by kind.
  /// Owed, not lost: the peer keeps the entry unadvanced and asks again next
  /// session. Counted because a push that quietly did nothing used to be
  /// indistinguishable from a session that sent everything.
  final int workspacePushFailed;
  final int blobsPushFailed;

  /// Business rows whose local version was replaced by the peer's newer row
  /// (slice 5): entities and synced preferences counted separately. "One
  /// number per face" — which row lost lives in the logs, not on the card.
  final int entityRowsLost;
  final int preferencesLost;

  /// Conversations whose own document (compression history, image context,
  /// compression config) the peer's copy replaced because it was newer (D-7),
  /// counted once per conversation however many of its documents changed.
  ///
  /// These families were device-local until the subtree carried them, so the
  /// first sessions after the upgrade are exactly when both sides have their own
  /// version. The newer one wins and the other is replaced — which is fine as a
  /// rule and unacceptable as a secret, so it is counted here: nothing else on
  /// the card could reveal that a compression this device performed is gone.
  ///
  /// Provider artifacts are not counted: they are the state a native
  /// continuation needs, not something the user produced or could act on, and
  /// the card names compression history and settings.
  final int conversationsWithDocumentsReplaced;

  /// Signed clock divergence against this peer in milliseconds, present only
  /// when it exceeded [kClockSkewWarnMs] (positive: this device ran ahead).
  /// The session still succeeded — this is the yellow flag, not a failure.
  final int? clockSkewMs;
  final SyncRefusalReason? refusal;

  /// Why the session failed, when it was not a refusal. Null on success, and
  /// on records written before the reason was structured — the panel falls
  /// back to a generic line rather than showing a stored exception text.
  final SyncFailureReason? failure;

  const SyncPeerReport({
    required this.success,
    this.cancelled = false,
    this.sent = 0,
    this.received = 0,
    this.upsertedMessages = 0,
    this.deletedMessages = 0,
    this.deletedConversations = 0,
    this.deletedBlocked = 0,
    this.deferred = 0,
    this.entityRows = 0,
    this.preferenceRows = 0,
    this.blobsMoved = 0,
    this.blobBytes = 0,
    this.skillsUpdated = 0,
    this.skillConflicts = 0,
    this.blobsMissing = 0,
    this.workspaceFiles = 0,
    this.workspaceBytes = 0,
    this.workspaceFilesRemoved = 0,
    this.workspaceConflicts = 0,
    this.workspaceFilesMissing = 0,
    this.workspaceFoldersKept = 0,
    this.workspacesOmitted = 0,
    this.workspacesOmittedReason,
    this.pluginRootsOmitted = 0,
    this.pluginRootsOmittedReason,
    this.sessionRootsOmitted = 0,
    this.sessionRootsOmittedReason,
    this.sessionFiles = 0,
    this.sessionFilesMissing = 0,
    this.sessionFilesPushed = 0,
    this.pluginFiles = 0,
    this.pluginBytes = 0,
    this.pluginFilesRemoved = 0,
    this.pluginFilesMerged = 0,
    this.pluginFilesReplaced = 0,
    this.pluginFilesMissing = 0,
    this.pluginsRemoved = 0,
    this.pluginPushFailed = 0,
    this.sessionPushFailed = 0,
    this.workspacePushFailed = 0,
    this.blobsPushFailed = 0,
    this.entityRowsLost = 0,
    this.preferencesLost = 0,
    this.conversationsWithDocumentsReplaced = 0,
    this.clockSkewMs,
    this.refusal,
    this.failure,
  });

  Map<String, dynamic> toJson() => {
    'success': success,
    if (cancelled) 'cancelled': true,
    'sent': sent,
    'received': received,
    'upserted': upsertedMessages,
    'deleted': deletedMessages,
    'deletedConversations': deletedConversations,
    'deletedBlocked': deletedBlocked,
    'deferred': deferred,
    'entityRows': entityRows,
    'preferenceRows': preferenceRows,
    'blobsMoved': blobsMoved,
    'blobBytes': blobBytes,
    'skillsUpdated': skillsUpdated,
    'skillConflicts': skillConflicts,
    'blobsMissing': blobsMissing,
    'workspaceFiles': workspaceFiles,
    'workspaceBytes': workspaceBytes,
    'workspaceFilesRemoved': workspaceFilesRemoved,
    'workspaceConflicts': workspaceConflicts,
    'workspaceFilesMissing': workspaceFilesMissing,
    'workspaceFoldersKept': workspaceFoldersKept,
    'workspacesOmitted': workspacesOmitted,
    if (workspacesOmittedReason != null)
      'workspacesOmittedReason': workspacesOmittedReason!.wire,
    if (pluginRootsOmitted > 0) 'pluginRootsOmitted': pluginRootsOmitted,
    if (pluginRootsOmittedReason != null)
      'pluginRootsOmittedReason': pluginRootsOmittedReason!.wire,
    if (sessionRootsOmitted > 0) 'sessionRootsOmitted': sessionRootsOmitted,
    if (sessionRootsOmittedReason != null)
      'sessionRootsOmittedReason': sessionRootsOmittedReason!.wire,
    if (sessionFiles > 0) 'sessionFiles': sessionFiles,
    if (sessionFilesMissing > 0) 'sessionFilesMissing': sessionFilesMissing,
    if (sessionFilesPushed > 0) 'sessionFilesPushed': sessionFilesPushed,
    if (pluginFiles > 0) 'pluginFiles': pluginFiles,
    if (pluginBytes > 0) 'pluginBytes': pluginBytes,
    if (pluginFilesRemoved > 0) 'pluginFilesRemoved': pluginFilesRemoved,
    if (pluginFilesMerged > 0) 'pluginFilesMerged': pluginFilesMerged,
    if (pluginFilesReplaced > 0) 'pluginFilesReplaced': pluginFilesReplaced,
    if (pluginFilesMissing > 0) 'pluginFilesMissing': pluginFilesMissing,
    if (pluginsRemoved > 0) 'pluginsRemoved': pluginsRemoved,
    if (pluginPushFailed > 0) 'pluginPushFailed': pluginPushFailed,
    if (sessionPushFailed > 0) 'sessionPushFailed': sessionPushFailed,
    if (workspacePushFailed > 0) 'workspacePushFailed': workspacePushFailed,
    if (blobsPushFailed > 0) 'blobsPushFailed': blobsPushFailed,
    'entityRowsLost': entityRowsLost,
    'preferencesLost': preferencesLost,
    'conversationsWithDocumentsReplaced': conversationsWithDocumentsReplaced,
    if (clockSkewMs != null) 'clockSkewMs': clockSkewMs,
    if (refusal != null) 'refusal': refusal!.wire,
    if (failure != null) 'failure': failure!.wire,
  };

  static SyncPeerReport fromJson(Map<String, dynamic> json) => SyncPeerReport(
    success: (json['success'] as bool?) ?? true,
    cancelled: json['cancelled'] == true,
    sent: (json['sent'] as num?)?.toInt() ?? 0,
    received: (json['received'] as num?)?.toInt() ?? 0,
    upsertedMessages: (json['upserted'] as num?)?.toInt() ?? 0,
    deletedMessages: (json['deleted'] as num?)?.toInt() ?? 0,
    deletedConversations: (json['deletedConversations'] as num?)?.toInt() ?? 0,
    deletedBlocked: (json['deletedBlocked'] as num?)?.toInt() ?? 0,
    deferred: (json['deferred'] as num?)?.toInt() ?? 0,
    entityRows: (json['entityRows'] as num?)?.toInt() ?? 0,
    preferenceRows: (json['preferenceRows'] as num?)?.toInt() ?? 0,
    blobsMoved: (json['blobsMoved'] as num?)?.toInt() ?? 0,
    blobBytes: (json['blobBytes'] as num?)?.toInt() ?? 0,
    skillsUpdated: (json['skillsUpdated'] as num?)?.toInt() ?? 0,
    skillConflicts: (json['skillConflicts'] as num?)?.toInt() ?? 0,
    blobsMissing: (json['blobsMissing'] as num?)?.toInt() ?? 0,
    workspaceFiles: (json['workspaceFiles'] as num?)?.toInt() ?? 0,
    workspaceBytes: (json['workspaceBytes'] as num?)?.toInt() ?? 0,
    workspaceFilesRemoved:
        (json['workspaceFilesRemoved'] as num?)?.toInt() ?? 0,
    workspaceConflicts: (json['workspaceConflicts'] as num?)?.toInt() ?? 0,
    workspaceFilesMissing:
        (json['workspaceFilesMissing'] as num?)?.toInt() ?? 0,
    workspaceFoldersKept: (json['workspaceFoldersKept'] as num?)?.toInt() ?? 0,
    workspacesOmitted: (json['workspacesOmitted'] as num?)?.toInt() ?? 0,
    workspacesOmittedReason: SyncRootsOmittedReason.tryParse(
      json['workspacesOmittedReason'] as String?,
    ),
    pluginRootsOmitted: (json['pluginRootsOmitted'] as num?)?.toInt() ?? 0,
    pluginRootsOmittedReason: SyncRootsOmittedReason.tryParse(
      json['pluginRootsOmittedReason'] as String?,
    ),
    sessionRootsOmitted: (json['sessionRootsOmitted'] as num?)?.toInt() ?? 0,
    sessionRootsOmittedReason: SyncRootsOmittedReason.tryParse(
      json['sessionRootsOmittedReason'] as String?,
    ),
    sessionFiles: (json['sessionFiles'] as num?)?.toInt() ?? 0,
    sessionFilesMissing: (json['sessionFilesMissing'] as num?)?.toInt() ?? 0,
    sessionFilesPushed: (json['sessionFilesPushed'] as num?)?.toInt() ?? 0,
    pluginFiles: (json['pluginFiles'] as num?)?.toInt() ?? 0,
    pluginBytes: (json['pluginBytes'] as num?)?.toInt() ?? 0,
    pluginFilesRemoved: (json['pluginFilesRemoved'] as num?)?.toInt() ?? 0,
    pluginFilesMerged: (json['pluginFilesMerged'] as num?)?.toInt() ?? 0,
    pluginFilesReplaced: (json['pluginFilesReplaced'] as num?)?.toInt() ?? 0,
    pluginFilesMissing: (json['pluginFilesMissing'] as num?)?.toInt() ?? 0,
    pluginsRemoved: (json['pluginsRemoved'] as num?)?.toInt() ?? 0,
    pluginPushFailed: (json['pluginPushFailed'] as num?)?.toInt() ?? 0,
    sessionPushFailed: (json['sessionPushFailed'] as num?)?.toInt() ?? 0,
    workspacePushFailed: (json['workspacePushFailed'] as num?)?.toInt() ?? 0,
    blobsPushFailed: (json['blobsPushFailed'] as num?)?.toInt() ?? 0,
    entityRowsLost: (json['entityRowsLost'] as num?)?.toInt() ?? 0,
    preferencesLost: (json['preferencesLost'] as num?)?.toInt() ?? 0,
    conversationsWithDocumentsReplaced:
        (json['conversationsWithDocumentsReplaced'] as num?)?.toInt() ?? 0,
    clockSkewMs: (json['clockSkewMs'] as num?)?.toInt(),
    refusal: SyncRefusalReason.tryParse(json['refusal'] as String?),
    failure: SyncFailureReason.tryParse(json['failure'] as String?),
  );
}

/// One conversation subtree on the wire: the conversation row, plus one row list
/// per travelling family under that family's registered wire key.
///
/// The rows are keyed by family *name* here and by [SyncFamily.wireKey] in JSON,
/// which is the whole of "a family is a registration, not a wire field": this
/// class carries whatever the registry names, so a new family is a new entry
/// rather than a new field. All values are JSON primitives; timestamps as µs
/// ints; nullable columns may be absent.
class SyncSubtreePayload {
  /// The subtree root: the conversation row itself.
  final Map<String, dynamic> conversation;

  /// Rows per registered family name. The root family is not in here — it is
  /// [conversation] — but [rowsOf] answers for it too.
  final Map<String, List<Map<String, dynamic>>> families;

  /// Whether another page of this same conversation follows this one.
  ///
  /// A conversation is sent in as many pages as its size needs, and a page is
  /// **not** a transfer: rows it carries are written as they arrive, but nothing
  /// about the conversation is agreed until the page whose [more] is false
  /// arrives. The receiver's deletion oracle is what that protects — the rows a
  /// later page carries are, from this page's point of view, rows the peer
  /// deleted.
  final bool more;

  /// Every message id the sender holds for this conversation. Carried on the
  /// last page only; empty while [more].
  ///
  /// It is the incoming set the deletion oracle reads, and it is separate from
  /// [families] because the pages are: a row sent on page 2 is absent from page
  /// 3's rows but present here. Without it every multi-page transfer would read
  /// its own earlier pages as deletions.
  ///
  /// It also closes the one hole a keyset cursor has: a row written while the
  /// transfer ran can sort *before* the cursor and be skipped by every page. The
  /// sender appends exactly those rows to its last page, so "every id this device
  /// holds" is also "every id this transfer carried".
  final List<String> ids;

  const SyncSubtreePayload({
    required this.conversation,
    this.families = const {},
    this.more = false,
    this.ids = const [],
  });

  /// The rows of [family] as they travel here, or empty when the payload does
  /// not carry it.
  List<Map<String, dynamic>> rowsOf(SyncFamily family) => family.isSubtreeRoot
      ? [conversation]
      : (families[family.name] ?? const []);

  Map<String, dynamic> toJson() => {
    for (final family in syncedConversationFamilies)
      if (family.isSubtreeRoot)
        'conversation': conversation
      else
        family.wireKey!: [for (final row in rowsOf(family)) row],
    if (more) 'more': true,
    // Written whenever the page is the last one, empty list included: an absent
    // key and "the sender holds nothing" are different statements, and only the
    // second may justify a deletion.
    if (!more) 'ids': ids,
  };

  static SyncSubtreePayload fromJson(Map<String, dynamic> json) =>
      SyncSubtreePayload(
        conversation: (json['conversation'] as Map).cast<String, dynamic>(),
        families: {
          for (final family in syncedConversationFamilies)
            if (!family.isSubtreeRoot)
              family.name: [
                for (final row in (json[family.wireKey] as List? ?? const []))
                  (row as Map).cast<String, dynamic>(),
              ],
        },
        more: json['more'] == true,
        ids: [
          for (final id in (json['ids'] as List? ?? const [])) id.toString(),
        ],
      );
}

/// Business rows travelling in one direction: entity rows by wire kind (table
/// name) plus synced preference rows. Every row map uses raw column names and
/// raw SQLite values, exactly like a conversation subtree — storage format is
/// wire format.
class SyncBusinessPayload {
  final Map<String, List<Map<String, dynamic>>> entities;
  final List<Map<String, dynamic>> preferences;

  const SyncBusinessPayload({
    this.entities = const {},
    this.preferences = const [],
  });

  bool get isEmpty =>
      entities.values.every((rows) => rows.isEmpty) && preferences.isEmpty;

  Map<String, dynamic> toJson() => {
    'entities': entities.map(
      (kind, rows) => MapEntry(kind, rows.map((row) => row).toList()),
    ),
    'preferences': preferences,
  };

  static SyncBusinessPayload fromJson(Map<String, dynamic> json) =>
      SyncBusinessPayload(
        entities: {
          if (json['entities'] is Map)
            for (final kind in (json['entities'] as Map).entries)
              kind.key.toString(): [
                for (final row in (kind.value as List? ?? const []))
                  (row as Map).cast<String, dynamic>(),
              ],
        },
        preferences: [
          for (final row in (json['preferences'] as List? ?? const []))
            (row as Map).cast<String, dynamic>(),
        ],
      );
}

/// A well-formed blob hash: the sha256 hex digest a manifest publishes and a
/// blob route names.
final RegExp _blobHashPattern = RegExp(r'^[0-9a-f]{64}$');

/// Whether [value] is a blob hash — one spelling for the wire parser and the
/// server's route check, so "a hash" cannot mean two things on the two sides of
/// a request.
bool isBlobHash(String value) => _blobHashPattern.hasMatch(value);

/// One blob the sender can serve, discovered from the payloads it is sending:
/// every `kelivo-file` URI that appears in a travelling row (message part,
/// entity payload, preference value) becomes a file entry; a skill whose
/// record travels becomes a skill-directory entry keyed by the directory hash.
///
/// The GET path is always `/sync/blob/<contentHash>`; [kind] tells the
/// receiver how to apply the bytes, and [key] is the placement target (the
/// canonical URI for a file, the skill id for a directory).
class SyncBlobEntry {
  static const String kindFile = 'file';
  static const String kindSkillDir = 'skill-dir';

  /// The kinds the wire accepts, and the only values a parsed entry may
  /// carry: everything downstream branches on [kind], so an unknown one is a
  /// dropped entry rather than a behaviour nobody wrote.
  static const Set<String> kinds = {kindFile, kindSkillDir};

  final String kind;
  final String key;
  final String contentHash;
  final int byteSize;

  const SyncBlobEntry({
    required this.kind,
    required this.key,
    required this.contentHash,
    this.byteSize = 0,
  });

  /// Stable identity of what this entry wants, independent of content: used
  /// to key pending-blob retries (a new hash for the same target supersedes).
  String get target => targetOf(kind, key);

  /// The same identity from its two halves, for a caller that has them without
  /// an entry to hand (the push route reads them off the request headers).
  static String targetOf(String kind, String key) => '$kind\u0000$key';

  /// Lenient parse of one entry off the wire, or null when it is not one. The
  /// entries arrive from a peer (a manifest, a checkpoint that travelled, an
  /// acknowledgement), and a malformed one is a blob that stays owed — never a
  /// session that throws.
  static SyncBlobEntry? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final kind = raw['k'];
    final key = raw['t'];
    final hash = raw['h'];
    final size = raw['s'];
    if (kind is! String || !kinds.contains(kind)) return null;
    if (key is! String || key.isEmpty) return null;
    if (hash is! String || !isBlobHash(hash)) return null;
    final bytes = size is num ? size.toInt() : 0;
    if (bytes < 0) return null;
    return SyncBlobEntry(
      kind: kind,
      key: key,
      contentHash: hash,
      byteSize: bytes,
    );
  }

  /// The same entry with the byte size actually landed (the manifest may not
  /// know it — a skill zip is produced on demand).
  SyncBlobEntry withSize(int bytes) => SyncBlobEntry(
    kind: kind,
    key: key,
    contentHash: contentHash,
    byteSize: bytes,
  );

  Map<String, dynamic> toJson() => {
    'k': kind,
    't': key,
    'h': contentHash,
    's': byteSize,
  };

  static SyncBlobEntry fromJson(Map<String, dynamic> json) => SyncBlobEntry(
    kind: (json['k'] as String?) ?? kindFile,
    key: json['t'] as String,
    contentHash: json['h'] as String,
    byteSize: (json['s'] as num?)?.toInt() ?? 0,
  );

  @override
  bool operator ==(Object other) =>
      other is SyncBlobEntry &&
      other.kind == kind &&
      other.key == key &&
      other.contentHash == contentHash;

  @override
  int get hashCode => Object.hash(kind, key, contentHash);
}

/// Digest that makes a skill's content edits visible in the business
/// manifest: the record payload digest combined with the directory hash. A
/// content-only edit leaves `updated_at` alone, so without this combination
/// the plan would say "same clock, same content" and never transfer the body.
String combineSkillDigest(String payloadDigest, String dirHash) =>
    crypto.sha256.convert(utf8.encode('$payloadDigest\n$dirHash')).toString();

/// A batch of changes travelling in one direction: conversation subtrees,
/// the business rows (entities + preferences) that changed, and since slice 3
/// the blob manifest for everything these rows reference — the file blobs the
/// receiver may need plus the directory hashes of travelling skill records.
class SyncDeltaBatch {
  final List<SyncSubtreePayload> subtrees;
  final SyncBusinessPayload business;
  final List<SyncBlobEntry> assets;
  final Map<String, String> skillHashes;

  /// Every workspace this device shares content for, with its file table
  /// (slice 18). Sent on both beats — the push and the fetch response — because
  /// each direction's receiver is the one that pulls, and a session that
  /// skipped one of them would leave that direction's files unplanned.
  final SyncWorkspaceFileTables workspaceFiles;

  /// Every conversation-outputs root this device shares content for (#1160),
  /// keyed by `Conversation.fileSessionId`. The second root kind rides the same
  /// beats as the first: one file plane moves both.
  final SyncWorkspaceFileTables sessionFiles;

  /// Every plugin folder this device shares content for (protocol 16), keyed by
  /// plugin id. The third root kind rides the same beats as the other two: one
  /// file plane moves every kind, and a plugin's code and `data/` are just files
  /// in one more root.
  ///
  /// A root absent from this map is one this device has no opinion about — the
  /// plugin is not installed here, or the user holds it local-only — and the
  /// peer then plans nothing for it, in either direction.
  final SyncWorkspaceFileTables pluginFiles;

  const SyncDeltaBatch(
    this.subtrees, {
    this.business = const SyncBusinessPayload(),
    this.assets = const [],
    this.skillHashes = const {},
    this.workspaceFiles = const {},
    this.sessionFiles = const {},
    this.pluginFiles = const {},
  });

  Map<String, dynamic> toJson() => {
    'subtrees': subtrees.map((s) => s.toJson()).toList(),
    'business': business.toJson(),
    'assets': [for (final entry in assets) entry.toJson()],
    'skillHashes': skillHashes,
    'workspaceFiles': {
      for (final entry in workspaceFiles.entries)
        entry.key: {
          for (final file in entry.value.entries) file.key: file.value.toJson(),
        },
    },
    'sessionFiles': {
      for (final entry in sessionFiles.entries)
        entry.key: {
          for (final file in entry.value.entries) file.key: file.value.toJson(),
        },
    },
    'pluginFiles': {
      for (final entry in pluginFiles.entries)
        entry.key: {
          for (final file in entry.value.entries) file.key: file.value.toJson(),
        },
    },
  };

  static SyncDeltaBatch fromJson(Map<String, dynamic> json) => SyncDeltaBatch(
    [
      for (final subtree in (json['subtrees'] as List? ?? const []))
        SyncSubtreePayload.fromJson((subtree as Map).cast<String, dynamic>()),
    ],
    business: json['business'] == null
        ? const SyncBusinessPayload()
        : SyncBusinessPayload.fromJson(
            (json['business'] as Map).cast<String, dynamic>(),
          ),
    assets: [
      for (final entry in (json['assets'] as List? ?? const []))
        SyncBlobEntry.fromJson((entry as Map).cast<String, dynamic>()),
    ],
    skillHashes: {
      if (json['skillHashes'] is Map)
        for (final entry in (json['skillHashes'] as Map).entries)
          entry.key.toString(): entry.value.toString(),
    },
    workspaceFiles: _fileTablesFromJson(json['workspaceFiles']),
    sessionFiles: _fileTablesFromJson(json['sessionFiles']),
    pluginFiles: _fileTablesFromJson(json['pluginFiles']),
  );

  /// Reads one message's file tables. A table whose entries all fail to parse
  /// stays present and empty rather than disappearing: "the peer shares this
  /// root and has nothing that rides" and "the peer does not share it" are
  /// opposite statements to the deletion rule, and a dropped key would turn the
  /// first into the second.
  static SyncWorkspaceFileTables _fileTablesFromJson(Object? raw) {
    if (raw is! Map) return const {};
    final tables = <String, SyncWorkspaceFileTable>{};
    for (final entry in raw.entries) {
      final workspaceId = entry.key.toString();
      if (workspaceId.isEmpty) continue;
      final table = <String, WorkspaceFileStamp>{};
      if (entry.value is Map) {
        for (final file in (entry.value as Map).entries) {
          final path = file.key.toString();
          final stamp = WorkspaceFileStamp.tryParse(file.value);
          if (path.isEmpty || stamp == null) continue;
          table[path] = stamp;
        }
      }
      tables[workspaceId] = table;
    }
    return tables;
  }

  String encodeJson() => jsonEncode(toJson());

  static SyncDeltaBatch decodeJson(String source) =>
      fromJson(jsonDecode(source) as Map<String, dynamic>);
}

/// The responder's answer to the push beat. Sending is not receipt: a
/// conversation the responder deferred (a generation was writing there) and a
/// business apply it deferred (a restore held its write fence) must not advance
/// the initiator's checkpoint, or the next session reads "the peer no longer
/// has this" and deletes the sender's own rows.
class SyncApplyAck {
  final int applied;

  /// Conversation ids the responder accepted the push for but did not apply.
  final Set<String> deferred;

  /// Whether the responder deferred the whole business apply.
  final bool businessDeferred;

  /// Skill records the responder received but did not apply because the body
  /// did not land. A skill is a record *plus* its directory, and the receiver
  /// strips the record when the body is missing — so the push delivered
  /// nothing for it and the sender must not record it as peer-seen.
  final Set<String> deferredSkills;

  /// Business rows the responder *holds* after this push: everything it was sent
  /// minus what its apply dropped as unstorable here — a kind or a key this
  /// build does not sync, or a row its own rules keep out of sync.
  ///
  /// This is the receipt the initiator's checkpoint may trust. The
  /// acknowledgement is otherwise blind to per-key rejection (a dropped row and
  /// a stored one are the same `applied` count), and a peer that dropped a row
  /// silently would make the *next* session read its absence as a deletion and
  /// remove the sender's own value — the #1062 backslide. Absent means "no
  /// receipt": an older build does not send this list, and the initiator then
  /// falls back to the peer's manifest and re-offers the row instead.
  final Set<String> businessAccepted;

  /// Files the responder planned to fetch and could not land — because it could
  /// not dial the initiator back, or because the transfer failed. The initiator
  /// pushes exactly these before the fetch beat, so the file moves over the one
  /// direction that is known to work (slice 23).
  ///
  /// Each entry names its root kind and root id, so one list serves every file
  /// root. Empty on every session where the reverse direction works, which is
  /// what keeps the ordinary pair on the original path.
  final List<SyncFileRequest> fileRequests;

  /// Blobs the responder planned to fetch and could not land, for the same
  /// reason and with the same shape as [fileRequests] (slice 24).
  ///
  /// Each entry is one the *initiator itself* advertised in this session's
  /// manifest (or asked for in an earlier one), so the list is not a wish: it
  /// is exactly the set of writes the responder's own plan can justify. The
  /// initiator pushes the ones it can still serve at that hash, before its
  /// fetch beat.
  final List<SyncBlobEntry> blobRequests;

  const SyncApplyAck({
    required this.applied,
    this.deferred = const {},
    this.businessDeferred = false,
    this.deferredSkills = const {},
    this.businessAccepted = const {},
    this.fileRequests = const [],
    this.blobRequests = const [],
  });

  Map<String, dynamic> toJson() => {
    'applied': applied,
    if (deferred.isNotEmpty) 'deferred': deferred.toList(growable: false),
    if (businessDeferred) 'businessDeferred': true,
    if (deferredSkills.isNotEmpty)
      'deferredSkills': deferredSkills.toList(growable: false),
    if (businessAccepted.isNotEmpty)
      'businessAccepted': businessAccepted.toList(growable: false),
    if (fileRequests.isNotEmpty)
      'fileRequests': [for (final request in fileRequests) request.toJson()],
    if (blobRequests.isNotEmpty)
      'blobRequests': [for (final entry in blobRequests) entry.toJson()],
  };

  static SyncApplyAck fromJson(Map<String, dynamic> json) => SyncApplyAck(
    applied: (json['applied'] as num?)?.toInt() ?? 0,
    deferred: {
      for (final id in (json['deferred'] as List? ?? const [])) id.toString(),
    },
    businessDeferred: json['businessDeferred'] == true,
    deferredSkills: {
      for (final id in (json['deferredSkills'] as List? ?? const []))
        id.toString(),
    },
    // An older peer omits the list; an unreadable one leaves it empty, which is
    // the fail-closed reading: no receipt, so nothing is recorded as agreed.
    businessAccepted: {
      for (final key in (json['businessAccepted'] as List? ?? const []))
        key.toString(),
    },
    fileRequests: _requestsFromJson(json['fileRequests']),
    blobRequests: _blobRequestsFromJson(json['blobRequests']),
  );

  /// One malformed entry is dropped, not a session: a request that cannot be
  /// read is a file that stays owed and is asked for again next time.
  static List<SyncFileRequest> _requestsFromJson(Object? raw) {
    if (raw is! List) return const [];
    final requests = <SyncFileRequest>[];
    for (final entry in raw) {
      final request = SyncFileRequest.tryParse(entry);
      if (request != null) requests.add(request);
    }
    return requests;
  }

  /// The same rule for blobs, plus the one bound the blob list needs: past
  /// [kMaxBlobRequestsPerSession] each further entry would cost the initiator a
  /// registry query and a skill-directory scan, so the list is cut there. The
  /// cut entries stay in the receiver's pending set and are asked for again.
  static List<SyncBlobEntry> _blobRequestsFromJson(Object? raw) {
    if (raw is! List) return const [];
    final requests = <SyncBlobEntry>[];
    for (final entry in raw) {
      if (requests.length >= kMaxBlobRequestsPerSession) break;
      final request = SyncBlobEntry.tryParse(entry);
      if (request != null) requests.add(request);
    }
    return requests;
  }
}

/// What the initiator asks the responder to send back in the fetch beat:
/// conversation subtrees, entity rows by kind, and preference keys. The fetch
/// beat runs even when this is empty — that request is where the responder
/// executes its own plan (deletions, checkpoint advance, report).
class SyncFetchRequest {
  final List<String> conversationIds;
  final Map<String, List<String>> entityIds;
  final List<String> preferenceKeys;

  const SyncFetchRequest({
    this.conversationIds = const [],
    this.entityIds = const {},
    this.preferenceKeys = const [],
  });

  Map<String, dynamic> toJson() => {
    'ids': conversationIds,
    'entities': entityIds,
    'preferences': preferenceKeys,
  };

  static SyncFetchRequest fromJson(Map<String, dynamic> json) =>
      SyncFetchRequest(
        conversationIds: [
          for (final id in (json['ids'] as List? ?? const [])) id.toString(),
        ],
        entityIds: {
          if (json['entities'] is Map)
            for (final kind in (json['entities'] as Map).entries)
              kind.key.toString(): [
                for (final id in (kind.value as List? ?? const []))
                  id.toString(),
              ],
        },
        preferenceKeys: [
          for (final key in (json['preferences'] as List? ?? const []))
            key.toString(),
        ],
      );
}

/// The per-peer checkpoint: the row state this peer last observed on the other
/// device. `rows` holds each message's coalesced mutation time so the merge
/// can tell "the peer deleted this row" from "I edited it since".
///
/// Since slice 2 it also remembers the business rows (entities by table name,
/// plus preference keys) this peer last had, which is what lets the plan tell
/// "the peer deleted this row" from "the peer never had it".
class SyncCheckpoint {
  final Map<String, SyncCheckpointConversation> conversations;
  final Map<String, Map<String, SyncCheckpointEntry>> entities;
  final Map<String, SyncCheckpointEntry> preferences;

  /// Blobs this device still owes from the peer, keyed by entry identity:
  /// a fetch that failed (peer GC'd the file, IO error, reverse connection
  /// refused) is retried at the start of the next session. Entries are
  /// removed on success and superseded when a newer hash arrives for the
  /// same target (slice 3).
  final Map<String, SyncBlobEntry> pendingBlobs;

  /// The directory hash of each skill at the moment both sides last agreed
  /// on it — the baseline for content-conflict detection (slice 3).
  final Map<String, String> skillHashes;

  /// Per workspace, the file versions both sides last demonstrably held, keyed
  /// by the canonical path key (slice 18, [workspacePathKey]). This is the
  /// ledger the workspace content plan reads: it is what tells "the peer deleted
  /// this file" from "the peer never had it", and what keeps a conflict from
  /// being re-decided every session.
  ///
  /// A spelling is a fact about one device's filesystem, not about the bytes, so
  /// the ledger never stores one: `A.md` here and `a.md` there are one entry.
  /// A checkpoint written before that identity existed is folded as it is read
  /// ([fromJson]); what this build writes is canonical.
  ///
  /// It lives inside the checkpoint rather than in a file of its own because
  /// it is per-peer state advanced by the same session, saved at the same
  /// moment, and covered by the same "one atomic write per session" rule —
  /// two files could only disagree with each other. A checkpoint an entry
  /// cannot be recovered from is resettable exactly like every other entry
  /// here: absent means "nothing was ever agreed", which the plan reads
  /// conservatively.
  final Map<String, Map<String, SyncAgreedFile>> workspaceFiles;

  /// Per conversation-outputs root, the same ledger as [workspaceFiles], keyed
  /// by `Conversation.fileSessionId` (#1160). One table per peer and per kind,
  /// with one entry per file.
  ///
  /// A checkpoint written by a protocol-13 build has no such table, which reads
  /// as "nothing was ever agreed" for every root: the first session offers each
  /// local output as new, which is conservative in both directions.
  final Map<String, Map<String, SyncAgreedFile>> sessionFiles;

  /// Per plugin folder, the same ledger as [workspaceFiles], keyed by plugin id
  /// (protocol 16). A checkpoint written by a protocol-15 build has no such
  /// table — that build carried plugin folders as zip blobs — which reads as
  /// "nothing was ever agreed" for every plugin root: the first session offers
  /// each local file as new, which is conservative in both directions and costs
  /// one re-transfer.
  final Map<String, Map<String, SyncAgreedFile>> pluginFiles;

  /// What this device still owes itself: conversations and the business face
  /// whose *apply* it deferred (a generation writing there, or a restore
  /// holding the write fence). Advertised in the next hello so the peer knows
  /// its earlier send never landed and re-sends instead of reading the
  /// absence as a deletion — the receive-side half of "sending is not
  /// receipt".
  final List<String> unappliedConversations;
  final bool unappliedBusiness;

  /// The peer's data epoch at the last session. A different value on the next
  /// hello means the peer's database was bulk-replaced since, so its missing
  /// rows prove nothing and every plan must be computed as if nothing had ever
  /// been shared (see [SyncStore.readDataEpoch]).
  final int peerEpoch;

  const SyncCheckpoint(
    this.conversations, {
    this.entities = const {},
    this.preferences = const {},
    this.pendingBlobs = const {},
    this.skillHashes = const {},
    this.workspaceFiles = const {},
    this.sessionFiles = const {},
    this.pluginFiles = const {},
    this.unappliedConversations = const [],
    this.unappliedBusiness = false,
    this.peerEpoch = 0,
  });

  Map<String, dynamic> toJson() => {
    'version': 1,
    'conversations': conversations.map(
      (id, entry) => MapEntry(id, entry.toJson()),
    ),
    'entities': entities.map(
      (kind, rows) =>
          MapEntry(kind, rows.map((id, entry) => MapEntry(id, entry.toJson()))),
    ),
    'preferences': preferences.map(
      (key, entry) => MapEntry(key, entry.toJson()),
    ),
    'pendingBlobs': pendingBlobs.map(
      (target, entry) => MapEntry(target, entry.toJson()),
    ),
    'skillHashes': skillHashes,
    if (workspaceFiles.isNotEmpty)
      'workspaceFiles': {
        for (final workspace in workspaceFiles.entries)
          if (workspace.value.isNotEmpty)
            workspace.key: {
              for (final file in workspace.value.entries)
                file.key: file.value.toJson(),
            },
      },
    if (sessionFiles.isNotEmpty)
      'sessionFiles': {
        for (final root in sessionFiles.entries)
          if (root.value.isNotEmpty)
            root.key: {
              for (final file in root.value.entries)
                file.key: file.value.toJson(),
            },
      },
    if (pluginFiles.isNotEmpty)
      'pluginFiles': {
        for (final root in pluginFiles.entries)
          if (root.value.isNotEmpty)
            root.key: {
              for (final file in root.value.entries)
                file.key: file.value.toJson(),
            },
      },
    if (unappliedConversations.isNotEmpty) 'unapplied': unappliedConversations,
    if (unappliedBusiness) 'unappliedBusiness': true,
    if (peerEpoch != 0) 'peerEpoch': peerEpoch,
  };

  static SyncCheckpoint fromJson(Map<String, dynamic> json) => SyncCheckpoint(
    {
      for (final entry
          in ((json['conversations'] as Map?)?.cast<String, dynamic>() ??
                  const <String, dynamic>{})
              .entries)
        entry.key: SyncCheckpointConversation.fromJson(
          (entry.value as Map).cast<String, dynamic>(),
        ),
    },
    entities: {
      for (final kind
          in ((json['entities'] as Map?)?.cast<String, dynamic>() ??
                  const <String, dynamic>{})
              .entries)
        kind.key: {
          for (final row in ((kind.value as Map?) ?? const {}).entries)
            row.key.toString(): SyncCheckpointEntry.fromJson(
              (row.value as Map).cast<String, dynamic>(),
            ),
        },
    },
    preferences: {
      for (final entry
          in ((json['preferences'] as Map?)?.cast<String, dynamic>() ??
                  const <String, dynamic>{})
              .entries)
        entry.key: SyncCheckpointEntry.fromJson(
          (entry.value as Map).cast<String, dynamic>(),
        ),
    },
    pendingBlobs: {
      if (json['pendingBlobs'] is Map)
        for (final entry
            in (json['pendingBlobs'] as Map).cast<String, dynamic>().entries)
          // A kind this build no longer has (v15's `plugin-dir`, which protocol
          // 16 replaced with the plugin-folder file root) can never be served:
          // folding it in would re-request it every session, 404, and report it
          // missing forever. The checkpoint is where a retired kind stops
          // existing, so the entry is dropped on read.
          if (SyncBlobEntry.kinds.contains(
            SyncBlobEntry.fromJson(
              (entry.value as Map).cast<String, dynamic>(),
            ).kind,
          ))
            entry.key.toString(): SyncBlobEntry.fromJson(
              (entry.value as Map).cast<String, dynamic>(),
            ),
    },
    skillHashes: {
      if (json['skillHashes'] is Map)
        for (final entry
            in (json['skillHashes'] as Map).cast<String, dynamic>().entries)
          entry.key.toString(): entry.value.toString(),
    },
    workspaceFiles: _fileLedgerFromJson(json['workspaceFiles']),
    sessionFiles: _fileLedgerFromJson(json['sessionFiles']),
    pluginFiles: _fileLedgerFromJson(json['pluginFiles']),
    unappliedConversations: [
      for (final id in (json['unapplied'] as List? ?? const [])) id.toString(),
    ],
    unappliedBusiness: json['unappliedBusiness'] == true,
    peerEpoch: (json['peerEpoch'] as num?)?.toInt() ?? 0,
  );

  static const empty = SyncCheckpoint({});

  /// Reads one kind's ledger, folding a checkpoint written before paths had one
  /// canonical identity ([workspacePathKey]).
  ///
  /// The key used to be the spelling of the day, and one file could appear
  /// twice under its two spellings — the two devices wrote from disks that
  /// disagreed. Both entries describe the same bytes, so both cannot be kept:
  /// the ledger would offer the peer two versions of one file. The
  /// lexicographically smaller spelling wins here, deterministically and
  /// without the local spelling this layer does not have; the application-time
  /// fold, which does have it, prefers the entry that names a file on this
  /// disk.
  static Map<String, Map<String, SyncAgreedFile>> _fileLedgerFromJson(
    Object? raw,
  ) {
    if (raw is! Map) return const {};
    final tables = <String, Map<String, SyncAgreedFile>>{};
    for (final workspace in raw.entries) {
      if (workspace.value is! Map) continue;
      final table = <String, SyncAgreedFile>{};
      final spellings = <String, String>{};
      for (final file in (workspace.value as Map).entries) {
        if (SyncAgreedFile.tryParse(file.value)
            case final SyncAgreedFile agreed) {
          final spelling = file.key.toString();
          final key = workspacePathKey(spelling);
          final existing = spellings[key];
          if (existing != null && spelling.compareTo(existing) >= 0) continue;
          table[key] = agreed;
          spellings[key] = spelling;
        }
      }
      tables[workspace.key.toString()] = table;
    }
    return tables;
  }
}

/// What this peer last had for one business row: its mutation clock and the
/// content hash that was current then.
class SyncCheckpointEntry {
  final int updatedAtUs;
  final String digest;

  const SyncCheckpointEntry({required this.updatedAtUs, required this.digest});

  Map<String, dynamic> toJson() => {'u': updatedAtUs, 'd': digest};

  static SyncCheckpointEntry fromJson(Map<String, dynamic> json) =>
      SyncCheckpointEntry(
        updatedAtUs: (json['u'] as num).toInt(),
        digest: json['d'] as String,
      );
}

class SyncCheckpointConversation {
  final int updatedAtUs;
  final String digest;
  final Map<String, int> rows;

  /// Where an unfinished transfer of this conversation stands, or null when the
  /// last exchange agreed on the whole conversation.
  ///
  /// Its presence *is* the statement "these [rows] are proven, the [digest] is
  /// not": while a conversation is being paged, [digest] and [updatedAtUs] keep
  /// the last agreement and [rows] grows with every page the peer took. A reader
  /// must not treat such an entry as an agreement — `SyncEngine` forces the
  /// direction the cursor names, and composes the entry only when the last page
  /// was acknowledged.
  final SyncTransferCursor? cursor;

  const SyncCheckpointConversation({
    required this.updatedAtUs,
    required this.digest,
    required this.rows,
    this.cursor,
  });

  Map<String, dynamic> toJson() => {
    'u': updatedAtUs,
    'd': digest,
    'r': rows,
    if (cursor != null) 'c': cursor!.toJson(),
  };

  static SyncCheckpointConversation fromJson(Map<String, dynamic> json) =>
      SyncCheckpointConversation(
        updatedAtUs: (json['u'] as num).toInt(),
        digest: json['d'] as String,
        rows: {
          for (final entry
              in ((json['r'] as Map).cast<String, dynamic>()).entries)
            entry.key: (entry.value as num).toInt(),
        },
        cursor: json['c'] is Map
            ? SyncTransferCursor.fromJson(
                (json['c'] as Map).cast<String, dynamic>(),
              )
            : null,
      );
}

/// Where an unfinished transfer of one conversation stands.
///
/// A transfer is a sequence of pages, and a checkpoint entry describes an
/// *agreement*. Between the two there is a third state — pages have crossed and
/// the two sides do not yet hold the same thing — and it needs a name, because
/// "we sent some of it" is not "they have it". That distinction is the one
/// `SyncApplyAck` exists for: a page the peer acknowledged is proven, a
/// conversation is not.
///
/// The direction is what makes the state readable by the side that did not write
/// it. A half-sent conversation must be finished by *this* device (iSend), a
/// half-received one must be finished by the peer (peerSends); without the flag
/// both sides plan `bothSend`, and the receiver pushing its partial copy is the
/// one thing that must never happen — the sender's deletion oracle would read
/// the rows that copy lacks as rows the receiver deleted.
class SyncTransferCursor {
  /// True when this device owes the rows: the conversation is half-sent.
  final bool sending;

  /// The sender's position: the last message id the peer is confirmed to hold,
  /// or null when nothing of this conversation has been taken yet.
  ///
  /// The receiver keeps its position in the request it makes rather than here:
  /// what it has is its own rows, and asking from the last id it applied is the
  /// same statement made by the only side that can prove it.
  final String? after;

  const SyncTransferCursor({required this.sending, this.after});

  Map<String, dynamic> toJson() => {
    's': sending ? 1 : 0,
    if (after != null) 'a': after,
  };

  static SyncTransferCursor fromJson(Map<String, dynamic> json) =>
      SyncTransferCursor(
        sending: (json['s'] as num?)?.toInt() == 1,
        after: json['a'] as String?,
      );
}

/// Post-apply state of one conversation, returned by the repository so the
/// engine can build the next checkpoint without re-reading the database.
class SyncSubtreeApplyOutcome {
  /// True when the apply was skipped because a generation is writing to this
  /// conversation (ADR-0003: apply yields to generation). The checkpoint entry
  /// for this conversation must then be left untouched so the next session
  /// retries it.
  final bool deferred;

  /// Post-merge conversation row, or null when the conversation does not exist
  /// here (nothing was applied).
  final Map<String, dynamic>? conversationRow;

  /// Post-merge message rows (`id`, `timestamp`, `updated_at`, `message_order`).
  final List<Map<String, dynamic>> messageRows;

  final int upsertedMessages;
  final int deletedMessages;
  final bool conversationRowChanged;

  /// True when the apply repaired a message order that disagreed with the order
  /// the re-derivation produced — a conversation an earlier build left shifted,
  /// or one whose rows arrived out of order.
  ///
  /// It rides beside the counters instead of inside them because no row's
  /// *content* changed: every other field here reports nothing while the
  /// timeline the user is reading is not the one the database now holds. Without
  /// this flag such an apply reloads nothing, and a window open on the
  /// conversation keeps rendering the pre-sync order until the user leaves and
  /// comes back.
  final bool reordered;

  /// The revisions this apply actually wrote (the incoming rows that survived
  /// the merge). Asset registration keys off this set: a revision that never
  /// landed here (a deferred conversation, a resolved version-group loser)
  /// would dangle against the revision foreign key, and the wire parts of a
  /// row the local copy beat describe references this device does not hold.
  final Set<String> appliedRevisionIds;

  /// Whether the peer's newer copy replaced a local document of this
  /// conversation (D-7) — one conversation is one line on the card, so this is
  /// a flag and the session report counts the conversations.
  ///
  /// Only the document families count. A provider artifact is the state a native
  /// continuation needs: applied, never reported.
  final bool documentReplaced;

  /// The conversation's identity as the apply left it, composed inside the same
  /// transaction — so the checkpoint records the state the two sides agreed on
  /// and not whatever a writer added in the window after it.
  final String? digest;

  const SyncSubtreeApplyOutcome({
    this.deferred = false,
    this.conversationRow,
    this.messageRows = const [],
    this.upsertedMessages = 0,
    this.deletedMessages = 0,
    this.conversationRowChanged = false,
    this.reordered = false,
    this.appliedRevisionIds = const {},
    this.documentReplaced = false,
    this.digest,
  });

  static const deferredOutcome = SyncSubtreeApplyOutcome(deferred: true);
}

/// Result of applying a business payload (entities + preferences). Deferred
/// means nothing was written — a restore holds the write fence, so the session
/// must keep the previous checkpoint entries and retry next time.
class SyncBusinessApplyOutcome {
  final bool deferred;
  final int entityRowsWritten;
  final int entityRowsDeleted;
  final int preferencesWritten;
  final int preferencesDeleted;
  final bool changed;

  /// Business rows the incoming payload replaced: a local row existed, the
  /// peer's row won the LWW comparison, and the content actually differed, so
  /// the local version is gone (slice 5). Counted, not named — the report shows
  /// the number, logs hold the ids. A winning row that carried the same content
  /// back (a bothSend echo) is not a loss and is not counted.
  final int entityRowsLost;
  final int preferencesLost;

  /// The rows this apply leaves this device holding, as `syncBusinessKey`
  /// strings — the payload's rows minus the ones it dropped as unstorable here
  /// (an unknown kind, a key this build does not sync, a row its own rules keep
  /// out of sync).
  ///
  /// A row that *lost* its LWW comparison is in the set: the key exists here,
  /// carrying this device's value, and "the peer holds this key" is exactly what
  /// the sender's checkpoint needs to know. This set is the receipt the
  /// responder sends back in [SyncApplyAck.businessAccepted]; without it the
  /// sender can only see its own copy leave and, one session later, read the
  /// peer's silence as a deletion.
  final Set<String> acceptedKeys;

  const SyncBusinessApplyOutcome({
    this.deferred = false,
    this.entityRowsWritten = 0,
    this.entityRowsDeleted = 0,
    this.preferencesWritten = 0,
    this.preferencesDeleted = 0,
    this.changed = false,
    this.entityRowsLost = 0,
    this.preferencesLost = 0,
    this.acceptedKeys = const {},
  });

  static const deferredOutcome = SyncBusinessApplyOutcome(deferred: true);

  static const nothing = SyncBusinessApplyOutcome();
}
