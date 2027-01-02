@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/database/generation_sync.dart';
import 'package:Cuplivo/core/database/media_repository.dart';
import 'package:Cuplivo/core/database/message_favorite_sync.dart';
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/media_creation.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/compression_config.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/skills/skill_directory_sync.dart';
import 'package:Cuplivo/core/services/sync/blob_sync.dart';
import 'package:Cuplivo/core/services/sync/sync_admission.dart';
import 'package:Cuplivo/core/services/sync/sync_client.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_family_registry.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_session_log.dart';
import 'package:Cuplivo/core/services/sync/sync_server.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/sync_transport.dart';
import 'package:Cuplivo/core/services/sync/sync_file_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_file_root_sources.dart';
import 'package:Cuplivo/features/home/controllers/chat_controller.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences/shared_preferences.dart';

import '../../../support/sync_payload.dart';
import 'sync_test_support.dart' show waitUntil;

/// End-to-end sync over the tailcat transport seam: two independent databases,
/// two device identities, one fake tailcat address each, plain HTTP inside a
/// loopback tunnel. This is the only place the wire format, the pairing
/// handshake, the session beats, the reverse dial and the apply/reload tail meet
/// at once — a transport change is proved here or it is not proved.
///
/// What the fake replaces is only the socket: production hands the client an
/// [HttpClient] whose `connectionFactory` opens a libtailcat tunnel, and this
/// suite hands it one whose factory opens a plain socket to a peer's loopback
/// listener. Everything above that — the surrogate URL, the auth headers, the
/// JSON/gzip codecs, the deadlines, the pairing secret — is the shipping code.

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

/// A data plane that claims a newer schema, standing in for a peer built on a
/// future app version (the symmetric version gate's other half).
class _NewerSchemaPlane extends SyncDataPlane {
  _NewerSchemaPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    super.blobPathResolver,
  });

  @override
  int get schemaVersion => super.schemaVersion + 1;
}

/// A data plane that writes one extra message into the first conversation of
/// the push payload at the moment that payload is packaged. `buildBlobManifest`
/// runs after `readSubtree` and before the checkpoint advance, so this is
/// exactly the window a real user write (or a generation appending a row) lands
/// in — the window the sent-payload rule is about.
class _MidPushWritePlane extends SyncDataPlane {
  _MidPushWritePlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    super.blobPathResolver,
    required this.writeInto,
  });

  /// Called once, with the first outgoing conversation id.
  final Future<void> Function(String conversationId) writeInto;
  var _fired = false;

  @override
  Future<List<SyncBlobEntry>> buildBlobManifest({
    required List<SyncSubtreePayload> subtrees,
    required SyncBusinessPayload business,
  }) async {
    if (!_fired && subtrees.isNotEmpty) {
      _fired = true;
      await writeInto(subtrees.first.conversation['id'] as String);
    }
    return super.buildBlobManifest(subtrees: subtrees, business: business);
  }
}

/// A data plane that deletes the first advertised file *after* the blob
/// manifest is built: the rows still name the file and the hash is still
/// advertised, but the peer's pull can only 404 — the exact "advertised,
/// never landed" state a pending-blob retry has to survive.
class _VanishingBlobPlane extends SyncDataPlane {
  _VanishingBlobPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.vanish,
  });

  final Future<void> Function() vanish;
  var _fired = false;

  @override
  Future<List<SyncBlobEntry>> buildBlobManifest({
    required List<SyncSubtreePayload> subtrees,
    required SyncBusinessPayload business,
  }) async {
    final entries = await super.buildBlobManifest(
      subtrees: subtrees,
      business: business,
    );
    if (!_fired && entries.isNotEmpty) {
      _fired = true;
      await vanish();
    }
    return entries;
  }
}

/// Counts the applies of one conversation, so a test can cut a transfer on the
/// page after the first and resume from the cursor that survives.
class _ApplyCounter {
  bool armed = false;
  int calls = 0;
}

/// A data plane whose apply dies on the Nth page of one conversation — the
/// responder's half of "the session ended between two pages".
class _FailApplyPlane extends SyncDataPlane {
  _FailApplyPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.counter,
    required this.conversationId,
  });

  final _ApplyCounter counter;
  final String conversationId;

  @override
  Future<Map<String, SyncSubtreeApplyOutcome>> applySubtrees(
    List<SyncSubtreePayload> subtrees, {
    required String myDeviceId,
    required String peerDeviceId,
    required Map<String, Map<String, int>> checkpointRowsByConversation,
    bool composeDigest = true,
    bool Function()? cancelled,
  }) async {
    if (counter.armed &&
        subtrees.isNotEmpty &&
        subtrees.first.conversation['id'] == conversationId) {
      counter.calls += 1;
      if (counter.calls == 2) {
        throw StateError('the responder died on the page after the first');
      }
    }
    return super.applySubtrees(
      subtrees,
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
      checkpointRowsByConversation: checkpointRowsByConversation,
      composeDigest: composeDigest,
      cancelled: cancelled,
    );
  }
}

/// A data plane that writes into the conversation being merged, at the moment
/// the merge is entered — once per session, which is enough for the window
/// between the blob pull and the first apply.
class _MidApplyWritePlane extends SyncDataPlane {
  _MidApplyWritePlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.writeBeforeApply,
  });

  final Future<void> Function(String conversationId) writeBeforeApply;
  var _fired = false;

  @override
  Future<Map<String, SyncSubtreeApplyOutcome>> applySubtrees(
    List<SyncSubtreePayload> subtrees, {
    required String myDeviceId,
    required String peerDeviceId,
    required Map<String, Map<String, int>> checkpointRowsByConversation,
    bool composeDigest = true,
    bool Function()? cancelled,
  }) async {
    if (!_fired && subtrees.isNotEmpty) {
      _fired = true;
      await writeBeforeApply(subtrees.first.conversation['id'] as String);
    }
    return super.applySubtrees(
      subtrees,
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
      checkpointRowsByConversation: checkpointRowsByConversation,
      composeDigest: composeDigest,
      cancelled: cancelled,
    );
  }
}

/// A data plane that calls back before *every* push page's apply. The
/// once-per-session variant above cannot hold the second page of a transfer,
/// which is what the cancel test needs: page one must be acknowledged first.
class _EveryApplyWritePlane extends SyncDataPlane {
  _EveryApplyWritePlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.writeBeforeApply,
  });

  final Future<void> Function(String conversationId) writeBeforeApply;

  @override
  Future<Map<String, SyncSubtreeApplyOutcome>> applySubtrees(
    List<SyncSubtreePayload> subtrees, {
    required String myDeviceId,
    required String peerDeviceId,
    required Map<String, Map<String, int>> checkpointRowsByConversation,
    bool composeDigest = true,
    bool Function()? cancelled,
  }) async {
    if (subtrees.isNotEmpty) {
      await writeBeforeApply(subtrees.first.conversation['id'] as String);
    }
    return super.applySubtrees(
      subtrees,
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
      checkpointRowsByConversation: checkpointRowsByConversation,
      composeDigest: composeDigest,
      cancelled: cancelled,
    );
  }
}

/// A data plane that calls back before the first file a fetch beat serves.
///
/// The fetch beat publishes its phase frames inside the read loop, so gating
/// before the first read is what lets a test cancel with the beat *mid-flight*:
/// the frames that follow the cancel are the ones that used to overwrite the
/// "cancelling" state.
class _MidFetchPlane extends SyncDataPlane {
  _MidFetchPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.beforeFirstRead,
  });

  final Future<void> Function(String conversationId) beforeFirstRead;
  var _fired = false;

  @override
  Future<bool> isStreaming(String conversationId) async {
    if (!_fired) {
      _fired = true;
      await beforeFirstRead(conversationId);
    }
    return super.isStreaming(conversationId);
  }
}

/// A data plane whose workspace walk runs [onFrame] after every progress frame
/// it publishes — the gap between two files, where the fake clock can be moved
/// and the session swept. A walk that publishes nothing never calls it, which is
/// exactly the silent landing the per-file frames exist to prevent.
class _WalkFramesPlane extends SyncDataPlane {
  _WalkFramesPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.onFrame,
  });

  final void Function(int done, int total) onFrame;

  @override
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
  }) => super.applyFiles(
    kind: kind,
    myDeviceId: myDeviceId,
    peerDeviceId: peerDeviceId,
    mine: mine,
    peerTables: peerTables,
    ledger: ledger,
    allowDeletes: allowDeletes,
    fetch: fetch,
    cancelled: cancelled,
    onProgress: (done, total, bytes) {
      onProgress?.call(done, total, bytes);
      onFrame(done, total);
    },
  );
}

/// A data plane that stops the *first* manifest build until [gate] completes.
///
/// The initiator round builds its manifest before it says hello, so this holds
/// the round in `_initiatorRounds` after a peer hello has superseded it — the
/// window `cancelSession` has to read correctly. The hello handler's own
/// manifest build is the second call and is not gated.
class _GateFirstManifestPlane extends SyncDataPlane {
  _GateFirstManifestPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.gate,
  });

  final Future<void> Function() gate;
  var _fired = false;

  @override
  Future<SyncManifest> buildManifest({
    Set<String> withheldKeys = const {},
  }) async {
    if (!_fired) {
      _fired = true;
      await gate();
    }
    return super.buildManifest(withheldKeys: withheldKeys);
  }
}

/// A data plane that advertises file entries of the test's choosing — what a
/// hostile (or compromised) paired peer can put on the wire: a path outside
/// the managed roots, with a hash it picked.
class _CraftedBlobPlane extends SyncDataPlane {
  _CraftedBlobPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.crafted,
  });

  final List<SyncBlobEntry> crafted;

  @override
  Future<List<SyncBlobEntry>> buildBlobManifest({
    required List<SyncSubtreePayload> subtrees,
    required SyncBusinessPayload business,
  }) async => [
    ...await super.buildBlobManifest(subtrees: subtrees, business: business),
    ...crafted,
  ];
}

/// A data plane that appends wire rows of the test's choosing to every subtree
/// it reads back — what a crafted peer sends: a row carrying another
/// conversation's message id, or one that labels itself as another
/// conversation.
class _CrossReferencingPlane extends SyncDataPlane {
  _CrossReferencingPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.craft,
  });

  final List<Map<String, dynamic>> Function() craft;

  @override
  Future<SyncSubtreePayload?> readSubtree(String conversationId) async {
    final subtree = await super.readSubtree(conversationId);
    final extra = craft();
    if (subtree == null || extra.isEmpty) return subtree;
    return subtreePayload(
      conversation: subtree.conversation,
      // The families this double does not name are carried through, not rebuilt:
      // a payload composed from three families drops the conversation's
      // documents, which the same side's manifest still counts, so the sender
      // would re-plan `iSend` every session and the peer would never receive them.
      families: subtree.families,
      messages: [
        ...subtree.rowsOf(syncFamilyOfTable('message_rows')),
        ...extra,
      ],
      parts: subtree.rowsOf(syncFamilyOfTable('message_part_rows')),
      mcpServers: subtree.rowsOf(
        syncFamilyOfTable('conversation_mcp_server_rows'),
      ),
    );
  }
}

/// A data plane that counts the per-conversation local checkpoint reads — the
/// cost a settled library must not pay again on every session.
class _CountingCheckpointPlane extends SyncDataPlane {
  _CountingCheckpointPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
  });

  int reads = 0;

  @override
  Future<SyncCheckpointConversation?> checkpointFromLocal(
    String conversationId,
  ) {
    reads++;
    return super.checkpointFromLocal(conversationId);
  }
}

/// A data plane that behaves like the *previous* build for a named set of
/// preference keys: it never advertises them (its manifest filter drops them,
/// exactly as `BusinessKeyRegistry.isSynced` does there) and it drops them at
/// apply instead of storing them. Everything else is the real plane.
///
/// This is the only way one process can host "this build" and "the build
/// before it" at once: the sync face is a static table, so the asymmetry has to
/// be expressed on the plane.
class _LegacyPeerPlane extends SyncDataPlane {
  _LegacyPeerPlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.filePlanes,
    required super.blobPathResolver,
    required this.hides,
  });

  /// The keys this "older build" neither advertises nor accepts.
  final Set<String> hides;

  @override
  Future<SyncManifest> buildManifest({
    Set<String> withheldKeys = const {},
  }) async {
    final manifest = await super.buildManifest(withheldKeys: withheldKeys);
    return SyncManifest(
      manifest.conversations,
      entities: manifest.entities,
      preferences: {
        for (final entry in manifest.preferences.entries)
          if (!hides.contains(entry.key)) entry.key: entry.value,
      },
    );
  }

  @override
  Future<SyncBusinessApplyOutcome> applyBusiness(
    SyncBusinessPayload payload, {
    required String myDeviceId,
    required String peerDeviceId,
    Set<String> skipKeys = const {},
  }) {
    // `continue`, not a deferral: the older build's apply silently skips a key
    // it does not sync, and reports success.
    final filtered = SyncBusinessPayload(
      entities: payload.entities,
      preferences: [
        for (final row in payload.preferences)
          if (!hides.contains(row['key'])) row,
      ],
    );
    return super.applyBusiness(
      filtered,
      myDeviceId: myDeviceId,
      peerDeviceId: peerDeviceId,
      skipKeys: skipKeys,
    );
  }
}

/// The fake tailcat network for the running test. One per test (rebuilt in
/// `setUp`), shared by every side so a fake address has exactly one route, as
/// tailcat's does.
late _LoopbackTransport _tunnel;

/// A fake tailcat address for [seed].
///
/// Deterministic within a test process and shaped like the real thing in the
/// only ways sync checks: long enough, and in the encoding's alphabet. Two
/// sides in one test therefore have distinct address strings a case can assert
/// on, which is what makes "the one stored address" provable.
String fakeTailcatAddress(String seed) => 'fake_${seed}_${'A' * 40}';

/// Counts addresses the tunnel cannot reach, so each is distinct.
int _deadAddressCounter = 0;

/// A tailcat address that answers nothing: registered against a loopback port
/// nothing listens on. A dial through it fails the way a peer that moved, was
/// unpaired or lost its keys fails — the one failure a tailcat pair has.
Future<String> _deadTailcatAddress() async {
  final address = fakeTailcatAddress('dead${_deadAddressCounter++}');
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  _tunnel.ports[address] = socket.port;
  await socket.close();
  return address;
}

/// [peer] with its route replaced by [address] — same device identity, same
/// secret, literally a different address. A test writes the result back
/// through the store to build the "the stored address is stale" topology,
/// which is exactly what a peer whose tailcat keys were reset leaves behind.
SyncPeerRecord _routeTo(SyncPeerRecord peer, String address) => SyncPeerRecord(
  deviceId: peer.deviceId,
  secret: peer.secret,
  address: address,
  name: peer.name,
  customName: peer.customName,
  platform: peer.platform,
  lastSyncedAt: peer.lastSyncedAt,
  lastReport: peer.lastReport,
);

/// Points [owner]'s record of [peer] at a tailcat address nothing answers.
Future<void> _repointToDead(SyncPeerRecord peer, _Side owner) async {
  await owner.store.savePeer(_routeTo(peer, await _deadTailcatAddress()));
}

/// The fake tailcat tunnel: a tailcat address resolves to a peer's loopback
/// listener.
///
/// It exists as an interface stand-in for exactly one reason — the sync stack
/// above [SyncTransport] is the production stack, and replacing the libtailcat
/// socket with a plain loopback socket is what lets the wire format, the
/// pairing secret and the session beats run in a unit-test process without the
/// native library.
///
/// An address is a capability: it reaches the one listener it was registered
/// for, or it does not reach anything. There is no second address to fall back
/// to, so a case that wants "unreachable" registers a closed port — not a
/// second candidate.
class _LoopbackTransport implements SyncTransport {
  /// The listener each fake tailcat address reaches, by address text. A side
  /// registers its own at start; [_deadTailcatAddress] registers a closed port.
  final Map<String, int> ports = <String, int>{};

  /// The answer [probePath] gives for an address, and the deterministic default
  /// (direct, 7 ms) for one no test armed.
  final Map<String, SyncTunnelPath> paths = <String, SyncTunnelPath>{};

  /// The address text of every client created via [httpClientFor], in order.
  final List<String> openedClients = <String>[];

  /// The address text of every dial, in order. A tailcat peer has one route, so
  /// more than one address here is the "tried another candidate" defect.
  final List<String> dialedAddresses = <String>[];

  /// The URL of every request, in order — always the surrogate host inside the
  /// tunnel, never the peer's address.
  final List<Uri> dialed = <Uri>[];

  @override
  HttpClient httpClientFor(String address) {
    openedClients.add(address);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      // The tunnel is the route: a surrogate host must never be resolved
      // through an environment proxy, exactly as the production transport does.
      ..findProxy = ((_) => 'DIRECT');
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      dialedAddresses.add(address);
      dialed.add(uri);
      final port = ports[address];
      if (port == null) {
        throw SocketException('no fake tunnel route to the address');
      }
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      return ConnectionTask.fromSocket(Future<Socket>.value(socket), () {});
    };
    return client;
  }

  @override
  Future<SyncTunnelPath> probePath(String address) async =>
      paths[address] ?? const SyncTunnelPath(isDirect: true, latencyMs: 7);
}

class _EndedRecord {
  const _EndedRecord({
    required this.trace,
    required this.report,
    required this.phases,
    required this.stoppedAt,
  });

  final SyncSessionTrace trace;
  final SyncSessionReport report;
  final Map<SyncSessionPhase, Duration> phases;
  final SyncSessionPhase? stoppedAt;
}

/// A logger that keeps what the engine handed it, so a test can assert the
/// record the file would receive without writing one.
class _RecordingSessionLogger implements SyncSessionLogger {
  final List<SyncSessionTrace> starts = [];
  final List<_EndedRecord> ends = [];
  final List<String> failures = [];

  @override
  void started(SyncSessionTrace trace) => starts.add(trace);

  @override
  void ended(
    SyncSessionTrace trace, {
    required SyncSessionReport report,
    required Map<SyncSessionPhase, Duration> phases,
    required SyncSessionPhase? stoppedAt,
    required DateTime at,
  }) {
    ends.add(
      _EndedRecord(
        trace: trace,
        report: report,
        phases: phases,
        stoppedAt: stoppedAt,
      ),
    );
  }

  @override
  void failed({
    required String peerId,
    required String peerName,
    required String reason,
    required DateTime at,
  }) {
    failures.add(reason);
  }

  @override
  Future<void> close() async {}
}

/// A store that counts the peer-record mutations that asked for a write.
///
/// The write itself is private to [SyncStore], and a same-content rewrite leaves
/// byte-identical JSON on disk — so a test cannot see "no write" in the file.
/// What it can see is the contract that produces one: `mutatePeer` writes
/// exactly when the mutation returns true. Counting those is what makes the
/// no-churn tests fail when the guard that skips an unchanged name is removed.
class _WriteCountingStore extends SyncStore {
  _WriteCountingStore(super.root);

  /// Peer-record mutations that reported a change — each one is a file write.
  int peerWrites = 0;

  @override
  Future<SyncPeerRecord?> mutatePeer(
    String deviceId,
    bool Function(SyncPeerRecord peer) mutate,
  ) {
    return super.mutatePeer(deviceId, (peer) {
      final changed = mutate(peer);
      if (changed) peerWrites++;
      return changed;
    });
  }
}

/// One device: its own sync directory, database, chat and business stores, and
/// its own listener.
class _Side {
  _Side(
    this.label, {
    this.newerSchema = false,
    this.withRecycle = false,
    this.clockOffsetUs = 0,
    this.workspaceMaxFiles = kMaxWorkspaceFiles,
    this.workspaceMaxLedgerEntries = kMaxWorkspaceLedgerEntries,
    this.yieldedSessionTtl = SyncEngine.kYieldedSessionTtl,
    this.sessionStallWindow,
    this.pageBytes = kSyncPageBytes,
    this.now,
    this.sessionLog,
  });

  final String label;
  final bool newerSchema;

  /// Whether this side keeps a recycle bin. Off by default: most of this suite
  /// never restores anything, and a bin on both sides would only add file writes.
  /// The one test that does restore turns it on for the side the peer deletes
  /// from, because that is where the bin entry is staged.
  final bool withRecycle;

  /// This side's bin, when [withRecycle] asked for one.
  RecycleService? recycle;

  /// Shifts this side's hello clock, so a test can manufacture the skew the
  /// report is supposed to flag. Row clocks are untouched (they come from the
  /// write path), which is exactly the split the warning exists for.
  final int clockOffsetUs;

  /// This side's workspace file cap — the production default, overridden by the
  /// one test that proves the over-cap path with three files instead of two
  /// thousand. (The byte cap is covered by the index's own test.)
  final int workspaceMaxFiles;

  /// This side's advertised-table cap — the production default, overridden by
  /// the test that proves a *dropped* workspace is counted rather than silently
  /// unsynced, which otherwise needs twenty thousand file entries.
  final int workspaceMaxLedgerEntries;

  /// How long a session this side accepted by yielding its own dial waits for
  /// the peer's first beat — the production default, shrunk by the crossing
  /// test so it does not have to sit through the real window.
  final Duration yieldedSessionTtl;

  /// How long a session this side has accepted may go untouched before its
  /// sweep drops it. The production default everywhere: the tests that drive a
  /// session's clock move *time*, which is what the rule is defined by.
  final Duration sessionIdleTtl = SyncEngine.kSessionIdleTtl;

  /// One whole session's budget — the production value, shrunk by the test that
  /// proves the backstop without waiting an hour for it. Null means the
  /// production [kSyncSessionDeadline].
  final Duration? sessionStallWindow;

  /// This side's page budget — the production value,
  /// shrunk by the budget tests so a conversation of a few kilobytes is "too
  /// large to push" instead of a fixture of tens of megabytes.
  final int pageBytes;

  /// This side's wall clock, when a test needs to move time instead of waiting
  /// for it. Null means the production `DateTime.now`.
  final DateTime Function()? now;

  /// Where sessions are recorded; null means logging off, which is what most
  /// tests want (no file on disk), and the tests that assert the record hand in
  /// a recorder.
  final SyncSessionLogger? sessionLog;

  late final Directory dir;
  late final AppDatabase database;
  late final ChatDatabaseRepository repository;
  late final ChatService chatService;
  late final BusinessRepository businessRepository;
  late final BusinessPreferences businessPreferences;
  late final SyncDeviceIdentity identity;
  late final _WriteCountingStore store;
  late final SkillDirectorySync skillDirectories;
  late final SyncFilePlane workspaceContent;

  /// This side's conversation-outputs plane (#1160): each conversation's own
  /// `sessions/<fileSessionId>/outputs`, resolved through this side's database.
  late final SyncFilePlane sessionContent;
  late final SyncDataPlane dataPlane;
  late final SyncEngine engine;

  /// This side's fake tailcat address: the one string every peer stores and
  /// dials, standing in for the address libtailcat would mint. It is long
  /// enough and in the alphabet `looksLikeTailcatAddress` accepts, so the
  /// production parser reads it.
  late final String fakeAddress;

  /// The socket the engine serves on, and the port [fakeAddress] resolves to in
  /// the fake tunnel.
  late final ServerSocket listener;

  /// How many times the engine reported a record-affecting change, and how many
  /// progress beats it published. Two channels on purpose: a blob pull fires the
  /// second once per file and must not fire the first, which is what keeps the
  /// panel from re-reading every peer record per file.
  int stateChanges = 0;
  int progressChanges = 0;

  /// Every progress frame this side published, in order. The map is overwritten
  /// by design, so a test that needs to know what a *later* beat published (the
  /// cancelled flag surviving a fetch beat's own frames) reads this history.
  final List<MapEntry<String, SyncSessionProgress>> progressFrames = [];

  /// This side's managed file root: `kelivo-file:///<rel>` resolves under it.
  /// One test process hosts both peers, so the sandbox resolver's single
  /// global root cannot serve both — each plane gets this instead.
  String? resolveBlob(String uri) {
    const prefix = 'kelivo-file:///';
    if (!uri.startsWith(prefix)) return null;
    final rest = uri.substring(prefix.length);
    if (rest.isEmpty) return null;
    return '${dir.path}/$rest';
  }

  /// The skills root the data plane hashes, zips and swaps in.
  Directory get skillsRoot => Directory('${dir.path}/skills');

  /// This side's installed plugins. Each side owns one, like its skills.
  Directory get pluginsRoot => Directory('${dir.path}/plugins');

  /// The plugin file plane: a plugin's code and `data/` are ordinary files in
  /// one more root kind (protocol 16).
  late PluginFolderRootSource pluginFolders;
  late SyncFilePlane pluginContent;

  /// The reload tail a session runs after it changed business state
  /// (ADR-0003 decision 8), and how often it ran. A plugin folder can land with
  /// no row moving at all, so the count is the only thing a test can see.
  late BusinessStateReloader reloader;
  int stateReloads = 0;

  /// This side's conversation digest, composed the way the manifest composes it:
  /// every travelling family, but not the conversation row's own clock. A restore
  /// that writes that row is therefore invisible here, which is the whole reason
  /// the announcement needed a clock.
  Future<String> conversationDigest(String id) =>
      repository.syncConversationDigest(id);

  /// This side's files root for one managed workspace. One test process hosts
  /// both peers, so `AppDirectories`' single global root cannot serve both —
  /// each side gets its own tree under its own sync directory.
  Directory workspaceRoot(String workspaceId) =>
      Directory('${dir.path}/workspaces/$workspaceId/files');

  /// Puts one file in a managed workspace, the way the workspace tools do:
  /// bytes on disk, under the workspace's own root.
  Future<File> putWorkspaceFile(
    String workspaceId,
    String relPath,
    String content, {
    int? mtimeMs,
  }) async {
    final file = File(
      '${workspaceRoot(workspaceId).path}/${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    await file.parent.create(recursive: true);
    await file.writeAsString(content, flush: true);
    if (mtimeMs != null) {
      await file.setLastModified(DateTime.fromMillisecondsSinceEpoch(mtimeMs));
    }
    return file;
  }

  /// The content of one workspace file, or null when this side does not have it.
  Future<String?> workspaceFileContent(
    String workspaceId,
    String relPath,
  ) async {
    final file = File(
      '${workspaceRoot(workspaceId).path}/${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    return await file.exists() ? file.readAsString() : null;
  }

  /// This side's sessions tree for one file session — the parent id for a
  /// subagent that shares its parent's files.
  Directory sessionRoot(String fileSessionId) =>
      Directory('${dir.path}/sessions/$fileSessionId');

  /// Puts one file in a conversation's outputs, the way a tool writes one.
  Future<File> putSessionOutput(
    String fileSessionId,
    String relPath,
    String content, {
    int? mtimeMs,
  }) async {
    final file = File(
      '${sessionRoot(fileSessionId).path}/outputs/'
      '${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    await file.parent.create(recursive: true);
    await file.writeAsString(content, flush: true);
    if (mtimeMs != null) {
      await file.setLastModified(DateTime.fromMillisecondsSinceEpoch(mtimeMs));
    }
    return file;
  }

  /// The content of one output file, or null when this side does not have it.
  Future<String?> sessionOutputContent(
    String fileSessionId,
    String relPath,
  ) async {
    final file = File(
      '${sessionRoot(fileSessionId).path}/outputs/'
      '${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    return await file.exists() ? file.readAsString() : null;
  }

  Future<void> removeSessionOutput(String fileSessionId, String relPath) async {
    final file = File(
      '${sessionRoot(fileSessionId).path}/outputs/'
      '${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    if (await file.exists()) await file.delete();
  }

  Future<void> removeWorkspaceFile(String workspaceId, String relPath) async {
    final file = File(
      '${workspaceRoot(workspaceId).path}/${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    if (await file.exists()) await file.delete();
  }

  /// Installs one plugin on this side: the folder, and the business row that
  /// tells a peer it exists. Mirrors what `PluginProvider.install` writes.
  ///
  /// The row carries no folder description (protocol 16): the folder's files
  /// ride the sync file plane, and the row is a plain row.
  Future<void> putPlugin(String id, Map<String, String> files) async {
    for (final entry in files.entries) {
      final file = File('${pluginsRoot.path}/$id/${entry.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value, flush: true);
    }
    await businessRepository.syncApplyBusinessRows(
      entities: {
        BusinessEntityKind.plugin.wireName: [
          {
            'kind': 'plugin',
            'id': id,
            'sort_order': 0,
            'owner_id': null,
            'payload': jsonEncode({
              'id': id,
              'version': '0.1.0',
              'api': '1',
              'enabled': true,
              'installedAt': '2026-01-01T00:00:00.000Z',
              'updatedAt': '2026-01-01T00:00:00.000Z',
            }),
            'updated_at': 1000000,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'seed',
      peerDeviceId: 'seed',
    );
  }

  /// Writes one file inside an installed plugin **without touching its record**:
  /// what the plugin's own write, a tool, or a peer with a newer folder does.
  Future<void> putPluginFile(String id, String rel, String text) async {
    final file = File('${pluginsRoot.path}/$id/$rel');
    await file.parent.create(recursive: true);
    await file.writeAsString(text, flush: true);
  }

  /// A file inside one installed plugin, or null when it is not there.
  Future<String?> pluginFile(String id, String rel) async {
    final file = File('${pluginsRoot.path}/$id/$rel');
    return await file.exists() ? file.readAsString() : null;
  }

  Future<bool> hasPluginRow(String id) async =>
      (await businessRepository.syncEntityIds(
        BusinessEntityKind.plugin.wireName,
      )).contains(id);

  Future<void> putSkill(
    String id,
    Map<String, String> files, {
    bool enabled = true,
  }) async {
    for (final entry in files.entries) {
      final file = File('${skillsRoot.path}/$id/${entry.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value, flush: true);
    }
    await businessRepository.syncApplyBusinessRows(
      entities: {
        BusinessEntityKind.skill.wireName: [
          {
            'kind': 'skill',
            'id': id,
            'sort_order': 0,
            'owner_id': null,
            'payload': jsonEncode({
              'id': id,
              'enabled': enabled,
              'useCount': 0,
              'source': 'file',
              'installedAt': '2026-01-01T00:00:00.000Z',
              'updatedAt': '2026-01-01T00:00:00.000Z',
            }),
            'updated_at': 1000000,
          },
        ],
      },
      preferences: const [],
      myDeviceId: 'seed',
      peerDeviceId: 'seed',
    );
  }

  Future<String> skillBody(String id) async {
    final file = File('${skillsRoot.path}/$id/SKILL.md');
    return await file.exists() ? file.readAsString() : '';
  }

  Future<bool> hasSkillRow(String id) async =>
      (await businessRepository.syncEntityIds(
        BusinessEntityKind.skill.wireName,
      )).contains(id);

  /// The report of the last session this side *answered*, as the responder's
  /// card would render it.
  SyncSessionReport? responderReport;

  Future<void> start(
    Directory root, {
    Future<void> Function(String conversationId)? midPushWrite,
    Future<void> Function(String conversationId)? midApplyWrite,
    Future<void> Function(String conversationId)? midApplyWriteEvery,
    Future<void> Function(String conversationId)? midFetchRead,
    void Function(int done, int total)? midWalkFrame,
    Future<void> Function()? firstManifestGate,
    Future<void> Function()? vanishBlob,
    _ApplyCounter? failApply,
    String? failApplyConversation,
    List<SyncBlobEntry>? craftedBlobs,
    List<Map<String, dynamic>> Function()? craftedRows,
    bool countCheckpointReads = false,
    Set<String> legacyPeerKeys = const {},
  }) async {
    fakeAddress = fakeTailcatAddress(label);
    dir = Directory('${root.path}/$label');
    await dir.create(recursive: true);
    database = AppDatabase(NativeDatabase.memory());
    if (withRecycle) {
      recycle = RecycleService(
        database,
        store: RecycleStore(
          directory: () async => Directory('${dir.path}/bin'),
        ),
        // This side's own sessions tree: the production resolver would hand both
        // peers in this process the same global directory.
        sessionOutputsRoot: (sessionId) async =>
            Directory('${dir.path}/sessions/$sessionId/outputs'),
      );
    }
    repository = ChatDatabaseRepository(database, recycle: recycle);
    await repository.ensureReady();
    businessRepository = BusinessRepository(database, recycle: recycle);
    businessPreferences = BusinessPreferences(businessRepository);
    await businessPreferences.load();
    reloader = BusinessStateReloader(businessPreferences)
      ..register(() async => stateReloads++);
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    identity = await SyncDeviceIdentity.loadOrCreate(dir, fallbackName: label);
    store = _WriteCountingStore(dir);
    skillDirectories = SkillDirectorySync(skillsRoot);
    pluginFolders = PluginFolderRootSource(
      businessRepository: businessRepository,
      store: store,
      // Each side owns its own plugins tree, the way each owns its workspaces.
      rootOf: (id) async {
        final root = Directory('${pluginsRoot.path}/$id');
        await root.create(recursive: true);
        return root;
      },
    );
    pluginContent = SyncFilePlane(
      source: pluginFolders,
      store: store,
      maxFiles: workspaceMaxFiles,
      maxLedgerEntries: workspaceMaxLedgerEntries,
    );
    workspaceContent = SyncFilePlane(
      source: WorkspaceFileRootSource(
        businessRepository: businessRepository,
        store: store,
        // Each side owns its own tree: the production resolver would hand both
        // peers in this process the same global directory.
        rootOf: (workspaceId) async {
          final root = workspaceRoot(workspaceId);
          await root.create(recursive: true);
          return root;
        },
      ),
      store: store,
      maxFiles: workspaceMaxFiles,
      maxLedgerEntries: workspaceMaxLedgerEntries,
    );
    sessionContent = SyncFilePlane(
      source: SessionOutputFileRootSource(
        owners: repository.syncFileSessionOwners,
        owns: repository.syncOwnsFileSession,
        // Each side owns its own sessions tree, the way each owns its
        // workspaces tree: the production resolver would hand both peers in
        // this process the same global directory.
        sessionsRoot: () async {
          final tree = Directory('${dir.path}/sessions');
          await tree.create(recursive: true);
          return tree;
        },
        sessionRoot: (fileSessionId) async {
          final session = Directory('${dir.path}/sessions/$fileSessionId');
          await session.create(recursive: true);
          await Directory('${session.path}/outputs').create(recursive: true);
          return session;
        },
      ),
      store: store,
      maxFiles: workspaceMaxFiles,
      recycle: recycle,
    );
    final planes = <SyncFileRootKind, SyncFilePlane>{
      SyncFileRootKind.workspace: workspaceContent,
      SyncFileRootKind.sessionOutputs: sessionContent,
      SyncFileRootKind.pluginFolder: pluginContent,
    };
    dataPlane = newerSchema
        ? _NewerSchemaPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
          )
        : midPushWrite != null
        ? _MidPushWritePlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            writeInto: midPushWrite,
          )
        : vanishBlob != null
        ? _VanishingBlobPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            vanish: vanishBlob,
          )
        : midApplyWrite != null
        ? _MidApplyWritePlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            writeBeforeApply: midApplyWrite,
          )
        : midApplyWriteEvery != null
        ? _EveryApplyWritePlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            writeBeforeApply: midApplyWriteEvery,
          )
        : midFetchRead != null
        ? _MidFetchPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            beforeFirstRead: midFetchRead,
          )
        : midWalkFrame != null
        ? _WalkFramesPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            onFrame: midWalkFrame,
          )
        : firstManifestGate != null
        ? _GateFirstManifestPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            gate: firstManifestGate,
          )
        : craftedBlobs != null
        ? _CraftedBlobPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            crafted: craftedBlobs,
          )
        : craftedRows != null
        ? _CrossReferencingPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            craft: craftedRows,
          )
        : failApply != null
        ? _FailApplyPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            counter: failApply,
            conversationId: failApplyConversation!,
          )
        : countCheckpointReads
        ? _CountingCheckpointPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
          )
        : legacyPeerKeys.isNotEmpty
        ? _LegacyPeerPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
            hides: legacyPeerKeys,
          )
        : SyncDataPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            // Wired so a test can see the reload tail (ADR-0003 decision 8).
            // The plugin half of the blob rule is only observable here: a
            // folder can land while no business row moves at all.
            reloader: reloader,
            skillDirectories: skillDirectories,
            pluginFolders: pluginFolders,
            filePlanes: planes,
            blobPathResolver: resolveBlob,
          );
    engine = SyncEngine(
      identity: identity,
      store: store,
      dataPlane: dataPlane,
      transport: _tunnel,
      onStateChanged: () => stateChanges++,
      onProgressChanged: () {
        progressChanges++;
        for (final entry in engine.sessionProgress.entries) {
          progressFrames.add(MapEntry(entry.key, entry.value));
        }
      },
      // The responder's counterpart to the report `syncWithPeer` returns: what
      // *this* device moved while answering the peer's session. Kept so a test
      // can read the card the answering side would show, summary included.
      onResponderSession: (peer, report) => responderReport = report,
      sessionLog: sessionLog,
      yieldedSessionTtl: yieldedSessionTtl,
      sessionIdleTtl: sessionIdleTtl,
      sessionStallWindow: sessionStallWindow ?? kSyncSessionStallWindow,
      pageBytes: pageBytes,
      now: now,
      clockUs: () => DateTime.now().microsecondsSinceEpoch + clockOffsetUs,
    );
    // The engine serves on a real loopback socket; the fake tunnel gives that
    // socket a tailcat address, so both halves of a session run the production
    // code and only the socket underneath is the harness's.
    listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _tunnel.ports[fakeAddress] = listener.port;
    await engine.start(listener);
    engine.localAddress = fakeAddress;
  }

  Future<void> dispose() async {
    await engine.stop();
    // The route dies with the side: a dial to this address after teardown is
    // the unreachable case, not a connection to something else.
    _tunnel.ports.remove(fakeAddress);
    try {
      await listener.close();
    } catch (_) {
      // The engine's HttpServer already owns the socket; a second close is not
      // a teardown failure.
    }
    await chatService.close();
    await repository.close();
  }

  Future<SyncPeerRecord> peer(_Side other) async {
    final record = await store.findPeer(other.identity.deviceId);
    if (record == null) {
      throw StateError('$label has no record for ${other.label}');
    }
    return record;
  }

  /// A request's gate, as the listener builds one: the whole budget still
  /// ahead, which is what a test that is not about a deadline needs.
  SyncAdmission gate({Duration budget = const Duration(minutes: 5)}) =>
      SyncAdmission(budget: budget);

  /// A gate whose budget is already gone — the state the listener hands a
  /// handler the deadline has abandoned.
  SyncAdmission spentGate({Duration budget = const Duration(minutes: 30)}) =>
      SyncAdmission(budget: budget, alreadySpent: budget * 2);

  SyncHello hello({
    int? schemaVersion,
    int? protocolVersion,
    String? deviceId,
    String? deviceName,
  }) => SyncHello(
    protocolVersion: protocolVersion ?? kSyncProtocolVersion,
    schemaVersion: schemaVersion ?? dataPlane.schemaVersion,
    deviceId: deviceId ?? identity.deviceId,
    deviceName: deviceName ?? label,
    platform: 'test',
    manifest: const SyncManifest(<String, SyncManifestEntry>{}),
  );
}

/// Writes an assistant list the way a provider does: one whole-list rewrite of
/// a business entity key, routed into `assistant_rows`.
Future<void> _setAssistants(
  _Side side,
  List<({String id, String name})> list,
) => side.businessPreferences.setString(
  'assistants_v1',
  jsonEncode([
    for (final item in list) {'id': item.id, 'name': item.name},
  ]),
);

/// The assistant entities this side holds, as `id → payload`.
Future<Map<String, String>> _assistantsOf(_Side side) async => {
  for (final row in await side.businessRepository.readEntities(
    BusinessEntityKind.assistant,
  ))
    row.id: row.payload,
};

/// The assistants in the order the app renders them (their `sort_order`).
Future<List<String>> _assistantOrder(_Side side) async => [
  for (final row in await side.businessRepository.readEntities(
    BusinessEntityKind.assistant,
  ))
    row.id,
];

/// Inserts a workspace row the way the workspace provider does. Written through
/// the store rather than the sync apply path on purpose: the apply path is what
/// refuses a linked row, so seeding through it could not build the world these
/// tests need.
Future<void> _putWorkspace(
  _Side side, {
  required String id,
  required String kind,
  String? hostPath,
}) => ExtensionEntityStore(side.database).upsert('workspace', id, {
  'id': id,
  'name': id,
  'kind': kind,
  'hostPath': hostPath,
  'shellNeedsApproval': false,
  'defaultCwd': '',
  'disabledTools': const <String>[],
  'createdAt': '2026-01-01T00:00:00.000Z',
  'updatedAt': '2026-01-01T00:00:00.000Z',
  'lastUsedAt': null,
});

/// The workspace ids this side holds, in the order it renders them.
Future<List<String>> _workspaceIds(_Side side) async => [
  for (final row in await side.businessRepository.readEntities(
    BusinessEntityKind.workspace,
  ))
    row.id,
];

Future<void> _forceUpdatedAt(
  _Side side, {
  required String table,
  required String idColumn,
  required String id,
  required int updatedAtUs,
}) => side.database.customStatement(
  'UPDATE $table SET updated_at = ? WHERE $idColumn = ?;',
  <Object?>[updatedAtUs, id],
);

/// Marks a conversation as mid-generation on [side] — the state that makes sync
/// apply and peer deletion yield and be retried. The flag is not part of any
/// digest, so it changes nothing except the deferral.
Future<void> _setStreaming(
  _Side side,
  String conversationId, {
  required bool streaming,
}) => side.database.customStatement(
  'UPDATE message_rows SET is_streaming = ? WHERE conversation_id = ?;',
  <Object?>[streaming ? 1 : 0, conversationId],
);

/// The message ids this side currently has starred.
Future<Set<String>> _favoriteIds(_Side side) async {
  final rows = await side.database
      .customSelect(
        'SELECT id FROM extension_entity_rows WHERE kind = ?;',
        variables: const [Variable<String>(MessageFavoriteSyncStore.wireName)],
      )
      .get();
  return {for (final row in rows) row.read<String>('id')};
}

/// The star time of one favorite, or null when the row is gone.
Future<int?> _favoriteSortOrder(_Side side, String id) async {
  final row = await side.database
      .customSelect(
        'SELECT sort_order FROM extension_entity_rows WHERE kind = ? AND id = ?;',
        variables: [
          const Variable<String>(MessageFavoriteSyncStore.wireName),
          Variable<String>(id),
        ],
      )
      .getSingleOrNull();
  return row?.read<int>('sort_order');
}

/// Reads a row's mutation clock — the value the LWW comparison actually uses.
Future<int?> _rowClock(
  _Side side, {
  required String table,
  required String idColumn,
  required String id,
}) async {
  final row = await side.database
      .customSelect(
        'SELECT updated_at FROM $table WHERE $idColumn = ?;',
        variables: <Variable<Object>>[Variable<String>(id)],
      )
      .getSingleOrNull();
  return row?.read<int>('updated_at');
}

Future<void> _seedConversation(
  _Side side, {
  required String id,
  required List<String> contents,
  Map<String, dynamic> extras = const {},
}) async {
  final messages = [
    for (final (index, content) in contents.indexed)
      ChatMessage(
        id: '$id-m$index',
        conversationId: id,
        role: index.isEven ? 'user' : 'assistant',
        content: content,
      ),
  ];
  await side.repository.putMigrationBatch(
    conversations: [
      Conversation(
        id: id,
        title: id,
        extras: extras,
      ).copyWith(messageIds: [for (final message in messages) message.id]),
    ],
    messages: [
      for (final (index, message) in messages.indexed)
        (message: message, messageOrder: index),
    ],
    toolEventsByMessageId: const {},
    geminiSignaturesByMessageId: const {},
  );
  // v1.3.8 keeps the conversation list in a cache the service loads in `init`,
  // and the seed writes past it — the app would have had this conversation on
  // screen before the sync, so re-read the list here rather than testing a
  // service whose cache predates the row.
  await side.chatService.reloadAfterExternalChange();
}

/// A conversation whose only message carries an attachment part pointing at
/// [uri]. Written the way the backup importer does, so parts and the asset
/// reference dirty markers are produced by the real write path.
Future<void> _seedConversationWithImage(
  _Side side, {
  required String id,
  required String uri,
}) async {
  final message = ChatMessage(
    id: '$id-m0',
    conversationId: id,
    role: 'user',
    content: '',
    parts: [ImagePart(uri: uri, mime: 'image/png')],
  );
  await side.repository.putMigrationBatch(
    conversations: [
      Conversation(id: id, title: id).copyWith(messageIds: [message.id]),
    ],
    messages: [(message: message, messageOrder: 0)],
    toolEventsByMessageId: const {},
    geminiSignaturesByMessageId: const {},
  );
}

/// Writes a managed file the way an upload does, so a blob exists to be
/// hashed, advertised and pulled.
Future<void> _writeBlob(_Side side, String rel, String content) async {
  final file = File('${side.dir.path}/$rel');
  await file.parent.create(recursive: true);
  await file.writeAsString(content, flush: true);
}

/// The paths whose assets [revisionId] references here — the reference set the
/// registration maintains.
Future<Set<String>> _assetPathsFor(_Side side, String revisionId) async {
  final rows = await side.database
      .customSelect(
        'SELECT a.path AS path FROM message_asset_rows r '
        'JOIN asset_rows a ON a.id = r.asset_id WHERE r.revision_id = ?;',
        variables: [Variable.withString(revisionId)],
      )
      .get();
  return {for (final row in rows) row.read<String>('path')};
}

/// Polls [check] until it answers true, or fails naming what never appeared.
///
/// Unpair propagation is fire-and-forget on purpose (unpairing must not wait on
/// a peer), so a test that asserts the *peer* reacted has to poll for it.
Future<void> _waitUntil(
  Future<bool> Function() check, {
  required String what,
  Duration timeout = const Duration(seconds: 60),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('$what did not happen within $timeout');
}

/// Removes a test's scratch directory, retrying while a late handle holds it.
///
/// The provider's tails are deliberately fire-and-forget (`refreshPeers` after a
/// session, the presence probe), so a read can still be in flight when a test
/// ends — and Windows refuses to delete a directory whose file is open. That is
/// scratch space under the system temp, so retrying briefly and then giving up
/// is strictly better than failing a green test in teardown.
Future<void> _deleteTree(Directory root) async {
  for (var attempt = 0; attempt < 10; attempt++) {
    try {
      if (await root.exists()) await root.delete(recursive: true);
      return;
    } on FileSystemException {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}

Future<Set<String>> _conversationIds(_Side side) async => {
  for (final ref in await side.repository.syncConversationRefs())
    ref.conversationId,
};
Future<Set<String>> _messageIds(_Side side, String conversationId) async => {
  for (final row in await side.repository.syncReadMessageRows(conversationId))
    row['id'] as String,
};

/// One message row's stored text, or null when the row is not there.
///
/// The wire read of a message row carries no `content` (the body travels as a
/// document, not in the ledger row), so this goes through [getMessage], which
/// rebuilds the message the way a reader sees it.
Future<String?> _messageContent(
  _Side side,
  String conversationId,
  String messageId,
) async {
  final message = await side.repository.getMessage(messageId);
  if (message == null || message.conversationId != conversationId) return null;
  return message.content;
}

/// The stored `message_order` of every row, in order — the property the apply's
/// re-derivation must produce, and the one id-set assertions cannot see.
Future<List<int>> _messageOrders(_Side side, String conversationId) async {
  final rows = await side.database
      .customSelect(
        'SELECT message_order FROM message_rows WHERE conversation_id = ? '
        'ORDER BY message_order, id;',
        variables: [Variable.withString(conversationId)],
      )
      .get();
  return [for (final row in rows) row.read<int>('message_order')];
}

/// Message content lives in `message_part_rows.payload`; comparing it is what
/// proves the wire carried content, not just row skeleton.
Future<Map<String, String>> _partPayloads(
  _Side side,
  String conversationId,
) async => {
  for (final row in await side.repository.syncReadMessagePartRows(
    conversationId,
  ))
    '${row['revision_id']}:${row['ordinal']}': row['payload'] as String,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // This suite is the one place that needs real sockets: the test binding
  // installs a mock HttpClient that answers every request with an empty 400,
  // so a pairing attempt would fail without ever reaching a server.
  HttpOverrides.global = null;

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  final sides = <_Side>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_sync_it_');
    _tunnel = _LoopbackTransport();
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
  });

  tearDown(() async {
    for (final side in sides.reversed) {
      await side.dispose();
    }
    sides.clear();
    PathProviderPlatform.instance = previousPathProvider;
    await _deleteTree(root);
  });

  /// Pairs two already-started sides through the responder's one tailcat
  /// address. [pin] lets a test keep a window it opened (or show a wrong PIN);
  /// [expectedDeviceId] drives the QR binding check.
  Future<void> pairSides(
    _Side initiator,
    _Side responder, {
    String? pin,
    String? expectedDeviceId,
  }) async {
    final pairingPin = pin ?? responder.engine.openPairing();
    await initiator.engine.pairWithAddress(
      address: responder.fakeAddress,
      pin: pairingPin,
      expectedDeviceId: expectedDeviceId,
    );
  }

  /// Starts two sides and pairs them: the fixture nearly every case below uses.
  Future<(_Side, _Side)> pair({
    bool newerSchema = false,
    bool aWithRecycle = false,
    bool bWithRecycle = false,
  }) async {
    final a = _Side('a', withRecycle: aWithRecycle);
    final b = _Side('b', withRecycle: bWithRecycle, newerSchema: newerSchema);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);
    return (a, b);
  }

  test('pairing stores one tailcat address on each side', () async {
    final (a, b) = await pair();

    // The initiator stored the address it dialled; the responder stored the
    // address the pairing request carried. An inbound tunneled socket says
    // nothing about where the caller is, so the request body is its only way
    // back — and it must be the caller's address, never its own.
    expect((await a.peer(b)).address, b.fakeAddress);
    expect((await b.peer(a)).address, a.fakeAddress);
    expect((await b.peer(a)).address, isNot(b.fakeAddress));
    expect((await a.peer(b)).deviceId, b.identity.deviceId);
    expect((await b.peer(a)).deviceId, a.identity.deviceId);
    expect(b.engine.isPairingOpen, isFalse, reason: 'the PIN is one-shot');

    // Every request went to the surrogate host inside the tunnel: the peer's
    // address is never put into a URL, a log line or an exception.
    expect(_tunnel.dialed, isNotEmpty);
    expect(_tunnel.dialed.last.host, kSyncTunnelUrlHost);
    expect(_tunnel.dialed.last.port, kSyncTunnelPort);

    // The one stored address is what the reverse direction runs on too.
    await _seedConversation(b, id: 'conv-b', contents: ['b1']);
    final report = await b.engine.syncWithPeer(await b.peer(a));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _conversationIds(a), {'conv-b'});
  });

  test(
    'the responder can initiate a session with the address it learned at pairing',
    () async {
      final (a, b) = await pair();
      await _seedConversation(b, id: 'conv-b', contents: ['b1']);

      // b was the responder during pairing; its record for a carries the
      // address the pairing request advertised, which is its only route back.
      final report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isTrue, reason: report.summary);
      expect(report.conversationsSent, 1);
      expect(await _conversationIds(a), {'conv-b'});
      expect(
        await _partPayloads(a, 'conv-b'),
        await _partPayloads(b, 'conv-b'),
      );
    },
  );

  /// The peer-record file a side holds for [peer]: the same path
  /// [SyncStore] owns, read directly so a test can see a write that should not
  /// have happened.
  File peerFile(_Side side, _Side peer) => File(
    '${side.dir.path}${Platform.pathSeparator}peers'
    '${Platform.pathSeparator}${peer.identity.deviceId}.json',
  );

  test(
    'a session makes each peer record follow what the other reports',
    () async {
      final (a, b) = await pair();
      // What a pairing made by a phone before it could name itself stored: the
      // placeholder, taken at the handshake and never asked again.
      await a.store.mutatePeer(b.identity.deviceId, (peer) {
        peer.name = 'localhost';
        return true;
      });
      await b.store.mutatePeer(a.identity.deviceId, (peer) {
        peer.name = 'localhost';
        return true;
      });

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      // One session repairs both cards: the initiator mirrored the responder's
      // hello, the responder mirrored the initiator's in `handleHello`.
      expect(
        (await a.store.findPeer(b.identity.deviceId))!.name,
        b.identity.name,
      );
      expect(
        (await b.store.findPeer(a.identity.deviceId))!.name,
        a.identity.name,
      );
    },
  );

  test(
    "a refresh keeps the user's custom name and updates the name under it",
    () async {
      final (a, b) = await pair();
      await a.store.mutatePeer(b.identity.deviceId, (peer) {
        peer.name = 'localhost';
        peer.customName = 'Desk phone';
        return true;
      });

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      final record = (await a.store.findPeer(b.identity.deviceId))!;
      expect(
        record.customName,
        'Desk phone',
        reason: "the user's label is not the peer's to overwrite",
      );
      expect(
        record.displayName,
        'Desk phone',
        reason: 'the card keeps the label',
      );
      expect(
        record.name,
        b.identity.name,
        reason: 'the mirror follows the hello',
      );
    },
  );

  test('an unchanged reported name writes nothing', () async {
    final (a, b) = await pair();
    final record = peerFile(a, b);
    final before = await record.readAsString();
    final writesBefore = a.store.peerWrites;

    // The hello is what carries the name, and the stored copy already says
    // exactly this. A same-content rewrite emits byte-identical JSON, so the
    // byte check below passes either way — the store spy is the assertion that
    // can see the write the guard skips.
    final accepted = await a.engine.handleHello(
      b.identity.deviceId,
      b.hello(),
      admission: a.gate(),
    );
    expect(accepted, isA<SyncHello>());
    expect(await record.readAsString(), before);
    expect(a.store.peerWrites, writesBefore, reason: 'no peer-record write');
  });

  test('an empty reported name writes nothing', () async {
    final (a, b) = await pair();
    final record = peerFile(a, b);
    final before = await record.readAsString();
    final writesBefore = a.store.peerWrites;

    final accepted = await a.engine.handleHello(
      b.identity.deviceId,
      b.hello(deviceName: ''),
      admission: a.gate(),
    );
    expect(accepted, isA<SyncHello>());
    expect(await record.readAsString(), before);
    expect(a.store.peerWrites, writesBefore, reason: 'no peer-record write');
  });

  test('a changed reported name is exactly one write', () async {
    // The control for the two cases above: the spy is only worth its assertion
    // if it counts the write a repair really makes.
    final (a, b) = await pair();
    await a.store.mutatePeer(b.identity.deviceId, (peer) {
      peer.name = 'localhost';
      return true;
    });
    final writesBefore = a.store.peerWrites;

    final accepted = await a.engine.handleHello(
      b.identity.deviceId,
      b.hello(),
      admission: a.gate(),
    );
    expect(accepted, isA<SyncHello>());
    expect(
      a.store.peerWrites,
      writesBefore + 1,
      reason: 'the refreshed record is written once',
    );
  });

  test('the session that repairs a peer name logs the repaired name', () async {
    final initiatorLog = _RecordingSessionLogger();
    final responderLog = _RecordingSessionLogger();
    final a = _Side('a', sessionLog: initiatorLog);
    final b = _Side('b', sessionLog: responderLog);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);
    // The stale copies the hello is about to repair.
    await a.store.mutatePeer(b.identity.deviceId, (peer) {
      peer.name = 'localhost';
      return true;
    });
    await b.store.mutatePeer(a.identity.deviceId, (peer) {
      peer.name = 'localhost';
      return true;
    });

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    // The one log entry that documents the repair carries the repaired name on
    // both sides, not the record each side read before the hello.
    expect(initiatorLog.starts, hasLength(1));
    expect(initiatorLog.starts.single.peerName, b.identity.name);
    expect(responderLog.starts, hasLength(1));
    expect(responderLog.starts.single.peerName, a.identity.name);
  });

  test('a wrong PIN pairs nothing', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);

    final pin = b.engine.openPairing();
    final wrong = pin == '000000' ? '111111' : '000000';
    await expectLater(
      pairSides(a, b, pin: wrong),
      throwsA(isA<SyncClientException>()),
    );
    expect(await a.store.findPeer(b.identity.deviceId), isNull);
    expect(b.engine.isPairingOpen, isTrue, reason: 'a failed attempt keeps it');
  });

  test('a pair whose answer names another device is refused', () async {
    final a = _Side('a');
    final b = _Side('b');
    final c = _Side('c'); // only a source of a wrong device identity
    await a.start(root);
    await b.start(root);
    await c.start(root);
    sides.addAll([a, b, c]);

    final pin = b.engine.openPairing();
    await expectLater(
      pairSides(a, b, pin: pin, expectedDeviceId: c.identity.deviceId),
      throwsA(
        isA<SyncClientException>().having(
          (error) => error.message,
          'message',
          'pair_identity_mismatch',
        ),
      ),
    );
    expect(await a.store.findPeer(b.identity.deviceId), isNull);
    expect(
      b.engine.isPairingOpen,
      isFalse,
      reason: 'the responder answered, so its PIN was spent',
    );

    // The very same PIN still pairs once the identity is the right one: the
    // refusal cost the joiner nothing but the attempt. (The responder spent the
    // one-shot window on the answer, so a fresh one is opened.)
    await pairSides(a, b, expectedDeviceId: b.identity.deviceId);
    expect(await a.store.findPeer(b.identity.deviceId), isNotNull);
  });

  test('five wrong PINs close the pairing window, and a retry waits', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);

    final pin = b.engine.openPairing();
    final wrong = pin == '000000' ? '111111' : '000000';
    matcher() => throwsA(
      isA<SyncClientException>().having(
        (error) => error.message,
        'message',
        'invalid_pin',
      ),
    );
    Future<void> dialWrong() =>
        expectLater(pairSides(a, b, pin: wrong), matcher());

    // Guess 1: counted, and it opens the throttle.
    await dialWrong();
    expect(b.engine.isPairingOpen, isTrue);
    expect(
      b.engine.isPairingThrottled,
      isTrue,
      reason: 'a wrong PIN costs the next attempt a delay',
    );

    // An immediate retry is refused by the throttle, and refused with the same
    // 403 `invalid_pin` a wrong guess gets: the wire protocol does not grow a
    // "too fast" code, because that would tell a guesser when it was being
    // slowed down.
    await dialWrong();
    expect(b.engine.isPairingOpen, isTrue);
    expect(
      b.engine.isPairingThrottled,
      isTrue,
      reason: 'a refused retry does not spend the delay it ran into',
    );

    // A throttled attempt is not a guess: the window closes on the five that
    // were. If the refused retry above had counted, this loop would reach five
    // failures in four dials — so the count is what proves it did not.
    var guesses = 1;
    final waited = Stopwatch()..start();
    while (b.engine.isPairingOpen) {
      await waitUntil(
        () async => !b.engine.isPairingThrottled,
        what: 'the pairing throttle to expire after $guesses wrong guesses',
      );
      await dialWrong();
      guesses++;
    }
    waited.stop();

    expect(guesses, 5, reason: 'five wrong guesses are still what closes it');
    // The four gaps this loop actually had to wait for are 500, 1000, 1500 and
    // 2000 ms: the window cannot close sooner than that if the throttle exists.
    expect(
      waited.elapsed,
      greaterThanOrEqualTo(const Duration(seconds: 4)),
      reason: 'the throttle is a real delay, not a counter',
    );
    expect(b.engine.isPairingThrottled, isFalse);

    // The sixth attempt still fails: the window is closed, so there is no PIN
    // left to guess and the answer is the same refusal.
    await dialWrong();
    expect(b.engine.isPairingOpen, isFalse);

    // A fresh window resets the counter, the throttle and mints a new PIN.
    final reopened = b.engine.openPairing();
    expect(b.engine.isPairingThrottled, isFalse);
    await pairSides(a, b, pin: reopened);
    expect(await a.peer(b), isNotNull);
  });

  test('the pairing retry delay grows 500 ms per wrong guess, capped', () {
    // The rule, apart from the clock: one wrong PIN costs half a second, every
    // further one adds the same again, and the fifth closes the window (which
    // is why the cap cannot bind in practice — it is here so raising that
    // tolerance cannot turn a retry after a typo into an unbounded stall).
    expect(SyncEngine.pairingRetryDelay(1), const Duration(milliseconds: 500));
    expect(SyncEngine.pairingRetryDelay(2), const Duration(seconds: 1));
    expect(SyncEngine.pairingRetryDelay(5), const Duration(milliseconds: 2500));
    expect(SyncEngine.pairingRetryDelay(10), const Duration(seconds: 5));
    expect(SyncEngine.pairingRetryDelay(1000), const Duration(seconds: 5));
  });

  test(
    'a failed tunnel dial is the unreachable verdict, not a second address',
    () async {
      // A tailcat address is a capability, not a guess: when the dial fails
      // there is no candidate walk left to run. The round must come back as
      // `unreachable` after exactly one dial, never as a refusal and never as a
      // second attempt at an address the pair does not have.
      final (a, b) = await pair();
      final dead = await _deadTailcatAddress();
      await a.store.savePeer(_routeTo(await a.peer(b), dead));

      final before = _tunnel.dialedAddresses.length;
      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isFalse);
      expect(report.refusal, isNull);
      expect(report.failure, SyncFailureReason.unreachable);
      expect(
        _tunnel.dialedAddresses.length - before,
        1,
        reason: 'one stored address: a failed dial is the verdict',
      );
      expect(_tunnel.dialedAddresses.sublist(before), [dead]);
    },
  );

  test(
    're-pairing refreshes the stored address and rotates the secret',
    () async {
      final (a, b) = await pair();

      // Pretend the peer's keys were reset and it paired here again: A still
      // holds the route the previous pairing minted, and that route is gone.
      final staleSecret = (await a.peer(b)).secret;
      await _repointToDead(await a.peer(b), a);

      final pin = b.engine.openPairing();
      await pairSides(a, b, pin: pin);

      final refreshed = await a.peer(b);
      expect(
        refreshed.address,
        b.fakeAddress,
        reason: 'the drifted address is replaced by the one pairing dialled',
      );
      expect(refreshed.secret, isNot(staleSecret), reason: 'a fresh secret');

      // The secret the old pairing minted is dead on the responder.
      final stale = SyncPeerRecord(
        deviceId: b.identity.deviceId,
        secret: staleSecret,
        address: b.fakeAddress,
        name: b.label,
        platform: 'test',
      );
      final report = await a.engine.syncWithPeer(stale);
      expect(report.success, isFalse);
      expect(report.refusal, SyncRefusalReason.notPaired);
      // A dead secret must land as a *refusal*, not as a raw transport error: the
      // card renders the localized "no longer paired" line from this field.
      final persisted = (await a.store.findPeer(b.identity.deviceId))!;
      expect(persisted.lastReport?.refusal, SyncRefusalReason.notPaired);
    },
  );

  /// A raw plain-HTTP client against one listener, for /pair requests no honest
  /// [SyncClient] would ever send.
  Future<(int, String)> postPair(_Side target, String body) async {
    final client = HttpClient()..findProxy = ((_) => 'DIRECT');
    try {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:${target.listener.port}/pair'),
      );
      request.headers.contentType = ContentType.json;
      request.write(body);
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      return (response.statusCode, text);
    } finally {
      client.close(force: true);
    }
  }

  test('an unauthenticated /pair body is capped and shape-checked', () async {
    final b = _Side('b');
    await b.start(root);
    sides.add(b);

    // Valid JSON without the pairing fields is a client error, not a 500
    // that prints the server's stack trace into the log.
    final (badStatus, _) = await postPair(b, '{"hello": "world"}');
    expect(badStatus, HttpStatus.badRequest);

    // A body past the cap is refused while being read — it is the only
    // unauthenticated input the listener buffers.
    final overCap = '{ "pad": "${'x' * (70 * 1024)}" }';
    final (bigStatus, bigBody) = await postPair(b, overCap);
    expect(bigStatus, HttpStatus.requestEntityTooLarge);
    expect(bigBody, contains('body_too_large'));

    // A pairing request carrying an address this build cannot dial is a client
    // error too, not a 500 — the tunnel is addressed by that string.
    final (badAddressStatus, badAddressBody) = await postPair(
      b,
      '{"pin": "000000", "deviceId": "${'a' * 64}", "deviceName": "", '
      '"platform": "t", "address": "short"}',
    );
    expect(badAddressStatus, HttpStatus.badRequest);
    expect(badAddressBody, contains('bad_request'));

    // A well-shaped request still reaches the pairing logic (refused here
    // because no window is open), so the guards gate nothing else.
    final (idleStatus, idleBody) = await postPair(
      b,
      '{"pin": "000000", "deviceId": "${b.identity.deviceId}", '
      '"deviceName": "", "platform": "t", '
      '"address": "${fakeTailcatAddress('stranger')}"}',
    );
    expect(idleStatus, HttpStatus.forbidden);
    expect(idleBody, contains('invalid_pin'));
  });

  test('a half-sent /pair body does not wedge the listener', () async {
    // The request loop is serial: a body that announces itself and then stops
    // arriving used to hold it forever, so no pairing and no sync request was
    // ever served again. The route deadline frees the loop; the short budget
    // here is the test seam for the same path.
    //
    // *Both* requests get the short budget, deliberately. Pairing has a lane of
    // its own (`sync_admission_test.dart` holds that), so the complete request
    // is not queued behind the stalled one and answers well inside 300 ms —
    // while a budget that depended on which connection the loop happened to read
    // first would make this test's meaning depend on that order.
    final b = _Side('b');
    await b.start(root);
    sides.add(b);
    final server = SyncServer(
      store: b.store,
      handler: b.engine,
      deadlineFor: (_) => const Duration(milliseconds: 300),
    );
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    await server.start(listener);
    addTearDown(() async {
      await server.stop();
      await listener.close();
    });
    final port = listener.port;

    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    socket.write(
      'POST /pair HTTP/1.1\r\n'
      'Host: 127.0.0.1\r\n'
      'Content-Type: application/json\r\n'
      'Content-Length: 100000\r\n'
      '\r\n'
      '{"',
    );
    await socket.flush();

    // A normal request is served while the partial one is still open.
    final client = HttpClient()..findProxy = ((_) => 'DIRECT');
    try {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/pair'),
      );
      request.headers.contentType = ContentType.json;
      request.write('{"hello": "world"}');
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.badRequest);
    } finally {
      client.close(force: true);
    }

    // And the stalled request itself is answered with the timeout status. The
    // five-second guard is what makes a regression fail fast instead of
    // hanging: with the deadline gone, the answer only arrives after the
    // production budget. The status line is read out of the bytes rather than
    // waiting for the socket to close — whether the connection is reused or
    // dropped is not this test's subject, and a keep-alive connection that
    // stays open would turn a correct answer into a false failure.
    final raw = <int>[];
    final answered = Completer<void>();
    final subscription = socket.listen(
      (chunk) {
        raw.addAll(chunk);
        final head = latin1.decode(raw.take(512).toList(), allowInvalid: true);
        if (head.contains('504') && !answered.isCompleted) answered.complete();
      },
      onError: (_) {
        if (!answered.isCompleted) answered.complete();
      },
      onDone: () {
        if (!answered.isCompleted) answered.complete();
      },
      cancelOnError: true,
    );
    await answered.future.timeout(const Duration(seconds: 5), onTimeout: () {});
    await subscription.cancel();
    final head = latin1.decode(raw.take(512).toList(), allowInvalid: true);
    expect(head, contains('504'));
    socket.destroy();
  });

  test('a fetch beat the deadline abandoned writes no checkpoint', () async {
    // G1. The old route `.timeout()` answered 504 and left the handler running:
    // it went on to write the checkpoint and remove the session, advancing state
    // the peer had been told never arrived. The gate is what stops it, and the
    // commit point is the checkpoint write.
    final (a, b) = await pair();
    expect(
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.gate(),
      ),
      isA<SyncHello>(),
    );
    await b.engine.handleApplySubtrees(
      a.identity.deviceId,
      const SyncDeltaBatch([]),
      admission: b.gate(),
    );

    final checkpointPath =
        '${b.store.root.path}${Platform.pathSeparator}checkpoints'
        '${Platform.pathSeparator}${a.identity.deviceId}.json.gz';
    expect(
      File(checkpointPath).existsSync(),
      isFalse,
      reason: 'nothing before the fetch beat writes the checkpoint',
    );

    // A gate whose budget is already spent, exactly as the listener would hand
    // one to a handler the deadline had abandoned. Everything the beat does
    // before its commit point is allowed; the checkpoint is not.
    Object? cancelled;
    try {
      await b.engine.handleFetchSubtrees(
        a.identity.deviceId,
        const SyncFetchRequest(),
        admission: b.spentGate(),
      );
    } catch (error) {
      cancelled = error;
    }

    // The state first, and deliberately: with the commit-point check removed the
    // beat completes normally and writes the file, so this is the assertion that
    // names the defect. (The throw is the transport's half — `_serveOne` answers
    // 504 on it — and is asserted below.)
    expect(
      File(checkpointPath).existsSync(),
      isFalse,
      reason: 'a cancelled fetch beat must not write the checkpoint',
    );
    expect(cancelled, isA<SyncAdmissionLost>());
    expect(
      b.engine.hasResponderSession(a.identity.deviceId),
      isTrue,
      reason:
          'nor remove the session it did not finish — the peer retries on it',
    );

    // And the session is still usable: the same beat, with a live budget,
    // commits. Without this a gate that killed the session would pass above.
    await b.engine.handleFetchSubtrees(
      a.identity.deviceId,
      const SyncFetchRequest(),
      admission: b.gate(),
    );
    expect(File(checkpointPath).existsSync(), isTrue);
    expect(b.engine.hasResponderSession(a.identity.deviceId), isFalse);
  });

  test('a hello the deadline abandoned installs no session', () async {
    // The other commit point of the responder role: installing the session is
    // what makes every later beat of the exchange possible, so it is the point a
    // cancelled hello must stop at. The peer is told 504 and re-drives; a session
    // left behind here would answer its next hello with `busy` instead.
    final (a, b) = await pair();
    Object? cancelled;
    try {
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.spentGate(budget: const Duration(seconds: 60)),
      );
    } catch (error) {
      cancelled = error;
    }

    expect(cancelled, isA<SyncAdmissionLost>());
    expect(
      b.engine.hasResponderSession(a.identity.deviceId),
      isFalse,
      reason: 'a cancelled hello leaves no session to refuse the retry',
    );

    // And the retry lands: the same hello with a live budget opens the session.
    expect(
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.gate(),
      ),
      isA<SyncHello>(),
    );
    expect(b.engine.hasResponderSession(a.identity.deviceId), isTrue);
  });

  test('a pairing the deadline abandoned installs nothing', () async {
    // `/pair` writes a peer record and a secret, and the initiator only learns
    // the secret from the answer. A pairing abandoned at the deadline must
    // therefore install neither: a record here would show a paired device whose
    // every request this side refuses 401, and only a re-pair would fix it.
    final a = _Side('a');
    await a.start(root);
    sides.add(a);
    final pin = a.engine.openPairing();
    final strangerId = 'ab' * 32; // 64 lowercase hex: the shape of a device id
    final request = SyncPairRequest(
      pin: pin,
      deviceId: strangerId,
      deviceName: 'stranger',
      platform: 'test',
      address: fakeTailcatAddress('stranger'),
    );

    Object? cancelled;
    try {
      await a.engine.handlePair(
        request,
        admission: a.spentGate(budget: const Duration(seconds: 60)),
      );
    } catch (error) {
      cancelled = error;
    }

    expect(cancelled, isA<SyncAdmissionLost>());
    expect(await a.store.findPeer(strangerId), isNull);
    expect(
      a.engine.isPairingOpen,
      isTrue,
      reason:
          'a cancellation before the PIN is spent leaves the window the '
          'user is standing at open',
    );

    // The same request with a live gate does pair, so the gate is what refused.
    expect(
      await a.engine.handlePair(request, admission: a.gate()),
      isA<SyncPairAnswer>(),
    );
    expect(await a.store.findPeer(strangerId), isNotNull);
  });

  test('a revoke the deadline abandoned forgets nothing', () async {
    // Unpair propagation is one commit: the session, the publication, the record
    // and the in-memory secret. A revoke abandoned at the deadline must leave the
    // pairing exactly as it was — the peer's next session finds it too and asks
    // again, so stopping early is the safe half.
    final (a, b) = await pair();
    Object? cancelled;
    try {
      await b.engine.handleRevoke(
        a.identity.deviceId,
        admission: b.spentGate(budget: const Duration(seconds: 30)),
      );
    } catch (error) {
      cancelled = error;
    }
    expect(cancelled, isA<SyncAdmissionLost>());
    expect(
      await b.store.findPeer(a.identity.deviceId),
      isNotNull,
      reason: 'a cancelled revoke keeps the pairing it was asked to drop',
    );

    await b.engine.handleRevoke(a.identity.deviceId, admission: b.gate());
    expect(await b.store.findPeer(a.identity.deviceId), isNull);
  });

  test('a push beat the deadline abandoned applies no conversation', () async {
    // The cell below proves the *loop* stops between conversations; this one
    // proves the engine hands it a predicate that can stop it. Without the hook
    // the loop applies every conversation and only the later `check()` throws —
    // the DB writes are already committed, so the beat lands rows the peer was
    // told never arrived.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-x1', contents: ['one']);
    await _seedConversation(a, id: 'conv-x2', contents: ['two']);
    final first = (await a.dataPlane.readSubtree('conv-x1'))!;
    final second = (await a.dataPlane.readSubtree('conv-x2'))!;
    expect(
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.gate(),
      ),
      isA<SyncHello>(),
    );

    Object? cancelled;
    try {
      await b.engine.handleApplySubtrees(
        a.identity.deviceId,
        SyncDeltaBatch([first, second]),
        admission: b.spentGate(),
      );
    } catch (error) {
      cancelled = error;
    }

    expect(cancelled, isA<SyncAdmissionLost>());
    final ids = await _conversationIds(b);
    expect(
      ids,
      isNot(contains('conv-x1')),
      reason:
          'a cancelled push applies nothing, not even its first conversation',
    );
    expect(ids, isNot(contains('conv-x2')));
  });

  test(
    'a cancelled apply finishes the conversation it is on, then stops',
    () async {
      // Cancellation lands between transactions, never inside one: the apply checks
      // before each conversation, so a beat that dies mid-push keeps what it already
      // wrote (the next session re-plans it) and starts nothing new.
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-c1', contents: ['one']);
      await _seedConversation(a, id: 'conv-c2', contents: ['two']);
      final first = (await a.dataPlane.readSubtree('conv-c1'))!;
      final second = (await a.dataPlane.readSubtree('conv-c2'))!;

      var asked = 0;
      final outcomes = await b.dataPlane.applySubtrees(
        [first, second],
        myDeviceId: b.identity.deviceId,
        peerDeviceId: a.identity.deviceId,
        checkpointRowsByConversation: const {},
        cancelled: () => asked++ > 0,
      );

      expect(outcomes.keys, {'conv-c1'});
      expect(await _conversationIds(b), contains('conv-c1'));
      expect(await _conversationIds(b), isNot(contains('conv-c2')));
    },
  );

  test('/sync/ping authenticates and is idempotent', () async {
    final (a, b) = await pair();
    final peer = await a.peer(b);
    final session = a.engine.client.openSession(peer);
    addTearDown(session.close);

    // Repeating it proves exactly one thing each time and writes nothing: the
    // listener has no state for this route, which is what lets the panel call
    // it every ten seconds.
    await session.ping();
    await session.ping();

    // Without a secret the same request is refused, so a success can only mean
    // reachable *and* paired. The request is sent straight at the loopback
    // listener because an honest client always authenticates.
    final client = HttpClient()..findProxy = ((_) => 'DIRECT');
    try {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:${b.listener.port}${SyncServer.pingPath}'),
      );
      request.contentLength = 0;
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.unauthorized);
    } finally {
      client.close(force: true);
    }
  });

  test('/sync/ping is answered beside a beat that is still running', () async {
    // The request loop is serial, and a session's data beat can run for
    // twenty minutes. A probe queued behind it would report the peer offline
    // for the whole time — every tick, every peer — so the probe runs on its
    // own lane.
    final (a, b) = await pair();
    final server = SyncServer(
      store: b.store,
      handler: b.engine,
      // Long enough that the held request cannot free the lane on its own.
      deadlineFor: (_) => const Duration(minutes: 5),
    );
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    await server.start(listener);
    addTearDown(() async {
      await server.stop();
      await listener.close();
    });
    final port = listener.port;
    // The session under test dials this second listener, so the peer's route
    // is pointed at it — the one address a tailcat pair has, re-pointed.
    final peer = _routeTo(await a.peer(b), fakeTailcatAddress('held-beat'));
    _tunnel.ports[peer.address] = port;

    // Hold the serial lane with a request whose body never finishes arriving.
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    socket.write(
      'PUT /sync/subtrees HTTP/1.1\r\n'
      'Host: 127.0.0.1\r\n'
      '${SyncServer.deviceHeader}: ${a.identity.deviceId}\r\n'
      '${SyncServer.tokenHeader}: ${peer.secret}\r\n'
      'Content-Type: application/json\r\n'
      'Content-Length: 900000\r\n'
      '\r\n'
      '{"x":',
    );
    await socket.flush();
    await Future<void>.delayed(const Duration(milliseconds: 150));

    final session = a.engine.client.openSession(peer);
    final watch = Stopwatch()..start();
    try {
      await session.ping().timeout(const Duration(seconds: 3));
    } finally {
      watch.stop();
      session.close();
      socket.destroy();
    }

    expect(
      watch.elapsed,
      lessThan(const Duration(seconds: 2)),
      reason: 'a probe must not queue behind a running data beat',
    );
  });

  test('disconnect releases the responder before the next session', () async {
    final (a, b) = await pair();
    final peer = await a.peer(b);
    final session = a.engine.client.openSession(peer);
    addTearDown(session.close);
    final hello = await session.hello(a.hello());
    expect(hello.hello, isNotNull);
    expect(b.engine.hasResponderSession(a.identity.deviceId), isTrue);
    session.close();
    await _waitUntil(
      () async => !b.engine.hasResponderSession(a.identity.deviceId),
      what: 'the closed socket released its responder session',
    );
    expect(b.engine.sessionProgress, isEmpty);
    final next = await a.engine.syncWithPeer(peer);
    expect(next.success, isTrue, reason: next.summary);
  });

  test('a request against a peer that stops answering times out', () async {
    // Trigger (a) of the review: a peer that completes the handshake and then
    // stalls must not leave the caller's await pending forever — the provider's
    // busyDeviceIds would stay set and automatic rounds would stop for the life
    // of the process.
    final (a, b) = await pair();
    // A listener that accepts the connection and never answers — a peer whose
    // tunnel is up but whose application stopped.
    final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => silent.close(force: true));
    final peer = _routeTo(await a.peer(b), fakeTailcatAddress('silent'));
    _tunnel.ports[peer.address] = silent.port;

    final session = a.engine.client.openSession(
      peer,
      helloDeadline: const Duration(milliseconds: 300),
    );
    final started = DateTime.now();
    Object? failure;
    try {
      await session.hello(a.hello()).timeout(const Duration(seconds: 10));
    } catch (error) {
      failure = error;
    }
    final elapsed = DateTime.now().difference(started);
    session.close();

    expect(failure, isA<TimeoutException>());
    expect(
      elapsed,
      lessThan(const Duration(seconds: 5)),
      reason: 'the request deadline must be what ends the wait',
    );
  });

  test('a pair runs one session at a time, in both roles', () async {
    // Both roles write the same checkpoint file from the copy each read at its
    // own hello, so two concurrent sessions for a pair would lose one of the
    // advances — and both devices resuming at once is routine.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    final aPeer = await a.peer(b);
    final bPeer = await b.peer(a);

    // (1) A responder session is live here: initiating to that peer is refused.
    final hello = await b.engine.handleHello(
      a.identity.deviceId,
      SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: a.dataPlane.schemaVersion,
        deviceId: a.identity.deviceId,
        deviceName: a.label,
        platform: 'test',
        manifest: await a.dataPlane.buildManifest(),
      ),
      admission: b.gate(),
    );
    expect(hello, isA<SyncHello>(), reason: 'the session was accepted');
    final refused = await b.engine.syncWithPeer(bPeer);
    expect(refused.success, isFalse);
    expect(refused.refusal, SyncRefusalReason.busy);
    // The live session survived: its push beat still finds it — and the push is
    // what every session opens with, so the fetch beat below is the second half
    // of a session rather than a beat out of nowhere.
    await b.engine.handleApplySubtrees(
      a.identity.deviceId,
      const SyncDeltaBatch([]),
      admission: b.gate(),
    );
    await b.engine.handleFetchSubtrees(
      a.identity.deviceId,
      const SyncFetchRequest(),
      admission: b.gate(),
    );

    // (2) An initiator round in flight here that has not heard the peer's hello
    // yet: the peer's hello is *accepted* and the local round yields. The target
    // is a listener that accepts the connection and never answers, so the round
    // is still dialing when the hello arrives — exactly the one-way tunnel case,
    // where refusing would leave both devices failing forever while the
    // reachable direction sat idle.
    final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dialTarget = _routeTo(aPeer, fakeTailcatAddress('silent-hold'));
    _tunnel.ports[dialTarget.address] = silent.port;
    final pending = a.engine.syncWithPeer(dialTarget);
    final answer = await a.engine.handleHello(
      b.identity.deviceId,
      SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: b.dataPlane.schemaVersion,
        deviceId: b.identity.deviceId,
        deviceName: b.label,
        platform: 'test',
        manifest: await b.dataPlane.buildManifest(),
      ),
      admission: a.gate(),
    );
    expect(answer, isA<SyncHello>(), reason: 'the arriving hello wins');
    // The yielded round reports that it was superseded, and records nothing:
    // the answered session is the one that runs.
    final yielded = await pending;
    expect(yielded.success, isFalse);
    expect(yielded.refusal, SyncRefusalReason.superseded);
    expect((await a.peer(b)).lastReport, isNull);

    // Dropping the acceptor ends the session; a later hello from the same peer
    // is admitted rather than refused for good (a live *answered* round is what
    // the refusal is for, and this round was never one).
    await silent.close(force: true);
    final again = await a.engine.handleHello(
      b.identity.deviceId,
      SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: b.dataPlane.schemaVersion,
        deviceId: b.identity.deviceId,
        deviceName: b.label,
        platform: 'test',
        manifest: await b.dataPlane.buildManifest(),
      ),
      admission: a.gate(),
    );
    expect(again, isA<SyncHello>());
  });

  test(
    'cancelSession stops the live session, not the round the hello superseded',
    () async {
      // The state is one instant wide and real: the peer's hello supersedes this
      // device's unanswered dial, installs the answered session, and the old
      // round sits in `_initiatorRounds` until its socket unwinds. The cancel
      // button belongs to the live session. Reading the round first cancelled a
      // dead round, marked nothing, and returned true while the live session ran.
      final gate = Completer<void>();
      final insideManifest = Completer<void>();
      final a = _Side('a');
      final b = _Side('b');
      await a.start(
        root,
        firstManifestGate: () {
          insideManifest.complete();
          return gate.future;
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dialTarget = _routeTo(
        await a.peer(b),
        fakeTailcatAddress('silent-cancel'),
      );
      _tunnel.ports[dialTarget.address] = silent.port;
      final pending = a.engine.syncWithPeer(dialTarget);
      await insideManifest.future;
      expect(
        await a.engine.handleHello(
          b.identity.deviceId,
          SyncHello(
            protocolVersion: kSyncProtocolVersion,
            schemaVersion: b.dataPlane.schemaVersion,
            deviceId: b.identity.deviceId,
            deviceName: b.label,
            platform: 'test',
            manifest: await b.dataPlane.buildManifest(),
          ),
          admission: a.gate(),
        ),
        isA<SyncHello>(),
      );
      expect(a.engine.hasResponderSession(b.identity.deviceId), isTrue);
      expect(a.engine.sessionProgress[b.identity.deviceId], isNotNull);

      // The round is still in the map — the gate holds it past the hello that
      // superseded it — so this is the exact instant the cancel must read the
      // session first.
      expect(await a.engine.cancelSession(b.identity.deviceId), isTrue);
      expect(
        a.engine.hasResponderSession(b.identity.deviceId),
        isFalse,
        reason: 'the live session was the one cancelled, not the dead round',
      );
      expect(a.engine.sessionProgress[b.identity.deviceId], isNull);

      gate.complete();
      await silent.close(force: true);
      final yielded = await pending;
      expect(yielded.refusal, SyncRefusalReason.superseded);
    },
  );

  test('a crossing dial leaves no pair stuck on busy', () async {
    // Both devices decide to sync in the same moment. Each one's hello lands
    // while its own round is still unanswered, so each yields and answers —
    // and since neither client is left running, each holds a session nobody
    // will drive. That pair used to stay busy until the listener restarted:
    // `_sessions` was only swept at the top of `handleHello`, which is a call
    // a pair that refuses its own dials never makes.
    const window = Duration(seconds: 2);
    var clock = DateTime.now();
    final a = _Side('a', yieldedSessionTtl: window, now: () => clock);
    final b = _Side('b', yieldedSessionTtl: window, now: () => clock);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    // One listener per direction that accepts the connection and never answers
    // a hello: each round is in flight and provably unanswered when the other
    // side's hello arrives.
    final silentForA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final silentForB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      // Each round is pointed at a dead-answer listener through the pair's one
      // stored address, re-pointed for the dial only.
      final silentAddressForA = fakeTailcatAddress('silent-a');
      _tunnel.ports[silentAddressForA] = silentForA.port;
      final silentAddressForB = fakeTailcatAddress('silent-b');
      _tunnel.ports[silentAddressForB] = silentForB.port;
      final pendingA = a.engine.syncWithPeer(
        _routeTo(await a.peer(b), silentAddressForA),
      );
      final pendingB = b.engine.syncWithPeer(
        _routeTo(await b.peer(a), silentAddressForB),
      );

      final helloAtA = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: b.dataPlane.schemaVersion,
        deviceId: b.identity.deviceId,
        deviceName: b.label,
        platform: 'test',
        manifest: await b.dataPlane.buildManifest(),
      );
      final helloAtB = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: a.dataPlane.schemaVersion,
        deviceId: a.identity.deviceId,
        deviceName: a.label,
        platform: 'test',
        manifest: await a.dataPlane.buildManifest(),
      );
      expect(
        await a.engine.handleHello(
          b.identity.deviceId,
          helloAtA,
          admission: a.gate(),
        ),
        isA<SyncHello>(),
      );
      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          helloAtB,
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );

      // Each answered session owns the progress entry the other side's round
      // started. One entry, and it is not a cancelled one.
      for (final side in [a, b]) {
        final peerId = side == a ? b.identity.deviceId : a.identity.deviceId;
        final progress = side.engine.sessionProgress[peerId];
        expect(progress, isNotNull);
        expect(progress!.cancelling, isFalse);
      }

      // Neither client survives the yield, so both rounds end superseded. The
      // silent listeners are closed first: that settles the two pending
      // requests now instead of leaving them to their own deadline, and it
      // leaves the abandoned session as the *only* thing that can refuse the
      // next round (a cancelled round leaves `_initiatorRounds` when it ends).
      await silentForA.close(force: true);
      await silentForB.close(force: true);
      expect((await pendingA).refusal, SyncRefusalReason.superseded);
      expect((await pendingB).refusal, SyncRefusalReason.superseded);
      // The superseded rounds unwound; their `finally` must not have taken the
      // answered sessions' progress with them.
      for (final side in [a, b]) {
        final peerId = side == a ? b.identity.deviceId : a.identity.deviceId;
        expect(
          side.engine.sessionProgress[peerId],
          isNotNull,
          reason: 'the answered session still owns the entry',
        );
      }
      expect(
        (await a.engine.syncWithPeer(await a.peer(b))).refusal,
        SyncRefusalReason.busy,
        reason: 'the session nobody drives is what refuses this round',
      );
      expect(
        (await b.engine.syncWithPeer(await b.peer(a))).refusal,
        SyncRefusalReason.busy,
      );

      // The window is all it takes: a yielded session the peer never came
      // back to push into is dropped, so the pair's next attempt is a real
      // session over the address pairing proved. Time is moved rather than
      // waited out, which is what makes this the window's test and not a
      // two-second bet on the machine's load.
      clock = clock.add(window + const Duration(seconds: 1));
      final recovered = await a.engine.syncWithPeer(await a.peer(b));
      expect(recovered.success, isTrue, reason: recovered.summary);
    } finally {
      await silentForA.close(force: true);
      await silentForB.close(force: true);
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a session that has just been beaten survives a sweep', () async {
    // The round-2 review's first finding. The sweep keyed on age-since-hello, so
    // a session that was *working* was removed by whatever ran next — the peer's
    // own trigger, or this device's own foreground round — and the peer's next
    // beat then failed against a session the sweep had deleted underneath it.
    var clock = DateTime(2026, 1, 1, 12);
    final a = _Side('a', now: () => clock);
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    expect(
      await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(),
        admission: a.gate(),
      ),
      isA<SyncHello>(),
      reason: 'this device answers B, so it holds a live session for it',
    );
    expect(a.engine.hasResponderSession(b.identity.deviceId), isTrue);

    // Beat at 2:29, sweep at 2:30: the session is older than the idle window and
    // has been idle for one second. The peer is pointed at a dead address first,
    // so a round that was *not* refused would come back `unreachable` instead of
    // running a real session.
    clock = clock.add(const Duration(minutes: 2, seconds: 29));
    await a.engine.handleApplySubtrees(
      b.identity.deviceId,
      const SyncDeltaBatch([]),
      admission: a.gate(),
    );
    clock = clock.add(const Duration(seconds: 1));
    final peer = await a.peer(b);
    await _repointToDead(peer, a);

    // A local trigger — exactly what `SyncProvider.syncNow` does on a resume, a
    // panel round, or a busy retry.
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(
      a.engine.hasResponderSession(b.identity.deviceId),
      isTrue,
      reason: 'one second of idleness is not an abandoned session',
    );
    expect(
      report.refusal,
      SyncRefusalReason.busy,
      reason: 'the live session is what refuses this device own round',
    );

    // And the session is still drivable: the peer's own next beat runs.
    final batch = await a.engine.handleFetchSubtrees(
      b.identity.deviceId,
      const SyncFetchRequest(),
      admission: a.gate(),
    );
    expect(batch.subtrees, isEmpty);
  });

  test(
    'a session idle past the window is dropped and the round proceeds',
    () async {
      // The other half of the same rule, and the property the old sweep did have:
      // a session nobody has touched is a session nobody will drive, and it must
      // not hold the pair's single slot for the rest of the launch.
      var clock = DateTime(2026, 1, 1, 12);
      final a = _Side('a', now: () => clock);
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      expect(
        await a.engine.handleHello(
          b.identity.deviceId,
          b.hello(),
          admission: a.gate(),
        ),
        isA<SyncHello>(),
      );
      final peer = await a.peer(b);
      await _repointToDead(peer, a);

      clock = clock.add(const Duration(minutes: 3));
      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(
        a.engine.hasResponderSession(b.identity.deviceId),
        isFalse,
        reason: 'three untouched minutes is an abandoned session',
      );
      expect(
        report.refusal,
        isNot(SyncRefusalReason.busy),
        reason: 'the sweep runs before the refusal, or nothing clears it',
      );
      expect(report.failure, SyncFailureReason.unreachable);
    },
  );

  test('a beat in flight is not swept, however long it runs', () async {
    // The state the old single rule could not express: a first sync of a large
    // library is one push beat that runs for minutes with no other traffic.
    var clock = DateTime(2026, 1, 1, 12);
    final gate = Completer<void>();
    final insideBeat = Completer<void>();
    final a = _Side('a');
    final b = _Side('b', now: () => clock);
    await a.start(root);
    await b.start(
      root,
      midApplyWrite: (conversationId) {
        if (!insideBeat.isCompleted) insideBeat.complete();
        return gate.future;
      },
    );
    sides.addAll([a, b]);
    await pairSides(a, b);
    await _seedConversation(a, id: 'conv-inflight', contents: ['big']);

    final pending = a.engine.syncWithPeer(await a.peer(b));
    await insideBeat.future;
    expect(
      b.engine.beatsInFlightFor(a.identity.deviceId),
      1,
      reason: 'B is inside the push beat this test is about',
    );

    // Not three minutes: the whole stall window plus a minute. The idle rule
    // and the stall rule both have to spare a beat in flight — this one proves
    // the stall rule does, because three minutes only ever proved the idle one.
    clock = clock.add(kSyncSessionStallWindow + const Duration(minutes: 1));
    final peer = await b.peer(a);
    await _repointToDead(peer, b);
    final round = await b.engine.syncWithPeer(peer);

    expect(
      b.engine.hasResponderSession(a.identity.deviceId),
      isTrue,
      reason: 'a beat in flight is activity, not a stalled session',
    );
    expect(round.refusal, SyncRefusalReason.busy);

    // And the session survives to the end of its own work: the fetch beat that
    // closes it is still served, so the push completes.
    gate.complete();
    final report = await pending;
    expect(report.success, isTrue, reason: report.summary);
    expect(b.engine.hasResponderSession(a.identity.deviceId), isFalse);
  });

  test(
    'a workspace walk that keeps publishing frames survives a stall sweep',
    () async {
      // The walk is the one beat whose work is thousands of small files: one
      // frame per file, and between two frames the clock can cross the stall
      // window. This is the long landing the per-file frames were added for —
      // the sweep must see a session that is moving, not silence.
      var clock = DateTime(2026, 1, 1, 12);
      final a = _Side('a');
      final b = _Side(
        'b',
        sessionStallWindow: const Duration(minutes: 5),
        now: () => clock,
      );
      await a.start(root);
      await b.start(
        root,
        midWalkFrame: (done, total) {
          // Four minutes elapse between two files, then the sweep asks whether
          // the session published anything: the frame that just went out is the
          // answer, and the walk stays alive file after file even as its total
          // age passes the window many times.
          clock = clock.add(const Duration(minutes: 4));
          b.engine.sweepSessions();
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      for (var i = 0; i < 14; i++) {
        await a.putWorkspaceFile(
          'w1',
          'f$i.txt',
          'bytes $i',
          mtimeMs: 1000000 + i,
        );
      }

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      final frames = [
        for (final entry in b.progressFrames)
          if (entry.value.phase == SyncSessionPhase.files) entry.value,
      ];
      expect(frames, isNotEmpty, reason: 'a long walk must not be silent');
      expect(
        frames.where((frame) => frame.total == 14).map((frame) => frame.done),
        contains(14),
        reason: 'one frame per file, and the last frame counts the last file',
      );
      expect(
        clock.difference(DateTime(2026, 1, 1, 12)),
        greaterThan(const Duration(minutes: 50)),
        reason: 'the transfer ran past the production stall window',
      );
      expect(await b.workspaceFileContent('w1', 'f13.txt'), 'bytes 13');
      expect(b.engine.sessionProgress, isEmpty);
    },
  );

  test('a replaced database makes the peer re-send, not delete', () async {
    // A restore (or an overwrite import) replaces the local history wholesale.
    // The rows it drops were never deleted, so the peer's checkpoint — which
    // says "we both had conv-a" — must not turn their absence into a deletion
    // of the peer's own copy: it re-sends instead, and the two converge again.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _conversationIds(b), contains('conv-a'));

    // What a restore leaves behind: the rows are gone, with no deletion event
    // written (deleteConversation would write a tombstone, which is the
    // deliberate-deletion path), plus the bulk-replacement sync reset.
    await b.database.customStatement(
      'DELETE FROM message_rows WHERE conversation_id = ?;',
      ['conv-a'],
    );
    await b.database.customStatement(
      'DELETE FROM conversation_rows WHERE id = ?;',
      ['conv-a'],
    );
    await SyncStore.resetForBulkReplacement(b.dir);
    expect(await _conversationIds(b), isEmpty);

    await a.engine.syncWithPeer(await a.peer(b));

    expect(
      await _conversationIds(a),
      contains('conv-a'),
      reason: 'the peer lost the row; it did not delete it',
    );
    expect(await _conversationIds(b), contains('conv-a'));
    // The epoch is recorded, so only the first session after the replacement
    // pays for the re-convergence.
    final checkpoint = await a.store.loadCheckpoint(b.identity.deviceId);
    expect(checkpoint.peerEpoch, 1);
  });

  test(
    'the first session converges both sides and the next is a no-op',
    () async {
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-a', contents: ['a1', 'a2']);
      await _seedConversation(b, id: 'conv-b', contents: ['b1']);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(report.conversationsSent, 1);
      expect(report.conversationsReceived, 1);

      // Both sides now hold both conversations...
      expect(await _conversationIds(a), {'conv-a', 'conv-b'});
      expect(await _conversationIds(b), {'conv-a', 'conv-b'});
      // ...with the same messages and the same content.
      for (final id in ['conv-a', 'conv-b']) {
        expect(await _messageIds(a, id), await _messageIds(b, id));
        expect(await _partPayloads(a, id), await _partPayloads(b, id));
        // Orders form a dense sequence on both sides. An apply that left rows
        // in the shifted range would pass the id comparison above and still
        // show the conversation in the wrong order.
        final orders = await _messageOrders(b, id);
        expect(orders, [for (var i = 0; i < orders.length; i++) i]);
        expect(await _messageOrders(a, id), orders);
      }
      expect(await _messageIds(b, 'conv-a'), {'conv-a-m0', 'conv-a-m1'});

      // The responder persisted its own outcome (it never returns one to us).
      final bPeer = await b.peer(a);
      expect(bPeer.lastReport, isNotNull);
      expect(bPeer.lastReport!.success, isTrue);
      expect(bPeer.lastReport!.sent, 1);
      expect(bPeer.lastReport!.received, 1);

      // Nothing left to move in either direction.
      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      expect(second.conversationsSent, 0);
      expect(second.conversationsReceived, 0);
      expect(second.deferred, 0);
    },
  );

  test('a local deletion reaches the peer in the same session', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await _seedConversation(b, id: 'conv-b', contents: ['b1']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _conversationIds(b), {'conv-a', 'conv-b'});

    await a.repository.deleteConversation('conv-b');
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    // The peer applied the deletion through the tombstone path, so a third
    // paired device can learn about it too.
    expect(await b.repository.syncReadConversationRow('conv-b'), isNull);
    expect(await a.repository.syncReadConversationRow('conv-b'), isNull);
    final tombstones = await b.database
        .customSelect(
          'SELECT entity_id FROM tombstone_rows WHERE entity_id = ?;',
          variables: [Variable.withString('conv-b')],
        )
        .get();
    expect(tombstones, isNotEmpty);

    // And it stays deleted: no checkpoint entry survives to re-adopt it.
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await a.repository.syncReadConversationRow('conv-b'), isNull);
    expect(await b.repository.syncReadConversationRow('conv-b'), isNull);
    expect(await _conversationIds(a), {'conv-a'});
  });

  test('a conversation restored after the peer deleted it survives the next '
      'session, on both devices', () async {
    // The advertised flow: the sync report says a conversation was deleted and
    // points at the recycle bin; the user restores it; the next session must keep
    // it — here *and* on the peer, because a restore is an edit.
    //
    // What makes this hard: the bin writes the conversation row back with
    // `now()` and every message row back byte-identical, so the digest the
    // peer's checkpoint holds still matches. Only the row clock can tell the
    // restored copy from the deleted one, which is why the announcement carries
    // it (protocol v8).
    final (a, b) = await pair(aWithRecycle: true);
    final bin = a.recycle!;
    await _seedConversation(a, id: 'conv-a', contents: ['a1', 'a2']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _conversationIds(b), contains('conv-a'));
    final digestAtDeletion = await a.conversationDigest('conv-a');

    await b.repository.deleteConversation('conv-a');
    final applied = await a.engine.syncWithPeer(await a.peer(b));
    expect(applied.success, isTrue, reason: applied.summary);
    await bin.settle();
    final entry = (await bin.list()).single;
    expect(entry.origin, RecycleOrigin.remote);

    expect(await bin.restore(entry), RecycleRestoreOutcome.restored);
    expect(
      await a.conversationDigest('conv-a'),
      digestAtDeletion,
      reason:
          'the bin writes the messages back verbatim: only the row clock '
          'moves, which is the half the announcement used to be missing',
    );

    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _conversationIds(a),
      contains('conv-a'),
      reason: 'the announced deletion must not fire on a copy the bin wrote',
    );
    expect(
      await _messageIds(a, 'conv-a'),
      containsAll(<String>['conv-a-m0', 'conv-a-m1']),
      reason: 'the restored copy is the whole subtree, not the row alone',
    );
    expect(
      await _conversationIds(b),
      contains('conv-a'),
      reason: 'restoring an announced deletion undoes it on the peer too',
    );
  });

  test('an announced deletion still removes a copy nobody wrote since', () async {
    // The other half of the clock rule: the same plan state a restore starts
    // from — the local copy present, the peer's gone, no checkpoint entry — but
    // with nothing written here since the two sides agreed. The announcement is
    // then the only thing that can delete it, and it must.
    final (a, b) = await pair(aWithRecycle: true);
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));

    // Drop this device's checkpoint entry: the state a restore leaves behind,
    // minus the row write that makes a restore an edit.
    await a.store.saveCheckpoint(b.identity.deviceId, SyncCheckpoint(const {}));
    await b.repository.deleteConversation('conv-a');

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(
      await a.repository.syncReadConversationRow('conv-a'),
      isNull,
      reason: 'a copy nobody wrote since is a copy the peer really deleted',
    );
    expect(await _conversationIds(a), isEmpty);
  });

  test('a conversation this device deleted, then restored, is not deleted '
      'again by the session that asked the peer to delete it', () async {
    // The other direction of the restore, and the one the announcement cannot
    // save: here *this* device deleted, so its plan was `peerDeletes` — the one
    // branch of the advance that keeps its checkpoint entry, because dropping it
    // would let the next session read "the peer has a conversation this device
    // never had" and download the deleted subtree back. The entry surviving is
    // what leaves the plan's delete branch live on the restored copy: the digest
    // is the agreement's, the row clock is not.
    final (a, b) = await pair(aWithRecycle: true);
    final bin = a.recycle!;
    await _seedConversation(a, id: 'conv-a', contents: ['a1', 'a2']);
    await a.engine.syncWithPeer(await a.peer(b));
    final digestAtDeletion = await a.conversationDigest('conv-a');

    await a.repository.deleteConversation('conv-a');
    await bin.settle();
    final first = await a.engine.syncWithPeer(await a.peer(b));
    expect(first.success, isTrue, reason: first.summary);
    expect(await _conversationIds(b), isNot(contains('conv-a')));
    expect(
      (await a.store.loadCheckpoint(b.identity.deviceId)).conversations,
      contains('conv-a'),
      reason: 'a peerDeletes entry is kept until the peer catches up',
    );

    final entry = (await bin.list()).single;
    expect(await bin.restore(entry), RecycleRestoreOutcome.restored);
    expect(
      await a.conversationDigest('conv-a'),
      digestAtDeletion,
      reason: 'the messages come back verbatim: only the row clock moved',
    );

    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _conversationIds(a),
      contains('conv-a'),
      reason: 'a copy newer than the agreement is an edit, not a deletion',
    );
    expect(
      await _conversationIds(b),
      contains('conv-a'),
      reason: 'the restore goes back to the peer in the same session',
    );
  });

  test('a stale conversation entry is healed by the none beat', () async {
    // An interrupted session can leave an entry older than the state both
    // devices actually hold. `none` must refresh it from local (the business
    // face always has): keeping the stale digest would read the peer's next
    // deletion as a local edit and re-upload the conversation, silently
    // undoing the deletion once.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    await a.engine.syncWithPeer(await a.peer(b)); // fully converged

    // Simulate the interrupted advance: keep the rows clock but backdate the
    // digest, so `none` is planned yet the entry disagrees with both sides.
    final checkpoint = await a.store.loadCheckpoint(b.identity.deviceId);
    final entry = checkpoint.conversations['conv-a']!;
    final healed = entry.digest;
    await a.store.saveCheckpoint(
      b.identity.deviceId,
      SyncCheckpoint({
        'conv-a': SyncCheckpointConversation(
          updatedAtUs: entry.updatedAtUs,
          digest: 'stale-${entry.digest}',
          rows: entry.rows,
        ),
      }),
    );

    await a.engine.syncWithPeer(await a.peer(b));
    final after = await a.store.loadCheckpoint(b.identity.deviceId);
    expect(
      after.conversations['conv-a']?.digest,
      healed,
      reason: 'none means both manifests agree: local state IS the entry',
    );

    // The healed entry is what lets B's deletion land instead of reading as
    // an A-side edit that resurrects the conversation.
    await b.repository.deleteConversation('conv-a');
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _conversationIds(a), isEmpty);
    expect(await _conversationIds(b), isEmpty);
  });

  test('a settled library is not re-read on every session', () async {
    // The none beat used to rebuild each settled conversation's entry from
    // local — every message row of every conversation, once per session. The
    // manifest carries the same digest and row clock the refresh would read,
    // so when they equal the entry there is nothing to rebuild.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, countCheckpointReads: true);
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);
    await _seedConversation(a, id: 'conv-a', contents: ['a1', 'a2']);
    await _seedConversation(a, id: 'conv-b', contents: ['b1']);
    await a.engine.syncWithPeer(await a.peer(b));

    final plane = a.dataPlane as _CountingCheckpointPlane;
    plane.reads = 0;
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(report.conversationsSent, 0);
    expect(
      plane.reads,
      0,
      reason: 'a settled conversation must not be re-read from local',
    );
  });

  test(
    'a message written while the session is in flight is not peer-seen',
    () async {
      // "Sending is not receipt" applied to the content of the send: the entry
      // for a pushed conversation must describe the payload that crossed the
      // wire, not a re-read taken later in the session. A row written in that
      // window was never sent, so recording it as peer-seen makes the next
      // session's deletion oracle remove it here.
      final a = _Side('a');
      final b = _Side('b');
      await a.start(
        root,
        midPushWrite: (conversationId) async {
          await a.repository.putMessage(
            ChatMessage(
              id: 'conv-a-m1',
              conversationId: conversationId,
              role: 'user',
              content: 'written mid-session',
            ),
          );
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      final pin = b.engine.openPairing();
      await pairSides(a, b, pin: pin);
      await _seedConversation(a, id: 'conv-a', contents: ['a1']);

      // The push carries m0 only: m1 is written as the payload is packaged.
      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      expect(await _messageIds(b, 'conv-a'), {'conv-a-m0'});

      // The next session must re-send, not read B's older copy as a deletion
      // of the row A wrote after the payload was read.
      await a.engine.syncWithPeer(await a.peer(b));
      expect(
        await _messageIds(a, 'conv-a'),
        contains('conv-a-m1'),
        reason: 'a row written during the session must not be deleted here',
      );

      await a.engine.syncWithPeer(await a.peer(b));
      expect(await _messageIds(b, 'conv-a'), contains('conv-a-m1'));
    },
  );

  test('a reference already present survives a landed subset', () async {
    // A revision that references two files where only one needs fetching (the
    // other is already here with the advertised hash) must keep both
    // references: the registration replaces the revision's whole set, so
    // registering only this session's arrivals unlinked the present file and
    // left it to the asset GC.
    final (a, b) = await pair();
    for (final entry in {
      'images/one.png': 'one',
      'images/two.png': 'two',
    }.entries) {
      final file = File('${a.dir.path}/${entry.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value, flush: true);
    }
    // B already holds the second file, byte-identical.
    final present = File('${b.dir.path}/images/two.png');
    await present.parent.create(recursive: true);
    await present.writeAsString('two', flush: true);

    final message = ChatMessage(
      id: 'conv-a-m0',
      conversationId: 'conv-a',
      role: 'user',
      content: '',
      parts: [
        ImagePart(uri: 'kelivo-file:///images/one.png', mime: 'image/png'),
        FilePart(uri: 'kelivo-file:///images/two.png', name: 'two.png'),
      ],
    );
    await a.repository.putMigrationBatch(
      conversations: [
        Conversation(
          id: 'conv-a',
          title: 'conv-a',
        ).copyWith(messageIds: [message.id]),
      ],
      messages: [(message: message, messageOrder: 0)],
      toolEventsByMessageId: const {},
      geminiSignaturesByMessageId: const {},
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final refs = await b.database
        .customSelect(
          'SELECT asset_id FROM message_asset_rows WHERE revision_id = ?;',
          variables: [Variable.withString('conv-a-m0')],
        )
        .get();
    expect(
      refs.length,
      2,
      reason: 'both referenced files stay linked, fetched or already present',
    );
    expect(await File('${b.dir.path}/images/one.png').readAsString(), 'one');
    expect(await present.readAsString(), 'two');
  });

  test(
    "a revision the merge kept does not adopt the rejected parts' references",
    () async {
      // A local edit landing between the incoming payload's blob pull and the
      // merge makes the local row win LWW: the wire parts then describe a
      // revision this device rejected. Building the revision's reference set
      // from them would replace the winner's own file with the loser's and
      // leave the live attachment to the asset GC.
      final a = _Side('a');
      final b = _Side('b');
      await a.start(
        root,
        midApplyWrite: (conversationId) async {
          await a.repository.putMessage(
            ChatMessage(
              id: 'conv-a-m0',
              conversationId: conversationId,
              role: 'user',
              content: 'edited here',
              parts: [
                ImagePart(
                  uri: 'kelivo-file:///images/mine.png',
                  mime: 'image/png',
                ),
              ],
            ),
          );
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      final pin = b.engine.openPairing();
      await pairSides(a, b, pin: pin);

      await _writeBlob(a, 'images/mine.png', 'mine');
      await _writeBlob(b, 'images/theirs.png', 'theirs');
      await _seedConversationWithImage(
        a,
        id: 'conv-a',
        uri: 'kelivo-file:///images/mine.png',
      );
      await _seedConversationWithImage(
        b,
        id: 'conv-a',
        uri: 'kelivo-file:///images/theirs.png',
      );
      // B's copy is newer at hello, so A requests it; the edit above then
      // makes A's own row win at merge time.
      await _forceUpdatedAt(
        a,
        table: 'message_rows',
        idColumn: 'id',
        id: 'conv-a-m0',
        updatedAtUs: 1000000,
      );
      await _forceUpdatedAt(
        b,
        table: 'message_rows',
        idColumn: 'id',
        id: 'conv-a-m0',
        updatedAtUs: 2000000,
      );
      // The reference state the merge must preserve, registered the way the
      // asset backfill does.
      await a.repository.replaceMessageAssetReferences(
        conversationId: 'conv-a',
        revisionId: 'conv-a-m0',
        assets: const [
          MessageAssetRegistration(
            assetId: 'asset_local',
            contentHash: 'localhash',
            path: 'kelivo-file:///images/mine.png',
            byteSize: 4,
            kind: 'image',
          ),
        ],
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      // The local row kept the merge, so its own parts — and only they —
      // describe the revision. (The harness's asset backfill resolves files
      // against one shared root, so the registry is asserted on what the sync
      // registration must not do, not on what that backfill later re-adds.)
      final parts = await a.repository.syncReadMessagePartRows('conv-a');
      expect(
        parts.map((part) => part['payload']).join(),
        contains('kelivo-file:///images/mine.png'),
        reason: 'the local edit must have won the merge',
      );
      expect(
        await _assetPathsFor(a, 'conv-a-m0'),
        isNot(contains('kelivo-file:///images/theirs.png')),
        reason: "the rejected parts' file must not take the revision over",
      );
    },
  );

  test('a peer-named path outside the blob roots is never served', () async {
    // The blob manifest arrives from the peer. Remembering a file entry by
    // whatever path it names let a paired peer point at any readable local
    // file and fetch it back by the hash it chose: the resolver returns an
    // existing path unchanged, and the only gate left is the root allowlist.
    final outside = File('${root.path}/a/outside/secret.txt');
    await outside.parent.create(recursive: true);
    await outside.writeAsString('secret', flush: true);

    final a = _Side('a');
    final b = _Side('b');
    await a.start(
      root,
      craftedBlobs: [
        SyncBlobEntry(
          kind: SyncBlobEntry.kindFile,
          key: 'kelivo-file:///outside/secret.txt',
          contentHash: 'a' * 64,
          byteSize: 6,
        ),
      ],
    );
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);

    // The session publishes that manifest on A's own push beat.
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    expect(
      await a.engine.handleFetchBlob(
        b.identity.deviceId,
        'a' * 64,
        admission: a.gate(),
      ),
      isNull,
      reason: 'the blob route must not serve a path the peer named',
    );
  });

  test('a conversation-row-only change transfers', () async {
    // A rename, a pin and a version selection touch only conversation_rows:
    // no message row moves, so the conversation digest cannot see them — the
    // row's own clock is the only thing that makes them visible.
    final (a, b) = await pair();
    await a.repository.putMigrationBatch(
      conversations: [
        Conversation(
          id: 'conv-a',
          title: 'first',
        ).copyWith(messageIds: ['conv-a-v0', 'conv-a-v1']),
      ],
      messages: [
        (
          message: ChatMessage(
            id: 'conv-a-v0',
            conversationId: 'conv-a',
            role: 'assistant',
            content: 'v0',
            groupId: 'g',
            version: 0,
          ),
          messageOrder: 0,
        ),
        (
          message: ChatMessage(
            id: 'conv-a-v1',
            conversationId: 'conv-a',
            role: 'assistant',
            content: 'v1',
            groupId: 'g',
            version: 1,
          ),
          messageOrder: 1,
        ),
      ],
      toolEventsByMessageId: const {},
      geminiSignaturesByMessageId: const {},
    );
    await a.chatService.reloadAfterExternalChange();
    await a.engine.syncWithPeer(await a.peer(b));
    expect(
      (await b.repository.syncReadConversationRow('conv-a'))!['title'],
      'first',
    );

    await a.chatService.renameConversation('conv-a', 'renamed');
    await a.chatService.togglePinConversation('conv-a');
    await a.chatService.setSelectedVersion('conv-a', 'g', 1);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final rowB = (await b.repository.syncReadConversationRow('conv-a'))!;
    expect(rowB['title'], 'renamed');
    expect(rowB['is_pinned'], 1);
    expect(rowB['version_selections_json'], jsonEncode({'g': 1}));
    // And nothing about the messages moved with it.
    expect(await _messageIds(b, 'conv-a'), {'conv-a-v0', 'conv-a-v1'});
  });

  test(
    'a blob-carrying push into a streaming conversation does not abort',
    () async {
      // The responder pulls the blob before the apply defers the whole
      // conversation, so a registration keyed off the wire payload would
      // insert a reference for a revision that was never written — the
      // revision foreign key aborts the session after the push committed
      // and before the checkpoint, and every later session repeats it.
      final (a, b) = await pair();
      await _writeBlob(a, 'images/first.png', 'first');
      await _seedConversationWithImage(
        a,
        id: 'conv-a',
        uri: 'kelivo-file:///images/first.png',
      );
      await a.engine.syncWithPeer(await a.peer(b));

      // B is now generating in that conversation; A appends a message with
      // a fresh attachment.
      await _setStreaming(b, 'conv-a', streaming: true);
      await _writeBlob(a, 'images/second.png', 'second');
      await a.repository.putMessage(
        ChatMessage(
          id: 'conv-a-m1',
          conversationId: 'conv-a',
          role: 'assistant',
          content: '',
          parts: [
            ImagePart(
              uri: 'kelivo-file:///images/second.png',
              mime: 'image/png',
            ),
          ],
        ),
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _messageIds(b, 'conv-a'), {'conv-a-m0'});
    },
  );

  test('a blob whose pull failed is referenced before it lands', () async {
    // The reference must exist from the moment the advertisement is
    // believed: the retry that finally lands the file arrives in a session
    // that carries no subtree for this conversation, and an unregistered
    // file is GC meat.
    final a = _Side('a');
    final b = _Side('b');
    File? blob;
    await a.start(
      root,
      vanishBlob: () async {
        final target = blob;
        if (target != null && await target.exists()) await target.delete();
      },
    );
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);

    blob = File('${a.dir.path}/images/vanish.png');
    await blob.parent.create(recursive: true);
    await blob.writeAsString('vanish', flush: true);
    await _seedConversationWithImage(
      a,
      id: 'conv-a',
      uri: 'kelivo-file:///images/vanish.png',
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final registeredOnB =
        (await b.database
                .customSelect(
                  'SELECT COUNT(*) AS n FROM message_asset_rows '
                  'WHERE revision_id = ?;',
                  variables: [Variable.withString('conv-a-m0')],
                )
                .getSingle())
            .read<int>('n');
    expect(
      registeredOnB,
      1,
      reason: 'the advertisement alone must own the reference',
    );
    final checkpoint = await b.store.loadCheckpoint(a.identity.deviceId);
    expect(
      checkpoint.pendingBlobs.values.map((entry) => entry.key),
      contains('kelivo-file:///images/vanish.png'),
    );
  });

  test(
    'a pending blob retry survives a session with nothing to push',
    () async {
      // The fetch beat persists what the push beat pulled, so skipping the push
      // when this device had nothing outgoing wrote the empty default over the
      // responder's retry list: a blob it still owes would never be asked for
      // again, despite the checkpoint contract promising the retry.
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-a', contents: ['a1']);
      await a.engine.syncWithPeer(await a.peer(b));

      // B owes a blob A can no longer serve (the hash was never published).
      final pending = SyncBlobEntry(
        kind: SyncBlobEntry.kindFile,
        key: 'kelivo-file:///missing.bin',
        contentHash: 'f' * 64,
        byteSize: 1,
      );
      final checkpoint = await b.store.loadCheckpoint(a.identity.deviceId);
      await b.store.saveCheckpoint(
        a.identity.deviceId,
        SyncCheckpoint(
          checkpoint.conversations,
          entities: checkpoint.entities,
          preferences: checkpoint.preferences,
          pendingBlobs: {pending.target: pending},
          skillHashes: checkpoint.skillHashes,
        ),
      );

      // A has nothing to push in this session.
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      final after = await b.store.loadCheckpoint(a.identity.deviceId);
      expect(
        after.pendingBlobs.keys,
        contains(pending.target),
        reason: 'the retry list must survive a session with an empty push',
      );
    },
  );

  test('an announced deletion does not remove a copy edited since', () async {
    // The announcement carries the digest both sides last agreed on, so a
    // local copy that has moved on since is an edit, and an edit beats a
    // delete exactly as it does in the plan table: the deletion loses.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _messageIds(b, 'conv-a'), {'conv-a-m0'});

    await a.repository.deleteConversation('conv-a');
    await b.repository.putMessage(
      ChatMessage(
        id: 'conv-a-m1',
        conversationId: 'conv-a',
        role: 'user',
        content: 'edited on b',
      ),
    );

    await a.engine.syncWithPeer(await a.peer(b));
    expect(
      await _messageIds(a, 'conv-a'),
      contains('conv-a-m1'),
      reason: 'the edit wins, so the announced deletion must not fire here',
    );
    expect(await _messageIds(b, 'conv-a'), contains('conv-a-m1'));
  });

  test(
    'a fetch beat the initiator never applies keeps the responder copy',
    () async {
      // The fetch response is not acknowledged. This drives the beat by hand
      // and throws the result away — an initiator killed between fetching and
      // applying, with the responder's checkpoint already committed. Before the
      // responder stopped advancing unconfirmed sends, the next sessions read
      // the initiator's silence as a deletion and destroyed the only copy on
      // both devices.
      final (a, b) = await pair();
      await _seedConversation(b, id: 'c1', contents: ['the only copy']);
      expect(await _conversationIds(a), isEmpty);
      final aPeer = await a.peer(b);

      final session = a.engine.client.openSession(aPeer);
      final hello = await session.hello(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: a.dataPlane.schemaVersion,
          deviceId: a.identity.deviceId,
          deviceName: a.label,
          platform: 'test',
          manifest: await a.dataPlane.buildManifest(),
          clockUs: DateTime.now().microsecondsSinceEpoch,
        ),
      );
      expect(hello.hello, isNotNull, reason: 'the peer answered the hello');
      // The push beat first: every session is one push then one fetch, and the
      // responder refuses a fetch that belongs to no push (`push_required`)
      // rather than answering it from a ledger that was never produced.
      await session.pushDelta(const SyncDeltaBatch([]));
      final batch = await session.fetchSubtrees(
        const SyncFetchRequest(conversationIds: ['c1']),
      );
      expect(
        [for (final subtree in batch.subtrees) subtree.conversation['id']],
        contains('c1'),
        reason: 'the responder sent its conversation in this beat',
      );
      session.close();
      expect(
        await _conversationIds(a),
        isEmpty,
        reason: 'the batch was never applied (an interrupted initiator)',
      );

      // Ordinary sessions after that: B re-sends, A applies, and the entry
      // appears once both manifests agree.
      await a.engine.syncWithPeer(aPeer);
      expect(await _conversationIds(a), contains('c1'));
      expect(await _conversationIds(b), contains('c1'));

      await a.engine.syncWithPeer(aPeer);
      expect(await _conversationIds(a), contains('c1'));
      expect(
        await _conversationIds(b),
        contains('c1'),
        reason: 'an unacknowledged fetch is not a deletion on either device',
      );
    },
  );

  test(
    "a peer's uninstall removes this device's plugin, keeping its data",
    () async {
      // A plugin is a record *and* a folder: the record's absence is the peer's
      // deletion, and the code has to go with it or this device reinstalls a
      // plugin the user removed over there — the next `catalog.scan()` adopts a
      // row-less folder as a fresh install. What survives is the plugin's own
      // `data/`, exactly as a local uninstall with "keep data" leaves it: the bin
      // entry that makes the deletion undoable carries code, not user data.
      final (a, b) = await pair();
      await a.putPlugin('cpl-wordbook', {
        'plugin.json': jsonEncode({
          'schema': 1,
          'id': 'cpl-wordbook',
          'name': {'zh': '生词本', 'en': 'Word book'},
          'description': {'zh': '存词并复述', 'en': 'Save and review words'},
          'version': '0.1.0',
          'api': 1,
          'runtime': 'lua',
          'entry': 'main.lua',
          'capabilities': ['storage'],
        }),
        'main.lua': 'return {}',
        'data/words.json': '[{"text":"serendipity"}]',
      });
      final aPeer = await a.peer(b);
      expect((await a.engine.syncWithPeer(aPeer)).success, isTrue);
      expect(await b.pluginFile('cpl-wordbook', 'main.lua'), isNotNull);

      // A removes its own copy: the row and the folder, as an uninstall does.
      await a.pluginsRoot.delete(recursive: true);
      await a.businessRepository.deleteEntity(
        BusinessEntityKind.plugin,
        'cpl-wordbook',
      );
      expect(await a.hasPluginRow('cpl-wordbook'), isFalse);

      final second = await a.engine.syncWithPeer(aPeer);
      expect(second.success, isTrue, reason: second.summary);

      expect(
        await b.hasPluginRow('cpl-wordbook'),
        isFalse,
        reason: 'a row that stayed would be advertised back to the peer',
      );
      expect(
        await b.pluginFile('cpl-wordbook', 'plugin.json'),
        isNull,
        reason: 'a folder that stayed is a plugin the next scan re-adopts',
      );
      expect(
        await b.pluginFile('cpl-wordbook', 'main.lua'),
        isNull,
        reason: 'the code goes where a local uninstall puts it',
      );
      expect(
        await b.pluginFile('cpl-wordbook', 'data/words.json'),
        contains('serendipity'),
        reason: "the peer's uninstall must not reach into this device's data",
      );
      // A whole-plugin uninstall is a *row* deletion: the uninstalling side stops
      // advertising the folder, so the file plane has no files to count and the
      // card used to read "Up to date" for a session that removed a plugin.
      expect(
        (await b.peer(a)).lastReport?.pluginsRemoved,
        1,
        reason: 'the deletion is movement, and the report has to say so',
      );

      // And it stays gone: the peer's own copy is now a `data/` folder with no
      // manifest, which is not a plugin a scan (or a later session) can bring
      // back — the row is what makes a folder an install.
      final third = await a.engine.syncWithPeer(aPeer);
      expect(third.success, isTrue, reason: third.summary);
      expect(
        await b.hasPluginRow('cpl-wordbook'),
        isFalse,
        reason: 'a resurrection would show up as the row coming back',
      );
      expect(await b.pluginFile('cpl-wordbook', 'plugin.json'), isNull);
      expect(await b.pluginFile('cpl-wordbook', 'main.lua'), isNull);
    },
  );

  test('a plugin folder that lands on its own reloads the state', () async {
    // A plugin's folder can change while no business row moves at all (the row
    // is already here; only the files are new). The business apply has nothing
    // to report in that case, so the reload comes from the file plane's landed
    // roots: without it a page that is open keeps the code it loaded at start,
    // and the list keeps describing the old folder.
    final (a, b) = await pair();
    await a.putPlugin('cpl-folder', {
      'plugin.json': jsonEncode({
        'schema': 1,
        'id': 'cpl-folder',
        'name': {'zh': '资料', 'en': 'Data'},
        'description': {'zh': '存资料', 'en': 'Keep data'},
        'version': '0.1.0',
        'api': 1,
        'runtime': 'lua',
        'entry': 'main.lua',
        'capabilities': ['storage'],
      }),
      'main.lua': 'return {}',
    });
    final aPeer = await a.peer(b);
    expect((await a.engine.syncWithPeer(aPeer)).success, isTrue);
    expect(await b.pluginFile('cpl-folder', 'main.lua'), 'return {}');

    // The folder moves; the record does not — `putPluginFile` leaves the entity
    // row untouched, so the row the peer already holds is byte-identical and the
    // apply writes and announces nothing.
    await a.putPluginFile('cpl-folder', 'main.lua', 'return {} // v2');
    b.stateReloads = 0;

    final second = await a.engine.syncWithPeer(aPeer);
    expect(second.success, isTrue, reason: second.summary);
    expect(await b.pluginFile('cpl-folder', 'main.lua'), 'return {} // v2');
    expect(
      b.stateReloads,
      greaterThanOrEqualTo(1),
      reason:
          'a landed plugin file is state a provider has to re-read, record or '
          'no record',
    );
  });

  test('a plugin travels as its row and its folder, on one plane', () async {
    // Two carriers, one session: the row travels as a business row and the
    // folder's files travel as a file root kind (protocol 16). The row is what
    // makes the folder an install — without it the receiver's own scan would
    // adopt a row-less folder as a fresh install.
    final (a, b) = await pair();
    await a.putPlugin('cpl-wordbook', {
      'plugin.json': jsonEncode({
        'schema': 1,
        'id': 'cpl-wordbook',
        'name': {'zh': '生词本', 'en': 'Word book'},
        'description': {'zh': '存词并复述', 'en': 'Save words and review them'},
        'version': '0.1.0',
        'api': 1,
        'runtime': 'lua',
        'entry': 'main.lua',
        'capabilities': ['storage'],
      }),
      'main.lua':
          "function panel_state() return cuplivo.genui({type='Text',text='hi'}) end",
      'data/words.json': '[{"text":"serendipity"}]',
    });
    expect(await a.hasPluginRow('cpl-wordbook'), isTrue);

    final aPeer = await a.peer(b);
    final first = await a.engine.syncWithPeer(aPeer);
    expect(first.success, isTrue, reason: first.summary);

    expect(
      await b.pluginFile('cpl-wordbook', 'main.lua'),
      contains('panel_state'),
      reason: 'the code crossed',
    );
    expect(
      await b.pluginFile('cpl-wordbook', 'data/words.json'),
      contains('serendipity'),
      reason: "the plugin's own data crossed with it",
    );
    expect(
      await b.hasPluginRow('cpl-wordbook'),
      isTrue,
      reason: 'the row is what makes the folder an installed plugin',
    );
  });

  test('plugin files the peer could not fetch are pushed', () async {
    // The file-plane push path, one kind over from the workspace cases: the
    // responder cannot dial the initiator, so the folder's files travel on the
    // connection the initiator holds, answering the file requests the
    // acknowledgement carried.
    final (a, b) = await pair();
    await a.putPlugin('cpl-pushed', {
      'plugin.json': jsonEncode({
        'schema': 1,
        'id': 'cpl-pushed',
        'name': {'zh': '推送', 'en': 'Pushed'},
        'description': {'zh': '仅靠推送到达', 'en': 'Only ever pushed'},
        'version': '0.1.0',
        'api': 1,
        'runtime': 'lua',
        'entry': 'main.lua',
        'capabilities': ['storage'],
      }),
      'main.lua': 'return {}',
    });
    final aPeer = await a.peer(b);

    // The responder cannot reach the initiator — the state a tunnel has when
    // only the direction the initiator opened is up. The folder can only travel
    // the other way, in the push that answers the acknowledgement.
    await a.engine.stop();
    final first = await a.engine.syncWithPeer(aPeer);
    expect(first.success, isTrue, reason: first.summary);
    expect(
      await b.pluginFile('cpl-pushed', 'main.lua'),
      'return {}',
      reason: 'the folder was pushed over the connection A holds',
    );
    expect(
      await b.hasPluginRow('cpl-pushed'),
      isTrue,
      reason: 'a folder without its record is a plugin the next scan invents',
    );
    // A plain (non-merged) pushed landing still records the pair: these bytes are
    // the pusher's own version at the stamp it named, so `(landed, advertised)`
    // describes a state it really holds. Only a merge may not claim.
    expect(
      (await b.store.loadCheckpoint(
        a.identity.deviceId,
      )).pluginFiles['cpl-pushed']?['main.lua'],
      isNotNull,
      reason: 'a replaced file keeps its ledger entry',
    );

    // Converged: nothing left to move, and A's own copy is intact — the peer's
    // silence about a plugin is not a deletion either.
    final second = await a.engine.syncWithPeer(aPeer);
    expect(second.success, isTrue, reason: second.summary);
    expect(await a.hasPluginRow('cpl-pushed'), isTrue);
    expect(await b.pluginFile('cpl-pushed', 'main.lua'), 'return {}');
  });

  test('a push the landing keeps leaves nothing owed', () async {
    // The `kept` push, at the engine level: a rule-matched path whose two
    // documents cannot be merged as records, where the *receiver* holds the newer
    // version. The responder cannot fetch the initiator's older copy (the tunnel
    // is one-directional here), so it asks for it in the acknowledgement; the
    // push arrives, the landing judges it and keeps its own bytes.
    //
    // What must not happen: a checkpoint entry for a write that did not happen,
    // a byte count, a "repaired" push — or keeping the miss that push answered.
    // The kept file is not owed any more, and a card that said "could not be
    // applied" would be describing a file both sides call settled.
    final (a, b) = await pair();
    const manifest =
        '{"schema":1,"id":"cpl-kept","name":{"zh":"保留","en":"Kept"},'
        '"description":{"zh":"推送被保留","en":"Push kept"},"version":"0.1.0",'
        '"api":1,"runtime":"js","entry":"main.js","capabilities":["storage"],'
        '"sync":{"merge":[{"path":"data/ledger/**","mode":"union",'
        '"recordKey":["at"],"recordClock":"at"}]}}';
    await a.putPlugin('cpl-kept', {
      'plugin.json': manifest,
      'main.js': 'return {}',
      'data/ledger/l.json': '{"written":"older"}',
    });
    await b.putPlugin('cpl-kept', {
      'plugin.json': manifest,
      'main.js': 'return {}',
      'data/ledger/l.json': '{"written":"newer"}',
    });
    // The manifest and the code are one version on both devices (a conflict there
    // would add movement this test is not about); the ledger differs, and B's is
    // the newer one, so B's landing of A's older copy has to keep B's.
    for (final side in [a, b]) {
      for (final rel in ['plugin.json', 'main.js']) {
        await File(
          '${side.pluginsRoot.path}/cpl-kept/$rel',
        ).setLastModified(DateTime.fromMillisecondsSinceEpoch(5000));
      }
    }
    await File(
      '${a.pluginsRoot.path}/cpl-kept/data/ledger/l.json',
    ).setLastModified(DateTime.fromMillisecondsSinceEpoch(1000));
    await File(
      '${b.pluginsRoot.path}/cpl-kept/data/ledger/l.json',
    ).setLastModified(DateTime.fromMillisecondsSinceEpoch(2000));

    final aPeer = await a.peer(b);
    // The responder cannot reach the initiator: B's fetch fails, so B asks A to
    // push, which is the only way this landing is reached.
    await a.engine.stop();
    final first = await a.engine.syncWithPeer(aPeer);
    expect(first.success, isTrue, reason: first.summary);

    final responder = (await b.peer(a)).lastReport!;
    expect(
      await b.pluginFile('cpl-kept', 'data/ledger/l.json'),
      '{"written":"newer"}',
      reason: 'the kept landing did not write the older pushed copy',
    );
    expect(
      responder.pluginFiles,
      0,
      reason: 'nothing was written here, so nothing was moved for the user',
    );
    expect(
      responder.pluginFilesMissing,
      0,
      reason: 'the miss the push answered is not owed any more',
    );
  });

  test(
    'a pushed union merge that degrades to a replacement counts the loss',
    () async {
      // The other half of the pushed rule-matched landing: the incoming version
      // wins the ordinary verdict, so the write *replaces* this device's edit. The
      // receiver's report counted the arrival and not the loss — the fetch's
      // `replacedUnlanded` set only ever named `peerWins` — so the card said one
      // plugin file moved and nothing about the edit it overwrote.
      final (a, b) = await pair();
      const manifest =
          '{"schema":1,"id":"cpl-replaced","name":{"zh":"替换","en":"Replaced"},'
          '"description":{"zh":"推送覆盖","en":"Push replaced"},"version":"0.1.0",'
          '"api":1,"runtime":"js","entry":"main.js","capabilities":["storage"],'
          '"sync":{"merge":[{"path":"data/ledger/**","mode":"union",'
          '"recordKey":["at"],"recordClock":"at"}]}}';
      await a.putPlugin('cpl-replaced', {
        'plugin.json': manifest,
        'main.js': 'return {}',
        'data/ledger/l.json': '{"written":"newer"}',
      });
      await b.putPlugin('cpl-replaced', {
        'plugin.json': manifest,
        'main.js': 'return {}',
        'data/ledger/l.json': '{"written":"older"}',
      });
      for (final side in [a, b]) {
        for (final rel in ['plugin.json', 'main.js']) {
          await File(
            '${side.pluginsRoot.path}/cpl-replaced/$rel',
          ).setLastModified(DateTime.fromMillisecondsSinceEpoch(5000));
        }
      }
      // A holds the newer copy; B is the one that must ask for a push.
      await File(
        '${a.pluginsRoot.path}/cpl-replaced/data/ledger/l.json',
      ).setLastModified(DateTime.fromMillisecondsSinceEpoch(2000));
      await File(
        '${b.pluginsRoot.path}/cpl-replaced/data/ledger/l.json',
      ).setLastModified(DateTime.fromMillisecondsSinceEpoch(1000));

      final aPeer = await a.peer(b);
      await a.engine.stop();
      final first = await a.engine.syncWithPeer(aPeer);
      expect(first.success, isTrue, reason: first.summary);

      final responder = (await b.peer(a)).lastReport!;
      expect(
        await b.pluginFile('cpl-replaced', 'data/ledger/l.json'),
        '{"written":"newer"}',
        reason: 'the newer pushed copy wins the ordinary verdict',
      );
      expect(responder.pluginFiles, 1, reason: 'the write landed');
      expect(
        responder.pluginFilesReplaced,
        1,
        reason: 'a local edit was overwritten and the report has to say so',
      );
    },
  );

  test(
    'a pushed merge advances no ledger entry, so the pusher cannot delete it',
    () async {
      // The push fallback's half of the ledger rule: a *merged* landing must not
      // record `(union, advertised)`, because the pusher never computed the union.
      // If it does, the pusher deleting its own (unmerged) copy makes this device
      // read `mine == agreed.mine` and delete the only union there is.
      final (a, b) = await pair();
      const manifest =
          '{"schema":1,"id":"cpl-merged","name":{"zh":"合并","en":"Merged"},'
          '"description":{"zh":"推送合并","en":"Pushed merge"},"version":"0.1.0",'
          '"api":1,"runtime":"js","entry":"main.js","capabilities":["storage"],'
          '"sync":{"merge":[{"path":"data/ledger/**","mode":"union",'
          '"recordKey":["at","conversation"],"recordClock":"at"}]}}';
      const path = 'data/ledger/l.json';
      await a.putPlugin('cpl-merged', {
        'plugin.json': manifest,
        'main.js': 'return {}',
        path: jsonEncode([
          {'at': 1, 'conversation': 'a'},
        ]),
      });
      await b.putPlugin('cpl-merged', {
        'plugin.json': manifest,
        'main.js': 'return {}',
        path: jsonEncode([
          {'at': 2, 'conversation': 'b'},
        ]),
      });
      for (final side in [a, b]) {
        for (final rel in ['plugin.json', 'main.js']) {
          await File(
            '${side.pluginsRoot.path}/cpl-merged/$rel',
          ).setLastModified(DateTime.fromMillisecondsSinceEpoch(5000));
        }
      }
      await File(
        '${a.pluginsRoot.path}/cpl-merged/$path',
      ).setLastModified(DateTime.fromMillisecondsSinceEpoch(1000));
      await File(
        '${b.pluginsRoot.path}/cpl-merged/$path',
      ).setLastModified(DateTime.fromMillisecondsSinceEpoch(2000));

      final aPeer = await a.peer(b);
      // B cannot fetch A, so it asks for a push — the only path that reaches a
      // merged landing from the *pusher's* side.
      await a.engine.stop();
      final first = await a.engine.syncWithPeer(aPeer);
      expect(first.success, isTrue, reason: first.summary);
      final union = await b.pluginFile('cpl-merged', path);
      expect(
        (jsonDecode(union!) as List<Object?>).length,
        2,
        reason: 'B merged the pushed copy with its own',
      );
      expect(
        (await b.store.loadCheckpoint(
          a.identity.deviceId,
        )).pluginFiles['cpl-merged']?[path],
        isNull,
        reason: 'a merged push is not an agreement, so it records no entry',
      );

      // A never fetched the union and now removes its own copy.
      await File('${a.pluginsRoot.path}/cpl-merged/$path').delete();
      expect(await a.pluginFile('cpl-merged', path), isNull);

      // Next session: B must offer the union it alone holds, not delete it. A's
      // own listener stays down (a tunnel can fail in one direction for a while),
      // which is also what keeps the push fallback in play.
      final second = await a.engine.syncWithPeer(aPeer);
      expect(second.success, isTrue, reason: second.summary);
      final responder = (await b.peer(a)).lastReport!;
      expect(
        responder.pluginFilesRemoved,
        0,
        reason: 'an edit beats a delete — A holds nothing B ever agreed to',
      );
      expect(
        (jsonDecode((await b.pluginFile('cpl-merged', path))!) as List<Object?>)
            .length,
        2,
        reason: 'the union survives on the device that held it',
      );
      expect(
        (jsonDecode((await a.pluginFile('cpl-merged', path))!) as List<Object?>)
            .length,
        2,
        reason: 'and comes back to the device that removed its own copy',
      );
    },
  );

  test('a skill body the peer could not fetch is pushed, record and all', () async {
    // The compound unit, on the push path: a skill is a record plus its
    // directory, and the receiver strips the record while the body is missing.
    // The body arrives *after* that apply — the acknowledgement is what asks for
    // it — so the push has to put the record back in the same session. Leaving
    // it out is not a harmless lag: the skills rescan adopts a row-less
    // directory as a fresh record stamped now, which would beat the peer's own
    // record on the next merge and silently replace its settings.
    final (a, b) = await pair();
    await a.putSkill('demo', {'SKILL.md': '# demo'});
    expect(await a.hasSkillRow('demo'), isTrue);
    final aPeer = await a.peer(b);

    // The responder cannot reach the initiator — the state a tunnel has when
    // only the direction the initiator opened is up. The body can only travel
    // the other way.
    await a.engine.stop();
    final first = await a.engine.syncWithPeer(aPeer);
    expect(first.success, isTrue, reason: first.summary);
    expect(
      await b.skillBody('demo'),
      '# demo',
      reason: 'the body was pushed over the connection A holds',
    );
    expect(
      await b.hasSkillRow('demo'),
      isTrue,
      reason: 'a body without its record is a directory the rescan would adopt',
    );

    // Converged: nothing left for the next session to move, and A's own skill is
    // intact — the peer's silence about a skill is never a deletion.
    final second = await a.engine.syncWithPeer(aPeer);
    expect(second.success, isTrue, reason: second.summary);
    expect(await a.hasSkillRow('demo'), isTrue);
    expect(await a.skillBody('demo'), '# demo');
    expect(await b.skillBody('demo'), '# demo');
  });

  test('a skill body no side can deliver is not a deleted skill', () async {
    // The other half of the compound unit, kept honest by making the body
    // genuinely unservable: A's directory changes *after* the manifest is built,
    // so neither B's fetch nor A's push can back the advertised hash. The record
    // must then stay undeployed rather than be installed broken — and the next
    // session must re-send it, because a skill the peer never received is not a
    // deletion of the sender's own skill.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(
      root,
      vanishBlob: () async {
        final dir = Directory('${a.dir.path}/skills/demo');
        if (await dir.exists()) await dir.delete(recursive: true);
      },
    );
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);
    await a.putSkill('demo', {'SKILL.md': '# demo'});

    final first = await a.engine.syncWithPeer(await a.peer(b));
    expect(first.success, isTrue, reason: first.summary);
    expect(
      await b.hasSkillRow('demo'),
      isFalse,
      reason: 'the record is stripped while the body is missing',
    );

    await a.engine.syncWithPeer(await a.peer(b));
    expect(
      await a.hasSkillRow('demo'),
      isTrue,
      reason: 'the peer never received it, so it is not a deletion here',
    );
  });

  test('a deferred push never deletes the sender\'s own new message', () async {
    // Sending is not receipt. While B is generating in the conversation it
    // accepts the push and writes nothing; treating that as "B has it" made
    // the next session read B's older copy as a deletion of A's own message.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _messageIds(b, 'conv-a'), {'conv-a-m0'});

    await _setStreaming(b, 'conv-a', streaming: true);
    await a.repository.putMessage(
      ChatMessage(
        id: 'conv-a-m1',
        conversationId: 'conv-a',
        role: 'user',
        content: 'written on a',
      ),
    );
    final pushed = await a.engine.syncWithPeer(await a.peer(b));
    expect(pushed.success, isTrue, reason: pushed.summary);
    expect(await _messageIds(b, 'conv-a'), isNot(contains('conv-a-m1')));

    await a.engine.syncWithPeer(await a.peer(b));
    expect(
      await _messageIds(a, 'conv-a'),
      contains('conv-a-m1'),
      reason: 'the session must not undo the message its own device wrote',
    );

    await _setStreaming(b, 'conv-a', streaming: false);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _messageIds(b, 'conv-a'), contains('conv-a-m1'));
  });

  test(
    'a deferred business apply never deletes the sender\'s own row',
    () async {
      final (a, b) = await pair();
      await a.businessPreferences.setString('user_name', 'Alice');

      // B is mid-restore: the write fence makes the whole business apply defer.
      final release = Completer<void>();
      final fence = b.businessPreferences.runWithRestoreWriteFence(
        () => release.future,
      );
      await Future<void>.delayed(Duration.zero);

      final pushed = await a.engine.syncWithPeer(await a.peer(b));
      expect(pushed.success, isTrue, reason: pushed.summary);
      expect(
        await b.businessRepository.syncReadPreferenceRows({'user_name'}),
        isEmpty,
        reason: 'the fence deferred the apply',
      );

      // The session after that used to plan an iDelete for A's own row: the
      // write fence never advanced B's state, and A had recorded its send as
      // received.
      await a.engine.syncWithPeer(await a.peer(b));
      expect(
        await a.businessRepository.syncReadPreferenceRows({'user_name'}),
        hasLength(1),
        reason: 'A must keep the row it wrote',
      );

      release.complete();
      await fence;
    },
  );

  group('a row held on this device', () {
    // One MCP server as the settings face writes it. Both sides can hold the
    // same id with a different command, which is exactly what a stdio server
    // is — and what #1029 reported arriving on the wrong machine.
    Future<void> putServer(_Side side, String id, String command) =>
        side.businessRepository.upsertEntity(
          BusinessEntityKind.mcpServer,
          BusinessEntityValue(
            id: id,
            sortOrder: 0,
            payload: jsonEncode({
              'id': id,
              'name': id,
              'transport': 'stdio',
              'command': command,
            }),
          ),
        );

    Future<String?> commandOf(_Side side, String id) async {
      final rows = await side.businessRepository.syncReadEntityRows(
        BusinessEntityKind.mcpServer.wireName,
        {id},
      );
      if (rows.isEmpty) return null;
      final payload = jsonDecode(rows.single['payload'] as String) as Map;
      return payload['command'] as String?;
    }

    String keyOf(String id) =>
        syncBusinessKey(BusinessEntityKind.mcpServer.wireName, id);

    Future<void> hold(_Side side, String id) =>
        side.store.mutateLocalOnlyKeys((keys) => keys.add(keyOf(id)));

    Future<void> release(_Side side, String id) =>
        side.store.mutateLocalOnlyKeys((keys) => keys.remove(keyOf(id)));

    test('the peer keeps its own copy and neither side moves', () async {
      final (a, b) = await pair();
      await putServer(a, 'm1', 'C:/tools/a.exe');
      await putServer(b, 'm1', '/usr/local/bin/b');
      await hold(a, 'm1');

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await commandOf(a, 'm1'), 'C:/tools/a.exe');
      expect(
        await commandOf(b, 'm1'),
        '/usr/local/bin/b',
        reason: "the held row is not the peer's to overwrite",
      );
    });

    test("the peer's own edit does not reach the holding device", () async {
      final (a, b) = await pair();
      await putServer(a, 'm1', 'C:/tools/a.exe');
      await putServer(b, 'm1', '/usr/local/bin/b');
      await hold(a, 'm1');

      // The peer edits its copy and drives the next session: the announcement
      // it received with *this* hello is what keeps its `iSend` off the wire.
      // The apply gate would also drop the row, so this cell proves the two
      // together — the deletion cell is the one only the announcement can pass.
      await putServer(b, 'm1', '/opt/homebrew/bin/b');
      final report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isTrue, reason: report.summary);
      expect(await commandOf(a, 'm1'), 'C:/tools/a.exe');
      expect(await commandOf(b, 'm1'), '/opt/homebrew/bin/b');
    });

    test('deleting the held row leaves the peer copy alone', () async {
      // The cell the whole announcement exists for: this device deleted a row
      // it never offered, and the peer must not read the absence as its own
      // deletion. Without the hello list this is `peerDeletes` on the peer.
      final (a, b) = await pair();
      await putServer(a, 'm1', 'C:/tools/a.exe');
      await putServer(b, 'm1', '/usr/local/bin/b');
      await hold(a, 'm1');
      await a.engine.syncWithPeer(await a.peer(b));

      await a.businessRepository.deleteEntity(
        BusinessEntityKind.mcpServer,
        'm1',
      );
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await commandOf(a, 'm1'), isNull);
      expect(
        await commandOf(b, 'm1'),
        '/usr/local/bin/b',
        reason:
            'it never agreed to share the row, so its deletion says nothing',
      );
    });

    test('a held row keeps the entry it had, not a made-up agreement', () async {
      // The checkpoint entry of a withheld key has to stay where it was. The
      // plain `none` arm records the local row as the shared state, which would
      // claim the peer holds this version — and the first session after the
      // hold is released would then resolve by "this device wins" instead of by
      // the table's own last-write-wins.
      final (a, b) = await pair();
      await putServer(a, 'm1', 'C:/tools/a.exe');
      await putServer(b, 'm1', '/usr/local/bin/b');
      // One unheld session first, so there is an agreement to keep.
      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      final agreed = (await a.store.loadCheckpoint(
        b.identity.deviceId,
      )).entities['mcp_server_rows']!['m1']!;

      await hold(a, 'm1');
      await putServer(a, 'm1', 'C:/tools/a-v2.exe');
      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      final kept = (await a.store.loadCheckpoint(
        b.identity.deviceId,
      )).entities['mcp_server_rows']!['m1']!;
      expect(kept.digest, agreed.digest);
      expect(kept.updatedAtUs, agreed.updatedAtUs);
    });

    test('releasing the hold lets the pair converge', () async {
      final (a, b) = await pair();
      await putServer(a, 'm1', 'C:/tools/a.exe');
      await putServer(b, 'm1', '/usr/local/bin/b');
      await hold(a, 'm1');
      await a.engine.syncWithPeer(await a.peer(b));

      await release(a, 'm1');
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      final left = await commandOf(a, 'm1');
      expect(left, isNotNull);
      expect(
        await commandOf(b, 'm1'),
        left,
        reason: 'one last-write-wins verdict, not two copies in the dark',
      );
      expect(
        report.entityRowsLost + report.preferencesLost,
        anyOf(0, 1),
        reason: 'losing the older copy is the merge, not an error',
      );
    });

    test('a row held before the pairing never arrives', () async {
      // The common journey: the PC is set up first, marked, and only then is
      // the phone paired. Nothing about the row may reach the new device.
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await putServer(a, 'm1', 'C:/tools/a.exe');
      await hold(a, 'm1');
      await pairSides(a, b);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await commandOf(b, 'm1'), isNull);
      expect(await commandOf(a, 'm1'), 'C:/tools/a.exe');
    });

    test('a 4.7.0 peer (protocol 8) is refused, not half-spoken to', () async {
      // Withholding is a hello shape change: an older build would read the
      // absence as a deletion and delete the held row on its own device.
      final (a, b) = await pair();
      final refusal = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(protocolVersion: 8),
        admission: a.gate(),
      );
      expect(refusal, isA<SyncHelloRefusal>());
      expect(
        (refusal as SyncHelloRefusal).reason,
        SyncRefusalReason.protocolUnknown,
      );
    });
  });

  group('a provider row no user has written (#1152)', () {
    // A first launch seeds provider rows for the whole built-in list and stamps
    // them now; the reported defect is a fresh device's first sync letting one
    // of them win last-write-wins against the peer that had configured the same
    // provider. The rows are withheld here instead, and the hello announces
    // them so the peer does not read their absence as a deletion.
    const deepSeek = <String, Object?>{
      'id': 'DeepSeek',
      'name': 'DeepSeek',
      'enabled': true,
      'apiKey': 'sk-live',
      'models': <String>['deepseek-chat'],
    };
    const acme = <String, Object?>{
      'id': 'Acme',
      'name': 'Acme',
      'enabled': true,
      'apiKey': 'sk-acme',
      'models': <String>['acme-1'],
      // The v1.3.11 routing fields that made protocol 17 necessary. They live
      // in the synced provider row, so a protocol-16 peer would drop them.
      'balanceMode': 'custom',
      'keyGroups': <Object?>[
        <String, Object?>{
          'id': 'g1',
          'name': 'Group one',
          'enabled': true,
          'priceRate': 1.25,
        },
      ],
      'modelOverrides': <String, Object?>{
        'acme-1': <String, Object?>{
          'apiProtocol': 'anthropic',
          'keyGroupId': 'g1',
          'pricing': <String, Object?>{
            'input': 1.0,
            'output': 2.0,
            'schedule': <String, Object?>{
              'enabled': true,
              'zone': 'Asia/Shanghai',
              'periods': <Object?>[
                <String, Object?>{
                  'start': 0,
                  'end': 480,
                  'weekdays': <int>[1, 2, 3, 4, 5],
                  'factor': 0.5,
                },
              ],
            },
          },
        },
      },
    };

    Future<Map<String, String>> providerRows(_Side side) async => {
      for (final row in await side.businessRepository.readEntities(
        BusinessEntityKind.provider,
      ))
        row.id: row.payload,
    };

    Map<String, dynamic> payloadOf(Map<String, String> rows, String id) =>
        jsonDecode(rows[id]!) as Map<String, dynamic>;

    String keyOf(String id) =>
        syncBusinessKey(BusinessEntityKind.provider.wireName, id);

    test('a fresh device inherits the configured peer\'s providers', () async {
      final (a, b) = await pair();
      // The configured peer: one provider the user saved by hand.
      await a.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'DeepSeek': deepSeek}),
      );
      await a.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      final configuredAt = (await a.businessRepository.syncEntityRefs())
          .singleWhere((ref) => ref.id == 'DeepSeek')
          .updatedAtUs;

      // The fresh device's first launch, running after the peer was configured:
      // its factory rows carry the newer clock, which is the order that made the
      // report's loss happen.
      await b.businessPreferences.setString(
        'providers_order_v1',
        jsonEncode(['DeepSeek', 'Gemini']),
      );
      await _forceUpdatedAt(
        b,
        table: 'provider_rows',
        idColumn: 'provider_key',
        id: 'DeepSeek',
        updatedAtUs: configuredAt + 1000,
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      // The reported bug, fixed on both sides: the configured row survives
      // here...
      final onPeer = payloadOf(await providerRows(a), 'DeepSeek');
      expect(
        onPeer['apiKey'],
        'sk-live',
        reason:
            'the reported bug: a factory row must not win LWW over content the '
            'user configured',
      );
      expect(onPeer['enabled'], isTrue);

      // ...and the fresh device adopts it, although its own placeholder is the
      // newer row: factory state does not participate in last-write-wins.
      final inherited = payloadOf(await providerRows(b), 'DeepSeek');
      expect(inherited['apiKey'], 'sk-live');
      expect(inherited['models'], ['deepseek-chat']);
      expect(
        payloadOf(await providerRows(b), 'Gemini')['enabled'],
        '__kelivo_provider_order_only__',
        reason: 'the key the peer does not configure stays factory state here',
      );
      expect(
        await b.businessRepository.readUserWrittenKeys(),
        contains(keyOf('DeepSeek')),
        reason: 'the inherited row is this device\'s content from now on',
      );
    });

    test('the fresh device inherits when it is the one that dials', () async {
      // The mirror role: the factory side is the initiator, so its plan is
      // `peerSends` and the peer serves the real row in the fetch beat.
      final (a, b) = await pair();
      await a.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'DeepSeek': deepSeek}),
      );
      await a.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      await b.businessPreferences.setString(
        'providers_order_v1',
        jsonEncode(['DeepSeek']),
      );

      final report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isTrue, reason: report.summary);
      expect(payloadOf(await providerRows(b), 'DeepSeek')['apiKey'], 'sk-live');
      expect(payloadOf(await providerRows(a), 'DeepSeek')['apiKey'], 'sk-live');
    });

    test('a written provider travels, and a later clear propagates', () async {
      final (a, b) = await pair();
      await a.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'Acme': acme}),
      );
      await a.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'Acme',
      ]);
      var report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(payloadOf(await providerRows(b), 'Acme')['apiKey'], 'sk-acme');
      final routed = payloadOf(await providerRows(b), 'Acme');
      expect(routed['balanceMode'], 'custom');
      expect(
        (routed['keyGroups'] as List).single,
        containsPair('id', 'g1'),
        reason: 'provider key groups travel with their provider row',
      );
      final override =
          (routed['modelOverrides'] as Map)['acme-1'] as Map<String, dynamic>;
      expect(override['apiProtocol'], 'anthropic');
      expect(override['keyGroupId'], 'g1');
      final schedule =
          (override['pricing'] as Map)['schedule'] as Map<String, dynamic>;
      expect(schedule['zone'], 'Asia/Shanghai');
      expect((schedule['periods'] as List).single, containsPair('factor', 0.5));

      // The receiver learned it is user content because the sender offered it,
      // which is what keeps it offered from this device from now on.
      expect(
        await b.businessRepository.readUserWrittenKeys(),
        contains(keyOf('Acme')),
      );

      // The user clears the provider: the config goes, the order keeps the key,
      // so the router writes its order-only placeholder. The key stays in the
      // ledger, so the cleared row is still offered and LWW carries the clear —
      // a payload-based rule would withhold it as factory state and the clear
      // would never arrive.
      await a.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode(const <String, Object?>{}),
      );
      expect(
        payloadOf(await providerRows(a), 'Acme')['enabled'],
        '__kelivo_provider_order_only__',
        reason: 'the fixture must build the placeholder the clear produces',
      );
      report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(
        payloadOf(await providerRows(b), 'Acme')['enabled'],
        '__kelivo_provider_order_only__',
        reason: 'a user clear has to propagate, or the row cannot be cleared',
      );
      expect(
        await b.businessRepository.readUserWrittenKeys(),
        contains(keyOf('Acme')),
      );
    });

    test('a held factory row is not read as a deletion', () async {
      final (a, b) = await pair();
      await a.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'DeepSeek': deepSeek}),
      );
      await a.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      await b.businessPreferences.setString(
        'providers_order_v1',
        jsonEncode(['DeepSeek']),
      );

      // The agreement a pair from before this fix already holds. B's factory
      // row is now absent from its manifest, and without the hello announcement
      // A plans `iDelete` for the only copy of a row it wrote — the trap the
      // announcement exists for.
      final agreed = (await a.businessRepository.syncEntityRefs()).singleWhere(
        (ref) => ref.id == 'DeepSeek',
      );
      // The fresh device launched after the peer was configured, so its factory
      // row is the newer one: without the announcement the plan settles on the
      // peer's placeholder rather than on a deletion, and the row is blanked
      // instead of kept.
      await _forceUpdatedAt(
        b,
        table: 'provider_rows',
        idColumn: 'provider_key',
        id: 'DeepSeek',
        updatedAtUs: agreed.updatedAtUs + 1000,
      );
      await a.store.saveCheckpoint(
        b.identity.deviceId,
        SyncCheckpoint(
          const {},
          entities: {
            'provider_rows': {
              'DeepSeek': SyncCheckpointEntry(
                updatedAtUs: agreed.updatedAtUs,
                digest: agreed.digest,
              ),
            },
          },
        ),
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(
        payloadOf(await providerRows(a), 'DeepSeek')['apiKey'],
        'sk-live',
        reason: 'the absence is a held row, not a deletion',
      );
      expect(
        payloadOf(await providerRows(b), 'DeepSeek')['apiKey'],
        'sk-live',
        reason: 'the held side still adopts the real row it was missing',
      );
    });

    test('a manual hold on the same key stays bilateral', () async {
      // The MCP toggle's semantics, on a provider key: a row the user chose to
      // keep here is neither sent nor accepted. The split must not turn that
      // into the send-side rule, or "keep this server on this machine" would
      // start letting the peer overwrite it.
      final (a, b) = await pair();
      const brand = <String, Object?>{
        'id': 'DeepSeek',
        'name': 'DeepSeek',
        'enabled': true,
        'apiKey': 'sk-brand',
        'models': <String>['deepseek-chat'],
      };
      await a.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'DeepSeek': deepSeek}),
      );
      await a.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      await b.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'DeepSeek': brand}),
      );
      await b.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      await b.store.mutateLocalOnlyKeys((keys) => keys.add(keyOf('DeepSeek')));
      // The held copy is the older row, so a split that let the peer's push
      // through would overwrite it — with the natural order the held copy would
      // win on the clock and the test could not see the defect.
      final aAt = (await a.businessRepository.syncEntityRefs())
          .singleWhere((ref) => ref.id == 'DeepSeek')
          .updatedAtUs;
      await _forceUpdatedAt(
        b,
        table: 'provider_rows',
        idColumn: 'provider_key',
        id: 'DeepSeek',
        updatedAtUs: aAt - 1000,
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(
        payloadOf(await providerRows(a), 'DeepSeek')['apiKey'],
        'sk-live',
        reason: 'the peer\'s held row is not sent, so this copy survives',
      );
      expect(
        payloadOf(await providerRows(b), 'DeepSeek')['apiKey'],
        'sk-brand',
        reason: 'a held row is not accepted either: the hold is bilateral',
      );
    });

    test('a deleted factory row is not a tombstone, so the real row still '
        'arrives', () async {
      // Removing a provider the user never configured is not a decision about
      // the peer's configuration, and no tombstone is written for it. The
      // factory row's absence therefore plans nothing, and the peer's real row
      // is inherited — the intended half of #1152.
      final (a, b) = await pair();
      await b.businessPreferences.setString(
        'provider_configs_v1',
        jsonEncode({'DeepSeek': deepSeek}),
      );
      await b.businessRepository.markUserWritten(BusinessEntityKind.provider, [
        'DeepSeek',
      ]);
      // A's first launch wrote the placeholder; the user then removed the
      // provider (a custom provider's row is deleted, not degraded to a
      // placeholder by the settings path).
      await a.businessPreferences.setString(
        'providers_order_v1',
        jsonEncode(['DeepSeek']),
      );
      await a.businessRepository.deleteEntity(
        BusinessEntityKind.provider,
        'DeepSeek',
      );
      expect((await providerRows(a)).keys, isNot(contains('DeepSeek')));

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(
        payloadOf(await providerRows(a), 'DeepSeek')['apiKey'],
        'sk-live',
        reason: 'the peer\'s real row is inherited, not read as deleted here',
      );
    });

    test('a v12 peer is refused, not half-spoken to', () async {
      // Factory withholding is a hello shape change: a v12 peer announces its
      // factory rows in `localOnly`, so every one of them would plan `none` and
      // a fresh device would never inherit the peer's providers.
      final (a, b) = await pair();
      final refusal = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(protocolVersion: 12),
        admission: a.gate(),
      );
      expect(refusal, isA<SyncHelloRefusal>());
      expect(
        (refusal as SyncHelloRefusal).reason,
        SyncRefusalReason.protocolUnknown,
      );
    });
  });

  group("a fresh install's compression defaults (#1152)", () {
    // The test gate's second report: pairing a fresh Android device with a
    // configured Windows one replaced `compression_defaults_v1` on Windows. The
    // fresh device's load materialised the default with a `now` stamp, both
    // sides then planned `bothSend`, and the newer default replaced the real row
    // (with a recycle-bin entry). The default is read-time now, so the fresh
    // device has nothing to offer and the configured side's value is the one
    // that travels.
    Future<CompressionConfig> storedCompression(_Side side) async {
      final raw = await side.businessRepository.getPreference(
        'compression_defaults_v1',
      );
      return CompressionConfig.fromJson(
        Map<String, dynamic>.from(jsonDecode(raw! as String) as Map),
      );
    }

    test(
      'the configured side keeps its value and the fresh side adopts it',
      () async {
        SharedPreferences.setMockInitialValues(const {});
        final (a, b) = await pair();

        // The configured device: the user saved a compression default by hand.
        final configured = SettingsProvider(a.businessPreferences);
        addTearDown(configured.dispose);
        await configured.loaded;
        await configured.setCompressionDefaults(
          configured.compressionDefaults.withOverrides(<String, dynamic>{
            'templateId': 'original',
            'keepRecentUserTurns': 3,
          }),
        );

        // The fresh device's first launch, running after that save. Its load must
        // not write a default row — that row would be stamped now and would win
        // last-write-wins against the saved value on the configured side.
        final fresh = SettingsProvider(b.businessPreferences);
        addTearDown(fresh.dispose);
        await fresh.loaded;
        final freshRowAfterLoad = await b.businessRepository.getPreference(
          'compression_defaults_v1',
        );

        final report = await a.engine.syncWithPeer(await a.peer(b));
        expect(report.success, isTrue, reason: report.summary);

        final onConfigured = await storedCompression(a);
        expect(
          onConfigured.templateId,
          'original',
          reason: "the reported bug: the fresh default must not replace it",
        );
        expect(onConfigured.keepRecentUserTurns, 3);
        final onFresh = await storedCompression(b);
        expect(onFresh.templateId, 'original');
        expect(onFresh.keepRecentUserTurns, 3);
        expect(
          freshRowAfterLoad,
          isNull,
          reason:
              'the cause: the load itself must not materialise a synced default',
        );
      },
    );
  });

  test(
    'a deferred receive never makes the sender delete its own message',
    () async {
      // The mirror of the push case: B is the one that sends, and A is the one
      // that defers. B's optimistic entry must not turn A's older copy into a
      // deletion of B's new message when B initiates the next session.
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-a', contents: ['a1']);
      await a.engine.syncWithPeer(await a.peer(b));

      await b.repository.putMessage(
        ChatMessage(
          id: 'conv-a-m1',
          conversationId: 'conv-a',
          role: 'user',
          content: 'written on b',
        ),
      );
      await _setStreaming(a, 'conv-a', streaming: true);
      final sent = await a.engine.syncWithPeer(await a.peer(b));
      expect(sent.success, isTrue, reason: sent.summary);
      expect(await _messageIds(a, 'conv-a'), isNot(contains('conv-a-m1')));

      // A's generation ends without A ever applying B's message, and A says so
      // on its hello. B, which recorded its own send as received, would
      // otherwise read A's older copy as a deletion of its own message.
      await _setStreaming(a, 'conv-a', streaming: false);
      final mirrored = await b.engine.syncWithPeer(await b.peer(a));
      expect(mirrored.success, isTrue, reason: mirrored.summary);
      expect(
        await _messageIds(b, 'conv-a'),
        contains('conv-a-m1'),
        reason: "B's own message must survive",
      );

      await a.engine.syncWithPeer(await a.peer(b));
      expect(await _messageIds(a, 'conv-a'), contains('conv-a-m1'));
    },
  );

  group("a conversation is sent in pages", () {
    // A page of a couple of kilobytes, so "more than one page" is a few thousand
    // characters of message rather than a fixture of tens of megabytes. The
    // production value is derived in `sync_limits.dart`.
    const tinyPage = 1500;

    Future<(_Side, _Side)> pagePair({int page = tinyPage}) async {
      final a = _Side("a", pageBytes: page);
      final b = _Side("b");
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      final pin = b.engine.openPairing();
      await pairSides(a, b, pin: pin);
      return (a, b);
    }

    test("a conversation larger than one page arrives whole", () async {
      // The wall this replaces: a conversation past the per-conversation ceiling
      // was omitted every round and arrived only if the peer happened to pull it.
      // Six rows past a page that holds two are the same statement at test scale.
      final (a, b) = await pagePair();
      await _seedConversation(
        a,
        id: "conv-big",
        contents: [for (var i = 0; i < 6; i++) "row $i ${"x" * 900}"],
      );
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(report.conversationsSent, 1);
      expect(report.deferred, 0, reason: "a page is not a deferral");
      expect(await _messageIds(b, "conv-big"), hasLength(6));

      // The entry this transfer writes is composed from the pages that arrived,
      // not from a re-read of the conversation, so the two sides record the same
      // agreement — and a session that finds nothing to do is what proves it.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(settled.conversationsSent, 0, reason: "the pair already agrees");
      expect(settled.conversationsReceived, 0, reason: "nothing left to fetch");
    });

    test("an intermediate page deletes nothing", () async {
      // The one place a page can be mistaken for a deletion: page two does not
      // carry page one's rows, and the oracle would read them as rows the sender
      // no longer has.
      final (a, b) = await pagePair();
      await _seedConversation(a, id: "conv-a", contents: ["first"]);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await _messageIds(b, "conv-a"), {"conv-a-m0"});

      for (var i = 1; i <= 5; i++) {
        await a.repository.putMessage(
          ChatMessage(
            id: "conv-a-late$i",
            conversationId: "conv-a",
            role: "user",
            content: "late $i ${"y" * 900}",
          ),
        );
      }
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(
        await _messageIds(b, "conv-a"),
        containsAll(<String>["conv-a-m0", "conv-a-late5"]),
        reason: "every page's rows survive the pages after them",
      );
    });

    test(
      "a bothSend split across pages keeps the row it did not carry",
      () async {
        final (a, b) = await pagePair();
        await _seedConversation(a, id: "conv-a", contents: ["shared"]);
        await a.engine.syncWithPeer(await a.peer(b));

        await a.repository.putMessage(
          ChatMessage(
            id: "conv-a-aonly",
            conversationId: "conv-a",
            role: "user",
            content: "x" * 4000,
          ),
        );
        await b.repository.putMessage(
          ChatMessage(
            id: "conv-a-bonly",
            conversationId: "conv-a",
            role: "user",
            content: "written on b",
          ),
        );

        final report = await a.engine.syncWithPeer(await a.peer(b));
        expect(report.success, isTrue, reason: report.summary);
        expect(
          await _messageIds(a, "conv-a"),
          containsAll(<String>["conv-a-aonly", "conv-a-bonly"]),
          reason: "B's copy was applied; A's own row is still here",
        );

        final next = await a.engine.syncWithPeer(await a.peer(b));
        expect(next.success, isTrue, reason: next.summary);
        expect(
          await _messageIds(a, "conv-a"),
          contains("conv-a-aonly"),
          reason: "a page that did not cross must not be recorded as received",
        );
        expect(await _messageIds(b, "conv-a"), contains("conv-a-aonly"));
      },
    );

    test("a page the peer deferred leaves the transfer resumable", () async {
      final (a, b) = await pagePair();
      await _seedConversation(a, id: "conv-a", contents: ["shared"]);
      await a.engine.syncWithPeer(await a.peer(b));

      await a.repository.putMessage(
        ChatMessage(
          id: "conv-a-late",
          conversationId: "conv-a",
          role: "user",
          content: "z" * 4000,
        ),
      );
      await _setStreaming(b, "conv-a", streaming: true);
      final deferred = await a.engine.syncWithPeer(await a.peer(b));
      expect(deferred.success, isTrue, reason: deferred.summary);
      expect(deferred.deferred, 1);
      expect(
        await _messageIds(a, "conv-a"),
        contains("conv-a-late"),
        reason: "a deferred page must not delete what it never delivered",
      );

      await _setStreaming(b, "conv-a", streaming: false);
      final next = await a.engine.syncWithPeer(await a.peer(b));
      expect(next.success, isTrue, reason: next.summary);
      expect(await _messageIds(b, "conv-a"), contains("conv-a-late"));
    });

    test("a session that dies after the push keeps what it proved", () async {
      // The peer defers the conversation, so nothing about it is agreed; the beat
      // after the push then throws. Without the partial write this session would
      // leave the previous entry untouched and the deferral would exist only in
      // memory — which is what "every way of ending a session other than cleanly"
      // used to mean.
      final a = _Side("a", pageBytes: tinyPage);
      final b = _Side("b", pageBytes: tinyPage);
      await a.start(
        root,
        midApplyWrite: (conversationId) async =>
            throw StateError("the beat after the push died"),
      );
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      await _seedConversation(a, id: "conv-a", contents: ["shared"]);
      await a.engine.syncWithPeer(await a.peer(b));
      await a.repository.putMessage(
        ChatMessage(
          id: "conv-a-late",
          conversationId: "conv-a",
          role: "user",
          content: "z" * 4000,
        ),
      );
      await _setStreaming(b, "conv-a", streaming: true);
      // Something to fetch, so the failing beat is an apply rather than a no-op.
      await _seedConversation(b, id: "conv-b", contents: ["from-b"]);

      final failed = await a.engine.syncWithPeer(await a.peer(b));
      expect(failed.success, isFalse, reason: failed.summary);

      final checkpoint = await a.store.loadCheckpoint(b.identity.deviceId);
      final entry = checkpoint.conversations["conv-a"];
      expect(
        entry?.cursor,
        isNotNull,
        reason:
            "the peer took the page, so the entry has to say the transfer is "
            "owed — the prior entry said nothing and lost the deferral",
      );
      expect(entry!.cursor!.sending, isTrue);
      expect(
        entry.rows,
        isNotEmpty,
        reason: "the agreement the transfer started from is still in it",
      );

      await _setStreaming(b, "conv-a", streaming: false);
      final after = await a.engine.syncWithPeer(await a.peer(b));
      expect(after.success, isTrue, reason: after.summary);
      expect(await _messageIds(b, "conv-a"), contains("conv-a-late"));
    });

    test("a transfer an earlier session started finishes, and the pair agrees", () {
      return () async {
        // The ADR's cross-session resume, end to end: the responder dies on the
        // page after the first, so session one records one acknowledged page;
        // session two finishes from that cursor; session three must find nothing
        // to do. If either side composed its entry from the pages that arrived
        // after the cursor, the entries would disagree and session three would
        // re-send the whole conversation for ever.
        final a = _Side("a", pageBytes: tinyPage);
        final b = _Side("b", pageBytes: tinyPage);
        final counter = _ApplyCounter();
        await a.start(root);
        await b.start(
          root,
          failApply: counter,
          failApplyConversation: "conv-a",
        );
        sides.addAll([a, b]);
        await pairSides(a, b);

        await _seedConversation(a, id: "conv-a", contents: ["shared"]);
        final first = await a.engine.syncWithPeer(await a.peer(b));
        expect(first.success, isTrue, reason: first.summary);

        for (var index = 0; index < 4; index++) {
          await a.repository.putMessage(
            ChatMessage(
              id: "conv-a-page-$index",
              conversationId: "conv-a",
              role: index.isEven ? "user" : "assistant",
              content: "p$index ${"z" * 800}",
            ),
          );
        }

        counter
          ..armed = true
          ..calls = 0;
        final cut = await a.engine.syncWithPeer(await a.peer(b));
        expect(cut.success, isFalse, reason: cut.summary);

        final half = (await a.store.loadCheckpoint(
          b.identity.deviceId,
        )).conversations["conv-a"];
        expect(
          half?.cursor,
          isNotNull,
          reason: "one page crossed, the rest did not",
        );
        expect(
          half!.cursor!.after,
          isNotNull,
          reason: "page one was acknowledged, so the resume point is past it",
        );

        counter.armed = false;
        final resumed = await a.engine.syncWithPeer(await a.peer(b));
        expect(resumed.success, isTrue, reason: resumed.summary);

        final aEntry = (await a.store.loadCheckpoint(
          b.identity.deviceId,
        )).conversations["conv-a"]!;
        final bEntry = (await b.store.loadCheckpoint(
          a.identity.deviceId,
        )).conversations["conv-a"]!;
        expect(aEntry.cursor, isNull);
        expect(bEntry.cursor, isNull);
        expect(
          aEntry.digest,
          bEntry.digest,
          reason: "one agreement, recorded by both sides",
        );
        expect(
          aEntry.rows.keys.toSet(),
          bEntry.rows.keys.toSet(),
          reason:
              "the receiver has to record the pages the earlier session took",
        );

        final settled = await a.engine.syncWithPeer(await a.peer(b));
        expect(settled.success, isTrue, reason: settled.summary);
        expect(
          settled.conversationsSent,
          0,
          reason: "nothing to send once the pair agrees",
        );
        expect(
          settled.conversationsReceived,
          0,
          reason: "nothing to fetch once the pair agrees",
        );
      }();
    });
  });

  test('a write during the session is not recorded as the peer\'s', () async {
    // The window is the push beat plus the whole blob pull, and a user types in
    // it. The apply reads its base inside its own transaction, so that row is
    // part of the post-merge snapshot — and an entry built from the snapshot
    // recorded it as peer-held. The next session then served the peer's copy
    // without it and deleted it here.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(
      root,
      midApplyWrite: (conversationId) async {
        await a.repository.putMessage(
          ChatMessage(
            id: 'conv-a-typed',
            conversationId: conversationId,
            role: 'user',
            content: 'typed while the session ran',
          ),
        );
      },
    );
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    await b.repository.putMessage(
      ChatMessage(
        id: 'conv-a-b',
        conversationId: 'conv-a',
        role: 'user',
        content: 'written on b',
      ),
    );

    // A is the receiver here (peerSends) and types while B's copy is fetched.
    final received = await a.engine.syncWithPeer(await a.peer(b));
    expect(received.success, isTrue, reason: received.summary);
    expect(
      await _messageIds(a, 'conv-a'),
      containsAll(<String>['conv-a-b', 'conv-a-typed']),
    );

    // The row is here and the entry never claimed it, so the next session
    // carries it instead of reading its absence from B's copy as a deletion.
    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _messageIds(a, 'conv-a'),
      contains('conv-a-typed'),
      reason: 'the peer never received it, so it is not a deletion here',
    );
    expect(
      await _messageIds(b, 'conv-a'),
      contains('conv-a-typed'),
      reason: 'and it travels, one round later',
    );
  });

  test('a write during a bothSend session is not recorded either', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(
      root,
      midApplyWrite: (conversationId) async {
        await a.repository.putMessage(
          ChatMessage(
            id: 'conv-a-typed',
            conversationId: conversationId,
            role: 'user',
            content: 'typed while the session ran',
          ),
        );
      },
    );
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    await a.repository.putMessage(
      ChatMessage(
        id: 'conv-a-aonly',
        conversationId: 'conv-a',
        role: 'user',
        content: 'written on a',
      ),
    );
    await b.repository.putMessage(
      ChatMessage(
        id: 'conv-a-bonly',
        conversationId: 'conv-a',
        role: 'user',
        content: 'written on b',
      ),
    );

    final both = await a.engine.syncWithPeer(await a.peer(b));
    expect(both.success, isTrue, reason: both.summary);

    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _messageIds(a, 'conv-a'),
      containsAll(<String>['conv-a-aonly', 'conv-a-typed']),
    );
    expect(
      await _messageIds(b, 'conv-a'),
      contains('conv-a-typed'),
      reason: 'the entry waited a round, then the next push carried it',
    );
  });

  test('a message deleted after a bothSend session goes on both sides', () async {
    // The responder's `bothSend` entry describes the payload the initiator
    // pushed — its own half is the fetch response, and nothing acknowledges a
    // response. It used to keep the *previous* agreement, so a row that arrived
    // in that push had no ledger clock: deleting it afterwards left it on the
    // responder, which then served it back.
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-p', contents: ['p0']);
    await a.engine.syncWithPeer(await a.peer(b)); // S1: the agreement

    await a.repository.putMessage(
      ChatMessage(
        id: 'conv-p-a',
        conversationId: 'conv-p',
        role: 'user',
        content: 'written on a',
      ),
    );
    await b.repository.putMessage(
      ChatMessage(
        id: 'conv-p-b',
        conversationId: 'conv-p',
        role: 'assistant',
        content: 'written on b',
      ),
    );
    final both = await a.engine.syncWithPeer(await a.peer(b)); // S2: bothSend
    expect(both.success, isTrue, reason: both.summary);
    expect(
      await _messageIds(b, 'conv-p'),
      containsAll(<String>['conv-p-a', 'conv-p-b']),
    );

    // The row that arrived in the push must be in the responder's ledger, or
    // the deletion below has no agreed clock to compare its absence against.
    final entry = (await b.store.loadCheckpoint(
      a.identity.deviceId,
    )).conversations['conv-p'];
    expect(entry?.rows.keys, contains('conv-p-a'));

    await a.repository.deleteMessage('conv-p-a');
    final next = await a.engine.syncWithPeer(await a.peer(b)); // S3: deletion
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _messageIds(b, 'conv-p'),
      isNot(contains('conv-p-a')),
      reason: 'the deletion reaches the responder',
    );

    final after = await a.engine.syncWithPeer(await a.peer(b)); // S4
    expect(after.success, isTrue, reason: after.summary);
    expect(
      await _messageIds(a, 'conv-p'),
      isNot(contains('conv-p-a')),
      reason: 'and does not come back',
    );
    expect(await _messageIds(b, 'conv-p'), isNot(contains('conv-p-a')));
  });

  test('a none heal does not record a row written during the session', () async {
    // The third writer of a checkpoint entry. A conversation this device holds
    // and the peer pulled leaves this side's entry at `prior` (a fetch response
    // is never acknowledged), so a later `none` session heals it — from a live
    // read, which includes a row written while that session ran. Recording it is
    // the same loss as the two send arms: the next session serves the peer's
    // copy without the row and deletes it here.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(
      root,
      midApplyWrite: (conversationId) async {
        await a.repository.putMessage(
          ChatMessage(
            id: 'conv-x-typed',
            conversationId: 'conv-x',
            role: 'user',
            content: 'typed while the session ran',
          ),
        );
      },
    );
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    await _seedConversation(a, id: 'conv-x', contents: ['x1']);
    final pulled = await b.engine.syncWithPeer(await b.peer(a));
    expect(pulled.success, isTrue, reason: pulled.summary);
    expect(await _messageIds(b, 'conv-x'), contains('conv-x-m0'));

    // A new conversation from B gives the next session something to apply, and
    // the write into conv-x lands while A heals it.
    await _seedConversation(b, id: 'conv-z', contents: ['z1']);
    final healed = await b.engine.syncWithPeer(await b.peer(a));
    expect(healed.success, isTrue, reason: healed.summary);
    expect(await _messageIds(a, 'conv-x'), contains('conv-x-typed'));
    expect(await _conversationIds(a), contains('conv-z'));

    // A initiates this one, because the deletion only happens to the side that
    // *fetches* a copy without the row: the responder serves its own.
    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _messageIds(a, 'conv-x'),
      contains('conv-x-typed'),
      reason: 'the heal never claimed it, so its absence is not a deletion',
    );
    expect(
      await _messageIds(b, 'conv-x'),
      contains('conv-x-typed'),
      reason: 'and it travels one round later',
    );
  });

  test('a rename during a heal is not recorded as the agreement', () async {
    // The heal's stamp vets message clocks. The entry's own clock is the
    // conversation row's, which a rename, a pin or a version selection moves on
    // its own — the digest never sees it. Recorded as the agreement, the entry
    // claims a write the peer never acknowledged.
    final a = _Side('a');
    final b = _Side('b');
    await b.start(
      root,
      midApplyWrite: (conversationId) async {
        await b.chatService.renameConversation(
          'conv-c',
          'renamed while healing',
        );
      },
    );
    await a.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    // B holds conv-c and serves it in a fetch, so B's own entry stays at prior.
    await _seedConversation(b, id: 'conv-c', contents: ['c1']);
    await b.chatService.reloadAfterExternalChange();
    final pulled = await a.engine.syncWithPeer(await a.peer(b));
    expect(pulled.success, isTrue, reason: pulled.summary);
    final agreement = (await a.store.loadCheckpoint(
      b.identity.deviceId,
    )).conversations['conv-c']!;

    // A gives the next session something B applies; the rename lands while B
    // heals conv-c from its live read.
    await _seedConversation(a, id: 'conv-z', contents: ['z1']);
    final healed = await a.engine.syncWithPeer(await a.peer(b));
    expect(healed.success, isTrue, reason: healed.summary);
    expect(
      (await b.repository.syncReadConversationRow('conv-c'))!['title'],
      'renamed while healing',
    );
    final entry = (await b.store.loadCheckpoint(
      a.identity.deviceId,
    )).conversations['conv-c'];
    expect(
      entry?.updatedAtUs,
      anyOf(isNull, agreement.updatedAtUs),
      reason:
          'a mid-session rename is not the agreed clock: the entry either '
          'inherits the agreement or waits a round',
    );

    // And the consequence the poisoned clock would have: A deletes conv-c, and
    // B's copy was renamed after the agreement, so the edit beats the delete.
    // (The announcement carries A's own honest clock, which is what blocks it
    // today — the entry above is the invariant, this is the behaviour.)
    await a.repository.deleteConversation('conv-c');
    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await b.repository.syncReadConversationRow('conv-c'),
      isNotNull,
      reason: 'the rename landed after the agreement: edit beats delete',
    );
  });

  test(
    'an edit during a bothSend session is not recorded as the agreement',
    () async {
      // The arm's guard compared ids, and an edit keeps the id: the snapshot
      // recorded the edit's clock as the agreement, and the peer's later
      // deletion of that row read "untouched here" and deleted the edit.
      final a = _Side('a');
      final b = _Side('b');
      await a.start(
        root,
        midApplyWrite: (conversationId) async {
          await a.repository.putMessage(
            ChatMessage(
              id: 'conv-c-m0',
              conversationId: 'conv-c',
              role: 'user',
              content: 'edited while syncing',
            ),
          );
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      await _seedConversation(a, id: 'conv-c', contents: ['c1']);
      await a.engine.syncWithPeer(await a.peer(b));

      // Both sides change conv-c, so the next session is bothSend; the edit of
      // m0 lands while A applies B's copy.
      await a.repository.putMessage(
        ChatMessage(
          id: 'conv-c-a1',
          conversationId: 'conv-c',
          role: 'assistant',
          content: 'written on a',
        ),
      );
      await b.repository.putMessage(
        ChatMessage(
          id: 'conv-c-b1',
          conversationId: 'conv-c',
          role: 'assistant',
          content: 'written on b',
        ),
      );
      final both = await a.engine.syncWithPeer(await a.peer(b));
      expect(both.success, isTrue, reason: both.summary);
      expect(
        await _messageContent(a, 'conv-c', 'conv-c-m0'),
        'edited while syncing',
      );

      // B deletes m0. A edited it after the last agreement, so the edit beats
      // the deletion: the row stays here and travels back.
      await b.repository.deleteMessage('conv-c-m0');
      final next = await a.engine.syncWithPeer(await a.peer(b));
      expect(next.success, isTrue, reason: next.summary);
      expect(
        await _messageContent(a, 'conv-c', 'conv-c-m0'),
        'edited while syncing',
        reason:
            'the entry never claimed the edit, so its absence is not a '
            'deletion',
      );
      expect(
        await _messageContent(b, 'conv-c', 'conv-c-m0'),
        'edited while syncing',
        reason: 'and the edit travels, one round later',
      );
    },
  );

  test('a heal is not blocked by a peer clock that runs ahead', () async {
    // The heal used to compare a message clock against this device's own
    // instant. A row written by a device whose clock runs ahead — the skew the
    // report names — or imported with a future timestamp is "newer than the
    // manifest" forever: the heal never writes an entry, the ledger stays
    // empty, and every later deletion in that conversation is undone. The
    // agreement is compared by value instead, and a clock that merely runs
    // ahead changes neither value.
    final (a, b) = await pair();
    final future = DateTime.now().add(const Duration(hours: 1)).toUtc();
    await b.repository.putMigrationBatch(
      conversations: [
        Conversation(
          id: 'conv-f',
          title: 'conv-f',
        ).copyWith(messageIds: ['conv-f-m0']),
      ],
      messages: [
        (
          message: ChatMessage(
            id: 'conv-f-m0',
            conversationId: 'conv-f',
            role: 'user',
            content: 'from the future',
            timestamp: future,
          ),
          messageOrder: 0,
        ),
      ],
      toolEventsByMessageId: const {},
      geminiSignaturesByMessageId: const {},
    );
    await b.chatService.reloadAfterExternalChange();

    // S1: A pulls it. B served it in a fetch response, so B's own entry stays
    // at prior — which is none.
    final pulled = await a.engine.syncWithPeer(await a.peer(b));
    expect(pulled.success, isTrue, reason: pulled.summary);
    expect(await _messageIds(a, 'conv-f'), contains('conv-f-m0'));

    // S2: both manifests agree, so the plan is `none` and the heal is the only
    // writer that can record what A now holds.
    final idle = await a.engine.syncWithPeer(await a.peer(b));
    expect(idle.success, isTrue, reason: idle.summary);
    final entry = (await b.store.loadCheckpoint(
      a.identity.deviceId,
    )).conversations['conv-f'];
    expect(
      entry,
      isNotNull,
      reason: 'the agreement, not this device\'s wall clock, decides',
    );

    // S3: A deletes that row. B's ledger knows it now, so the deletion lands
    // instead of coming back as a row B re-sends.
    await a.repository.deleteMessage('conv-f-m0');
    final next = await a.engine.syncWithPeer(await a.peer(b));
    expect(next.success, isTrue, reason: next.summary);
    expect(
      await _messageIds(b, 'conv-f'),
      isNot(contains('conv-f-m0')),
      reason: 'the deletion reaches B and stays',
    );
  });

  test('a peer deletion the peer deferred is retried, not undone', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _conversationIds(b), {'conv-a'});

    // B is generating, so its deletion of conv-a yields and must be retried.
    await _setStreaming(b, 'conv-a', streaming: true);
    await a.repository.deleteConversation('conv-a');
    final first = await a.engine.syncWithPeer(await a.peer(b));
    expect(first.success, isTrue, reason: first.summary);
    expect(
      await b.repository.syncReadConversationRow('conv-a'),
      isNotNull,
      reason: 'the peer could not delete yet',
    );
    expect(await a.repository.syncReadConversationRow('conv-a'), isNull);

    await _setStreaming(b, 'conv-a', streaming: false);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await b.repository.syncReadConversationRow('conv-a'), isNull);
    expect(
      await a.repository.syncReadConversationRow('conv-a'),
      isNull,
      reason: 'the peer retried the deletion; A must not re-adopt it',
    );
  });

  test(
    'a peer at this protocol is accepted and its session table travels on the batch',
    () async {
      final (a, b) = await pair();
      // The hello is the session's opening: a peer at this protocol is spoken
      // to, and the session-output table (v14) rides the batch that carries the
      // file faces — the hello itself carries none, so there is one reader of
      // the table and one place that sizes it.
      expect(
        await a.engine.handleHello(
          b.identity.deviceId,
          b.hello(),
          admission: a.gate(),
        ),
        isA<SyncHello>(),
        reason: 'a hello at this protocol is accepted',
      );
      final batch = SyncDeltaBatch(
        const <SyncSubtreePayload>[],
        sessionFiles: const {
          'conv-1': {
            'outputs/x.txt': WorkspaceFileStamp(size: 7, mtimeMs: 1000000),
          },
        },
      );
      final decoded = SyncDeltaBatch.decodeJson(batch.encodeJson());
      expect(
        decoded.sessionFiles['conv-1']?['outputs/x.txt']!.size,
        7,
        reason: 'the table survives the batch it is carried in',
      );
    },
  );

  test('the symmetric version gate refuses a newer peer', () async {
    // Initiator half: our own hello is accepted, their newer schema is not.
    final (a, newer) = await pair(newerSchema: true);
    final report = await a.engine.syncWithPeer(await a.peer(newer));
    expect(report.success, isFalse);
    expect(report.refusal, SyncRefusalReason.peerSchemaNewer);
  });

  test(
    'hello refuses an unknown protocol, a newer schema, an unpaired caller',
    () async {
      final (a, b) = await pair();

      final unknownProtocol = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(protocolVersion: kSyncProtocolVersion + 1),
        admission: a.gate(),
      );
      expect(unknownProtocol, isA<SyncHelloRefusal>());
      expect(
        (unknownProtocol as SyncHelloRefusal).reason,
        SyncRefusalReason.protocolUnknown,
      );

      // The shipped predecessor, not a made-up number: a 17 build carries
      // v1.3.11 routing fields but speaks HTTP `/sync/hello` and
      // `/sync/subtrees` instead of the v18 WebSocket session.
      final predecessor = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(protocolVersion: 17),
        admission: a.gate(),
      );
      expect(predecessor, isA<SyncHelloRefusal>());
      expect(
        (predecessor as SyncHelloRefusal).reason,
        SyncRefusalReason.protocolUnknown,
      );

      // v4 added the clock reading. An older build is refused rather than
      // synced quietly without the skew warning it cannot produce.
      final olderProtocol = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(protocolVersion: kSyncProtocolVersion - 1),
        admission: a.gate(),
      );
      expect(olderProtocol, isA<SyncHelloRefusal>());
      expect(
        (olderProtocol as SyncHelloRefusal).reason,
        SyncRefusalReason.protocolUnknown,
      );

      final newerSchema = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(schemaVersion: a.dataPlane.schemaVersion + 1),
        admission: a.gate(),
      );
      expect(newerSchema, isA<SyncHelloRefusal>());
      expect(
        (newerSchema as SyncHelloRefusal).reason,
        SyncRefusalReason.peerSchemaNewer,
      );

      final unpaired = await a.engine.handleHello(
        'nobody-in-the-peer-store',
        b.hello(deviceId: 'nobody-in-the-peer-store'),
        admission: a.gate(),
      );
      expect(unpaired, isA<SyncHelloRefusal>());
      expect(
        (unpaired as SyncHelloRefusal).reason,
        SyncRefusalReason.notPaired,
      );

      // A paired caller whose hello body names another paired device must not
      // build a session under that device's name: the secret authenticates
      // exactly one identity, and the substitution would serve the caller's
      // plan to the named peer's next fetch beat (and hold the single session
      // slot under a foreign name).
      final c = _Side('c');
      await c.start(root);
      sides.add(c);
      await pairSides(c, a);
      final mismatch = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(deviceId: c.identity.deviceId),
        admission: a.gate(),
      );
      expect(mismatch, isA<SyncHelloRefusal>());
      expect(
        (mismatch as SyncHelloRefusal).reason,
        SyncRefusalReason.identityMismatch,
      );

      // A same-schema paired caller is answered with a hello, not a refusal.
      final accepted = await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(),
        admission: a.gate(),
      );
      expect(accepted, isA<SyncHello>());
    },
  );

  test('a new device receives entities and synced preferences', () async {
    final (a, b) = await pair();
    await _setAssistants(a, [
      (id: 'assistant-1', name: 'Researcher'),
      (id: 'assistant-2', name: 'Editor'),
    ]);
    await a.businessPreferences.setString('user_name', 'Alice');
    await a.businessPreferences.setString('theme_mode_v1', 'dark');
    // Device-local: the new device must keep its own value.
    await b.businessPreferences.setString('current_assistant_id_v1', 'b-only');

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(report.entityRows, 2);
    expect(report.preferenceRows, greaterThanOrEqualTo(2));

    expect(await _assistantsOf(b), await _assistantsOf(a));
    expect((await _assistantsOf(b)).keys, {'assistant-1', 'assistant-2'});

    // The in-memory view the providers read was refreshed by the apply, so the
    // synced values are visible without a restart.
    expect(b.businessPreferences.getString('user_name'), 'Alice');
    expect(b.businessPreferences.getString('theme_mode_v1'), 'dark');
    expect(
      b.businessPreferences.getString('current_assistant_id_v1'),
      'b-only',
      reason: 'session-position keys are device-local by the new-device test',
    );

    // Nothing left to move.
    final second = await a.engine.syncWithPeer(await a.peer(b));
    expect(second.success, isTrue, reason: second.summary);
    expect(second.entityRows, 0);
    expect(second.preferenceRows, 0);
  });

  test(
    'a key an older peer cannot accept is re-sent, never read as a deletion',
    () async {
      // The window every user has after one device updates: the newer build
      // advertises the organization keys (#1062), the older one neither
      // advertises them nor stores them, and its acknowledgement says nothing
      // about the refusal — it reports deferrals, never per-key rejections.
      const key = 'provider_group_map_v1';
      const value = '{"p1":"group-1"}';
      final a = _Side('a', withRecycle: true);
      final b = _Side('b');
      await a.start(root);
      await b.start(root, legacyPeerKeys: {key});
      sides.addAll([a, b]);
      await pairSides(a, b);
      final bin = a.recycle!;

      await a.businessPreferences.setString(key, value);

      // Session 1: sent, and dropped on the older build's apply.
      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      expect(
        b.businessPreferences.getString(key),
        isNull,
        reason: 'the older build drops a key it does not sync, and still acks',
      );

      // Session 2: the row was never confirmed, so it is offered again. This is
      // the session that used to delete it from this device.
      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      expect(
        second.preferenceRows,
        greaterThanOrEqualTo(1),
        reason: 'an unconfirmed row is re-offended, not withdrawn',
      );
      expect(
        a.businessPreferences.getString(key),
        value,
        reason: 'the peer never took the row, so its absence is not a deletion',
      );
      expect(
        (await a.store.loadCheckpoint(b.identity.deviceId)).preferences,
        isNot(contains(key)),
        reason:
            'no agreement is recorded for a row the peer does not advertise',
      );
      await bin.settle();
      expect(
        (await bin.list()).where(
          (entry) => entry.type == RecycleEntryType.preference,
        ),
        isEmpty,
        reason: 'nothing was deleted on this device',
      );

      // The peer updates. Its next hello advertises the key it now stores, the
      // plan becomes `none`, and the agreement is recorded from there on.
      (b.dataPlane as _LegacyPeerPlane).hides.clear();
      final third = await a.engine.syncWithPeer(await a.peer(b));
      expect(third.success, isTrue, reason: third.summary);
      expect(b.businessPreferences.getString(key), value);

      final fourth = await a.engine.syncWithPeer(await a.peer(b));
      expect(fourth.success, isTrue, reason: fourth.summary);
      expect(fourth.preferenceRows, 0);
      expect(
        (await a.store.loadCheckpoint(b.identity.deviceId)).preferences,
        contains(key),
        reason: 'the peer advertises it, so this is state both sides hold',
      );
    },
  );

  test(
    'a workspace record reaches the peer and a linked folder never leaves',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'managed-1', kind: 'managed');
      await _putWorkspace(
        a,
        id: 'linked-1',
        kind: 'linked',
        hostPath: '/home/me/notes',
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(report.entityRows, 1);

      // Managed travels with its ordering; the linked folder's row is not merely
      // un-sent — the peer never learns the id exists.
      expect(await _workspaceIds(b), ['managed-1']);
      expect(
        (await a.businessRepository.readEntities(
          BusinessEntityKind.workspace,
        )).map((row) => row.id),
        ['managed-1', 'linked-1'],
        reason: 'the sending device keeps its own folder',
      );

      // Nothing left to move, and in particular no id churn around the linked
      // row: a manifest that announced it would make the peer ask for, or delete,
      // a folder this device never offered.
      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      expect(second.entityRows, 0);
      expect(await _workspaceIds(b), ['managed-1']);
    },
  );

  test('a linked folder is untouched by every session, on both sides', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'a-managed', kind: 'managed');
    await _putWorkspace(
      b,
      id: 'b-linked',
      kind: 'linked',
      hostPath: '/home/b/notes',
    );

    // Both directions, so neither side's silence can be mistaken for a delete.
    await a.engine.syncWithPeer(await a.peer(b));
    final back = await b.engine.syncWithPeer(await b.peer(a));
    expect(back.success, isTrue, reason: back.summary);

    expect(await _workspaceIds(a), contains('a-managed'));
    expect(await _workspaceIds(b), containsAll(['a-managed', 'b-linked']));
    expect(
      await _workspaceIds(a),
      isNot(contains('b-linked')),
      reason:
          'the other device\'s linked folder is not this device\'s business',
    );
  });

  test(
    'a managed workspace deleted on one device disappears on the peer',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'managed-1', kind: 'managed');
      await _putWorkspace(
        a,
        id: 'linked-1',
        kind: 'linked',
        hostPath: '/home/me/notes',
      );
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await _workspaceIds(b), ['managed-1']);

      await ExtensionEntityStore(a.database).delete('workspace', 'managed-1');
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      expect(await _workspaceIds(b), isEmpty);
      expect(await _workspaceIds(a), [
        'linked-1',
      ], reason: 'the device that deleted keeps the folder sync never carried');
    },
  );

  test('a workspace renamed on one device follows on the peer', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'managed-1', kind: 'managed');
    await a.engine.syncWithPeer(await a.peer(b));

    // b renames it through the store, the way the workspace provider does.
    final store = ExtensionEntityStore(b.database);
    final payload = (await store.get('workspace', 'managed-1'))!.payload;
    payload['name'] = 'Renamed on B';
    await store.upsert('workspace', 'managed-1', payload, sortOrder: 0);

    final report = await b.engine.syncWithPeer(await b.peer(a));
    expect(report.success, isTrue, reason: report.summary);

    final onA = (await a.businessRepository.readEntities(
      BusinessEntityKind.workspace,
    )).single;
    expect(jsonDecode(onA.payload)['name'], 'Renamed on B');
  });

  // ---- workspace content (slice 18) ----

  test('a workspace folder follows its record, and only what changed', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'src/a.dart', 'aaa', mtimeMs: 1000000);
    await a.putWorkspaceFile('w1', 'notes/todo.md', '# todo', mtimeMs: 1000000);
    // Neither of these rides: one is a VCS store, the other a dependency tree.
    await a.putWorkspaceFile('w1', '.git/config', 'repo', mtimeMs: 1000000);
    await a.putWorkspaceFile(
      'w1',
      'node_modules/pkg/index.js',
      'x',
      mtimeMs: 1000000,
    );

    final first = await a.engine.syncWithPeer(await a.peer(b));
    expect(first.success, isTrue, reason: first.summary);
    expect(await b.workspaceFileContent('w1', 'src/a.dart'), 'aaa');
    expect(await b.workspaceFileContent('w1', 'notes/todo.md'), '# todo');
    expect(await b.workspaceFileContent('w1', '.git/config'), isNull);
    expect(
      await b.workspaceFileContent('w1', 'node_modules/pkg/index.js'),
      isNull,
    );
    // The *receiver* is the side that fetches, so the files it landed are on
    // its own report, not on the initiator's.
    expect((await b.peer(a)).lastReport?.workspaceFiles, 2);
    expect(first.workspaceFiles, 0, reason: 'the initiator fetched nothing');

    // Nothing changed, so nothing moves: this is the ledger's whole job.
    final second = await a.engine.syncWithPeer(await a.peer(b));
    expect(second.success, isTrue, reason: second.summary);
    expect(second.workspaceFiles, 0);
    expect((await b.peer(a)).lastReport?.workspaceFiles, 0);

    // One edit carries one file — and B drives this round, so the fetch runs
    // the other way: the responder's push beat is not the only direction that
    // has to work.
    await b.putWorkspaceFile('w1', 'src/a.dart', 'aaaa', mtimeMs: 2000000);
    final third = await b.engine.syncWithPeer(await b.peer(a));
    expect(third.success, isTrue, reason: third.summary);
    expect(await a.workspaceFileContent('w1', 'src/a.dart'), 'aaaa');
    // The side that *fetches* is the one that counts, and here that is the
    // responder: its push-beat pull is what moved these bytes.
    expect((await a.peer(b)).lastReport?.workspaceFiles, 1);
    expect(third.workspaceFiles, 0, reason: 'the initiator fetched nothing');
  });

  test('a workspace only the responder holds lands in the same session', () async {
    final (a, b) = await pair();
    // Created on the *responder*: the record reaches the initiator inside the
    // fetch response, so the initiator's planning walk has to run after its own
    // business apply. Planning from the pre-push walk — which cannot contain a
    // workspace that did not exist when it ran — made this direction wait a
    // whole session, while the other direction transferred immediately.
    await _putWorkspace(b, id: 'w1', kind: 'managed');
    await b.putWorkspaceFile('w1', 'src/a.dart', 'aaa', mtimeMs: 1000000);

    final report = await a.engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue, reason: report.summary);
    expect(await _workspaceIds(a), ['w1']);
    expect(
      await a.workspaceFileContent('w1', 'src/a.dart'),
      'aaa',
      reason: 'the initiator fetched the folder the record just made its own',
    );
    expect(report.workspaceFiles, 1);

    // And it settles: the next session moves nothing.
    final settled = await a.engine.syncWithPeer(await a.peer(b));
    expect(settled.success, isTrue, reason: settled.summary);
    expect(settled.workspaceFiles, 0);
  });

  test(
    'both devices edited one file: the newer version wins on both',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'shared.txt', 'base', mtimeMs: 1000000);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await b.workspaceFileContent('w1', 'shared.txt'), 'base');

      await a.putWorkspaceFile('w1', 'shared.txt', 'from a', mtimeMs: 2000000);
      await b.putWorkspaceFile(
        'w1',
        'shared.txt',
        'from b!!',
        mtimeMs: 3000000,
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await a.workspaceFileContent('w1', 'shared.txt'), 'from b!!');
      expect(await b.workspaceFileContent('w1', 'shared.txt'), 'from b!!');
      expect(report.workspaceFiles, 1);
      expect(
        report.workspaceConflicts,
        1,
        reason: 'the local edit that lost is named, never silent',
      );

      // And it settles: the session after a conflict moves nothing, on either
      // side. The winner's ledger entry was never advanced, so this is what
      // proves the plan reads two identical stamps as agreement.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(settled.workspaceFiles, 0);
      expect(settled.workspaceConflicts, 0);
      expect((await b.peer(a)).lastReport?.workspaceFiles, 0);
    },
  );

  test(
    'a file deleted on one device goes on the other, unless edited',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'gone.txt', 'x', mtimeMs: 1000000);
      await a.putWorkspaceFile('w1', 'kept.txt', 'y', mtimeMs: 1000000);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await b.workspaceFileContent('w1', 'gone.txt'), 'x');

      // One is deleted and the other edited *after* the peer last saw it: the
      // deletion stands, the edit beats the deletion.
      await a.removeWorkspaceFile('w1', 'gone.txt');
      await b.putWorkspaceFile(
        'w1',
        'kept.txt',
        'edited on b',
        mtimeMs: 2000000,
      );

      final report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isTrue, reason: report.summary);
      expect(await b.workspaceFileContent('w1', 'gone.txt'), isNull);
      expect(report.workspaceFilesRemoved, 1);
      expect(await a.workspaceFileContent('w1', 'kept.txt'), 'edited on b');
      expect(await a.workspaceFileContent('w1', 'gone.txt'), isNull);

      // Both directions settle afterwards.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.workspaceFiles, 0);
      expect(settled.workspaceFilesRemoved, 0);
    },
  );

  test('a file deleted here and edited there comes back', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'shared.txt', 'base', mtimeMs: 1000000);
    await a.engine.syncWithPeer(await a.peer(b));

    await a.removeWorkspaceFile('w1', 'shared.txt');
    await b.putWorkspaceFile(
      'w1',
      'shared.txt',
      'still here',
      mtimeMs: 2000000,
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(
      await a.workspaceFileContent('w1', 'shared.txt'),
      'still here',
      reason: 'an edit beats a deletion, so the file is fetched back',
    );
    expect(await b.workspaceFileContent('w1', 'shared.txt'), 'still here');
  });

  test(
    'a workspace over the caps keeps its record and moves no files',
    () async {
      final a = _Side('a', workspaceMaxFiles: 2);
      final b = _Side('b', workspaceMaxFiles: 2);
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'a.txt', 'a', mtimeMs: 1000000);
      await a.putWorkspaceFile('w1', 'b.txt', 'b', mtimeMs: 1000000);
      await a.putWorkspaceFile('w1', 'c.txt', 'c', mtimeMs: 1000000);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      expect(await _workspaceIds(b), [
        'w1',
      ], reason: 'the record is not the content: it always travels');
      for (final name in ['a.txt', 'b.txt', 'c.txt']) {
        expect(await b.workspaceFileContent('w1', name), isNull, reason: name);
      }
      expect(
        report.workspacesOmitted,
        1,
        reason:
            'the side that could not share its folder says so on its report',
      );
    },
  );

  test('the switch stops the files, never the record', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);
    await a.workspaceContent.setEnabled('w1', false);

    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _workspaceIds(b), ['w1']);
    expect(
      await b.workspaceFileContent('w1', 'a.txt'),
      isNull,
      reason: 'this device is not sharing the folder',
    );

    // And the device that turned it off deletes nothing either: the peer's
    // silence about a workspace it was never offered is not a deletion.
    await a.workspaceContent.setEnabled('w1', true);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await a.workspaceFileContent('w1', 'a.txt'), 'aa');
    expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');
  });

  test('a peer that is not sharing a workspace changes nothing here', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');

    // B stops sharing it. A must not read that as "B deleted every file".
    await b.workspaceContent.setEnabled('w1', false);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(report.workspaceFilesRemoved, 0);
    expect(await a.workspaceFileContent('w1', 'a.txt'), 'aa');
    expect(
      await b.workspaceFileContent('w1', 'a.txt'),
      'aa',
      reason: 'turning the switch off stops transfers, it does not wipe',
    );
  });

  test('a linked folder\'s files never move', () async {
    final (a, b) = await pair();
    final host = Directory('${a.dir.path}/host-notes');
    await host.create(recursive: true);
    await File('${host.path}/note.md').writeAsString('mine', flush: true);
    await _putWorkspace(a, id: 'linked-1', kind: 'linked', hostPath: host.path);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    expect(await _workspaceIds(a), ['linked-1']);
    expect(await _workspaceIds(b), isEmpty);
    expect(
      Directory(b.workspaceRoot('linked-1').path).existsSync(),
      isFalse,
      reason: 'the peer never learns the folder exists',
    );
  });

  test(
    'the managed workspace deleted by sync takes its folder with it',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');

      await ExtensionEntityStore(a.database).delete('workspace', 'w1');
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      expect(await _workspaceIds(b), isEmpty);
      expect(
        Directory(b.workspaceRoot('w1').path).existsSync(),
        isFalse,
        reason: 'a row-less folder is invisible in the app and visible on disk',
      );
    },
  );

  test('the switch keeps the folder a peer-driven deletion would take', () async {
    // What "off" promises, at the one moment the promise is expensive: the peer
    // deletes the workspace, so the row here goes with it — and the folder, which
    // is this device's own, stays. Deleting it would make the switch mean
    // "protected from transfers, removed when the peer tidies up".
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');
    await b.workspaceContent.setEnabled('w1', false);

    await ExtensionEntityStore(a.database).delete('workspace', 'w1');
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    expect(
      await _workspaceIds(b),
      isEmpty,
      reason: 'the row still follows the peer: the switch governs files only',
    );
    expect(
      await b.workspaceFileContent('w1', 'a.txt'),
      'aa',
      reason: 'the switch protected the folder from the deletion',
    );
    expect(
      (await b.peer(a)).lastReport?.workspaceFoldersKept,
      1,
      reason: 'and the session says so, so the protection is never silent',
    );
    expect(
      report.workspaceFoldersKept,
      0,
      reason: 'this device deleted nothing, so it kept nothing',
    );
  });

  test('an advertisement does not outlive the session that made it', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');

    // The initiator's table was published for the responder's reverse pulls
    // *inside* that round; with the round over it promises nothing.
    expect(
      await a.workspaceContent.serve(
        peerDeviceId: b.identity.deviceId,
        rootId: 'w1',
        relPath: 'a.txt',
      ),
      isNull,
      reason: 'the round that advertised this file is over',
    );

    // The responder's table was published at the fetch beat, because the
    // initiator pulls the files it was told about *after* that response: it has
    // to outlive the beat, and it is dropped at the next hello instead — a table
    // cleared when the response was written would 404 the pull it exists for.
    expect(
      await b.workspaceContent.serve(
        peerDeviceId: a.identity.deviceId,
        rootId: 'w1',
        relPath: 'a.txt',
      ),
      isNotNull,
      reason: 'the responder serves the pulls its own response invited',
    );
    expect(
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.gate(),
      ),
      isA<SyncHello>(),
    );
    expect(
      await b.workspaceContent.serve(
        peerDeviceId: a.identity.deviceId,
        rootId: 'w1',
        relPath: 'a.txt',
      ),
      isNull,
      reason: 'a new session does not inherit the old advertisement',
    );
  });

  test('a fetch beat without a push is refused and writes nothing', () async {
    final (a, b) = await pair();
    // B answers A's hello and then asks for its fetch beat without ever pushing:
    // the shape a mismatched or broken peer produces, and the one that used to be
    // answered from a session whose workspace ledger did not exist yet.
    expect(
      await a.engine.handleHello(
        b.identity.deviceId,
        b.hello(),
        admission: a.gate(),
      ),
      isA<SyncHello>(),
    );

    await expectLater(
      a.engine.handleFetchSubtrees(
        b.identity.deviceId,
        const SyncFetchRequest(),
        admission: a.gate(),
      ),
      throwsA(isA<SyncRequestRefusal>()),
    );
    expect(
      File(
        '${a.store.root.path}${Platform.pathSeparator}checkpoints'
        '${Platform.pathSeparator}${b.identity.deviceId}.json.gz',
      ).existsSync(),
      isFalse,
      reason: 'a refused beat writes no checkpoint at all',
    );
  });

  test('the fetch beat persists the ledger the push produced', () async {
    final (a, b) = await pair();
    await _putWorkspace(a, id: 'w1', kind: 'managed');
    await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);

    // A pushes and B — the side that pulls — records what both now hold. Losing
    // that record is not cosmetic: an empty ledger reads as "we never agreed",
    // so the next session re-transfers the file, and a file this device deleted
    // reads as one the peer never had.
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final ledger = (await b.store.loadCheckpoint(
      a.identity.deviceId,
    )).workspaceFiles;
    expect(ledger.keys, ['w1']);
    final agreed = ledger['w1']!['a.txt'];
    expect(agreed, isNotNull);
    expect(agreed!.mine.size, 2, reason: 'the bytes B landed');
    expect(agreed.peer.size, 2, reason: 'the version A advertised');
  });

  test(
    'a peer that cannot be dialled back has its file pushed to the responder',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile(
        'w1',
        'index.html',
        '<p>hi</p>',
        mtimeMs: 1000000,
      );
      // B's stored address for A answers nothing — the shape of a peer whose
      // tailcat keys were reset, or of a tunnel that is up only in the
      // direction A opened. That is the whole reason the push fallback exists:
      // A reaches B, B cannot reach A, so the only direction a file can travel
      // in is the one A opened. Without it the file simply never moved, while
      // both reports called the session a success.
      await _repointToDead(await b.peer(a), b);

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      expect(
        await b.workspaceFileContent('w1', 'index.html'),
        '<p>hi</p>',
        reason: 'the side that holds the file is the side that can deliver it',
      );
      expect(
        report.summary,
        contains('workspace files pushed 1'),
        reason: 'A is the side that pushed it',
      );
      expect(report.workspaceFiles, 1);
      // B recorded a miss when its own fetch failed, and the push repaired it:
      // one card cannot say the file arrived and that it is missing.
      final responder = (await b.peer(a)).lastReport!;
      expect(responder.workspaceFiles, 1);
      expect(responder.workspaceFilesMissing, 0);

      // The ledger advanced on the side that landed the file. This is the whole
      // reason the fetch beat finalises it: an entry the lander did not write
      // would ask for the same file again, for the life of the pairing.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(settled.workspaceFiles, 0);
      expect(settled.summary, isNot(contains('workspace files pushed')));
      expect((await b.peer(a)).lastReport?.workspaceFiles, 0);
    },
  );

  test(
    'a reachable pair fetches its files, and never has them pushed',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');
      // B pulled it over the connection A opened. The push is a fallback, and a
      // pair whose tunnel works must never start shipping every file a second
      // time.
      expect(report.summary, isNot(contains('workspace files pushed')));
      final responder = (await b.peer(a)).lastReport!;
      expect(responder.workspaceFiles, 1);
      expect(responder.workspaceFilesMissing, 0);
    },
  );

  test(
    'a file the peer spells differently by case converges in one round',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(b, id: 'w1', kind: 'managed');
      // B holds the file under its real name on this disk.
      await b.putWorkspaceFile('w1', 'bank/c001.md', 'mine', mtimeMs: 1000000);
      const advertised = WorkspaceFileStamp(size: 6, mtimeMs: 2000000);

      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          a.hello(),
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );
      // A's own walk cannot produce a case variant on Windows — the filesystem is
      // one file there — so the peer's table is injected, which is exactly the
      // wire shape a case-sensitive peer sends: the same file under the other
      // spelling. Before #1161 this planned two files, B's fetch landed under
      // `bank/C001.md` beside the real one (or the guard refused it every round).
      final ack = await b.engine.handleApplySubtrees(
        a.identity.deviceId,
        const SyncDeltaBatch(
          <SyncSubtreePayload>[],
          workspaceFiles: {
            'w1': {'bank/C001.md': advertised},
          },
        ),
        admission: b.gate(),
      );
      expect(
        ack.fileRequests.single.relPath,
        'bank/C001.md',
        reason: 'the ask names the peer\'s real file, not the folded key',
      );
      expect(
        ack.fileRequests.single.stamp,
        advertised,
        reason: 'the version asked for is the version advertised',
      );

      // B has no way back to A in this harness, so the fetch cannot happen: the
      // push is the one direction the bytes can travel, exactly as for a peer
      // whose tunnel is up only from the other side.
      expect(
        await b.engine.handlePutFile(
          a.identity.deviceId,
          SyncFileRootKind.workspace,
          'w1',
          'bank/C001.md',
          size: 6,
          body: Stream.value(utf8.encode('theirs')),
          admission: b.gate(),
        ),
        isTrue,
        reason: 'the requested version is the one the push is allowed to write',
      );

      expect(await b.workspaceFileContent('w1', 'bank/c001.md'), 'theirs');
      expect(
        Directory('${b.workspaceRoot('w1').path}${Platform.pathSeparator}bank')
            .listSync()
            .map((entity) => entity.path.split(Platform.pathSeparator).last),
        ['c001.md'],
        reason:
            'the file keeps the name it had: the landing is not a case-only '
            'rename, and no second file appears beside it',
      );
      // The responder writes its report (and finalises the ledger) at its fetch
      // beat; without that terminal beat there is no report to read, and the
      // landing above is already complete either way.
      await b.engine.handleFetchSubtrees(
        a.identity.deviceId,
        const SyncFetchRequest(),
        admission: b.gate(),
      );
      final responder = (await b.peer(a)).lastReport!;
      expect(responder.workspaceFiles, 1);
      expect(responder.workspaceFilesMissing, 0);
    },
  );

  test(
    'a case-variant push is judged against the stored baseline, not mtime',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(b, id: 'w1', kind: 'managed');
      // B's copy is *newer* than the version A advertises. The checkpoint says
      // the two sides last agreed on exactly B's bytes, so the peer's change is
      // the one to adopt — but only if the landing guard can find that entry.
      // The checkpoint is keyed canonically and the push is spelled the peer's
      // way; a raw lookup misses, the guard falls back to mtime, and the newer
      // local copy rejects a landing the plan asked for.
      await b.putWorkspaceFile('w1', 'c001.md', 'local', mtimeMs: 3000000);
      final walked = await b.workspaceContent.snapshots();
      final mine = walked.single.index.files['c001.md']!;
      const baselinePeer = WorkspaceFileStamp(size: 4, mtimeMs: 1000000);
      const advertised = WorkspaceFileStamp(size: 6, mtimeMs: 2000000);
      // What this build writes: one entry, under the canonical identity.
      await b.store.saveCheckpoint(
        a.identity.deviceId,
        SyncCheckpoint(
          const {},
          workspaceFiles: {
            'w1': {'c001.md': SyncAgreedFile(mine, baselinePeer)},
          },
        ),
      );

      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          a.hello(),
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );
      final ack = await b.engine.handleApplySubtrees(
        a.identity.deviceId,
        const SyncDeltaBatch(
          <SyncSubtreePayload>[],
          workspaceFiles: {
            'w1': {'C001.md': advertised},
          },
        ),
        admission: b.gate(),
      );
      expect(
        ack.fileRequests.single.relPath,
        'C001.md',
        reason: 'the ask names the peer\'s real file',
      );

      expect(
        await b.engine.handlePutFile(
          a.identity.deviceId,
          SyncFileRootKind.workspace,
          'w1',
          'C001.md',
          size: 6,
          body: Stream.value(utf8.encode('theirs')),
          admission: b.gate(),
        ),
        isTrue,
        reason:
            'the stored pair says the peer changed the file; an mtime-only '
            'comparison would refuse the landing',
      );
      expect(await b.workspaceFileContent('w1', 'c001.md'), 'theirs');
      expect(
        Directory('${b.workspaceRoot('w1').path}${Platform.pathSeparator}')
            .listSync()
            .map((entity) => entity.path.split(Platform.pathSeparator).last),
        ['c001.md'],
        reason: 'the landing keeps the name the file already had',
      );
    },
  );

  test(
    'a pushed file is written only for the version the session asked for',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(b, id: 'w1', kind: 'managed');
      const stamp = WorkspaceFileStamp(size: 2, mtimeMs: 1000000);

      // A's engine published no file table: this push is driven by hand, so no
      // session of A's advertised anything to fetch. B therefore plans the file
      // from the table the push carries, cannot fetch it, and asks for it — the
      // request set that authorizes the write, built from what the caller
      // advertised.
      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          a.hello(),
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );
      final ack = await b.engine.handleApplySubtrees(
        a.identity.deviceId,
        const SyncDeltaBatch(
          <SyncSubtreePayload>[],
          workspaceFiles: {
            'w1': {'a.txt': stamp},
          },
        ),
        admission: b.gate(),
      );
      expect(ack.fileRequests, hasLength(1));
      expect(ack.fileRequests.single.rootId, 'w1');
      expect(ack.fileRequests.single.relPath, 'a.txt');
      expect(ack.fileRequests.single.stamp, stamp);

      Future<bool> push(String relPath, int size, String body) =>
          b.engine.handlePutFile(
            a.identity.deviceId,
            SyncFileRootKind.workspace,
            'w1',
            relPath,
            size: size,
            body: Stream.value(utf8.encode(body)),
            admission: b.gate(),
          );

      // A pair nobody asked for: refused, and nothing reaches the disk. This is the
      // route's whole authorization story — the request set is built from the table
      // the caller advertised, so a crafted path cannot be written.
      expect(await push('other.txt', 2, 'zz'), isFalse);
      expect(await b.workspaceFileContent('w1', 'other.txt'), isNull);
      // A file that *was* asked for, as a different version than the one whose
      // stamp was agreed: refused too, and still nothing on disk.
      expect(await push('a.txt', 3, 'aaa'), isFalse);
      expect(await b.workspaceFileContent('w1', 'a.txt'), isNull);

      // The commit point: the requested version, delivered under a gate whose
      // budget is gone. The body arrives and is staged; the rename into the
      // workspace must not happen, and the request set must stay intact.
      Object? cancelled;
      try {
        await b.engine.handlePutFile(
          a.identity.deviceId,
          SyncFileRootKind.workspace,
          'w1',
          'a.txt',
          size: 2,
          body: Stream.value(utf8.encode('aa')),
          admission: b.spentGate(),
        );
      } catch (error) {
        cancelled = error;
      }
      expect(cancelled, isA<SyncAdmissionLost>());
      expect(
        await b.workspaceFileContent('w1', 'a.txt'),
        isNull,
        reason: 'a cancelled put lands nothing',
      );

      expect(await push('a.txt', 2, 'aa'), isTrue);
      expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');
      // Delivered once: the pair left the request set, so a replayed body is not a
      // second write.
      expect(await push('a.txt', 2, 'aa'), isFalse);

      await b.engine.handleFetchSubtrees(
        a.identity.deviceId,
        const SyncFetchRequest(),
        admission: b.gate(),
      );
      final ledger = (await b.store.loadCheckpoint(
        a.identity.deviceId,
      )).workspaceFiles;
      expect(
        ledger['w1']?['a.txt']?.mine.size,
        2,
        reason: 'the bytes B landed',
      );
      expect(
        ledger['w1']?['a.txt']?.peer.size,
        2,
        reason: 'the version asked for',
      );
      final responder = (await b.peer(a)).lastReport!;
      expect(responder.workspaceFiles, 1);
      expect(responder.workspaceFilesMissing, 0);
    },
  );

  test(
    'a put in flight is a beat: an idle sweep cannot kill the session',
    () async {
      var clock = DateTime(2026, 1, 1, 12);
      final a = _Side('a');
      final b = _Side('b', now: () => clock);
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      await _putWorkspace(b, id: 'w1', kind: 'managed');
      const stamp = WorkspaceFileStamp(size: 2, mtimeMs: 1000000);

      // B plans two files it cannot fetch — A published no file table, because
      // this push is driven by hand — so the push beat asks for both. That
      // request set authorizes the writes the upload phase is about to spend.
      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          a.hello(),
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );
      final ack = await b.engine.handleApplySubtrees(
        a.identity.deviceId,
        const SyncDeltaBatch(
          <SyncSubtreePayload>[],
          workspaceFiles: {
            'w1': {'a.txt': stamp, 'b.txt': stamp},
          },
        ),
        admission: b.gate(),
      );
      expect(ack.fileRequests, hasLength(2));

      // The first file's body is still arriving when more than the idle window
      // passes and this device runs one of its own rounds. A put that is merely
      // traffic is invisible to that sweep: it dropped the session mid-upload,
      // the second file had no session to land on, and the fetch beat that
      // finalises the ledger failed with `sessionMissing`.
      final body = StreamController<List<int>>();
      final firstPut = b.engine.handlePutFile(
        a.identity.deviceId,
        SyncFileRootKind.workspace,
        'w1',
        'a.txt',
        size: 2,
        body: body.stream,
        admission: b.gate(),
      );
      clock = clock.add(const Duration(minutes: 3));
      // The cheapest way one of this device's rounds touches the sweeper: a hello
      // from a device it is not paired with is refused, but only after the sweep
      // at its top.
      expect(
        await b.engine.handleHello('f' * 64, a.hello(), admission: b.gate()),
        isA<SyncHelloRefusal>(),
        reason: 'only here to run the sweep, not to open a session',
      );

      body.add(utf8.encode('aa'));
      await body.close();
      expect(await firstPut, isTrue, reason: 'the body was never refused');

      // Same session, so the second file still has its authorization and the
      // fetch beat can finalise the ledger.
      expect(
        await b.engine.handlePutFile(
          a.identity.deviceId,
          SyncFileRootKind.workspace,
          'w1',
          'b.txt',
          size: 2,
          body: Stream.value(utf8.encode('bb')),
          admission: b.gate(),
        ),
        isTrue,
        reason: 'the sweep may not take the request set out of a live upload',
      );
      await expectLater(
        b.engine.handleFetchSubtrees(
          a.identity.deviceId,
          const SyncFetchRequest(),
          admission: b.gate(),
        ),
        completes,
        reason: 'the session the upload ran inside is still there to finalise',
      );
      expect(await b.workspaceFileContent('w1', 'a.txt'), 'aa');
      expect(await b.workspaceFileContent('w1', 'b.txt'), 'bb');
    },
  );

  // ---- conversation outputs (#1160) ----

  group('conversation outputs', () {
    test('a peer’s outputs reach this device, and settle', () async {
      final (a, b) = await pair();
      await _seedConversation(b, id: 'conv-1', contents: ['hi']);
      await b.putSessionOutput('conv-1', 'x.txt', 'made', mtimeMs: 1000000);

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      expect(
        await a.sessionOutputContent('conv-1', 'x.txt'),
        'made',
        reason: 'the file arrives under sessions/<fileSessionId>/outputs',
      );
      expect(report.sessionFiles, 1);
      expect(report.summary, contains('session files 1'));

      // The ledger advanced on the side that landed the file, so the next round
      // is a `none`: no re-offer and no second transfer.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(settled.sessionFiles, 0);
      expect(settled.summary, isNot(contains('session files')));
      final ledger = (await a.store.loadCheckpoint(
        b.identity.deviceId,
      )).sessionFiles;
      expect(ledger.keys, ['conv-1']);
      expect(ledger['conv-1']!['x.txt']!.mine.size, 4);
      expect(ledger['conv-1']!['x.txt']!.peer.size, 4);
    });

    test('a file the peer deleted is deleted here once both agreed', () async {
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-1', contents: ['hi']);
      await a.putSessionOutput('conv-1', 'x.txt', 'made', mtimeMs: 1000000);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await b.sessionOutputContent('conv-1', 'x.txt'), 'made');

      // A settling round is what puts the agreement on *both* ledgers: the
      // sender never advances its own entry, and without that entry a root the
      // user empties would vanish from the table instead of being reported
      // empty — which the peer reads as "no opinion" and never deletes from.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.sessionFiles, 0, reason: settled.summary);

      await a.removeSessionOutput('conv-1', 'x.txt');
      final report = await b.engine.syncWithPeer(await b.peer(a));

      expect(report.success, isTrue, reason: report.summary);
      expect(
        await b.sessionOutputContent('conv-1', 'x.txt'),
        isNull,
        reason: 'the empty table plus the agreed ledger is a deletion',
      );
      expect(await a.sessionOutputContent('conv-1', 'x.txt'), isNull);
      expect(report.sessionFilesMissing, 0);
    });

    test(
      'both devices edited one output: the newer version wins on both',
      () async {
        final a = _Side('a', withRecycle: true);
        final b = _Side('b');
        await a.start(root);
        await b.start(root);
        sides.addAll([a, b]);
        await pairSides(a, b);

        await _seedConversation(a, id: 'conv-1', contents: ['hi']);
        await a.putSessionOutput('conv-1', 'x.txt', 'base', mtimeMs: 1000000);
        await a.engine.syncWithPeer(await a.peer(b));
        expect(await b.sessionOutputContent('conv-1', 'x.txt'), 'base');
        expect((await a.engine.syncWithPeer(await a.peer(b))).sessionFiles, 0);

        await a.putSessionOutput('conv-1', 'x.txt', 'from a', mtimeMs: 2000000);
        await b.putSessionOutput(
          'conv-1',
          'x.txt',
          'from b!!',
          mtimeMs: 3000000,
        );

        final report = await a.engine.syncWithPeer(await a.peer(b));

        expect(report.success, isTrue, reason: report.summary);
        expect(await a.sessionOutputContent('conv-1', 'x.txt'), 'from b!!');
        expect(await b.sessionOutputContent('conv-1', 'x.txt'), 'from b!!');
        expect(
          report.sessionFiles,
          1,
          reason: 'the peer’s version landed here',
        );
        // The losing edit is staged, not deleted: the bin has a second kind now,
        // keyed by the file session, so a replaced output has a way back like a
        // replaced workspace file does.
        await a.recycle!.settle();
        final staged = (await a.recycle!.list()).single;
        expect(staged.type, RecycleEntryType.sessionOutput);
        expect(staged.sessionId, 'conv-1');
        expect(staged.relPath, 'x.txt');
        expect(staged.reason, RecycleReason.overwritten);
        expect(staged.origin, RecycleOrigin.remote);
        expect(
          await (await a.recycle!.bodyFile(staged))!.readAsString(),
          'from a',
          reason: 'the version the peer replaced is the one the bin keeps',
        );

        final settled = await a.engine.syncWithPeer(await a.peer(b));
        expect(settled.sessionFiles, 0, reason: settled.summary);

        // And it comes back: a restore is a fresh local write that beats the
        // version it lost to, and the winner goes into the bin in turn.
        expect(
          await a.recycle!.restore(staged),
          RecycleRestoreOutcome.restored,
        );
        expect(await a.sessionOutputContent('conv-1', 'x.txt'), 'from a');
        final displaced = (await a.recycle!.list()).single;
        expect(displaced.type, RecycleEntryType.sessionOutput);
        expect(
          await (await a.recycle!.bodyFile(displaced))!.readAsString(),
          'from b!!',
        );
      },
    );

    test('a subagent that shares its parent’s files is one root', () async {
      final (a, b) = await pair();
      await _seedConversation(b, id: 'parent-1', contents: ['parent']);
      await _seedConversation(
        b,
        id: 'child-1',
        contents: ['child'],
        extras: const {
          'subagent': {'shareParentFiles': true, 'parent': 'parent-1'},
        },
      );
      await b.putSessionOutput('parent-1', 'x.txt', 'made', mtimeMs: 1000000);

      final advertised = b.sessionContent.tablesOf(
        await b.sessionContent.snapshots(),
      );
      expect(advertised.tables.keys, [
        'parent-1',
      ], reason: 'one file session, one table — not one per conversation');

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      expect(await a.sessionOutputContent('parent-1', 'x.txt'), 'made');
      expect(await a.sessionOutputContent('child-1', 'x.txt'), isNull);
      final ledger = (await a.store.loadCheckpoint(
        b.identity.deviceId,
      )).sessionFiles;
      expect(ledger.keys, ['parent-1']);
    });

    test('a crafted root id from the wire lands nothing', () async {
      final (a, b) = await pair();
      // A root the peer names and this device has no conversation for — the
      // shape a hostile or broken peer produces. Nothing may be created: the id
      // never becomes a path, and the acknowledgement asks for nothing.
      const stamp = WorkspaceFileStamp(size: 4, mtimeMs: 1);
      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          a.hello(),
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );
      final ack = await b.engine.handleApplySubtrees(
        a.identity.deviceId,
        const SyncDeltaBatch(
          <SyncSubtreePayload>[],
          sessionFiles: {
            '../escape': {'x.txt': stamp},
            '/absolute': {'x.txt': stamp},
            'no-such-conversation': {'x.txt': stamp},
          },
        ),
        admission: b.gate(),
      );

      expect(ack.applied, 0);
      expect(
        ack.fileRequests,
        isEmpty,
        reason: 'nothing was planned, so nothing can be pushed',
      );
      for (final directory in [
        Directory('${b.dir.path}/escape'),
        Directory('${b.dir.path}/sessions/no-such-conversation'),
      ]) {
        expect(directory.existsSync(), isFalse, reason: directory.path);
      }
    });
  });

  test('a responder keeps the address the pairing request carried', () async {
    final (a, b) = await pair();

    // The responder has no source address to learn from: an inbound tunneled
    // connection is relayed by tailcat, so the socket says nothing about where
    // the caller is. The pairing request's address is its only route back, and
    // it must never be this device's own.
    final record = await b.peer(a);
    expect(record.address, a.fakeAddress);
    expect(record.address, isNot(b.fakeAddress));

    // A session in the other direction does not turn this device's address into
    // the peer's either.
    await _seedConversation(b, id: 'conv-b', contents: ['b1']);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect((await b.peer(a)).address, a.fakeAddress);
  });

  // ---- the blob a peer cannot fetch is pushed to it ----

  test('two image pages share a single reverse dial', () async {
    final (a, b) = await pair();
    for (final id in ['first', 'second']) {
      await _writeBlob(a, 'images/$id.png', id);
      await _seedConversationWithImage(
        a,
        id: id,
        uri: 'kelivo-file:///images/$id.png',
      );
    }
    final address = (await b.peer(a)).address;
    final before = _tunnel.dialedAddresses.length;
    final report = await a.engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue, reason: report.summary);
    for (final id in ['first', 'second']) {
      expect(await File('${b.dir.path}/images/$id.png').readAsString(), id);
    }
    expect(_tunnel.dialedAddresses.skip(before).where((a) => a == address), [
      address,
    ]);
  });

  test(
    'a settled sync with a shared workspace opens no reverse dial',
    () async {
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'src/a.dart', 'aaa', mtimeMs: 1000000);
      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      expect(await b.workspaceFileContent('w1', 'src/a.dart'), 'aaa');

      final address = (await b.peer(a)).address;
      final before = _tunnel.dialedAddresses.length;
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(
        _tunnel.dialedAddresses.skip(before).where((a) => a == address),
        isEmpty,
      );
    },
  );

  test(
    'session outputs and plugin folders pull over one shared reverse dial',
    () async {
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-1', contents: ['hi']);
      await a.putSessionOutput('conv-1', 'x.txt', 'made', mtimeMs: 1000000);
      await a.putPlugin('cpl-pull', {
        'plugin.json': jsonEncode({
          'schema': 1,
          'id': 'cpl-pull',
          'name': {'zh': '拉取', 'en': 'Pull'},
          'description': {'zh': '反向拉取', 'en': 'Pulled'},
          'version': '0.1.0',
          'api': 1,
          'runtime': 'lua',
          'entry': 'main.lua',
          'capabilities': ['storage'],
        }),
        'main.lua': 'return {}',
      });

      final address = (await b.peer(a)).address;
      final clientsBefore = _tunnel.openedClients.length;
      final urisBefore = _tunnel.dialed.length;
      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      expect(await b.sessionOutputContent('conv-1', 'x.txt'), 'made');
      expect(await b.pluginFile('cpl-pull', 'main.lua'), 'return {}');
      expect(report.sessionFilesPushed, 0);
      // One shared reverse client and one ping probe across both file roots;
      // HttpClient may still open parallel sockets for concurrent file pulls
      // inside cpl-pull (kMaxFileTransfersInFlight).
      expect(
        _tunnel.openedClients.skip(clientsBefore).where((a) => a == address),
        [address],
      );
      expect(
        _tunnel.dialed
            .skip(urisBefore)
            .where((u) => u.path == SyncServer.pingPath),
        hasLength(1),
      );
    },
  );

  test(
    'a peer that cannot be dialled back has its image pushed to the responder',
    () async {
      final (a, b) = await pair();
      await _writeBlob(a, 'images/shot.png', 'the whole picture');
      await _seedConversationWithImage(
        a,
        id: 'conv-img',
        uri: 'kelivo-file:///images/shot.png',
      );
      // The topology that made the workspace case necessary, and the one a real
      // emulator always has: A can reach B, B cannot reach A, so the only
      // direction an attachment can travel in is the one A opened. Without the
      // fallback the rows arrived and the picture never did, while both reports
      // said the session succeeded.
      await _repointToDead(await b.peer(a), b);

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      final landed = File('${b.dir.path}/images/shot.png');
      expect(
        await landed.exists(),
        isTrue,
        reason: 'the side that holds the blob is the side that can deliver it',
      );
      expect(await landed.readAsString(), 'the whole picture');
      expect(
        report.summary,
        contains('blobs pushed 1'),
        reason: 'A is the side that pushed it',
      );
      // B counted the blob as moved, not as missing: the push repaired the miss
      // its own failed fetch had recorded, and one card may not claim both.
      final responder = (await b.peer(a)).lastReport!;
      expect(responder.blobsMoved, 1);
      expect(responder.blobsMissing, 0);

      // Settled: nothing left to move in either direction.
      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(settled.blobsMoved, 0);
      expect(settled.summary, isNot(contains('blobs pushed')));
      expect((await b.peer(a)).lastReport?.blobsMoved, 0);
    },
  );

  test('a pushed blob is written only for the hash the session asked for', () async {
    final (a, b) = await pair();
    await _writeBlob(a, 'images/one.png', 'one!');
    final file = File('${a.dir.path}/images/one.png');
    final entry = SyncBlobEntry(
      kind: SyncBlobEntry.kindFile,
      key: 'kelivo-file:///images/one.png',
      contentHash: await BlobFileHasher().hashOf(file) ?? '',
      byteSize: 4,
    );

    // A's hello carries no listener port, so B has nothing to dial back: it
    // plans the blob from the manifest A advertised, cannot fetch it, and asks
    // for it — the request set that authorizes the write.
    expect(
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.gate(),
      ),
      isA<SyncHello>(),
    );
    final ack = await b.engine.handleApplySubtrees(
      a.identity.deviceId,
      SyncDeltaBatch(const <SyncSubtreePayload>[], assets: [entry]),
      admission: b.gate(),
    );
    expect(ack.blobRequests, hasLength(1));
    expect(ack.blobRequests.single.contentHash, entry.contentHash);
    expect(ack.blobRequests.single.key, entry.key);

    final target = File('${b.dir.path}/images/one.png');
    Future<bool> push({
      String? hash,
      String key = 'kelivo-file:///images/one.png',
      int size = 4,
      String body = 'one!',
    }) => b.engine.handlePutBlob(
      a.identity.deviceId,
      hash ?? entry.contentHash,
      kind: SyncBlobEntry.kindFile,
      key: key,
      size: size,
      body: Stream.value(utf8.encode(body)),
      admission: b.gate(),
    );

    // A target nobody asked for: refused, and nothing reaches the disk. The
    // request set is built from what A itself advertised, so a crafted key can
    // never be written.
    expect(await push(key: 'kelivo-file:///images/other.png'), isFalse);
    expect(await target.exists(), isFalse);
    // The entry that *was* asked for, under a hash that is not its own: the
    // route's hash is part of the request, not a hint.
    expect(await push(hash: 'a' * 64), isFalse);
    expect(await target.exists(), isFalse);
    // The right entry as a different version than the one agreed: refused.
    expect(await push(size: 5, body: 'one!!'), isFalse);
    expect(await target.exists(), isFalse);
    // The right entry, wrong bytes: the receiving side's digest check is what
    // makes the hash the content, not a label.
    expect(await push(body: 'two!'), isFalse);
    expect(await target.exists(), isFalse);
    // The right target under a *different valid* hash: the bytes match the hash
    // the route names, so the digest check below accepts them — the route's hash
    // being the requested entry's own is what refuses this, which is why that
    // comparison is load-bearing rather than an early exit the digest duplicates.
    final decoy = File('${a.dir.path}/images/decoy.png');
    await decoy.writeAsString('two!', flush: true);
    final decoyHash = await BlobFileHasher().hashOf(decoy);
    expect(decoyHash, isNotNull);
    expect(await push(hash: decoyHash!, body: 'two!'), isFalse);
    expect(await target.exists(), isFalse);

    // The commit point: the exact entry the session asked for, under a gate whose
    // budget is gone. The body lands in staging and the placement must not run.
    Object? cancelled;
    try {
      await b.engine.handlePutBlob(
        a.identity.deviceId,
        entry.contentHash,
        kind: SyncBlobEntry.kindFile,
        key: entry.key,
        size: 4,
        body: Stream.value(utf8.encode('one!')),
        admission: b.spentGate(),
      );
    } catch (error) {
      cancelled = error;
    }
    expect(cancelled, isA<SyncAdmissionLost>());
    expect(
      await target.exists(),
      isFalse,
      reason: 'a cancelled blob push places nothing',
    );

    expect(await push(), isTrue);
    expect(await target.readAsString(), 'one!');
    // Delivered once: the entry left the request set, so a replayed body is not
    // a second write.
    expect(await push(), isFalse);

    await b.engine.handleFetchSubtrees(
      a.identity.deviceId,
      const SyncFetchRequest(),
      admission: b.gate(),
    );
    final checkpoint = await b.store.loadCheckpoint(a.identity.deviceId);
    expect(
      checkpoint.pendingBlobs,
      isEmpty,
      reason: 'a blob that landed is not owed',
    );
    final responder = (await b.peer(a)).lastReport!;
    expect(responder.blobsMoved, 1);
    expect(responder.blobsMissing, 0);
  });

  test('a retry the peer has moved past is replaced by the fresh entry', () async {
    // A blob's target is (kind, key), so re-referencing an attachment keeps the
    // target and changes the hash. This device's retry set holds the hash that
    // was *pending*, which is exactly the hash a fresh advertisement
    // supersedes: folding the retry in over it makes this device ask, session
    // after session, for a hash the peer no longer backs — the peer skips it as
    // "no longer backed", neither side reports anything, and that picture never
    // arrives. The initiator and the responder fold one set, so they fold it
    // the same way.
    final (a, b) = await pair();
    await _writeBlob(a, 'images/one.png', 'new!');
    const uri = 'kelivo-file:///images/one.png';

    // B owes the *old* version of that same target.
    final stale = SyncBlobEntry(
      kind: SyncBlobEntry.kindFile,
      key: uri,
      contentHash: 'e' * 64,
      byteSize: 4,
    );
    final checkpoint = await b.store.loadCheckpoint(a.identity.deviceId);
    await b.store.saveCheckpoint(
      a.identity.deviceId,
      SyncCheckpoint(
        checkpoint.conversations,
        entities: checkpoint.entities,
        preferences: checkpoint.preferences,
        pendingBlobs: {stale.target: stale},
        skillHashes: checkpoint.skillHashes,
      ),
    );

    await _seedConversationWithImage(a, id: 'conv-img', uri: uri);
    final report = await a.engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue, reason: report.summary);
    expect(
      await File('${b.dir.path}/images/one.png').readAsString(),
      'new!',
      reason: 'the fresh advertisement must supersede the stale retry',
    );
    final after = await b.store.loadCheckpoint(a.identity.deviceId);
    expect(
      after.pendingBlobs,
      isEmpty,
      reason: 'the superseded retry is settled, not owed forever',
    );
  });

  test('a session takes its pages, and a fetch needs one push first', () async {
    // A session used to be one push; a conversation crosses in pages now, so a
    // push beat is one *page* and several are ordinary. Two things survive that
    // change: the fetch beat still requires a push to have opened the session,
    // and a page applies by clock, so one that arrives twice is idempotent
    // rather than a replay that would double-count.
    final (a, b) = await pair();
    expect(
      await b.engine.handleHello(
        a.identity.deviceId,
        a.hello(),
        admission: b.gate(),
      ),
      isA<SyncHello>(),
    );
    // Nothing has been pushed yet, so there is no session for the fetch to
    // answer.
    await expectLater(
      b.engine.handleFetchSubtrees(
        a.identity.deviceId,
        const SyncFetchRequest(),
        admission: b.gate(),
      ),
      throwsA(
        isA<SyncRequestRefusal>().having(
          (refusal) => refusal.error,
          'error',
          'push_required',
        ),
      ),
    );

    const batch = SyncDeltaBatch(<SyncSubtreePayload>[]);
    final first = await b.engine.handleApplySubtrees(
      a.identity.deviceId,
      batch,
      admission: b.gate(),
    );
    expect(first.fileRequests, isEmpty);

    // The session's next page is another push beat, not a refused replay.
    final second = await b.engine.handleApplySubtrees(
      a.identity.deviceId,
      batch,
      admission: b.gate(),
    );
    expect(second.fileRequests, isEmpty);

    // The fetch beat still belongs to the session those pushes opened.
    await b.engine.handleFetchSubtrees(
      a.identity.deviceId,
      const SyncFetchRequest(),
      admission: b.gate(),
    );
  });

  test(
    'a conflict repaired by a push is counted, and not called missing',
    () async {
      // Both sides edited one file and the peer's version wins here, but this
      // device cannot dial the peer back: the bytes that replace the local edit
      // arrive over the push fallback. That is the one arrival the fetch's own
      // counter never sees, and `peerWins` promises it is "counted, never
      // silent" — while the miss the failed fetch recorded must not be reported
      // beside it, which is what the raw-count gate used to print as
      // "workspace files missing 0".
      final (a, b) = await pair();
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'shared.txt', 'base', mtimeMs: 1000000);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await b.workspaceFileContent('w1', 'shared.txt'), 'base');

      // A's version is the newer one, so B's own edit is the one replaced — and
      // B is the side that has to fetch it.
      await a.putWorkspaceFile('w1', 'shared.txt', 'from a', mtimeMs: 3000000);
      await b.putWorkspaceFile(
        'w1',
        'shared.txt',
        'from b!!',
        mtimeMs: 2000000,
      );
      await _repointToDead(await b.peer(a), b);

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      expect(
        await b.workspaceFileContent('w1', 'shared.txt'),
        'from a',
        reason: 'the push is what carried the winning version here',
      );
      expect(report.summary, contains('workspace files pushed 1'));
      final responder = b.responderReport!;
      expect(responder.workspaceFiles, 1);
      expect(
        responder.workspaceConflicts,
        1,
        reason: 'the local edit the push replaced is named, never silent',
      );
      expect(responder.workspaceFilesMissing, 0);
      expect(
        responder.summary,
        isNot(contains('workspace files missing')),
        reason: 'a miss the push repaired is not a miss',
      );
      expect(responder.summary, contains('workspace files replaced 1'));
      // The peer record's counters agree with the report the card renders.
      expect((await b.peer(a)).lastReport?.workspaceConflicts, 1);
    },
  );

  test(
    'a workspace dropped by the advertised-table cap is named, not silent',
    () async {
      // Past the table cap a shared workspace is dropped from the advertisement
      // and the peer reads its absence as "no opinion": nothing transfers, and
      // no card used to say so. The drop is deterministic (by id), so without a
      // count that workspace would never sync again and the user would never be
      // told. The cap is a parameter so this needs two files, not twenty
      // thousand.
      final a = _Side('a', workspaceMaxLedgerEntries: 1);
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await _putWorkspace(a, id: 'w2', kind: 'managed');
      await a.putWorkspaceFile('w1', 'one.txt', '1', mtimeMs: 1000000);
      await a.putWorkspaceFile('w2', 'two.txt', '2', mtimeMs: 1000000);

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(report.success, isTrue, reason: report.summary);
      // The records are not the content: both workspaces arrive on the peer, so
      // what the cap cost is the *folders* — and the user's switch was never the
      // reason, which is why the count has to name the cap separately.
      expect(await _workspaceIds(b), ['w1', 'w2']);
      // `w1` sorted first and fits; `w2` was dropped from the table the peer
      // read, so the peer planned nothing for it and its file never moved.
      expect(await b.workspaceFileContent('w1', 'one.txt'), '1');
      expect(await b.workspaceFileContent('w2', 'two.txt'), isNull);
      expect(
        report.workspacesOmitted,
        1,
        reason: 'the dropped workspace is counted, not silently unsynced',
      );
      // The line names the kind *and* the reason: "omitted" alone could not say
      // whether the user switched it off, the walk was truncated or the table
      // cap dropped it.
      expect(
        report.summary,
        contains('workspace roots not syncing 1 (over the table cap: 1)'),
      );
    },
  );

  test('an entity deleted on one device disappears on the peer', () async {
    final (a, b) = await pair();
    await _setAssistants(a, [
      (id: 'assistant-1', name: 'Keep'),
      (id: 'assistant-2', name: 'Drop'),
    ]);
    await a.engine.syncWithPeer(await a.peer(b));
    expect((await _assistantsOf(b)).keys, {'assistant-1', 'assistant-2'});

    await _setAssistants(a, [(id: 'assistant-1', name: 'Keep')]);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    expect((await _assistantsOf(a)).keys, {'assistant-1'});
    expect((await _assistantsOf(b)).keys, {'assistant-1'});

    // And it stays gone across a second session, where the checkpoint entries
    // the deletion was held by are spent: both manifests now lack the row.
    await a.engine.syncWithPeer(await a.peer(b));
    expect((await _assistantsOf(b)).keys, {'assistant-1'});
  });

  test(
    'a deletion holds its checkpoint entry until both sides lack the row',
    () async {
      // The entry is the only thing that still says "this row was deleted
      // here". Dropping it when the deletion ran made the next session read the
      // peer's surviving copy as a row this device never had (`peerSends`) and
      // adopt it back — the resurrection, whenever the peer's own delete had not
      // landed.
      final (a, b) = await pair();
      await a.businessPreferences.setString('user_name', 'Alice');
      expect((await a.engine.syncWithPeer(await a.peer(b))).success, isTrue);
      expect(b.businessPreferences.getString('user_name'), 'Alice');

      // What the peer holds byte for byte: the agreed row, which is what a
      // delete that never landed on the peer leaves behind.
      final agreedRow = (await a.businessRepository.syncReadPreferenceRows({
        'user_name',
      })).single;

      await a.businessPreferences.remove('user_name');
      final deleted = await a.engine.syncWithPeer(await a.peer(b));
      expect(deleted.success, isTrue, reason: deleted.summary);
      expect(b.businessPreferences.getString('user_name'), isNull);

      expect(
        (await a.store.loadCheckpoint(
          b.identity.deviceId,
        )).preferences['user_name'],
        isNotNull,
        reason: 'the deleting side keeps the agreement it deleted',
      );
      expect(
        (await b.store.loadCheckpoint(
          a.identity.deviceId,
        )).preferences['user_name'],
        isNotNull,
        reason: 'the side that applied the delete keeps it for the same reason',
      );

      // The peer's delete did not land after all — a deferred apply, a write it
      // refused, a session cut in half. Its copy of the agreed row comes back,
      // unchanged, exactly as the peer would advertise it.
      await b.businessRepository.syncApplyBusinessRows(
        entities: const {},
        preferences: [agreedRow],
        myDeviceId: b.identity.deviceId,
        peerDeviceId: a.identity.deviceId,
      );
      expect(
        (await b.businessRepository.syncReadPreferenceRows({
          'user_name',
        })).single,
        agreedRow,
      );

      final again = await a.engine.syncWithPeer(await a.peer(b));
      expect(again.success, isTrue, reason: again.summary);
      expect(
        (await a.businessRepository.syncReadPreferenceRows({'user_name'})),
        isEmpty,
        reason: 'a deleted row is not resurrected by the peer still holding it',
      );
      expect(
        (await b.businessRepository.syncReadPreferenceRows({'user_name'})),
        isEmpty,
        reason: 'the deletion is offered again, and the peer applies it',
      );

      // Both manifests lack the row now, but the session that removed the
      // peer's copy planned from the manifest it held when that session began.
      // The next one sees neither side with the row, and that is what spends
      // the entries.
      await a.engine.syncWithPeer(await a.peer(b));
      expect(
        (await a.store.loadCheckpoint(
          b.identity.deviceId,
        )).preferences['user_name'],
        isNull,
      );
      expect(
        (await b.store.loadCheckpoint(
          a.identity.deviceId,
        )).preferences['user_name'],
        isNull,
      );
    },
  );

  test('a preference cleared on one device disappears on the peer', () async {
    final (a, b) = await pair();
    await a.businessPreferences.setString('user_name', 'Alice');
    await a.engine.syncWithPeer(await a.peer(b));
    expect(b.businessPreferences.getString('user_name'), 'Alice');

    await a.businessPreferences.remove('user_name');
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(b.businessPreferences.getString('user_name'), isNull);
  });

  test('a business row deleted and restored here survives the peer deleting '
      'the same row', () async {
    // Round 3 gave the conversation face the agreement's clock and left the
    // second caller of the same rule on the digest-only path. A business row's
    // digest is its content, so a restore — the same content back with a new
    // clock — still matches the agreement, and the delete branch plans
    // `iDelete` for the row the user just recovered. What makes the recovery
    // survive is the clock, not the absence of an entry: the checkpoint keeps
    // its delete entry until both manifests lack the row, so the agreement is
    // still here to compare against.
    final (a, b) = await pair(aWithRecycle: true);
    final bin = a.recycle!;
    await _setAssistants(a, [
      (id: 'assistant-1', name: 'Keep'),
      (id: 'assistant-2', name: 'Drop'),
    ]);
    await a.engine.syncWithPeer(await a.peer(b));
    expect((await _assistantsOf(b)).keys, {'assistant-1', 'assistant-2'});

    await _setAssistants(a, [(id: 'assistant-1', name: 'Keep')]);
    await bin.settle();
    final entry = (await bin.list()).single;
    expect(entry.key, 'assistant-2');
    expect(await bin.restore(entry), RecycleRestoreOutcome.restored);

    // The peer deletes the same row on its own, before its next session.
    await _setAssistants(b, [(id: 'assistant-1', name: 'Keep')]);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(
      (await _assistantsOf(a)).keys,
      contains('assistant-2'),
      reason: 'a row written here since the agreement is an edit',
    );
    expect(
      (await _assistantsOf(b)).keys,
      contains('assistant-2'),
      reason: 'the restore goes back to the peer in the same session',
    );
  });

  test('a business deletion through the data plane removes the row', () async {
    // The engine's own deletions go through SyncDataPlane.deleteBusinessRow,
    // which now runs on the serialized write queue (a provider's whole-list
    // read-modify-write must not interleave and re-insert the row); this
    // pins that the rerouting still deletes.
    final a = _Side('a');
    await a.start(root);
    sides.add(a);
    await a.businessPreferences.setString('user_name', 'Alice');

    final removed = await a.dataPlane.deleteBusinessRow(
      kSyncPreferenceWire,
      'user_name',
    );

    expect(removed.removed, isTrue);
    expect(
      removed.folderKept,
      isFalse,
      reason: 'a preference has no folder behind it',
    );
    expect(
      await a.businessRepository.syncReadPreferenceRows({'user_name'}),
      isEmpty,
    );
  });

  test(
    'a star travels both ways and an unstar deletes it through the business face',
    () async {
      final (a, b) = await pair(aWithRecycle: true, bWithRecycle: true);
      await _seedConversation(
        a,
        id: 'conv-a',
        contents: ['question', 'answer'],
      );
      const favId = 'conv-a-m1';
      final firstStar = DateTime.utc(2026, 12, 17, 12);
      final secondStar = firstStar.add(const Duration(minutes: 1));
      await a.repository.favorites.add(favId, at: firstStar);

      var report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _favoriteIds(b), {favId});
      // The host refuses a favorite whose message is not here. B has neither
      // row before this session, so receiving the star now proves the
      // conversation subtree was applied before the business payload.
      expect(await _messageIds(b, 'conv-a'), contains(favId));
      await b.repository.favorites.sweep();
      expect(await _favoriteIds(b), {
        favId,
      }, reason: 'the message was already here, so the startup sweep keeps it');
      final bAfterStar = await b.store.loadCheckpoint(a.identity.deviceId);
      expect(
        bAfterStar.entities[MessageFavoriteSyncStore.wireName]?[favId],
        isNotNull,
        reason: 'the business checkpoint holds the agreed star',
      );
      await a.recycle!.settle();
      await b.recycle!.settle();
      expect(await a.recycle!.list(), isEmpty);
      expect(await b.recycle!.list(), isEmpty);

      // A unstars: the row disappears from A's manifest, and B's plan for the
      // missing peer row is the ordinary business iDelete.
      await a.repository.favorites.remove(favId);
      report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _favoriteIds(b), isEmpty);
      expect(await a.repository.readTombstones(), isEmpty);
      expect(await b.repository.readTombstones(), isEmpty);
      await a.recycle!.settle();
      await b.recycle!.settle();
      expect(await a.recycle!.list(), isEmpty);
      expect(await b.recycle!.list(), isEmpty);
      final bAfterUnstar = await b.store.loadCheckpoint(a.identity.deviceId);
      expect(
        bAfterUnstar.entities[MessageFavoriteSyncStore.wireName]?[favId],
        isNotNull,
        reason:
            'the agreement outlives the deletion that used it: with no '
            'entry the peer still holding the star would resurrect it',
      );
      // A session in which neither side has the row is what ends it.
      await a.engine.syncWithPeer(await a.peer(b));
      expect(
        (await b.store.loadCheckpoint(
          a.identity.deviceId,
        )).entities[MessageFavoriteSyncStore.wireName]?[favId],
        isNull,
      );

      // The other direction: B stars and A receives; B unstars and A deletes.
      await b.repository.favorites.add(favId, at: secondStar);
      report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _favoriteIds(a), {favId});
      await b.repository.favorites.remove(favId);
      report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _favoriteIds(a), isEmpty);
      await a.recycle!.settle();
      await b.recycle!.settle();
      expect(await a.recycle!.list(), isEmpty);
      expect(await b.recycle!.list(), isEmpty);
    },
  );

  test('two independently starred copies settle on the newer star', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['question', 'answer']);
    expect((await a.engine.syncWithPeer(await a.peer(b))).success, isTrue);
    const favId = 'conv-a-m1';
    final older = DateTime.utc(2026, 12, 17, 12);
    final newer = older.add(const Duration(minutes: 1));
    await a.repository.favorites.add(favId, at: older);
    await b.repository.favorites.add(favId, at: newer);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _favoriteSortOrder(a, favId), newer.microsecondsSinceEpoch);
    expect(await _favoriteSortOrder(b, favId), newer.microsecondsSinceEpoch);
  });

  test(
    'a star whose message is missing waits, then lands with the message',
    () async {
      final (a, b) = await pair();
      await _seedConversation(a, id: 'conv-a', contents: ['question']);
      const favId = 'conv-a-m1';
      final at = DateTime.utc(2026, 12, 17, 12).microsecondsSinceEpoch;
      await a.database.customStatement(
        'INSERT INTO extension_entity_rows '
        '(kind, id, sort_order, owner_id, payload, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?);',
        <Object?>[
          MessageFavoriteSyncStore.wireName,
          favId,
          at,
          'conv-a',
          '{}',
          at,
        ],
      );

      var report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _favoriteIds(a), {favId});
      expect(
        await _favoriteIds(b),
        isEmpty,
        reason: 'the host refuses a star whose message is not here',
      );

      await a.repository.putMessage(
        ChatMessage(
          id: favId,
          conversationId: 'conv-a',
          role: 'assistant',
          content: 'answer',
        ),
      );
      report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _messageIds(b, 'conv-a'), contains(favId));
      expect(await _favoriteIds(b), {
        favId,
      }, reason: 'once the message lands, the still-offered star lands too');
    },
  );

  test('deleting a message removes its star on both devices', () async {
    final (a, b) = await pair(aWithRecycle: true, bWithRecycle: true);
    await _seedConversation(a, id: 'conv-a', contents: ['question', 'answer']);
    const favId = 'conv-a-m1';
    await a.repository.favorites.add(favId, at: DateTime.utc(2026, 12, 17, 12));
    expect((await a.engine.syncWithPeer(await a.peer(b))).success, isTrue);
    expect(await _favoriteIds(b), {favId});

    await a.repository.deleteMessage(favId);
    expect(await _favoriteIds(a), isEmpty);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _favoriteIds(b), isEmpty);
    expect(await _messageIds(b, 'conv-a'), isNot(contains(favId)));
    await a.recycle!.settle();
    await b.recycle!.settle();
    expect(
      await a.recycle!.list(),
      isEmpty,
      reason: 'a message-level delete stages no star or message',
    );
    expect(
      await b.recycle!.list(),
      isEmpty,
      reason: 'the favorite cleanup is not a bin operation',
    );
    expect(await b.repository.readTombstones(), isEmpty);
  });

  test(
    'deleting a conversation removes its star without a favorite bin entry',
    () async {
      final (a, b) = await pair(aWithRecycle: true, bWithRecycle: true);
      await _seedConversation(
        a,
        id: 'conv-a',
        contents: ['question', 'answer'],
      );
      const favId = 'conv-a-m1';
      await a.repository.favorites.add(
        favId,
        at: DateTime.utc(2026, 12, 17, 12),
      );
      expect((await a.engine.syncWithPeer(await a.peer(b))).success, isTrue);
      expect(await _favoriteIds(b), {favId});

      await a.repository.deleteConversation('conv-a');
      await a.recycle!.settle();
      final aEntries = await a.recycle!.list();
      expect(
        aEntries.where(
          (entry) => entry.type == RecycleEntryType.businessEntity,
        ),
        isEmpty,
        reason: 'a star is not staged; the conversation entry is the only one',
      );
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _favoriteIds(b), isEmpty);
      expect(await b.repository.syncReadConversationRow('conv-a'), isNull);
      await b.recycle!.settle();
      final bEntries = await b.recycle!.list();
      expect(
        bEntries.where(
          (entry) => entry.type == RecycleEntryType.businessEntity,
        ),
        isEmpty,
        reason: 'the peer iDelete deletes the star outright, not to the bin',
      );
    },
  );

  test('a clock tie resolves to the higher deviceId on both sides', () async {
    final (a, b) = await pair();
    await _setAssistants(a, [(id: 'assistant-1', name: 'From A')]);
    await _setAssistants(b, [(id: 'assistant-1', name: 'From B')]);
    // Same clock instant on both sides: only the deviceId rule can decide, and
    // both peers must decide identically without negotiating.
    const tie = 1700000000000000;
    await _forceUpdatedAt(
      a,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: tie,
    );
    await _forceUpdatedAt(
      b,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: tie,
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final expected = await _assistantsOf(
      a.identity.deviceId.compareTo(b.identity.deviceId) > 0 ? a : b,
    );
    expect(await _assistantsOf(a), expected);
    expect(await _assistantsOf(b), expected);
  });

  test('the responder pushes its own entity edits back', () async {
    final (a, b) = await pair();
    await _setAssistants(a, [(id: 'assistant-1', name: 'From A')]);
    await a.engine.syncWithPeer(await a.peer(b));

    // b edits the same assistant and starts the next session itself.
    await _setAssistants(b, [(id: 'assistant-1', name: 'Edited on B')]);
    final report = await b.engine.syncWithPeer(await b.peer(a));
    expect(report.success, isTrue, reason: report.summary);

    expect(
      (await _assistantsOf(a))['assistant-1'],
      (await _assistantsOf(b))['assistant-1'],
    );
    expect((await _assistantsOf(a))['assistant-1'], contains('Edited on B'));
  });

  test('a reorder of a list entity transfers', () async {
    // A drag rewrites every row's position and clock but not its payload, so
    // the manifest digest is the only thing that can tell the two devices
    // apart. A payload-only digest left each one on its own order forever.
    final (a, b) = await pair();
    await _setAssistants(a, [
      (id: 'assistant-1', name: 'One'),
      (id: 'assistant-2', name: 'Two'),
    ]);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _assistantOrder(b), ['assistant-1', 'assistant-2']);

    await _setAssistants(a, [
      (id: 'assistant-2', name: 'Two'),
      (id: 'assistant-1', name: 'One'),
    ]);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _assistantOrder(b), ['assistant-2', 'assistant-1']);
  });

  test('a crafted wire row cannot re-home or inject messages', () async {
    // A message id is a global primary key, so a wire row that carries
    // another conversation's id moves that message once the upsert's conflict
    // target fires, and one that labels itself as another conversation inserts
    // into it. An honest peer produces neither — its own reader filters by
    // conversation — so both are dropped before the merge.
    final a = _Side('a');
    final b = _Side('b');
    var inject = false;
    final crafted = <Map<String, dynamic>>[];
    await a.start(root, craftedRows: () => inject ? crafted : const []);
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);
    await _seedConversation(a, id: 'conv-a', contents: ['a1']);
    await _seedConversation(a, id: 'conv-b', contents: ['b1']);
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await _messageIds(b, 'conv-b'), {'conv-b-m0'});

    final convBRow = (await a.repository.syncReadMessageRows('conv-b')).single;
    crafted
      ..add({...convBRow, 'conversation_id': 'conv-a'})
      ..add({...convBRow, 'id': 'ghost-m9'});
    inject = true;
    // A change here is what puts conv-a back on the wire carrying the rows.
    await a.repository.putMessage(
      ChatMessage(
        id: 'conv-a-m1',
        conversationId: 'conv-a',
        role: 'user',
        content: 'a2',
      ),
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _messageIds(b, 'conv-b'), {
      'conv-b-m0',
    }, reason: "the other conversation's row must not move, nor gain a ghost");
    expect(await _messageIds(b, 'conv-a'), {'conv-a-m0', 'conv-a-m1'});
  });

  test('the crafted-row double still sends the conversation documents', () async {
    // The double rebuilds the payload from the families it names, and the
    // manifest the same side publishes is computed from the database. Before it
    // spread the real families, a conversation that owned a document travelled
    // with a payload missing it: the peer never received the document, and the
    // sender's checkpoint — composed from the payload — disagreed with its own
    // next manifest, so the conversation was re-planned `iSend` forever.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, craftedRows: () => const []);
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);
    await _seedConversation(a, id: 'conv-doc', contents: ['hello']);
    await ExtensionEntityStore(a.database).upsert(
      'conversationCompression',
      'conv-doc',
      const {'formatVersion': 1, 'operations': <Object>[]},
      ownerId: 'conv-doc',
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(
      await ExtensionEntityStore(
        b.database,
      ).get('conversationCompression', 'conv-doc'),
      isNotNull,
      reason: 'the crafted double dropped the document family from the payload',
    );
  });

  // ---- slice 3: blobs ----

  test('a skill with no carried files still converges', () async {
    // A directory whose only entry the policy excludes (a lone .DS_Store)
    // hashes to the empty body. The sender has to be able to serve that body,
    // or the peer asks for it every session and the record never lands.
    final (a, b) = await pair();
    await a.putSkill('blank', {'.DS_Store': 'junk'});

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(report.blobsMissing, 0);

    expect(await b.hasSkillRow('blank'), isTrue);
    expect(await b.skillDirectories.hashOf('blank'), kEmptySkillBodyHash);
    expect(await b.skillBody('blank'), '');
  });

  test('a skill record and its body both arrive', () async {
    final (a, b) = await pair();
    await a.putSkill('writer', {
      'SKILL.md': '# writer\n\nWrites things.\n',
      'scripts/run.sh': 'echo run\n',
    });

    final report = await a.engine.syncWithPeer(await a.peer(b));
    final responderReport = (await b.peer(a)).lastReport;
    expect(
      await b.hasSkillRow('writer'),
      isTrue,
      reason:
          'A=${report.summary} B=${jsonEncode(responderReport?.toJson() ?? const {})}',
    );
    // The body moved during the responder's reverse pull, so the counter that
    // names it lives on the responder's record.
    expect(responderReport?.skillsUpdated, 1);
    expect(responderReport?.blobsMissing, 0);
    // The body, not just the row: a record without its directory would install
    // a broken skill.
    expect(await b.skillBody('writer'), contains('Writes things.'));
    expect(
      await File('${b.skillsRoot.path}/writer/scripts/run.sh').readAsString(),
      'echo run\n',
    );
    // Both sides agree on the directory hash, which is the content baseline
    // the next session compares.
    expect(
      await b.skillDirectories.hashOf('writer'),
      await a.skillDirectories.hashOf('writer'),
    );

    // Nothing left to move.
    final second = await a.engine.syncWithPeer(await a.peer(b));
    expect(second.skillsUpdated, 0);
    expect(second.blobsMoved, 0);
  });

  test(
    'a body-only edit converges even though the record clock does not move',
    () async {
      final (a, b) = await pair();
      await a.putSkill('writer', {'SKILL.md': '# writer v1\n'});
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await b.skillBody('writer'), '# writer v1\n');

      // Editing the body alone: the record row and its `updated_at` are
      // untouched, so only the directory hash can make this visible.
      await File(
        '${a.skillsRoot.path}/writer/SKILL.md',
      ).writeAsString('# writer v2\n', flush: true);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      // The body is pulled by the responder, so its record carries the counters.
      expect((await b.peer(a)).lastReport?.skillsUpdated, 1);
      expect(await b.skillBody('writer'), '# writer v2\n');
    },
  );

  test('a skill deleted on one device loses its body on the other', () async {
    final (a, b) = await pair();
    await a.putSkill('writer', {'SKILL.md': '# writer\n'});
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await b.hasSkillRow('writer'), isTrue);

    // Deleting the record and the directory together is what the skills
    // service does; sync must do the same, or the rescan resurrects the row.
    await a.businessRepository.syncDeleteEntity('skill', 'writer');
    await a.skillDirectories.deleteDirectory('writer');

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await b.hasSkillRow('writer'), isFalse);
    expect(await Directory('${b.skillsRoot.path}/writer').exists(), isFalse);

    // And it stays gone across another session.
    await a.engine.syncWithPeer(await a.peer(b));
    expect(await b.hasSkillRow('writer'), isFalse);
  });

  test('a concurrent skill edit discards the loser and names it', () async {
    final (a, b) = await pair();
    await a.putSkill('writer', {'SKILL.md': '# shared\n'});
    await a.engine.syncWithPeer(await a.peer(b));

    // Both sides edit the body; the record clocks stay equal, so the deviceId
    // rule decides — and the loser is reported rather than dropped in silence.
    await File(
      '${a.skillsRoot.path}/writer/SKILL.md',
    ).writeAsString('# from A\n', flush: true);
    await File(
      '${b.skillsRoot.path}/writer/SKILL.md',
    ).writeAsString('# from B\n', flush: true);
    const tie = 1700000000000000;
    await _forceUpdatedAt(
      a,
      table: 'extension_entity_rows',
      idColumn: 'id',
      id: 'writer',
      updatedAtUs: tie,
    );
    await _forceUpdatedAt(
      b,
      table: 'extension_entity_rows',
      idColumn: 'id',
      id: 'writer',
      updatedAtUs: tie,
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final aWins = a.identity.deviceId.compareTo(b.identity.deviceId) > 0;
    final winner = aWins ? '# from A\n' : '# from B\n';
    expect(await a.skillBody('writer'), winner);
    expect(await b.skillBody('writer'), winner);
    // The side that lost its edit says so; the winner's report names nothing.
    expect(report.skillConflicts, aWins ? 0 : 1);
  });

  test('an attachment blob reaches the peer and is registered', () async {
    final (a, b) = await pair();
    // The peer has no such file: its own root is empty until the blob lands.
    final image = File('${a.dir.path}/images/shot.png');
    await image.parent.create(recursive: true);
    await image.writeAsBytes(
      List<int>.generate(4096, (index) => index % 251),
      flush: true,
    );
    await _seedConversationWithImage(
      a,
      id: 'conv-img',
      uri: 'kelivo-file:///images/shot.png',
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    // The file moved during the responder's reverse pull — and the push is a
    // fallback, so a pair whose reverse direction works must never ship every
    // attachment a second time.
    expect(report.summary, isNot(contains('blobs pushed')));
    final responderReport = (await b.peer(a)).lastReport;
    expect(responderReport?.blobsMoved, 1);
    expect(responderReport?.blobsMissing, 0);

    final landed = File('${b.dir.path}/images/shot.png');
    expect(await landed.exists(), isTrue);
    expect(
      await landed.readAsBytes(),
      await image.readAsBytes(),
      reason: 'the blob is byte-identical',
    );
    // The asset registry owns it on the receiving side, which is what protects
    // it from the GC sweep and lets a later session skip the transfer.
    final registered = await b.repository.assetPathForContentHash(
      await BlobFileHasher().hashOf(landed) ?? '',
    );
    expect(registered, 'kelivo-file:///images/shot.png');

    // The next session has nothing to fetch.
    final second = await a.engine.syncWithPeer(await a.peer(b));
    expect(second.blobsMoved, 0);
    expect(second.blobsMissing, 0);
  });

  test(
    'a blob the peer cannot serve is reported and retried, not fatal',
    () async {
      final (a, b) = await pair();
      // Reference a file that no longer exists on the sender: its own manifest
      // skips it, so the receiver simply never learns about it — the session
      // succeeds with no blob traffic and no missing-blob count.
      await _seedConversationWithImage(
        a,
        id: 'conv-ghost',
        uri: 'kelivo-file:///images/ghost.png',
      );

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(report.blobsMoved, 0);
      expect(await _conversationIds(b), contains('conv-ghost'));
    },
  );

  // ---- slice 5: clock skew, lost rows, unpair propagation, three devices ----

  test('a divergent clock warns on both sides and still syncs', () async {
    final a = _Side('a', clockOffsetUs: 6 * 60 * 1000 * 1000); // +6 min
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);
    await _setAssistants(a, [(id: 'assistant-1', name: 'Researcher')]);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(report.clockSkewMs, isNotNull);
    expect(report.clockSkewMs! > 0, isTrue, reason: 'A runs ahead of B');

    // The responder reads the same divergence from its side of the hello pair
    // and persists it on the record its card renders.
    final bReport = (await b.store.findPeer(a.identity.deviceId))!.lastReport!;
    expect(bReport.clockSkewMs, isNotNull);
    expect(bReport.clockSkewMs! < 0, isTrue, reason: 'A is ahead of B');

    // The warning is informational: the rows moved anyway.
    expect((await _assistantsOf(b)).keys, {'assistant-1'});
  });

  test('a clock inside the warn threshold is not flagged', () async {
    final a = _Side('a', clockOffsetUs: 60 * 1000 * 1000); // +1 min
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(report.clockSkewMs, isNull);
    final bReport = (await b.store.findPeer(a.identity.deviceId))!.lastReport!;
    expect(bReport.clockSkewMs, isNull);
  });

  test('a lost local edit is counted on the device that lost it', () async {
    final (a, b) = await pair();
    // A shared baseline first, so both sides then diverge from one checkpoint.
    await _setAssistants(a, [(id: 'assistant-1', name: 'Original')]);
    await a.businessPreferences.setString('user_name', 'Original');
    await a.engine.syncWithPeer(await a.peer(b));

    // Both edit the same rows; A's clocks are newer, so A wins and B's edits
    // are the ones that vanish.
    await _setAssistants(a, [(id: 'assistant-1', name: 'From A')]);
    await _setAssistants(b, [(id: 'assistant-1', name: 'From B')]);
    await a.businessPreferences.setString('user_name', 'From A');
    await b.businessPreferences.setString('user_name', 'From B');
    const base = 1700000000000000;
    await _forceUpdatedAt(
      a,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: base + 1000,
    );
    await _forceUpdatedAt(
      b,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: base,
    );
    await _forceUpdatedAt(
      a,
      table: 'preference_rows',
      idColumn: 'key',
      id: 'user_name',
      updatedAtUs: base + 1000,
    );
    await _forceUpdatedAt(
      b,
      table: 'preference_rows',
      idColumn: 'key',
      id: 'user_name',
      updatedAtUs: base,
    );

    // The setup is asserted, never assumed: an override that silently matched
    // no row would turn this into a deviceId tie-break race (device ids are
    // fresh per run) instead of the clock decision the counters describe.
    expect(
      await _rowClock(
        a,
        table: 'assistant_rows',
        idColumn: 'id',
        id: 'assistant-1',
      ),
      base + 1000,
    );
    expect(
      await _rowClock(
        b,
        table: 'assistant_rows',
        idColumn: 'id',
        id: 'assistant-1',
      ),
      base,
    );
    expect(
      await _rowClock(
        a,
        table: 'preference_rows',
        idColumn: 'key',
        id: 'user_name',
      ),
      base + 1000,
    );
    expect(
      await _rowClock(
        b,
        table: 'preference_rows',
        idColumn: 'key',
        id: 'user_name',
      ),
      base,
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    final bReport = (await b.store.findPeer(a.identity.deviceId))!.lastReport!;
    expect(report.success, isTrue, reason: report.summary);
    // A's side is the echo path: its own row came back at a tied clock, which
    // is a no-op write, not a loss. This is the assertion that would have read
    // 1 whenever the peer's deviceId won the tie.
    expect(report.entityRowsLost, 0);
    expect(report.preferencesLost, 0);
    // A kept its own versions, so nothing was lost here.
    expect(report.entityRowsLost, 0);
    expect(report.preferencesLost, 0);

    expect(bReport.entityRowsLost, 1);
    expect(bReport.preferencesLost, 1);
    // The counters describe what actually happened to B's edits.
    expect((await _assistantsOf(b))['assistant-1'], contains('From A'));
    expect(b.businessPreferences.getString('user_name'), 'From A');
  });

  test('unpairing tells a reachable peer to forget this device', () async {
    final (a, b) = await pair();
    expect(await b.store.findPeer(a.identity.deviceId), isNotNull);

    await a.engine.unpair(b.identity.deviceId);
    expect(await a.store.findPeer(b.identity.deviceId), isNull);

    // A's revoke is fire-and-forget, so B reacts a beat later.
    await _waitUntil(
      () async => await b.store.findPeer(a.identity.deviceId) == null,
      what: 'B forgot A after A unpaired',
    );
    expect(await b.store.findPeer(a.identity.deviceId), isNull);
  });

  test(
    'an unreachable peer keeps its record and learns at the next session',
    () async {
      final (a, b) = await pair();
      // B's listener is gone before A unpairs, so the revoke cannot land.
      await b.engine.stop();
      await a.engine.unpair(b.identity.deviceId);
      expect(await a.store.findPeer(b.identity.deviceId), isNull);
      expect(
        await b.store.findPeer(a.identity.deviceId),
        isNotNull,
        reason: 'B was never told',
      );

      // B still holds the stale record; its next session ends as a localized
      // refusal, because A's listener no longer honours the old secret.
      final report = await b.engine.syncWithPeer(await b.peer(a));
      expect(report.success, isFalse);
      expect(report.refusal, SyncRefusalReason.notPaired);
      final persisted = (await b.store.findPeer(
        a.identity.deviceId,
      ))!.lastReport!;
      expect(persisted.refusal, SyncRefusalReason.notPaired);
      expect(
        persisted.failure,
        isNull,
        reason: 'a refusal, not a raw 401 transport string',
      );
    },
  );

  test('a failed session reports a reason, not the exception', () async {
    // The card and the snackbar localize the reason. The raw exception — which
    // carries the peer's address and port — must reach neither, including
    // through the record that outlives the session.
    final (a, b) = await pair();
    await b.engine.stop();

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isFalse);
    expect(report.refusal, isNull);
    expect(report.failure, SyncFailureReason.unreachable);

    final persisted = (await a.store.findPeer(
      b.identity.deviceId,
    ))!.lastReport!;
    expect(persisted.failure, SyncFailureReason.unreachable);
    expect(
      persisted.toJson().containsKey('error'),
      isFalse,
      reason: 'the record carries a reason, not rendered text',
    );
  });

  test('a ring of three devices does not wait on itself', () async {
    // The shape that deadlocked the single request chain, and the reason the read
    // lane exists. Each device's push beat pulls the attachment its peer
    // advertised, and that pull is a request against the peer's own listener —
    // which is busy with *its* inbound session. A→B, B→C, C→A, each missing the
    // one attachment its sender holds: with one lane every link waits for the
    // next to finish answering, and none can.
    final a = _Side('a');
    final b = _Side('b');
    final c = _Side('c');
    await a.start(root);
    await b.start(root);
    await c.start(root);
    sides.addAll([a, b, c]);
    await pairSides(a, b);
    await pairSides(b, c);
    await pairSides(c, a);

    /// One conversation whose only attachment exists on [side], so the receiver
    /// has no copy to fall back on: it must pull, over the sender's listener.
    Future<void> seed(_Side side, String conversationId) async {
      final image = File(
        '${side.dir.path}${Platform.pathSeparator}images'
        '${Platform.pathSeparator}$conversationId.png',
      );
      await image.parent.create(recursive: true);
      await image.writeAsString(conversationId, flush: true);
      final message = ChatMessage(
        id: '$conversationId-m0',
        conversationId: conversationId,
        role: 'user',
        content: '',
        parts: [
          ImagePart(
            uri: 'kelivo-file:///images/$conversationId.png',
            mime: 'image/png',
          ),
        ],
      );
      await side.repository.putMigrationBatch(
        conversations: [
          Conversation(
            id: conversationId,
            title: conversationId,
          ).copyWith(messageIds: [message.id]),
        ],
        messages: [(message: message, messageOrder: 0)],
        toolEventsByMessageId: const {},
        geminiSignaturesByMessageId: const {},
      );
    }

    await seed(a, 'conv-a');
    await seed(b, 'conv-b');
    await seed(c, 'conv-c');

    // All three at once, which is what closes the ring: each device is a
    // responder to one peer and an initiator to the next while the third beats.
    final reports = await Future.wait([
      a.engine.syncWithPeer(await a.peer(b)),
      b.engine.syncWithPeer(await b.peer(c)),
      c.engine.syncWithPeer(await c.peer(a)),
    ]).timeout(const Duration(seconds: 90));

    for (final report in reports) {
      expect(report.success, isTrue, reason: report.summary);
    }
    // Each attachment reached the device that was missing it — the pull that the
    // ring would have starved.
    expect(
      await File(
        '${b.dir.path}${Platform.pathSeparator}images'
        '${Platform.pathSeparator}conv-a.png',
      ).readAsString(),
      'conv-a',
    );
    expect(
      await File(
        '${c.dir.path}${Platform.pathSeparator}images'
        '${Platform.pathSeparator}conv-b.png',
      ).readAsString(),
      'conv-b',
    );
    expect(
      await File(
        '${a.dir.path}${Platform.pathSeparator}images'
        '${Platform.pathSeparator}conv-c.png',
      ).readAsString(),
      'conv-c',
    );
  });

  test(
    'three devices converge through a middle hop, without re-flooding',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      final c = _Side('c');
      await a.start(root);
      await b.start(root);
      await c.start(root);
      sides.addAll([a, b, c]);
      await pairSides(a, b); // A ↔ B
      await pairSides(b, c); // B ↔ C — deliberately no A ↔ C pairing

      await _setAssistants(a, [(id: 'assistant-1', name: 'From A')]);
      await _seedConversation(a, id: 'conv-a', contents: ['hello from a']);

      // A's state reaches C through B.
      await a.engine.syncWithPeer(await a.peer(b));
      await b.engine.syncWithPeer(await b.peer(c));
      expect((await _assistantsOf(c)).keys, {'assistant-1'});
      expect(await _conversationIds(c), contains('conv-a'));

      // Re-running the chain moves nothing: B holds A's rows at A's own clock
      // (never re-stamped), so it cannot push them back, and C cannot push them
      // back at B. A re-stamping hop would ping-pong here forever.
      final back = await a.engine.syncWithPeer(await a.peer(b));
      expect(back.entityRows, 0);
      expect(back.conversationsSent, 0);
      final mid = await b.engine.syncWithPeer(await b.peer(c));
      expect(mid.entityRows, 0);
      expect(mid.conversationsSent, 0);
    },
  );

  test('a three-way concurrent edit converges on every device', () async {
    final a = _Side('a');
    final b = _Side('b');
    final c = _Side('c');
    await a.start(root);
    await b.start(root);
    await c.start(root);
    sides.addAll([a, b, c]);
    await pairSides(a, b);
    await pairSides(b, c);

    // The same row, edited independently on all three, on distinct clocks so
    // the newest is unambiguous and the merge is a pure function of the rows.
    await _setAssistants(a, [(id: 'assistant-1', name: 'From A')]);
    await _setAssistants(b, [(id: 'assistant-1', name: 'From B')]);
    await _setAssistants(c, [(id: 'assistant-1', name: 'From C')]);
    const base = 1700000000000000;
    await _forceUpdatedAt(
      a,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: base,
    );
    await _forceUpdatedAt(
      b,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: base + 1000,
    );
    await _forceUpdatedAt(
      c,
      table: 'assistant_rows',
      idColumn: 'id',
      id: 'assistant-1',
      updatedAtUs: base + 2000,
    );

    // Walk the chain until it reaches a fixed point; three rounds is more than
    // the two hops a three-node chain needs.
    for (var round = 0; round < 3; round++) {
      await a.engine.syncWithPeer(await a.peer(b));
      await b.engine.syncWithPeer(await b.peer(c));
    }

    final winner = await _assistantsOf(c);
    expect(winner['assistant-1'], contains('From C'), reason: 'newest clock');
    expect(await _assistantsOf(a), winner, reason: 'A reached the same row');
    expect(await _assistantsOf(b), winner, reason: 'B reached the same row');

    // And the fixed point is stable.
    final after = await a.engine.syncWithPeer(await a.peer(b));
    expect(after.entityRows, 0);
  });

  test('a manual rename survives a re-pair on both sides', () async {
    final (a, b) = await pair();

    // Each device's user renames the other on their own card.
    final aPeer = await a.peer(b);
    aPeer.customName = 'My laptop';
    await a.store.savePeer(aPeer);
    final bPeer = await b.peer(a);
    bPeer.customName = 'Jason phone';
    await b.store.savePeer(bPeer);

    // Re-pairing is the drift-repair journey, so it is routine: B opens a fresh
    // window and A pairs into it again.
    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin, expectedDeviceId: b.identity.deviceId);

    expect(
      (await a.peer(b)).displayName,
      'My laptop',
      reason: 'a name this user typed outlives the peer\'s self-report',
    );
    expect(
      (await b.peer(a)).displayName,
      'Jason phone',
      reason: 'the responder keeps its own override too',
    );
    expect(
      (await a.peer(b)).name,
      b.identity.name,
      reason: 'the reported name is still tracked behind the override',
    );
  });

  test('a session refreshes a window already open on the conversation', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-open', contents: ['hello']);
    await a.engine.syncWithPeer(await a.peer(b));

    // The user is back on the chat with that conversation open — the state they
    // return to after the sync screen — and it renders what the database held
    // when the window loaded.
    final controller = ChatController(chatService: a.chatService);
    await controller.setCurrentConversationAndLoad(
      Conversation(id: 'conv-open', title: 'conv-open'),
    );
    expect(controller.messages.map((message) => message.content), ['hello']);

    // The other device writes into that conversation and initiates: this device
    // is the responder, and the push lands under an open window.
    await b.repository.putMessage(
      ChatMessage(
        id: 'conv-open-m1',
        conversationId: 'conv-open',
        role: 'assistant',
        content: 'from b',
      ),
    );
    final report = await b.engine.syncWithPeer(await b.peer(a));
    expect(report.success, isTrue, reason: report.summary);

    // No switching away and back: the apply names the conversation it wrote, so
    // the window rebuilds itself.
    await _waitUntil(
      () async =>
          controller.messages.any((message) => message.content == 'from b'),
      what: 'the synced message arrived in the controller',
    );
    controller.dispose();
  });

  test('a re-pair keeps the last-sync stamp and the checkpoint', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['hello from a']);
    final first = await a.engine.syncWithPeer(await a.peer(b));
    expect(first.success, isTrue);
    final stamp = (await a.peer(b)).lastSyncedAt;
    expect(stamp, isNotNull);
    expect(
      (await a.store.loadCheckpoint(b.identity.deviceId)).conversations.keys,
      contains('conv-a'),
    );

    // The peer moved: A's remembered address is stale, which is exactly when a
    // re-pair happens.
    await _repointToDead(await a.peer(b), a);

    final pin = b.engine.openPairing();
    await pairSides(a, b, pin: pin);

    final repaired = await a.peer(b);
    expect(
      repaired.lastSyncedAt,
      stamp,
      reason: 'pairing again is not a reset: those sessions still happened',
    );
    expect(
      (await a.store.loadCheckpoint(b.identity.deviceId)).conversations.keys,
      contains('conv-a'),
      reason:
          'the checkpoint is keyed by deviceId, which pairing never changes',
    );

    final second = await a.engine.syncWithPeer(repaired);
    expect(second.success, isTrue);
    expect(
      second.conversationsSent,
      0,
      reason:
          'the surviving checkpoint makes the settled conversation a "none"',
    );
  });

  test('a failed session does not move the last-synced stamp', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['hello from a']);
    await a.engine.syncWithPeer(await a.peer(b));
    final synced = (await a.peer(b)).lastSyncedAt!;

    await b.engine.stop();
    final failed = await a.engine.syncWithPeer(await a.peer(b));
    expect(failed.success, isFalse);
    expect(failed.failure, SyncFailureReason.unreachable);

    final after = await a.peer(b);
    expect(
      after.lastSyncedAt,
      synced,
      reason:
          'the line answers "how fresh is what I see?", which a dead peer did '
          'not change — it used to say "just now" for every failure',
    );
    expect(
      after.lastReport?.success,
      isFalse,
      reason: 'the failure itself is still reported on the card',
    );
  });

  test('a session publishes its beats and clears them when it ends', () async {
    final (a, b) = await pair();
    await _seedConversation(a, id: 'conv-a', contents: ['hello from a']);

    final seen = <SyncSessionPhase>[];
    final answers = <bool>[];
    late final SyncEngine engine;
    engine = SyncEngine(
      identity: a.identity,
      store: a.store,
      dataPlane: a.dataPlane,
      transport: _tunnel,
      onStateChanged: () {
        final progress = engine.sessionProgress[b.identity.deviceId];
        if (progress != null) {
          seen.add(progress.phase);
          answers.add(progress.peerAnswered);
        }
      },
    );

    final report = await engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue);
    final exchange = seen.indexOf(SyncSessionPhase.exchanging);
    expect(exchange, greaterThan(0));
    expect(answers.take(exchange), everyElement(isFalse));
    expect(answers.skip(exchange), everyElement(isTrue));
    expect(
      seen,
      containsAllInOrder([
        SyncSessionPhase.preparing,
        SyncSessionPhase.connecting,
        SyncSessionPhase.exchanging,
        SyncSessionPhase.sending,
        SyncSessionPhase.receiving,
        SyncSessionPhase.applying,
      ]),
      reason: 'the card names the beat instead of showing a bare spinner',
    );
    expect(
      engine.sessionProgress,
      isEmpty,
      reason: 'progress lives exactly as long as the session',
    );
  });

  test(
    'a file beat is not a record change, however many files it pulls',
    () async {
      final (a, b) = await pair();

      // A pulls B's files, so the beat under test is this device's own blob
      // counter — the one that advances once per pulled blob.
      await _writeBlob(b, 'images/shot.png', 'first');
      await _seedConversationWithImage(
        b,
        id: 'conv-img',
        uri: 'kelivo-file:///images/shot.png',
      );

      final beforeOne = a.stateChanges;
      final beatsBeforeOne = a.progressChanges;
      final one = await a.engine.syncWithPeer(await a.peer(b));
      expect(one.success, isTrue, reason: one.summary);
      expect(one.blobsMoved, 1);
      final recordsForOneFile = a.stateChanges - beforeOne;
      final beatsForOneFile = a.progressChanges - beatsBeforeOne;

      for (var i = 0; i < 4; i++) {
        await _writeBlob(b, 'images/more$i.png', 'body$i');
        await _seedConversationWithImage(
          b,
          id: 'conv-more$i',
          uri: 'kelivo-file:///images/more$i.png',
        );
      }

      final beforeFour = a.stateChanges;
      final beatsBeforeFour = a.progressChanges;
      final four = await a.engine.syncWithPeer(await a.peer(b));
      expect(four.success, isTrue, reason: four.summary);
      expect(four.blobsMoved, 4);

      // The beats flowed — one per file and one to close the pull — so the
      // assertion below is about the channel they flowed on, not about a pull
      // that never happened.
      expect(
        a.progressChanges - beatsBeforeFour,
        greaterThan(beatsForOneFile + 2),
        reason: 'the file counter feeds the progress channel',
      );
      // The panel reloads every peer record on the record channel, so that channel
      // must not grow with the file count: four files cost what one file cost.
      expect(
        a.stateChanges - beforeFour,
        recordsForOneFile,
        reason: 'a beat cannot have changed a peer record',
      );
    },
  );

  // ---- S1/S2a/S3a: honest beats, a called side that shows them, a way out ----

  test(
    'a page counts its bytes before the peer acknowledges it, and the called '
    'side publishes its own beat',
    () async {
      final entered = Completer<void>();
      final gate = Completer<void>();
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root);
      await b.start(
        root,
        midApplyWrite: (conversationId) async {
          if (!entered.isCompleted) entered.complete();
          await gate.future;
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _seedConversation(a, id: 'conv-a', contents: ['hello']);

      final round = a.engine.syncWithPeer(await a.peer(b));
      await entered.future;

      // The responder is inside the apply and has not sent its acknowledgement,
      // so this is exactly the state the issue reports as "sending 0 B": the
      // page is on the wire but nothing has come back.
      final mine = a.engine.sessionProgress[b.identity.deviceId];
      expect(mine, isNotNull);
      expect(mine!.phase, SyncSessionPhase.sending);
      expect(
        mine.bytes,
        greaterThan(0),
        reason:
            'the page is measured when it is encoded, not when the peer '
            'answers — waiting for the ack is what printed 0 B for minutes',
      );
      expect(
        mine.done,
        0,
        reason: 'the acknowledgement is what marks the conversation complete',
      );
      expect(mine.startedAt, isNotNull);

      // The called side has a beat of its own while it applies the push: this
      // is the desktop that used to sit silent while the phone pushed.
      final theirs = b.engine.sessionProgress[a.identity.deviceId];
      expect(theirs, isNotNull);
      expect(theirs!.phase, SyncSessionPhase.receiving);
      expect(
        theirs.total,
        1,
        reason: "the caller's plan says how many conversations it will push",
      );

      gate.complete();
      final report = await round;
      expect(report.success, isTrue, reason: report.summary);
      expect(
        a.engine.sessionProgress,
        isEmpty,
        reason: 'a beat lives exactly as long as the session',
      );
      expect(b.engine.sessionProgress, isEmpty);
    },
  );

  test(
    'cancelling keeps the acknowledged page, ends in under a second, and the '
    'next session finishes the transfer',
    () async {
      var applies = 0;
      final firstPageApplied = Completer<void>();
      final secondPageEntered = Completer<void>();
      final holdSecondPage = Completer<void>();
      final recorder = _RecordingSessionLogger();
      final a = _Side('a', pageBytes: 1200, sessionLog: recorder);
      final b = _Side('b');
      await a.start(root);
      await b.start(
        root,
        midApplyWriteEvery: (conversationId) async {
          applies++;
          if (applies == 1 && !firstPageApplied.isCompleted) {
            firstPageApplied.complete();
          }
          if (applies == 2) {
            if (!secondPageEntered.isCompleted) secondPageEntered.complete();
            await holdSecondPage.future;
          }
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _seedConversation(
        a,
        id: 'conv-a',
        contents: [for (var i = 0; i < 24; i++) 'message $i ${'x' * 120}'],
      );

      final round = a.engine.syncWithPeer(await a.peer(b));
      await firstPageApplied.future;
      await secondPageEntered.future;

      final watch = Stopwatch()..start();
      expect(await a.engine.cancelSession(b.identity.deviceId), isTrue);
      final report = await round.timeout(const Duration(seconds: 5));
      watch.stop();

      expect(report.cancelled, isTrue);
      expect(report.success, isFalse);
      expect(report.failure, isNull, reason: 'a cancel is not a failure');
      expect(
        report.conversationsSent,
        1,
        reason: 'the acknowledged page is a conversation this session moved',
      );
      // The log's ended line is the report: it must carry the same fact. The
      // zeroed report used to print "stopped in sending" and "kept nothing" in
      // one row, while the checkpoint below proves a page crossed.
      expect(recorder.ends, hasLength(1));
      final cancelledEnd = recorder.ends.single;
      expect(cancelledEnd.report.cancelled, isTrue);
      expect(cancelledEnd.report.conversationsSent, 1);
      expect(
        cancelledEnd.report.conversationsReceived,
        0,
        reason: 'the fetch beat never ran, so nothing incoming crossed',
      );
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason:
            'the cancel must break the nearest await, not wait the beat out',
      );
      expect(a.engine.sessionProgress, isEmpty);
      expect(
        a.engine.sessionProgress[b.identity.deviceId],
        isNull,
        reason: 'the busy state is derived from the same entry',
      );

      // The acknowledged page is in the checkpoint: the next session resumes
      // from the cursor instead of re-sending from page one.
      final checkpoint = await a.store.loadCheckpoint(b.identity.deviceId);
      final entry = checkpoint.conversations['conv-a'];
      expect(
        entry,
        isNotNull,
        reason: 'the acked page was written on the way out',
      );
      expect(entry!.cursor, isNotNull);
      expect(entry.cursor!.sending, isTrue);
      expect(entry.cursor!.after, isNotNull);
      expect(entry.rows, isNotEmpty);

      // The page in flight was never acknowledged, so the next round sends it
      // again and the transfer completes.
      holdSecondPage.complete();
      final resumed = await a.engine.syncWithPeer(await a.peer(b));
      expect(resumed.success, isTrue, reason: resumed.summary);
      expect(await _messageIds(b, 'conv-a'), hasLength(24));
    },
  );

  test(
    'a session that goes silent for its stall window ends as a timeout',
    () async {
      final a = _Side(
        'a',
        sessionStallWindow: const Duration(milliseconds: 400),
      );
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _seedConversation(a, id: 'conv-a', contents: ['hello']);

      // An address that accepts the tunnel and never answers the hello: the one
      // shape no per-await deadline catches before its own minute, and the shape
      // a wedged peer leaves behind.
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final silentAddress = fakeTailcatAddress('silent');
      _tunnel.ports[silentAddress] = silent.port;
      await a.store.savePeer(_routeTo(await a.peer(b), silentAddress));

      final watch = Stopwatch()..start();
      final report = await a.engine.syncWithPeer(await a.peer(b));
      watch.stop();
      await silent.close();

      expect(report.success, isFalse);
      expect(report.cancelled, isFalse);
      expect(report.failure, SyncFailureReason.timeout);
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 10)),
        reason:
            'the whole-session timer, not the 60 s hello deadline, ended it',
      );
      expect(
        a.engine.sessionProgress,
        isEmpty,
        reason: 'the busy state is cleared by the session\'s own finally',
      );
      expect(
        a.engine.sessionProgress[b.identity.deviceId],
        isNull,
        reason: 'a budget expiry must not leave the peer looking busy',
      );
    },
  );

  test(
    'the called side cancels locally: the card clears at once, while its beat '
    'is still inside an apply',
    () async {
      final gate = Completer<void>();
      final insideBeat = Completer<void>();
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root);
      await b.start(
        root,
        midApplyWrite: (conversationId) {
          if (!insideBeat.isCompleted) insideBeat.complete();
          return gate.future;
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _seedConversation(a, id: 'conv-a', contents: ['hello']);

      final round = a.engine.syncWithPeer(await a.peer(b));
      await insideBeat.future;
      expect(
        b.engine.sessionProgress[a.identity.deviceId]?.cancelling,
        isFalse,
        reason: 'the beat is running normally before the user stops it',
      );
      expect(
        b.engine.beatsInFlightFor(a.identity.deviceId),
        1,
        reason:
            'the apply this test holds is the beat the cancel must not wait '
            'for',
      );
      final frameMark = b.progressFrames.length;

      expect(await b.engine.cancelSession(a.identity.deviceId), isTrue);

      // Cancelling is local. The session is written off in the call, not when
      // the transaction it is inside unwinds: a card that says "cancelling" for
      // as long as the peer stays inside an apply is the stuck state.
      expect(
        b.engine.hasResponderSession(a.identity.deviceId),
        isFalse,
        reason: 'the answering side ends the session when the user asks',
      );
      expect(
        b.engine.sessionProgress[a.identity.deviceId],
        isNull,
        reason: 'the progress entry is the card, and it goes with the session',
      );
      expect(
        (await b.store.findPeer(a.identity.deviceId))?.lastReport?.cancelled,
        isTrue,
        reason: 'the cancelled report is written without waiting for the beat',
      );

      // The beat still runs against a dead session. Its late frames are dropped
      // at the one place every beat goes through, so the card cannot come back
      // to life behind the user's back.
      gate.complete();
      final report = await round.timeout(const Duration(seconds: 10));
      expect(
        b.progressFrames
            .skip(frameMark)
            .where((entry) => entry.key == a.identity.deviceId),
        isEmpty,
        reason: 'a frame from the cancelled beat must not republish progress',
      );
      expect(
        report.cancelled,
        isTrue,
        reason:
            'the initiator is told sync_session_cancelled, so it reports a '
            'cancellation instead of a failure',
      );
      expect(report.failure, isNull);
      expect(a.engine.sessionProgress, isEmpty);
    },
  );

  test('a cancel inside the fetch beat ends the session, drops the late frames '
      'and writes no checkpoint', () async {
    final insideFetch = Completer<void>();
    final gate = Completer<void>();
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(
      root,
      midFetchRead: (_) async {
        insideFetch.complete();
        await gate.future;
      },
    );
    sides.addAll([a, b]);
    await pairSides(a, b);
    await _seedConversation(a, id: 'conv-a', contents: ['hello']);
    await _seedConversation(a, id: 'conv-b', contents: ['second']);
    // The initiator only fetches when the peer has something it lacks; one
    // conversation on the answering side is what makes the fetch beat happen
    // at all (and therefore what the gate below can hold).
    await _seedConversation(b, id: 'conv-from-b', contents: ['from b']);

    final round = a.engine.syncWithPeer(await a.peer(b));
    await insideFetch.future;
    final frameMark = b.progressFrames.length;
    expect(
      b.engine.beatsInFlightFor(a.identity.deviceId),
      1,
      reason: 'the user stops it while the fetch beat is in flight',
    );

    expect(await b.engine.cancelSession(a.identity.deviceId), isTrue);
    expect(
      b.engine.sessionProgress[a.identity.deviceId],
      isNull,
      reason:
          'the session is written off in the cancel, not when the beat '
          'unwinds',
    );

    gate.complete();
    final report = await round.timeout(const Duration(seconds: 10));

    expect(
      b.progressFrames
          .skip(frameMark)
          .where((entry) => entry.key == a.identity.deviceId),
      isEmpty,
      reason:
          'the beat keeps running against a dead session; its frames are '
          'dropped by ownership instead of republishing the card',
    );

    expect(report.cancelled, isTrue);
    expect(report.failure, isNull);
    expect(
      (await b.store.findPeer(a.identity.deviceId))?.lastReport?.cancelled,
      isTrue,
      reason: "the called side's cancelled report",
    );
    final peerAtB = await b.store.findPeer(a.identity.deviceId);
    expect(
      peerAtB?.lastSyncedAt,
      isNull,
      reason: 'a cancelled fetch must not advance the last-synced stamp',
    );
    expect((await a.store.findPeer(b.identity.deviceId))?.lastSyncedAt, isNull);
    // The cancelled beat must not have written the checkpoint: it is the one
    // commit the peer was told (session_cancelled) never arrived.
    expect(
      (await b.store.loadSession(a.identity.deviceId)).previous.conversations,
      isEmpty,
      reason: 'a cancelled fetch advances no checkpoint',
    );
    expect(b.engine.sessionProgress[a.identity.deviceId], isNull);
  });

  test(
    'unpairing empties the busy state even while the round has not unwound',
    () async {
      // A round the peer never answers sits in `_initiatorRounds` until its own
      // socket gives up. Removing the pairing must not leave its progress entry
      // behind: that entry *is* `busyDeviceIds`, so a re-pair of the same
      // device id would show a spinning card for a session nobody owns.
      final gate = Completer<void>();
      final insideManifest = Completer<void>();
      final a = _Side('a');
      final b = _Side('b');
      await a.start(
        root,
        firstManifestGate: () {
          insideManifest.complete();
          return gate.future;
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      final pending = a.engine.syncWithPeer(await a.peer(b));
      await insideManifest.future;
      expect(a.engine.sessionProgress[b.identity.deviceId], isNotNull);

      await a.engine.unpair(b.identity.deviceId);

      expect(
        a.engine.sessionProgress,
        isEmpty,
        reason: 'the pairing is gone, so its busy state goes with it',
      );

      // The cancelled round still unwinds on its own, and must not resurrect
      // the entry it no longer owns.
      gate.complete();
      final report = await pending.timeout(const Duration(seconds: 10));
      expect(report.cancelled, isTrue, reason: report.summary);
      expect(a.engine.sessionProgress, isEmpty);
    },
  );

  test(
    'a stopped round past the cancel grace is reaped, so the pair is not busy '
    'for the rest of the launch',
    () async {
      // The round is held before its hello, so the cancel cannot break an await
      // that reads the flag: this is the shape of a round whose socket never
      // gives up. Nothing else ever removed an entry from `_initiatorRounds`,
      // so the pair's single-flight lock stayed taken for the whole process.
      var clock = DateTime(2026, 12, 10, 11);
      final gate = Completer<void>();
      final insideManifest = Completer<void>();
      final a = _Side('a', now: () => clock);
      final b = _Side('b');
      await a.start(
        root,
        firstManifestGate: () {
          insideManifest.complete();
          return gate.future;
        },
      );
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      final pending = a.engine.syncWithPeer(await a.peer(b));
      await insideManifest.future;
      expect(await a.engine.cancelSession(b.identity.deviceId), isTrue);
      final refused = await a.engine.syncWithPeer(await a.peer(b));
      expect(
        refused.refusal,
        SyncRefusalReason.busy,
        reason: 'the stopped round still holds the pair',
      );

      clock = clock.add(kSyncCancelGrace).add(const Duration(seconds: 1));
      a.engine.sweepSessions();
      expect(
        a.engine.sessionProgress[b.identity.deviceId],
        isNull,
        reason: 'the sweep releases the progress entry the round owned',
      );

      // The pair is free again, even though the old round has not returned.
      final again = a.engine.syncWithPeer(await a.peer(b));
      gate.complete();
      final stopped = await pending.timeout(const Duration(seconds: 10));
      expect(stopped.cancelled, isTrue, reason: stopped.summary);
      final report = await again.timeout(const Duration(seconds: 30));
      expect(report.success, isTrue, reason: report.summary);
    },
  );

  test(
    'the stall sweep spares a beat in flight, however stale its last frame',
    () async {
      final insideApply = Completer<void>();
      final gate = Completer<void>();
      var clock = DateTime(2026, 12, 10, 9);
      final a = _Side('a');
      final b = _Side(
        'b',
        sessionStallWindow: const Duration(minutes: 5),
        now: () => clock,
      );
      await a.start(root);
      await b.start(
        root,
        midApplyWrite: (_) async {
          insideApply.complete();
          await gate.future;
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _seedConversation(a, id: 'conv-a', contents: ['hello']);

      final round = a.engine.syncWithPeer(await a.peer(b));
      await insideApply.future;
      // The session's last frame was the apply beat's start, now older than the
      // stall window. The beat is still in flight, so the backstop must spare it:
      // a handler inside a transaction is the one state the rule cannot judge —
      // the request's own admission is what ends it.
      clock = clock.add(const Duration(minutes: 6));
      b.engine.sweepSessions();
      expect(b.engine.hasResponderSession(a.identity.deviceId), isTrue);
      expect(b.engine.sessionProgress[a.identity.deviceId], isNotNull);

      // The beat finishes and the fetch beat closes the session: what the sweep
      // spared is not left behind, and the pair is free for the next round.
      gate.complete();
      final report = await round.timeout(const Duration(seconds: 10));
      expect(report.success, isTrue, reason: report.summary);
      expect(b.engine.sessionProgress, isEmpty);
      final again = await b.engine
          .syncWithPeer(await b.peer(a))
          .timeout(const Duration(seconds: 20));
      expect(again.success, isTrue, reason: again.summary);
    },
  );

  test(
    'a session that keeps publishing outlives the old whole-session budget',
    () async {
      // The axis under test: staleness, not total length. Every push page
      // advances the fake clock by four minutes and publishes a frame; the
      // session's age passes the old 66-minute budget while no gap ever reaches
      // the five-minute stall window. A sweep keyed on `startedAt` would drop
      // this session on the second page and fail the sync.
      var clock = DateTime(2026, 12, 10, 10);
      final a = _Side('a');
      final b = _Side(
        'b',
        sessionStallWindow: const Duration(minutes: 5),
        now: () => clock,
      );
      await a.start(root);
      await b.start(
        root,
        midApplyWriteEvery: (_) async {
          clock = clock.add(const Duration(minutes: 4));
          b.engine.sweepSessions();
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      for (var i = 0; i < 20; i++) {
        await _seedConversation(
          a,
          id: 'conv-${i.toString().padLeft(2, '0')}',
          contents: ['message $i'],
        );
      }

      final report = await a.engine
          .syncWithPeer(await a.peer(b))
          .timeout(const Duration(seconds: 60));
      expect(report.success, isTrue, reason: report.summary);
      expect(
        clock.difference(DateTime(2026, 12, 10, 10)),
        greaterThan(const Duration(minutes: 66)),
        reason: 'the session was longer than the old cap and still completed',
      );
      expect(b.engine.sessionProgress, isEmpty);
    },
  );

  test(
    'the answering side sweeps an idle session, and the pair recovers',
    () async {
      var clock = DateTime(2026, 12, 10, 12);
      final a = _Side('a', now: () => clock);
      final b = _Side('b', now: () => clock);
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: a.dataPlane.schemaVersion,
        deviceId: a.identity.deviceId,
        deviceName: a.label,
        platform: 'test',
        manifest: await a.dataPlane.buildManifest(),
      );
      expect(
        await b.engine.handleHello(
          a.identity.deviceId,
          hello,
          admission: b.gate(),
        ),
        isA<SyncHello>(),
      );
      expect(b.engine.hasResponderSession(a.identity.deviceId), isTrue);

      // Nothing drives the session; the idle window is the only thing that can end
      // it. Time is moved, not waited out.
      clock = clock.add(const Duration(minutes: 5));
      b.engine.sweepSessions();
      expect(b.engine.hasResponderSession(a.identity.deviceId), isFalse);
      expect(b.engine.sessionProgress, isEmpty);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
    },
  );

  test(
    'a workspace file that vanished before the ack is counted as a failed push',
    () async {
      final inside = Completer<void>();
      final gate = Completer<void>();
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root);
      await b.start(
        root,
        midApplyWrite: (_) async {
          inside.complete();
          await gate.future;
        },
      );
      sides.addAll([a, b]);
      await pairSides(a, b);
      await _seedConversation(a, id: 'conv-a', contents: ['hello']);
      await _putWorkspace(a, id: 'w1', kind: 'managed');
      await a.putWorkspaceFile('w1', 'a.txt', 'aa', mtimeMs: 1000000);
      // The peer cannot dial back: the push fallback is the only route the file
      // could take, and the file disappears between the push and the ack that asks
      // for it.
      await _repointToDead(await b.peer(a), b);

      final round = a.engine.syncWithPeer(await a.peer(b));
      await inside.future;
      await a.removeWorkspaceFile('w1', 'a.txt');
      gate.complete();
      final report = await round.timeout(const Duration(seconds: 20));

      expect(report.success, isTrue, reason: report.summary);
      expect(
        report.workspacePushFailed,
        1,
        reason: 'the ack asked for a file this device could no longer serve',
      );
      expect(await b.workspaceFileContent('w1', 'a.txt'), isNull);
    },
  );

  test('a cancelled session records the phase it stopped in', () async {
    final recorder = _RecordingSessionLogger();
    final inside = Completer<void>();
    final gate = Completer<void>();
    final a = _Side('a');
    final b = _Side('b', sessionLog: recorder);
    await a.start(root);
    await b.start(
      root,
      midFetchRead: (_) async {
        inside.complete();
        await gate.future;
      },
    );
    sides.addAll([a, b]);
    await pairSides(a, b);
    await _seedConversation(a, id: 'conv-a', contents: ['hello']);
    await _seedConversation(b, id: 'conv-b', contents: ['from b']);

    final round = a.engine.syncWithPeer(await a.peer(b));
    await inside.future;
    await b.engine.cancelSession(a.identity.deviceId);
    gate.complete();
    await round.timeout(const Duration(seconds: 10));
    await waitUntil(
      () async => recorder.ends.isNotEmpty,
      what: 'the answering session\'s ended record',
    );
    // `ended` is written before the report is, and the report's own write is the
    // last step of the chain ([cancelSession] awaits it). A test that stopped at
    // the log record would let teardown delete the store while that write was
    // still in flight — the CI failure this case started as. Wait for the record
    // itself.
    await waitUntil(
      () async =>
          (await b.store.findPeer(
            a.identity.deviceId,
          ))?.lastReport?.cancelled ==
          true,
      what: 'the cancelled session\'s report to reach the peer record',
    );

    expect(recorder.starts, hasLength(1));
    expect(recorder.ends, hasLength(1));
    final end = recorder.ends.single;
    expect(end.report.cancelled, isTrue);
    expect(
      end.stoppedAt,
      isNotNull,
      reason: 'the detail page\'s "stopped at" fact reads this',
    );
    final total = end.phases.values.fold(
      Duration.zero,
      (sum, phase) => sum + phase,
    );
    expect(
      total,
      greaterThan(Duration.zero),
      reason: 'the phase bar needs measured time, not zeros',
    );
  });

  test('a refused hello is a folded attempt, not a session', () async {
    final recorder = _RecordingSessionLogger();
    final a = _Side('a', sessionLog: recorder);
    final b = _Side('b', newerSchema: true);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.refusal, SyncRefusalReason.peerSchemaNewer);
    expect(
      recorder.starts,
      isEmpty,
      reason: 'the trace opens only after the schema gate',
    );
    expect(recorder.ends, isEmpty);
    expect(recorder.failures, [SyncLogResult.refused]);
  });

  // ---- the Create library (issue #1150) -------------------------------------

  group('the Create library', () {
    Future<void> putTopic(
      _Side side,
      String id, {
      String title = 'A topic',
      int at = 1000,
    }) => side.database.customStatement(
      'INSERT INTO generation_topic_rows '
      '(id, title, title_source, created_at, updated_at) VALUES (?,?,?,?,?);',
      [id, title, 'manual', at, at],
    );

    Future<void> putBatch(
      _Side side,
      String id, {
      String? topicId = 'topic-1',
      String status = 'succeeded',
      int createdAt = 2000,
      int? finishedAt = 3000,
      String source = 'workbench',
      String? conversationId,
      String? messageId,
    }) => side.database.customStatement(
      'INSERT INTO generation_batch_rows '
      '(id, topic_id, provider_id, model_id, mode, prompt, negative_prompt, '
      'params_json, references_json, status, error_json, source, '
      'parent_item_id, conversation_id, message_id, created_at, started_at, '
      'finished_at) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);',
      [
        id,
        topicId,
        'provider-1',
        'model-1',
        'image',
        'a prompt',
        null,
        '{"size":"1024"}',
        '[]',
        status,
        null,
        source,
        null,
        conversationId,
        messageId,
        createdAt,
        createdAt,
        finishedAt,
      ],
    );

    Future<void> putItem(
      _Side side,
      String id, {
      String batchId = 'batch-1',
      int ordinal = 0,
      String status = 'ready',
      String? path,
      int createdAt = 4000,
      bool favorite = false,
    }) => side.database.customStatement(
      'INSERT INTO generation_item_rows '
      '(id, batch_id, ordinal, mode, path, thumbnail_path, width, height, '
      'duration_ms, mime, byte_size, revised_prompt, favorite, status, '
      'created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);',
      [
        id,
        batchId,
        ordinal,
        'image',
        path ?? 'kelivo-file:///generations/batch-1/$id.png',
        null,
        512,
        512,
        null,
        'image/png',
        4,
        null,
        favorite ? 1 : 0,
        status,
        createdAt,
      ],
    );

    Future<String?> topicTitle(_Side side, String id) async {
      final row = await (side.database.select(
        side.database.generationTopicRows,
      )..where((row) => row.id.equals(id))).getSingleOrNull();
      return row?.title;
    }

    Future<File> putGenerationFile(
      _Side side,
      String uri,
      List<int> bytes,
    ) async {
      final path = side.resolveBlob(uri)!;
      final file = File(path);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      return file;
    }

    test('a finished picture reaches the peer with its bytes', () async {
      final (a, b) = await pair();
      const uri = 'kelivo-file:///generations/batch-1/gen-1.png';
      final bytes = utf8.encode('generated-png-bytes');
      await putGenerationFile(a, uri, bytes);
      await putTopic(a, 'topic-1', title: 'Cats');
      await putBatch(
        a,
        'batch-1',
        source: 'chat',
        conversationId: 'conv-1',
        messageId: 'message-1',
      );
      await putItem(a, 'gen-1', path: uri);

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      expect(await topicTitle(b, 'topic-1'), 'Cats');
      final receivedBatch = await MediaRepository(b.database).batch('batch-1');
      expect(receivedBatch, isNotNull);
      expect(receivedBatch!.topicId, 'topic-1');
      expect(receivedBatch.prompt, 'a prompt');
      expect(receivedBatch.paramsJson, '{"size":"1024"}');
      expect(
        receivedBatch.source,
        GenerationSource.chat,
        reason: 'the chat slot reads the batch off its message',
      );
      expect(receivedBatch.messageId, 'message-1');
      expect(receivedBatch.conversationId, 'conv-1');

      final receivedItem = await MediaRepository(b.database).item('gen-1');
      expect(receivedItem, isNotNull);
      expect(receivedItem!.path, uri);
      expect(receivedItem.mode, MediaMode.image);
      expect(receivedItem.status, GenerationItemStatus.ready);
      // The bytes crossed because the item's payload named them, and they landed
      // at the path the URI names on this device.
      expect(
        await File('${b.dir.path}/generations/batch-1/gen-1.png').readAsBytes(),
        bytes,
      );
    });

    test('a chat-image batch with no topic reaches the peer', () async {
      final (a, b) = await pair();
      // The chat image service enqueues no topic: its batch has a NULL
      // topic_id. Requiring a parent for a batch would refuse every chat image
      // on the peer and the slot would fall back to "deleted".
      await putBatch(
        a,
        'batch-chat',
        topicId: null,
        source: 'chat',
        conversationId: 'conv-1',
        messageId: 'message-1',
      );
      await putItem(a, 'gen-chat', batchId: 'batch-chat');

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);

      final batch = await MediaRepository(b.database).batch('batch-chat');
      expect(batch, isNotNull);
      expect(batch!.topicId, isNull);
      expect(batch.source, GenerationSource.chat);
      expect(batch.messageId, 'message-1');
      expect(await MediaRepository(b.database).item('gen-chat'), isNotNull);
      // B knows the job ran elsewhere: the timeline hides Retry and the runner
      // refuses it there. A ran it, so A may still retry.
      expect(
        await MediaRepository(b.database).isBatchReceived('batch-chat'),
        isTrue,
      );
      expect(
        await MediaRepository(a.database).isBatchReceived('batch-chat'),
        isFalse,
      );
    });

    test('a job still running here is not sent as work', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1');
      await putBatch(a, 'batch-running', status: 'running', finishedAt: null);

      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      expect(await MediaRepository(b.database).batch('batch-running'), isNull);

      // Once it finishes, the terminal row and its picture travel.
      await a.database.customStatement(
        "UPDATE generation_batch_rows SET status='succeeded', finished_at=9000 "
        "WHERE id='batch-running';",
      );
      await putItem(a, 'gen-running', batchId: 'batch-running');
      final second = await a.engine.syncWithPeer(await a.peer(b));
      expect(second.success, isTrue, reason: second.summary);
      expect(
        await MediaRepository(b.database).batch('batch-running'),
        isNotNull,
      );
      expect(await MediaRepository(b.database).item('gen-running'), isNotNull);
    });

    test("a retry in place does not delete the peer's picture", () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1');
      await putBatch(a, 'batch-1');
      await putItem(a, 'gen-1');
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await MediaRepository(b.database).item('gen-1'), isNotNull);

      // A chat-image retry re-queues the same batch id, and it keeps the last
      // agreed clock: a clock that fell would hand the peer's copy the win
      // forever. The row must stay published either way.
      await MediaRepository(a.database).requeueForRetry('batch-1');
      final during = await a.engine.syncWithPeer(await a.peer(b));
      expect(during.success, isTrue, reason: during.summary);
      expect(
        await MediaRepository(b.database).batch('batch-1'),
        isNotNull,
        reason: 'withdrawing a published row would read as a deletion',
      );
      expect(await MediaRepository(b.database).item('gen-1'), isNotNull);

      // A retry that ends badly must keep the picture too: the reviewer's probe
      // showed the batch and its item vanishing from the manifest here, which
      // the peer reads as a deletion.
      for (final failure in ['failed', 'cancelled', 'interrupted']) {
        await a.database.customStatement(
          "UPDATE generation_batch_rows SET status=?, finished_at=50000 "
          "WHERE id='batch-1';",
          [failure],
        );
        final bad = await a.engine.syncWithPeer(await a.peer(b));
        expect(bad.success, isTrue, reason: bad.summary);
        expect(
          await MediaRepository(b.database).batch('batch-1'),
          isNotNull,
          reason: '$failure must not withdraw a published picture',
        );
        expect(await MediaRepository(b.database).item('gen-1'), isNotNull);
      }

      // The finished retry replaces the published face.
      await a.database.customStatement(
        "UPDATE generation_batch_rows SET status='succeeded', finished_at=99000 "
        "WHERE id='batch-1';",
      );
      final after = await a.engine.syncWithPeer(await a.peer(b));
      expect(after.success, isTrue, reason: after.summary);
      final batch = await MediaRepository(b.database).batch('batch-1');
      expect(batch!.status, GenerationStatus.succeeded);
      expect(batch.finishedAt!.microsecondsSinceEpoch, 99000);
    });

    test('concurrent retries converge without a unique violation', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1');
      await putBatch(a, 'batch-1');
      await putItem(a, 'gen-1');
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await MediaRepository(b.database).item('gen-1'), isNotNull);

      // Both devices retry the partial batch and both compute the same next
      // ordinal. Different ids, same (batch_id, ordinal): the unique index used
      // to abort the apply and poison every later session.
      await putItem(
        a,
        'gen-a',
        batchId: 'batch-1',
        ordinal: 1,
        createdAt: 5000,
      );
      await putItem(
        b,
        'gen-b',
        batchId: 'batch-1',
        ordinal: 1,
        createdAt: 5001,
      );

      final first = await a.engine.syncWithPeer(await a.peer(b));
      expect(first.success, isTrue, reason: first.summary);
      final back = await b.engine.syncWithPeer(await b.peer(a));
      expect(back.success, isTrue, reason: back.summary);
      final settle = await a.engine.syncWithPeer(await a.peer(b));
      expect(settle.success, isTrue, reason: settle.summary);

      Future<Map<String, int>> ordinalsOf(_Side side) async => {
        for (final row in await (side.database.select(
          side.database.generationItemRows,
        )).get())
          row.id: row.ordinal,
      };
      final aItems = await ordinalsOf(a);
      final bItems = await ordinalsOf(b);
      expect(aItems.keys.toSet(), {'gen-1', 'gen-a', 'gen-b'});
      expect(
        bItems,
        aItems,
        reason: 'both devices must settle on the same ordinal assignment',
      );

      // A following session moves nothing: the assignment is stable, not a
      // perpetual both-send of two different ordinals.
      final idle = await a.engine.syncWithPeer(await a.peer(b));
      expect(idle.success, isTrue, reason: idle.summary);
      expect(idle.entityRows, 0);
      expect(idle.entityRowsReceived, 0);
    });

    test('a rename survives a later batch delete', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1', title: 'First');
      await putBatch(a, 'batch-1', createdAt: 2000);
      await a.engine.syncWithPeer(await a.peer(b));

      // A first rename the peer has seen gives B a strictly newer copy than the
      // batch's creation time.
      await MediaRepository(
        a.database,
      ).renameTopic('topic-1', 'Second', GenerationTitleSource.manual);
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await topicTitle(b, 'topic-1'), 'Second');

      // Rename again at t6, then delete the batch created at t2. The delete must
      // not stamp the topic's edit clock back to t2: the peer would keep
      // "Second" and the session would stall in peerSends.
      await MediaRepository(
        a.database,
      ).renameTopic('topic-1', 'Third', GenerationTitleSource.manual);
      await MediaRepository(a.database).deleteBatch('batch-1');

      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await topicTitle(b, 'topic-1'), 'Third');
      expect(await MediaRepository(b.database).batch('batch-1'), isNull);

      final settled = await a.engine.syncWithPeer(await a.peer(b));
      expect(settled.success, isTrue, reason: settled.summary);
      expect(settled.entityRows, 0);
      expect(settled.entityRowsReceived, 0);
    });

    test('a renamed topic carries the new title', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1', title: 'Before');
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await topicTitle(b, 'topic-1'), 'Before');

      await MediaRepository(
        a.database,
      ).renameTopic('topic-1', 'After', GenerationTitleSource.manual);
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await topicTitle(b, 'topic-1'), 'After');
    });

    test('deleting a topic removes its rows on the peer', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1');
      await putBatch(a, 'batch-1');
      await putItem(a, 'gen-1');
      await a.engine.syncWithPeer(await a.peer(b));
      expect(await MediaRepository(b.database).batch('batch-1'), isNotNull);

      await MediaRepository(a.database).deleteTopic('topic-1');
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await topicTitle(b, 'topic-1'), isNull);
      expect(await MediaRepository(b.database).batch('batch-1'), isNull);
      expect(await MediaRepository(b.database).item('gen-1'), isNull);
    });

    test('a favourite never crosses and survives an incoming apply', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1');
      await putBatch(a, 'batch-1');
      await putItem(a, 'gen-1', favorite: true);
      await a.engine.syncWithPeer(await a.peer(b));

      // A per-device taste: A favourited it, B did not.
      expect(
        (await MediaRepository(b.database).item('gen-1'))!.favorite,
        isFalse,
      );

      // B favourites it, then A republishes the row with a newer clock.
      await MediaRepository(b.database).setFavorite('gen-1', true);
      await a.database.customStatement(
        "UPDATE generation_item_rows SET revised_prompt='re-published', "
        "created_at=9000000 WHERE id='gen-1';",
      );
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      final received = await MediaRepository(b.database).item('gen-1');
      expect(received!.revisedPrompt, 're-published');
      expect(
        received.favorite,
        isTrue,
        reason: 'an incoming row must not clear a local favourite',
      );
    });

    test('an apply that names the child first still lands it', () async {
      final (a, b) = await pair();
      await putTopic(a, 'topic-1', title: 'Peer topic');
      await putBatch(a, 'batch-1');
      await putItem(a, 'gen-1');

      // Read the real wire rows from A, then hand them to B's own apply with the
      // map ordered child-first: a page boundary may deliver a kind before its
      // parent, and that must not abort the session.
      final read = await a.dataPlane.readBusinessRows(
        entityIds: {
          GenerationSyncKind.item.wireName: {'gen-1'},
          GenerationSyncKind.batch.wireName: {'batch-1'},
          GenerationSyncKind.topic.wireName: {'topic-1'},
        },
        preferenceKeys: const {},
      );
      final childFirst = SyncBusinessPayload(
        entities: {
          for (final kind in [
            GenerationSyncKind.item,
            GenerationSyncKind.batch,
            GenerationSyncKind.topic,
          ])
            kind.wireName: read.payload.entities[kind.wireName]!,
        },
      );
      final outcome = await b.dataPlane.applyBusiness(
        childFirst,
        myDeviceId: b.identity.deviceId,
        peerDeviceId: a.identity.deviceId,
      );

      expect(outcome.changed, isTrue);
      expect(outcome.acceptedKeys, hasLength(3));
      expect(await topicTitle(b, 'topic-1'), 'Peer topic');
      expect(await MediaRepository(b.database).batch('batch-1'), isNotNull);
      expect(await MediaRepository(b.database).item('gen-1'), isNotNull);
    });
  });
}
