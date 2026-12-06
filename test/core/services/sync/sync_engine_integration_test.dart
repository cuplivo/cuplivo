import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/core/services/skills/skill_directory_sync.dart';
import 'package:Cuplivo/core/services/sync/blob_sync.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/sync/sync_admission.dart';
import 'package:Cuplivo/core/services/sync/sync_client.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_endpoint_prober.dart';
import 'package:Cuplivo/core/services/sync/sync_family_registry.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_identity.dart';
import 'package:Cuplivo/core/services/sync/sync_limits.dart';
import 'package:Cuplivo/core/services/sync/sync_local_addresses.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_pair_qr.dart';
import 'package:Cuplivo/core/services/sync/sync_server.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/sync_transport.dart';
import '../../../support/sync_payload.dart';
import 'package:Cuplivo/core/services/sync/workspace_content_sync.dart';
import 'package:Cuplivo/features/home/controllers/chat_controller.dart';
import 'package:Cuplivo/features/sync/widgets/sync_pairing_dialogs.dart';
import 'package:Cuplivo/features/sync/widgets/sync_peer_card.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/custom_bottom_sheet.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:provider/provider.dart';
import 'package:Cuplivo/core/services/plugins/plugin_directory_sync.dart';
import 'package:Cuplivo/core/services/plugins/plugin_install_record.dart';

/// End-to-end LAN sync over the real stack: two independent databases, two
/// device identities, mutual TLS on loopback. This is the only place the wire
/// format, the certificate pinning, the session beats and the apply/reload tail
/// meet at once — slice 1 shipped without it, so the first execution is here.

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
    super.workspaceContent,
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
    super.workspaceContent,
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
    super.workspaceContent,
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
    super.workspaceContent,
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
/// the merge is entered: the window between the incoming payload's blob pull
/// and the apply, where a real user edit lands.
class _MidApplyWritePlane extends SyncDataPlane {
  _MidApplyWritePlane({
    required super.repository,
    required super.chatService,
    required super.businessRepository,
    super.businessPreferences,
    super.skillDirectories,
    super.workspaceContent,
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
    super.workspaceContent,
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
    super.workspaceContent,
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
    super.workspaceContent,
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
    super.workspaceContent,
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

/// Pumps [frames] frames of [step]: what a panel that never settles needs.
///
/// `pumpAndSettle` waits for a frame-free quiet, and the pairing dialog never
/// reaches one — its countdown is a `Timer.periodic` that calls `setState` every
/// second and its progress bar is an `AnimationController.repeat(reverse: true)`
/// (see `docs/flaky-tests.md` §15). So the call ran to its own ten-minute
/// deadline and the case failed on the deadline rather than on an expectation,
/// which is also why the eight cases after the first one hung: a deadline
/// reached mid-`pumpAndSettle` leaves the binding's timers behind.
///
/// A bounded pump reaches the same widget state — every route transition and every
/// rebuild these cases wait for is a frame or two — without waiting for a quiet
/// that cannot arrive.
Future<void> pumpPanel(
  WidgetTester tester, {
  int frames = 20,
  Duration step = const Duration(milliseconds: 50),
}) async {
  for (var frame = 0; frame < frames; frame++) {
    await tester.pump(step);
  }
}

/// Closes one widget case's side in the real zone.
///
/// `testWidgets` runs its body under a fake clock, and `ChatService.close()` waits
/// on drift's own shutdown — a future the fake clock never advances. Awaiting it
/// in the body does not fail the case, it *deadlocks* it, and the database it
/// leaves open is what wedged every case after it: those then hung inside the
/// next case's `_Side.start`, which is why one stuck case used to cost eight
/// ten-minute deadlines instead of one. `runAsync` puts the close back on the real
/// event loop, where it completes.
Future<void> _closePanel(
  WidgetTester tester,
  _Side side, {
  ChangeNotifier? release,
}) async {
  await tester.runAsync(() async {
    release?.dispose();
    await side.chatService.close();
    await side.repository.close();
  });
}

/// A [SyncTransport] that stands in for the tailcat tunnel on loopback.
///
/// The production transport rewrites a `tcat:` endpoint into the tunnel's
/// dialing form and supplies a factory whose socket is a plain loopback pipe;
/// the sync client then performs its own TLS handshake over that socket (a
/// `HttpClient` with a `connectionFactory` does not wrap it). This fake keeps
/// that shape exactly: a `tcat:` endpoint resolves to the harness peer's real
/// `127.0.0.1:<boundPort>` TLS listener, and the factory hands back a plain
/// socket to it. Everything above the transport — the pinned TLS, the pairing
/// PIN, the protocol — is the production code, so what a case proves is that
/// the rewrite carries it.
class _LoopbackTailcatTransport implements SyncTransport {
  /// The real listener each tailcat address resolves to, keyed by the address
  /// text the peer would store in a `tcat:` endpoint.
  final Map<String, int> addresses = <String, int>{};

  /// Every URI the sync client built for a remote endpoint, in order. The
  /// rewrite is the only thing between a stored `tcat:` memory and this list,
  /// so the entries show what the client actually dialed.
  final List<Uri> dialed = <Uri>[];

  @override
  SyncUriEndpoint uriEndpointFor(String host, int port) {
    final address = tailcatAddressFromHost(host);
    if (address == null) return (host: host, port: port);
    final peerPort = addresses[address];
    if (peerPort == null) {
      throw StateError('no loopback peer registered for $address');
    }
    // The resolved form is an ordinary loopback address, so the sync client's
    // `https://127.0.0.1:<port>` URL and its TLS handshake are the real ones.
    return (host: '127.0.0.1', port: peerPort);
  }

  /// The plain tunnel socket: connected, not TLS-terminated, exactly the
  /// contract [SyncTransport.connectionFactory] states (the sync client
  /// completes the handshake over it).
  @override
  Future<ConnectionTask<Socket>> Function(Uri, String?, int?)
  get connectionFactory => (uri, proxyHost, proxyPort) {
    dialed.add(uri);
    return Socket.startConnect(uri.host, uri.port);
  };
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
    this.pageBytes = kSyncPageBytes,
    this.now,
    this.transport,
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

  /// This side's page budget — the production value,
  /// shrunk by the budget tests so a conversation of a few kilobytes is "too
  /// large to push" instead of a fixture of tens of megabytes.
  final int pageBytes;

  /// This side's wall clock, when a test needs to move time instead of waiting
  /// for it. Null means the production `DateTime.now`.
  final DateTime Function()? now;

  /// The transport this side's engine dials `tcat:` endpoints through. Null for
  /// every side that only speaks the LAN path: the transport is what makes the
  /// remote cases remote, and an unpaired side never needs it.
  final SyncTransport? transport;

  late final Directory dir;
  late final AppDatabase database;
  late final ChatDatabaseRepository repository;
  late final ChatService chatService;
  late final BusinessRepository businessRepository;
  late final BusinessPreferences businessPreferences;
  late final SyncDeviceIdentity identity;
  late final SyncStore store;
  late final SkillDirectorySync skillDirectories;
  late final WorkspaceContentSync workspaceContent;
  late final SyncDataPlane dataPlane;
  late final SyncEngine engine;
  late final int port;

  /// How many times the engine reported a record-affecting change, and how many
  /// progress beats it published. Two channels on purpose: a blob pull fires the
  /// second once per file and must not fire the first, which is what keeps the
  /// panel from re-reading every peer record per file.
  int stateChanges = 0;
  int progressChanges = 0;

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

  late PluginDirectorySync pluginDirectories;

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

  Future<void> removeWorkspaceFile(String workspaceId, String relPath) async {
    final file = File(
      '${workspaceRoot(workspaceId).path}/${relPath.replaceAll('/', Platform.pathSeparator)}',
    );
    if (await file.exists()) await file.delete();
  }

  /// Installs a skill body the way the skills service does: files on disk plus
  /// the extension entity row that owns them.
  /// Installs one plugin on this side: the folder, and the business row that
  /// tells a peer it exists. Mirrors what `PluginProvider.install` writes.
  Future<void> putPlugin(String id, Map<String, String> files) async {
    for (final entry in files.entries) {
      final file = File('${pluginsRoot.path}/$id/${entry.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value, flush: true);
    }
    final hash = await PluginInstallRecord.codeHashOf(
      Directory('${pluginsRoot.path}/$id'),
    );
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
              'dirHash': hash ?? '',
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

  /// Set when this side is driven through [SyncProvider] instead of a raw
  /// engine — the provider owns the listener then (QR flow, foreground round).
  SyncProvider? provider;

  /// The report of the last session this side *answered*, as the responder's
  /// card would render it.
  SyncSessionReport? responderReport;

  Future<void> start(
    Directory root, {
    bool withEngine = true,
    Future<void> Function(String conversationId)? midPushWrite,
    Future<void> Function(String conversationId)? midApplyWrite,
    Future<void> Function()? vanishBlob,
    _ApplyCounter? failApply,
    String? failApplyConversation,
    List<SyncBlobEntry>? craftedBlobs,
    List<Map<String, dynamic>> Function()? craftedRows,
    bool countCheckpointReads = false,
    Set<String> legacyPeerKeys = const {},
  }) async {
    dir = Directory('${root.path}/$label');
    await dir.create(recursive: true);
    database = AppDatabase(NativeDatabase.memory());
    if (withRecycle) {
      recycle = RecycleService(
        database,
        store: RecycleStore(
          directory: () async => Directory('${dir.path}/bin'),
        ),
      );
    }
    repository = ChatDatabaseRepository(database, recycle: recycle);
    await repository.ensureReady();
    businessRepository = BusinessRepository(database, recycle: recycle);
    businessPreferences = BusinessPreferences(businessRepository);
    await businessPreferences.load();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    identity = await SyncDeviceIdentity.loadOrCreate(dir, fallbackName: label);
    store = SyncStore(dir);
    skillDirectories = SkillDirectorySync(skillsRoot);
    pluginDirectories = PluginDirectorySync(pluginsRoot);
    workspaceContent = WorkspaceContentSync(
      businessRepository: businessRepository,
      store: store,
      // Each side owns its own tree: the production resolver would hand both
      // peers in this process the same global directory.
      resolveRoot: (workspaceId) async {
        final root = workspaceRoot(workspaceId);
        await root.create(recursive: true);
        return root;
      },
      maxFiles: workspaceMaxFiles,
      maxLedgerEntries: workspaceMaxLedgerEntries,
    );
    dataPlane = newerSchema
        ? _NewerSchemaPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            workspaceContent: workspaceContent,
            blobPathResolver: resolveBlob,
          )
        : midPushWrite != null
        ? _MidPushWritePlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            workspaceContent: workspaceContent,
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
            workspaceContent: workspaceContent,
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
            workspaceContent: workspaceContent,
            blobPathResolver: resolveBlob,
            writeBeforeApply: midApplyWrite,
          )
        : craftedBlobs != null
        ? _CraftedBlobPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            workspaceContent: workspaceContent,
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
            workspaceContent: workspaceContent,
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
            workspaceContent: workspaceContent,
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
            workspaceContent: workspaceContent,
            blobPathResolver: resolveBlob,
          )
        : legacyPeerKeys.isNotEmpty
        ? _LegacyPeerPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            workspaceContent: workspaceContent,
            blobPathResolver: resolveBlob,
            hides: legacyPeerKeys,
          )
        : SyncDataPlane(
            repository: repository,
            chatService: chatService,
            businessRepository: businessRepository,
            businessPreferences: businessPreferences,
            skillDirectories: skillDirectories,
            pluginDirectories: pluginDirectories,
            workspaceContent: workspaceContent,
            blobPathResolver: resolveBlob,
          );
    if (!withEngine) return;
    engine = SyncEngine(
      identity: identity,
      store: store,
      dataPlane: dataPlane,
      transport: transport,
      onStateChanged: () => stateChanges++,
      onProgressChanged: () => progressChanges++,
      // The responder's counterpart to the report `syncWithPeer` returns: what
      // *this* device moved while answering the peer's session. Kept so a test
      // can read the card the answering side would show, summary included.
      onResponderSession: (peer, report) => responderReport = report,
      yieldedSessionTtl: yieldedSessionTtl,
      sessionIdleTtl: sessionIdleTtl,
      pageBytes: pageBytes,
      now: now,
      clockUs: () => DateTime.now().microsecondsSinceEpoch + clockOffsetUs,
    );
    port = await engine.start(preferredPort: 0);
  }

  /// Drives this side through the real [SyncProvider] — the layer the QR
  /// pairing and the foreground round live in. [addressSource] stands in for
  /// the machine's interface enumeration, so a test can move this device to
  /// another network without touching a real NIC, and [endpointProbe] stands in
  /// for the online dot's authenticated probe, so a peer can go on- and offline
  /// without a socket.
  Future<SyncProvider> startProvider({
    Future<List<LanAddress>> Function()? addressSource,
    EndpointProbeFn? endpointProbe,
  }) async {
    final started = SyncProvider(
      chatService: chatService,
      repository: repository,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      reloader: BusinessStateReloader(businessPreferences),
      syncDirectory: () async => dir,
      addressSource: addressSource,
      endpointProbe: endpointProbe,
    );
    provider = started;
    await started.start();
    port = started.port ?? 0;
    return started;
  }

  Future<void> dispose() async {
    final viaProvider = provider;
    if (viaProvider != null) {
      // A provider-level pairing kicks its own first session (the window a
      // first sync needs), so a test can end while one is still writing into
      // the temp directory — and teardown's recursive delete then fails with
      // "file in use" instead of reporting anything about the test. Bounded:
      // against a live loopback peer a session drains in milliseconds, and a
      // truly wedged one should surface as its own assertion failure rather
      // than as a teardown that never returns.
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (viaProvider.busyDeviceIds.isNotEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await viaProvider.stop();
      viaProvider.dispose();
    } else {
      await engine.stop();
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
  }) => SyncHello(
    protocolVersion: protocolVersion ?? kSyncProtocolVersion,
    schemaVersion: schemaVersion ?? dataPlane.schemaVersion,
    deviceId: deviceId ?? identity.deviceId,
    deviceName: label,
    platform: 'test',
    manifest: const SyncManifest(<String, SyncManifestEntry>{}),
  );
}

/// Test fixture: [peer] remembers exactly this one address afterwards.
///
/// The whole-set replacement these tests used to call is gone — the panel
/// repairs one address at a time now — so a fixture that wants "a peer whose
/// only remembered address is this one" says so with the per-endpoint API the
/// detail sheet drives.
void _onlyEndpoint(SyncPeerRecord peer, String host, int port) {
  for (final endpoint in List.of(peer.endpoints)) {
    peer.removeEndpoint(endpoint.host, endpoint.port);
  }
  peer.addEndpoint(host, port);
}

/// A [SyncProvider] whose pairing verdict is canned, so the pairing dialog's own
/// behavior — what it announces, and whether it tells a new pairing from an
/// update — is testable without a listener or a socket.
class _StubSyncProvider extends SyncProvider {
  _StubSyncProvider(_Side side)
    : super(
        chatService: side.chatService,
        repository: side.repository,
        businessRepository: side.businessRepository,
        businessPreferences: side.businessPreferences,
        reloader: BusinessStateReloader(side.businessPreferences),
        syncDirectory: () async => side.dir,
      );

  /// What [pairWith] answers; set before the dialog submits.
  SyncPairOutcome outcome = const SyncPairOutcome.success();

  /// The address repairs the detail sheet asked this provider to make, as
  /// `(oldHost, oldPort, newHost, newPort)`, so a test can see both the form
  /// that reached it and which tile it was aimed at.
  final repaired = <(String, int, String, int)>[];

  @override
  Future<void> editPeerEndpoint(
    String deviceId,
    String host,
    int port,
    String newHost,
    int newPort,
  ) async {
    repaired.add((host, port, newHost, newPort));
  }

  /// The addresses the detail sheet asked this provider to forget.
  final deleted = <(String, int)>[];

  @override
  Future<void> removePeerEndpoint(
    String deviceId,
    String host,
    int port,
  ) async {
    deleted.add((host, port));
  }

  @override
  Future<SyncPairOutcome> pairWith({
    required String host,
    required int port,
    required String pin,
    String? expectedDeviceId,
  }) async => outcome;

  /// Marks a peer online the way a probe round does, so a test can watch the
  /// card's reachability note come and go.
  void markOnline(String deviceId) {
    onlineDeviceIds.add(deviceId);
    notifyListeners();
  }
}

/// A provider whose foreground round records the address list it ran on, so a
/// test can see whether the round waited for the enumeration.
class _RoundRecordingProvider extends SyncProvider {
  _RoundRecordingProvider({
    required super.chatService,
    required super.repository,
    required super.businessRepository,
    required super.businessPreferences,
    required super.reloader,
    required super.syncDirectory,
    super.addressSource,
  });

  /// One entry per round that ran — the list the round would have ordered its
  /// dials by.
  final rounds = <List<LanAddress>>[];

  @override
  Future<void> autoSyncRound() async {
    rounds.add(List.of(localAddresses));
  }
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

/// A loopback port nothing is listening on: bound once to learn a free number,
/// then released.
///
/// What it makes constructible is the one topology a two-peer test cannot
/// otherwise produce — a peer whose listener the other side cannot reach — and
/// therefore the push fallback's whole reason to exist.
Future<int> closedPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// Forces a row's mutation clock, so a test can create the clock tie that the
/// deviceId rule exists for.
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

/// A loopback port nothing is listening on (bound then released): the dead
/// candidate the QR endpoint iteration must skip.
Future<int> _unusedPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// Unpair propagation is fire-and-forget on purpose (unpairing must not wait
/// on a peer), so a test that asserts the *peer* reacted has to poll for it.
/// A process-wide stand-in for a machine with a proxy exported: every client the
/// code under test builds is born with the environment's decision, the way
/// `findProxyFromEnvironment` would have given it one.
///
/// `HttpClient.findProxy` is write-only, so this is the only way to make the
/// rule observable from inside the process that runs it. The alternative — the
/// machine's own environment — is not test state, and on CI it decides DIRECT
/// for every address, which is how a guard becomes decoration.
class _ProxiedEnvironment extends HttpOverrides {
  _ProxiedEnvironment(this.environment);

  final Map<String, String> environment;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = (uri) =>
            HttpClient.findProxyFromEnvironment(uri, environment: environment);
}

Future<void> _waitUntil(
  Future<bool> Function() check, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('condition not met within $timeout');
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

  test('a disposed provider is never notified again', () async {
    // Deliberately not added to `sides`: this test disposes the provider itself,
    // and the shared teardown would dispose it a second time (which
    // ChangeNotifier asserts on). The cleanup below is what teardown would do.
    final a = _Side('a');
    await a.start(root, withEngine: false);
    final provider = await a.startProvider(addressSource: () async => const []);

    await provider.stop();
    provider.dispose();

    // Every unawaited tail the provider starts ends in a notification: the
    // interface enumeration, the firewall child process, a session that
    // outlives the screen. `ChangeNotifier` asserts on a notification after
    // dispose, and that assertion surfaces as an unhandled async error — it is
    // reported against whatever test happens to be running when it lands, not
    // against the one that disposed the provider.
    await provider.refreshPeers();
    await provider.refreshLocalAddresses();

    await a.chatService.close();
    await a.repository.close();
  });

  test('an arrival that lands after teardown is dropped, not thrown', () async {
    // Deliberately not added to `sides`: this test disposes its own provider
    // while the engine keeps listening (that is the race), and the shared
    // teardown would dispose it a second time — which ChangeNotifier asserts
    // on. The cleanup below is what teardown would do. Only `b` joins `sides`.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.add(b);

    final provider = await a.startProvider();
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // The provider is torn down; its listener is not. `dispose` closes the
    // arrival stream, and an unanswered `add` on a closed controller throws
    // into whatever is running — here the peer's request, which the server
    // answers as a 500 after the data has already been applied.
    provider.dispose();

    final inbound = await b.peer(a);
    _onlyEndpoint(inbound, '127.0.0.1', a.port);
    await b.store.savePeer(inbound);
    await _seedConversation(b, id: 'conv-late', contents: ['after teardown']);
    final report = await b.engine.syncWithPeer(inbound);

    expect(
      report.success,
      isTrue,
      reason: 'the peer must not be answered with an error: ${report.summary}',
    );
    expect(await _conversationIds(a), contains('conv-late'));

    await provider.stop();
    await a.chatService.close();
    await a.repository.close();
  });

  test(
    'a foreground round runs on the addresses the enumeration produced',
    () async {
      // Deliberately not added to `sides`: this test starts and disposes its own
      // provider, and the shared teardown would dispose it a second time.
      final a = _Side('a');
      await a.start(root, withEngine: false);

      const addresses = <LanAddress>[(name: 'en0', address: '192.168.1.20')];
      final gates = <Completer<void>>[];
      final provider = _RoundRecordingProvider(
        chatService: a.chatService,
        repository: a.repository,
        businessRepository: a.businessRepository,
        businessPreferences: a.businessPreferences,
        reloader: BusinessStateReloader(a.businessPreferences),
        syncDirectory: () async => a.dir,
        addressSource: () async {
          final gate = Completer<void>();
          gates.add(gate);
          await gate.future;
          return addresses;
        },
      );

      final starting = provider.start();
      // The enumeration is in flight and blocked here, which is the window the
      // round used to run in: it must be waiting behind it, not dialing with the
      // empty list the same-subnet preference cannot read anything from.
      await _waitUntil(() async => gates.isNotEmpty);
      expect(provider.rounds, isEmpty);

      gates[0].complete();
      await starting;
      await _waitUntil(() async => provider.rounds.isNotEmpty);
      expect(provider.rounds.single, addresses);

      // Resume goes through the same door, and the race is the same one: the
      // device may have changed networks while the app was away.
      provider.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await _waitUntil(() async => gates.length == 2);
      expect(provider.rounds.length, 1, reason: 'the resumed round waits too');

      gates[1].complete();
      await _waitUntil(() async => provider.rounds.length == 2);
      expect(provider.rounds.last, addresses);

      await provider.stop();
      provider.dispose();
      await a.chatService.close();
      await a.repository.close();
    },
  );

  Future<(_Side, _Side)> pair({
    bool newerSchema = false,
    String host = '127.0.0.1',
    bool aWithRecycle = false,
  }) async {
    final a = _Side('a', withRecycle: aWithRecycle);
    final b = _Side('b', newerSchema: newerSchema);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    final pin = b.engine.openPairing();
    await a.engine.pairWith(host: host, port: b.port, pin: pin);
    return (a, b);
  }

  /// Pairs two already-started sides — the explicit form a three-device
  /// topology needs, where not every pair is paired.
  Future<void> pairSides(_Side initiator, _Side responder) async {
    final pin = responder.engine.openPairing();
    await initiator.engine.pairWith(
      host: '127.0.0.1',
      port: responder.port,
      pin: pin,
    );
  }

  /// Pairs [initiator] with [responder] over the loopback stand-in for the
  /// tailcat tunnel: [initiator] is told only the responder's remote address,
  /// which [transport] resolves to the responder's real listener.
  Future<void> pairOverTailcat(
    _Side initiator,
    _Side responder,
    _LoopbackTailcatTransport transport, {
    required String address,
  }) async {
    transport.addresses[address] = responder.port;
    final pin = responder.engine.openPairing();
    await initiator.engine.pairWith(
      host: tailcatHost(address),
      port: kTailcatRemotePort,
      pin: pin,
      advertisedAddresses: [tailcatHost(address)],
    );
  }

  test('the listener pairs and syncs over IPv6 loopback', () async {
    final (a, b) = await pair(host: '::1');

    // Stored bare on both sides: the socket wants `::1`, a URI wants `[::1]`,
    // and the boundary that brackets it is the client's.
    expect((await a.peer(b)).primaryEndpoint?.host, '::1');
    expect(
      (await b.peer(a)).primaryEndpoint?.host,
      '::1',
      reason: 'the responder learned the address the caller connected from',
    );

    await _seedConversation(a, id: 'conv-v6', contents: ['over v6']);
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _conversationIds(b), contains('conv-v6'));
  });

  test('an IPv4 caller is stored as IPv4, not as its mapped form', () async {
    final (a, b) = await pair();

    // The listener is dual-stack, so an IPv4 caller arrives as
    // `::ffff:127.0.0.1`. Stored as-is, that endpoint cannot be dialed back —
    // `Uri.parse` refuses an unbracketed literal — so the server normalizes the
    // address before the engine ever sees it.
    final bPeer = await b.peer(a);
    expect(bPeer.primaryEndpoint?.host, '127.0.0.1');
    expect(
      bPeer.endpoints.map((endpoint) => endpoint.host),
      isNot(contains('::ffff:127.0.0.1')),
    );

    // The return direction works over that stored host.
    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
  });

  test(
    'pairing pins both sides and backfills the initiator endpoint',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);

      final pin = b.engine.openPairing();
      expect(pin.length, 6);
      expect(b.engine.isPairingOpen, isTrue);

      await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
      expect(b.engine.isPairingOpen, isFalse, reason: 'the PIN is one-shot');

      final aPeer = await a.peer(b);
      expect(aPeer.primaryEndpoint?.host, '127.0.0.1');
      expect(aPeer.primaryEndpoint?.port, b.port);
      expect(aPeer.certPem, b.identity.certPem, reason: 'pinned certificate');

      // The responder learns where the initiator connected from plus the
      // listener port it advertised, so it can start sessions too.
      final bPeer = await b.peer(a);
      expect(bPeer.primaryEndpoint?.host, '127.0.0.1');
      expect(bPeer.primaryEndpoint?.port, a.port);
      expect(bPeer.certPem, a.identity.certPem);
    },
  );

  test('a wrong PIN pairs nothing', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);

    final pin = b.engine.openPairing();
    final wrong = pin == '000000' ? '111111' : '000000';
    await expectLater(
      a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: wrong),
      throwsA(isA<Exception>()),
    );
    expect(await a.store.findPeer(b.identity.deviceId), isNull);
    expect(b.engine.isPairingOpen, isTrue, reason: 'a failed attempt keeps it');
  });

  /// A raw TLS client that accepts the self-signed listener — for /pair
  /// requests no honest SyncClient would ever send.
  Future<(int, String)> postPair(_Side target, String body) async {
    final client = HttpClient()
      ..badCertificateCallback = (cert, host, port) => true;
    try {
      final request = await client.postUrl(
        Uri.parse('https://127.0.0.1:${target.port}/pair'),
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

    // An unparseable certificate is a client error too, not a 500.
    final (badCertStatus, badCertBody) = await postPair(
      b,
      '{"pin": "000000", "deviceId": "d", "deviceName": "", '
      '"platform": "t", "certPem": "not-a-pem"}',
    );
    expect(badCertStatus, HttpStatus.badRequest);
    expect(badCertBody, contains('bad_cert'));

    // A well-shaped request still reaches the pairing logic (refused here
    // because no window is open), so the guards gate nothing else.
    final (idleStatus, idleBody) = await postPair(
      b,
      '{"pin": "000000", "deviceId": "${b.identity.deviceId}", '
      '"deviceName": "", "platform": "t", '
      '"certPem": ${jsonEncode(b.identity.certPem)}}',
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
      identity: b.identity,
      store: b.store,
      handler: b.engine,
      deadlineFor: (_) => const Duration(milliseconds: 300),
    );
    final port = await server.start(address: '127.0.0.1', requestedPort: 0);
    addTearDown(server.stop);

    final socket = await SecureSocket.connect(
      '127.0.0.1',
      port,
      onBadCertificate: (_) => true,
    );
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
    final client = HttpClient()
      ..badCertificateCallback = (cert, host, port) => true;
    try {
      final request = await client.postUrl(
        Uri.parse('https://127.0.0.1:$port/pair'),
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
    const strangerId = 'stranger-device';
    final request = SyncPairRequest(
      pin: pin,
      deviceId: strangerId,
      deviceName: 'stranger',
      platform: 'test',
      certPem: 'not-a-real-pem',
    );

    Object? cancelled;
    try {
      await a.engine.handlePair(
        request,
        '127.0.0.1',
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
      await a.engine.handlePair(request, '127.0.0.1', admission: a.gate()),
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
    final session = a.engine.client.openSession(
      peer,
      host: '127.0.0.1',
      port: b.port,
    );
    addTearDown(session.close);

    // Repeating it proves exactly one thing each time and writes nothing: the
    // listener has no state for this route, which is what lets the panel call
    // it every ten seconds.
    await session.ping();
    await session.ping();

    // Without a secret the same request is refused, so a success can only mean
    // reachable *and* paired.
    final client = HttpClient()
      ..badCertificateCallback = (cert, host, port) => true;
    try {
      final request = await client.postUrl(
        Uri.parse('https://127.0.0.1:${b.port}${SyncServer.pingPath}'),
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
      identity: b.identity,
      store: b.store,
      handler: b.engine,
      // Long enough that the held request cannot free the lane on its own.
      deadlineFor: (_) => const Duration(minutes: 5),
    );
    final port = await server.start(address: '127.0.0.1', requestedPort: 0);
    addTearDown(server.stop);
    final peer = await a.peer(b);

    // Hold the serial lane with a request whose body never finishes arriving.
    final socket = await SecureSocket.connect(
      '127.0.0.1',
      port,
      onBadCertificate: (_) => true,
    );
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

    final session = a.engine.client.openSession(
      peer,
      host: '127.0.0.1',
      port: port,
    );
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

  test('a request against a peer that stops answering times out', () async {
    // Trigger (a) of the review: a peer that completes the handshake and then
    // stalls must not leave the caller's await pending forever — the provider's
    // busyDeviceIds would stay set and automatic rounds would stop for the life
    // of the process.
    final (a, b) = await pair();
    final silent = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      b.identity.buildContext(),
      requestClientCertificate: false,
    );
    addTearDown(() => silent.close(force: true));

    final session = a.engine.client.openSession(
      await a.peer(b),
      host: '127.0.0.1',
      port: silent.port,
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
    // is a listener that speaks the peer's certificate and never answers, so the
    // round is still dialing when the hello arrives — exactly the one-way LAN
    // case, where refusing would leave both devices failing forever while the
    // reachable direction sat idle.
    final silent = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      b.identity.buildContext(),
      requestClientCertificate: false,
    );
    final pending = a.engine.syncWithPeer(
      aPeer,
      host: '127.0.0.1',
      port: silent.port,
    );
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

  test('a crossing dial leaves no pair stuck on busy', () async {
    // Both devices decide to sync in the same moment. Each one's hello lands
    // while its own round is still unanswered, so each yields and answers —
    // and since neither client is left running, each holds a session nobody
    // will drive. That pair used to stay busy until the listener restarted:
    // `_sessions` was only swept at the top of `handleHello`, which is a call
    // a pair that refuses its own dials never makes.
    const window = Duration(seconds: 2);
    final a = _Side('a', yieldedSessionTtl: window);
    final b = _Side('b', yieldedSessionTtl: window);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    // One listener per direction that completes the handshake and never
    // answers a hello: each round is in flight and provably unanswered when
    // the other side's hello arrives.
    final silentForA = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      b.identity.buildContext(),
      requestClientCertificate: false,
    );
    final silentForB = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      a.identity.buildContext(),
      requestClientCertificate: false,
    );
    try {
      final pendingA = a.engine.syncWithPeer(
        await a.peer(b),
        host: '127.0.0.1',
        port: silentForA.port,
      );
      final pendingB = b.engine.syncWithPeer(
        await b.peer(a),
        host: '127.0.0.1',
        port: silentForB.port,
      );

      final helloAtA = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: b.dataPlane.schemaVersion,
        deviceId: b.identity.deviceId,
        deviceName: b.label,
        platform: 'test',
        manifest: await b.dataPlane.buildManifest(),
        listenPort: b.port,
      );
      final helloAtB = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: a.dataPlane.schemaVersion,
        deviceId: a.identity.deviceId,
        deviceName: a.label,
        platform: 'test',
        manifest: await a.dataPlane.buildManifest(),
        listenPort: a.port,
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

      // Neither client survives the yield, so both rounds end superseded. The
      // silent listeners are closed first: that settles the two pending
      // requests now instead of leaving them to their own deadline, and it
      // leaves the abandoned session as the *only* thing that can refuse the
      // next round (a cancelled round leaves `_initiatorRounds` when it ends).
      await silentForA.close(force: true);
      await silentForB.close(force: true);
      expect((await pendingA).refusal, SyncRefusalReason.superseded);
      expect((await pendingB).refusal, SyncRefusalReason.superseded);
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
      // session over the address pairing proved.
      await Future<void>.delayed(window + const Duration(milliseconds: 500));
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
    _onlyEndpoint(peer, '127.0.0.1', 1);
    await a.store.savePeer(peer);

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
      _onlyEndpoint(peer, '127.0.0.1', 1);
      await a.store.savePeer(peer);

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

    // The push has now been running for longer than the whole idle window.
    clock = clock.add(const Duration(minutes: 3));
    final peer = await b.peer(a);
    _onlyEndpoint(peer, '127.0.0.1', 1);
    await b.store.savePeer(peer);
    final round = await b.engine.syncWithPeer(peer);

    expect(
      b.engine.hasResponderSession(a.identity.deviceId),
      isTrue,
      reason: 'a beat in flight is activity, not idleness',
    );
    expect(round.refusal, SyncRefusalReason.busy);

    // And the session survives to the end of its own work: the fetch beat that
    // closes it is still served, so the push completes.
    gate.complete();
    final report = await pending;
    expect(report.success, isTrue, reason: report.summary);
    expect(b.engine.hasResponderSession(a.identity.deviceId), isFalse);
  });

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

  testWidgets('the pairing code dialog cannot be dismissed by a gesture', (
    tester,
  ) async {
    // The pairing window outlives a dismissed dialog: the PIN and QR stay
    // valid for five minutes and nothing else on screen shows it. The dialog
    // therefore refuses barrier taps and system back.
    final a = _Side('a');
    // Real sockets and the identity filesystem do not complete under the
    // widget tester's fake clock, so the setup runs on the real one.
    late final SyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      sides.add(a);
      provider = await a.startProvider();
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showSyncPairingDialogs(context: context, showCode: true),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    // No pumpAndSettle: the dialog runs a one-second countdown ticker.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(provider.isPairingOpen, isTrue);

    // A barrier tap must not close it — that is the path that used to leave
    // an invisible open window behind.
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(provider.isPairingOpen, isTrue);

    // The explicit close cancels the window with the dialog.
    await tester.tap(find.text(l10n.lanSyncClosePairing));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsNothing);
    expect(provider.isPairingOpen, isFalse);
  });

  testWidgets('closing the pairing code dialog pops only the dialog', (
    tester,
  ) async {
    // Two closers race: the close button cancels the window (the expiry
    // reads null from then on) and pops, but `mounted` stays true until the
    // exit animation finishes — a countdown tick landing inside that window
    // used to see the nulled expiry and pop a second time, taking the page
    // beneath the dialog with it. The pumps below land a tick 50 ms into the
    // exit animation, which reproduces the race deterministically.
    final a = _Side('a');
    late final SyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      sides.add(a);
      provider = await a.startProvider();
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showSyncPairingDialogs(context: context, showCode: true),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump(); // Dialog built; the ticker's first tick is due at +1s.
    // Stop 50 ms short of the tick, so the close below starts its exit
    // animation with the next tick still ahead of it.
    await tester.pump(const Duration(milliseconds: 950));
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.tap(find.text(l10n.lanSyncClosePairing));
    // The due tick fires 50 ms into the exit animation, while the dialog's
    // state is still mounted.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(provider.isPairingOpen, isFalse);
    // Exactly one pop: the page that hosted the dialog survived the close.
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('the pairing QR is sized for an IPv6 endpoint', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(child: PairingQrImage(data: 'cuplivo-pair:v1:whatever')),
        ),
      ),
    );

    final image = tester.widget<PairingQrImage>(find.byType(PairingQrImage));
    expect(image.size, kPairingQrEdge);
    expect(image.errorCorrectLevel, kPairingQrErrorCorrectLevel);
    expect(kPairingQrErrorCorrectLevel, QrErrorCorrectLevel.L);
    // The rendered square really is that size — the module size a camera sees
    // is this number divided by the symbol's module count.
    expect(tester.getSize(find.byType(PrettyQrView)), const Size(220, 220));
  });

  testWidgets('the pairing QR follows this device onto another network', (
    tester,
  ) async {
    final a = _Side('a');
    late final SyncProvider provider;
    late final AppLocalizations l10n;
    var source = <LanAddress>[(name: 'wlan0', address: '10.9.0.5')];
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      sides.add(a);
      provider = await a.startProvider(addressSource: () async => source);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
      await pumpEventQueue();
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showSyncPairingDialogs(context: context, showCode: true),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 950));

    // What the image on screen actually encodes, not what the list says.
    SyncPairQrPayload encoded() => SyncPairQrPayload.parse(
      tester.widget<PairingQrImage>(find.byType(PairingQrImage)).data,
    );
    expect(encoded().endpoints, [('10.9.0.5', provider.port)]);

    // The device joins another network while the dialog is open. The QR used to
    // be encoded once, at open, so it kept advertising the network this device
    // had just left while the list below it showed the new one.
    source = [(name: 'wlan0', address: '192.168.44.9')];
    await tester.runAsync(() => provider.refreshLocalAddresses());
    await tester.pump(
      const Duration(seconds: 1),
    ); // the countdown tick rebuilds

    expect(encoded().endpoints, [('192.168.44.9', provider.port)]);
    // The addresses wait behind the dialog's disclosure now, so nothing on
    // screen names them until it is opened — and once it is, the list and the
    // image agree. The dialog scrolls, so the header has to be brought into the
    // viewport before it can be tapped.
    expect(find.text('192.168.44.9:${provider.port}'), findsNothing);
    final disclosure = find.text(l10n.lanSyncShowAddresses);
    await tester.ensureVisible(disclosure);
    await tester.pump();
    await tester.tap(disclosure);
    await tester.pump();
    expect(
      find.text('192.168.44.9:${provider.port}'),
      findsOneWidget,
      reason: 'the image and the list agree',
    );

    // Close it, so the countdown ticker does not outlive the test.
    await tester.tap(find.text(l10n.lanSyncClosePairing));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('entering a code re-reads this device addresses first', (
    tester,
  ) async {
    final a = _Side('a');
    late final SyncProvider provider;
    var source = <LanAddress>[(name: 'wlan0', address: '10.9.0.5')];
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      sides.add(a);
      provider = await a.startProvider(addressSource: () async => source);
      await pumpEventQueue();
    });

    // The device joined another network with the app in the foreground: no
    // lifecycle event fires, so nothing has re-enumerated yet.
    source = [(name: 'wlan0', address: '192.168.44.9')];
    expect(provider.localAddresses.single.address, '10.9.0.5');

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showSyncPairingDialogs(context: context, showCode: false),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    // Opening the entering side is what re-reads them: the addresses this side
    // advertises ride in the pairing request, and the peer remembers every
    // candidate it is handed — a hint from the network this device just left is
    // a dead candidate the peer would keep dialing.
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNWidgets(3), reason: 'the form opened');
    expect(provider.localAddresses.single.address, '192.168.44.9');

    // Dismissed, so no route outlives the test.
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
  });

  testWidgets('a hand-typed code announces the device it paired with', (
    tester,
  ) async {
    // Deliberately not added to `sides`: this side runs no engine of its own —
    // the dialog's provider is a stub — and the shared teardown disposes either
    // an engine or a provider started through `startProvider`. The cleanup at
    // the end of this test is what that teardown would do.
    final a = _Side('a');
    late final AppLocalizations l10n;
    late final _StubSyncProvider provider;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showSyncPairingDialogs(context: context, showCode: false),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Future<void> pairByHand() async {
      await tester.tap(find.text('open'));
      await pumpPanel(tester);
      await tester.enterText(find.byType(TextField).at(0), '192.168.1.7');
      await tester.enterText(find.byType(TextField).at(1), '9527');
      // Six digits submits the form, which is the path the phone user takes.
      await tester.enterText(find.byType(TextField).at(2), '123456');
      await pumpPanel(tester);
    }

    bool announced(String message) => AppSnackBarManager().activeToasts.any(
      (toast) => toast.notification.message == message,
    );

    provider.outcome = const SyncPairOutcome.success(
      peerName: 'Studio desktop',
      peerDeviceId: 'abc1234567890def',
    );
    await pairByHand();

    // Typing the code by hand used to pop in silence, so the one success the
    // user had to trigger themselves was the only one with no confirmation.
    expect(
      announced(l10n.lanSyncPairSuccess('Studio desktop')),
      isTrue,
      reason: 'the manual path names the device it paired with',
    );
    expect(find.byType(AlertDialog), findsNothing, reason: 'paired: it closes');

    // A device already in the list is an update rather than a new pairing — the
    // same distinction the scanned path draws from the peer list.
    provider.peers = [
      SyncPeerRecord(
        deviceId: 'abc1234567890def',
        certPem: 'pem',
        secret: 'secret',
        name: 'Studio desktop',
        platform: 'test',
      ),
    ];
    await pairByHand();
    expect(
      announced(l10n.lanSyncPairUpdatedSnackbar('Studio desktop')),
      isTrue,
      reason: 're-pairing an existing device reads as an update',
    );

    // Let both toasts expire: neither their own timer nor their exit animation
    // may outlive the test.
    await tester.pump(const Duration(seconds: 4));
    await pumpPanel(tester);
    expect(AppSnackBarManager().activeToasts, isEmpty);

    await _closePanel(tester, a, release: provider);
  });

  testWidgets('a peer card says how long ago, and one tile per address', (
    tester,
  ) async {
    // Not added to `sides`, for the same reason as the pairing-dialog test
    // above: this side runs no engine of its own.
    final a = _Side('a');
    late final _StubSyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    final copied = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied.add(call);
        return null;
      },
    );

    final peer = SyncPeerRecord(
      deviceId: 'peer-1',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'android',
      endpoints: [
        SyncPeerEndpoint(host: '192.168.1.5', port: 9527),
        SyncPeerEndpoint(host: 'fd00::5', port: 9527),
      ],
      lastSyncedAt: DateTime.now().subtract(const Duration(minutes: 4)),
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncPeerCard(peer: peer)),
        ),
      ),
    );

    // How long ago, not a timestamp — the tooltip keeps the exact time. The
    // address is *not* on this line any more: it is a tile below.
    final subtitle =
        '${l10n.lanSyncPlatformAndroid} · ${l10n.lanSyncMinutesAgo(4)}';
    expect(
      find.text('$subtitle · ${l10n.lanSyncTemporarilyUnreachable}'),
      findsOneWidget,
      reason:
          'nothing has answered for this peer yet, and being away is said '
          'in the weakest voice the card has',
    );

    // A peer an answer has reached loses the note; the platform and the
    // freshness stay.
    provider.markOnline('peer-1');
    await tester.pump();
    expect(find.text(subtitle), findsOneWidget);

    expect(
      find.text('192.168.1.5:9527'),
      findsNothing,
      reason: 'the header leaves the addresses to the tiles',
    );

    // Two addresses are two tiles, named by their bare host until the user
    // names them.
    expect(find.text('192.168.1.5'), findsOneWidget);
    expect(find.text('fd00::5'), findsOneWidget);
    // Nothing has probed them in this launch, so neither has a figure — and a
    // persisted one would be a stale claim.
    expect(find.text('—'), findsNWidgets(2));

    // The name is the rename target.
    await tester.tap(find.text('192.168.1.5'));
    await pumpPanel(tester);
    expect(find.text(l10n.lanSyncRenameEndpointTitle), findsWidgets);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await pumpPanel(tester);

    // The latency is the detail target, and the detail is where the address is
    // copied from.
    await tester.tap(
      find.descendant(
        of: find.byKey(
          ValueKey('syncEndpointTile:${peer.endpoints.first.label}'),
        ),
        matching: find.text('—'),
      ),
    );
    await pumpPanel(tester);
    expect(find.text('192.168.1.5:9527'), findsOneWidget);
    await tester.tap(find.text(l10n.lanSyncCopy));
    await pumpPanel(tester);

    expect(
      (copied.single.arguments as Map)['text'],
      '192.168.1.5:9527',
      reason: 'the tile that was tapped is the address that is copied',
    );
    expect(
      AppSnackBarManager().activeToasts.any(
        (toast) => toast.notification.message == l10n.lanSyncAddressCopied,
      ),
      isTrue,
      reason: 'a copy with no feedback is indistinguishable from a dead tap',
    );

    await tester.pump(const Duration(seconds: 4));
    await pumpPanel(tester);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );

    await _closePanel(tester, a, release: provider);
  });

  testWidgets('the address repair stores the bare host, like pairing does', (
    tester,
  ) async {
    // Not added to `sides`, for the same reason as the peer-card test above.
    final a = _Side('a');
    late final _StubSyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    final peer = SyncPeerRecord(
      deviceId: 'peer-1',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'linux',
      endpoints: [SyncPeerEndpoint(host: 'fd00::5', port: 9527)],
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncPeerCard(peer: peer)),
        ),
      ),
    );

    // The repair lives in the address's own detail now, one tile deep.
    await tester.tap(
      find.descendant(
        of: find.byKey(
          ValueKey('syncEndpointTile:${peer.endpoints.single.label}'),
        ),
        matching: find.text('—'),
      ),
    );
    await pumpPanel(tester);
    await tester.tap(find.text(l10n.lanSyncEditAddress));
    await pumpPanel(tester);
    // The bracketed literal is what the detail shows and copies, so pasting the
    // address back into the repair field is the journey this field exists for —
    // and storage keeps the bare host, which is what the dial needs.
    await tester.enterText(find.byType(TextField).at(0), '[fd00::9]');
    await tester.enterText(find.byType(TextField).at(1), '9528');
    await tester.tap(find.widgetWithText(FilledButton, 'OK'));
    await pumpPanel(tester);

    expect(provider.repaired.single, ('fd00::5', 9527, 'fd00::9', 9528));

    await _closePanel(tester, a, release: provider);
  });

  testWidgets('deleting one address from its detail reaches the store', (
    tester,
  ) async {
    // A started provider and a real store, because the point of this half is
    // that the destructive action is a *persisted* one: an address that comes
    // back after a restart is worse than one that was never deleted. The wiring
    // from the tap to this call is the widget test below.
    final a = _Side('a');
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      sides.add(a);
      await a.store.savePeer(
        SyncPeerRecord(
          deviceId: 'peer-1',
          certPem: 'pem',
          secret: 'secret',
          name: 'Studio desktop',
          platform: 'android',
          endpoints: [
            SyncPeerEndpoint(host: '10.0.0.3', port: 9527),
            SyncPeerEndpoint(host: '192.168.1.7', port: 9527),
          ],
        ),
      );
      final provider = await a.startProvider(
        addressSource: () async => const [],
      );
      await provider.refreshPeers();

      await provider.removePeerEndpoint('peer-1', '10.0.0.3', 9527);

      expect(
        provider.peers.single.endpoints.map((e) => e.host).toList(),
        ['192.168.1.7'],
        reason: 'the tile that was deleted is gone and the other is untouched',
      );
      final stored = await a.store.findPeer('peer-1');
      expect(stored!.endpoints.map((e) => e.host).toList(), [
        '192.168.1.7',
      ], reason: 'a delete that does not survive a restart is not a delete');
    });
  });

  testWidgets('the delete gesture in the detail is what asks for the delete', (
    tester,
  ) async {
    final a = _Side('a');
    late final _StubSyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    final peer = SyncPeerRecord(
      deviceId: 'peer-1',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'android',
      endpoints: [
        SyncPeerEndpoint(host: '10.0.0.3', port: 9527),
        SyncPeerEndpoint(host: '192.168.1.7', port: 9527),
      ],
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncPeerCard(peer: peer)),
        ),
      ),
    );

    await tester.tap(
      find.descendant(
        of: find.byKey(
          ValueKey('syncEndpointTile:${peer.endpoints.first.label}'),
        ),
        matching: find.text('—'),
      ),
    );
    await pumpPanel(tester);
    await tester.tap(find.text(l10n.lanSyncDeleteEndpoint));
    await pumpPanel(tester);

    expect(provider.deleted.single, (
      '10.0.0.3',
      9527,
    ), reason: 'the tile the detail was opened for is the one that goes');
    // The sheet is about an address that just stopped existing.
    expect(find.byType(CustomBottomSheet), findsNothing);

    await _closePanel(tester, a, release: provider);
  });

  testWidgets(
    'the address detail is a sheet on a phone and a dialog on a desk',
    (tester) async {
      final a = _Side('a');
      late final _StubSyncProvider provider;
      late final AppLocalizations l10n;
      await tester.runAsync(() async {
        await a.start(root, withEngine: false);
        provider = _StubSyncProvider(a);
        l10n = await AppLocalizations.delegate.load(const Locale('en'));
      });
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final peer = SyncPeerRecord(
        deviceId: 'peer-1',
        certPem: 'pem',
        secret: 'secret',
        name: 'Studio desktop',
        platform: 'macos',
        endpoints: [SyncPeerEndpoint(host: '192.168.1.5', port: 9527)],
      );
      final tile = find.descendant(
        of: find.byKey(
          ValueKey('syncEndpointTile:${peer.endpoints.single.label}'),
        ),
        matching: find.text('—'),
      );

      Future<void> openAt(Size size) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 3.0;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          ChangeNotifierProvider<SyncProvider>.value(
            value: provider,
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(body: SyncPeerCard(peer: peer)),
            ),
          ),
        );
        await tester.tap(tile);
        await pumpPanel(tester);
      }

      // A phone: the app's sheet. A desk: a dialog — the app never puts a bottom
      // sheet on a desktop, where the drag/expand gesture means nothing.
      await openAt(const Size(390 * 3, 844 * 3));
      expect(find.byType(CustomBottomSheet), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);

      await openAt(const Size(1440 * 3, 900 * 3));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byType(CustomBottomSheet), findsNothing);
      // The same body either way, rows and the two repairs included.
      expect(find.text(l10n.lanSyncEndpointLatency), findsOneWidget);
      expect(find.text(l10n.lanSyncDeleteEndpoint), findsOneWidget);

      await _closePanel(tester, a, release: provider);
    },
  );

  testWidgets('a peer card renders its outcome as chips, not one joined line', (
    tester,
  ) async {
    final a = _Side('a');
    late final _StubSyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    final peer = SyncPeerRecord(
      deviceId: 'peer-1',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'android',
      endpoints: [SyncPeerEndpoint(host: '192.168.1.5', port: 9527)],
      lastSyncedAt: DateTime.now(),
      lastReport: const SyncPeerReport(
        success: true,
        sent: 2,
        received: 3,
        upsertedMessages: 128,
        blobsMoved: 2,
        blobBytes: 3 * 1024 * 1024,
        skillsUpdated: 1,
        deferred: 1,
      ),
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncPeerCard(peer: peer)),
        ),
      ),
    );

    expect(find.text(l10n.lanSyncReportSent(2)), findsOneWidget);
    expect(find.text(l10n.lanSyncReportReceived(3)), findsOneWidget);
    expect(find.text(l10n.lanSyncReportMessagesUpserted(128)), findsOneWidget);
    expect(
      find.text(l10n.lanSyncReportBlobsWithSize(2, '3.00 MB')),
      findsOneWidget,
      reason: 'a file count carries its size, formatted the app-wide way',
    );
    expect(find.text(l10n.lanSyncReportSkills(1)), findsOneWidget);
    expect(
      find.text(l10n.lanSyncReportDeferred(1)),
      findsOneWidget,
      reason: 'a deferred item is named, not left to a log',
    );
    // The single " · "-joined line is exactly what this replaced.
    expect(
      find.text(
        '${l10n.lanSyncReportSent(2)} · ${l10n.lanSyncReportReceived(3)}',
      ),
      findsNothing,
    );
    // No probe has run, so the dot is the honest gray one.
    expect(find.byTooltip(l10n.lanSyncOffline), findsOneWidget);

    await _closePanel(tester, a, release: provider);
  });

  testWidgets('a settled session that moved nothing reads as up to date', (
    tester,
  ) async {
    final a = _Side('a');
    late final _StubSyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    final peer = SyncPeerRecord(
      deviceId: 'peer-1',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'linux',
      endpoints: [SyncPeerEndpoint(host: '192.168.1.5', port: 9527)],
      lastSyncedAt: DateTime.now(),
      lastReport: const SyncPeerReport(success: true),
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncPeerCard(peer: peer)),
        ),
      ),
    );

    expect(find.text(l10n.lanSyncUpToDate), findsOneWidget);
    expect(
      find.text(l10n.lanSyncReportSent(0)),
      findsNothing,
      reason: '"0 sent" is noise; nothing moved is the fact',
    );

    await _closePanel(tester, a, release: provider);
  });

  testWidgets('a card shows the online dot and the first-sync warning', (
    tester,
  ) async {
    final a = _Side('a');
    late final _StubSyncProvider provider;
    late final AppLocalizations l10n;
    await tester.runAsync(() async {
      await a.start(root, withEngine: false);
      provider = _StubSyncProvider(a);
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    // A session with this peer is running, and it is the first one ever.
    provider.onlineDeviceIds.add('peer-1');
    provider.busyDeviceIds.add('peer-1');

    final peer = SyncPeerRecord(
      deviceId: 'peer-1',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'android',
      endpoints: [SyncPeerEndpoint(host: '192.168.1.5', port: 9527)],
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<SyncProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncPeerCard(peer: peer)),
        ),
      ),
    );

    expect(find.byTooltip(l10n.lanSyncOnline), findsOneWidget);
    expect(
      find.text(l10n.lanSyncFirstSyncHint),
      findsOneWidget,
      reason: 'the longest session is the one that needs both apps awake',
    );
    expect(
      find.text(l10n.lanSyncPhaseConnecting),
      findsOneWidget,
      reason: 'no engine beat yet, so the card names the first one',
    );
    expect(
      find.text(l10n.lanSyncSyncNow),
      findsNothing,
      reason: 'the button is replaced by the progress it started',
    );

    await _closePanel(tester, a, release: provider);
  });

  test('a QR-scanned fingerprint pairs without a typed PIN', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);

    final pin = b.engine.openPairing();
    await a.engine.pairWith(
      host: '127.0.0.1',
      port: b.port,
      pin: pin,
      expectedDeviceId: b.identity.deviceId,
    );

    final aPeer = await a.peer(b);
    expect(aPeer.deviceId, b.identity.deviceId);
    expect(aPeer.primaryEndpoint?.host, '127.0.0.1');
    expect(aPeer.primaryEndpoint?.port, b.port);
    expect(b.engine.isPairingOpen, isFalse, reason: 'the PIN is spent');
  });

  test(
    'a QR-pinned remote pairing refuses a wrong fingerprint before the PIN',
    () async {
      // The QR hard pin is the one identity check the remote path must not lose:
      // the certificate arrives inside the TLS handshake the sync client now
      // performs over the tunnel socket, so a wrong scanned fingerprint has to be
      // refused there — before the pairing body (the PIN) leaves this device.
      const address = 'test-remote-address';
      final transport = _LoopbackTailcatTransport();
      final a = _Side('a', transport: transport);
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      transport.addresses[address] = b.port;

      final pin = b.engine.openPairing();
      await expectLater(
        a.engine.pairWith(
          host: tailcatHost(address),
          port: kTailcatRemotePort,
          pin: pin,
          expectedDeviceId: 'f' * 64,
        ),
        throwsA(
          isA<SyncClientException>().having(
            (error) => error.message,
            'message',
            'pair_fingerprint_mismatch',
          ),
        ),
      );
      expect(await a.store.findPeer(b.identity.deviceId), isNull);
      expect(
        b.engine.isPairingOpen,
        isTrue,
        reason: 'the handshake never completed, so nothing was spent here',
      );

      // The very same PIN still pairs once the fingerprint is the right one.
      await a.engine.pairWith(
        host: tailcatHost(address),
        port: kTailcatRemotePort,
        pin: pin,
        expectedDeviceId: b.identity.deviceId,
        advertisedAddresses: [tailcatHost(address)],
      );
      final aPeer = await a.peer(b);
      expect(aPeer.primaryEndpoint?.host, tailcatHost(address));
      expect(aPeer.primaryEndpoint?.port, kTailcatRemotePort);
    },
  );

  test('a manually typed remote pairing stores the tcat endpoint', () async {
    // The address + PIN path has no fingerprint to pin, so what this case
    // proves is the transport half: the pairing reached the peer through the
    // rewritten endpoint, and both records kept the remote memory — the
    // initiator's proven endpoint and the responder's advertised candidate.
    const address = 'test-remote-address';
    final transport = _LoopbackTailcatTransport();
    final a = _Side('a', transport: transport);
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);

    await pairOverTailcat(a, b, transport, address: address);

    final aPeer = await a.peer(b);
    expect(aPeer.primaryEndpoint?.host, tailcatHost(address));
    expect(aPeer.primaryEndpoint?.port, kTailcatRemotePort);
    expect(
      transport.dialed,
      isNotEmpty,
      reason: 'pairing went through the storage-rewrite seam',
    );
    expect(
      transport.dialed.every(
        (uri) => uri.host == '127.0.0.1' && uri.port == b.port,
      ),
      isTrue,
      reason: 'the tcat host never reached the socket layer',
    );

    // The responder learned the candidate the initiator advertised, on the
    // remote port constant (a tcat endpoint's port is the protocol constant,
    // not the peer's LAN listener port).
    final bPeer = await b.peer(a);
    expect(
      bPeer.endpointFor(tailcatHost(address), kTailcatRemotePort),
      isNotNull,
    );
    expect(
      bPeer.endpoints.where((endpoint) => endpoint.host == '127.0.0.1'),
      isEmpty,
      reason:
          'a relayed connection comes from this device\'s own loopback, and '
          'the remote marker suppresses that source hint',
    );
  });

  test('a tcat endpoint carries a later session over real TLS', () async {
    // The paired memory must be dialable again: the session resolves the stored
    // `tcat:` endpoint through the transport, completes a real TLS handshake
    // over the returned plain socket and runs protocol 11 end to end.
    const address = 'test-remote-address';
    final transport = _LoopbackTailcatTransport();
    final a = _Side('a', transport: transport);
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairOverTailcat(a, b, transport, address: address);
    final dialsBeforeSession = transport.dialed.length;

    await _seedConversation(
      a,
      id: 'conv-remote',
      contents: ['over the tcat tunnel'],
    );
    final report = await a.engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue, reason: report.summary);
    expect(await _conversationIds(b), contains('conv-remote'));
    final sessionDials = transport.dialed.sublist(dialsBeforeSession);
    expect(
      sessionDials,
      isNotEmpty,
      reason: 'the session dialed the stored tcat endpoint again',
    );
    expect(
      sessionDials.every(
        (uri) => uri.host == '127.0.0.1' && uri.port == b.port,
      ),
      isTrue,
    );
    // The hello carried the remote marker too: answering must not teach the
    // responder that the peer's LAN address is its own loopback.
    final bPeer = await b.peer(a);
    expect(
      bPeer.endpoints.where((endpoint) => endpoint.host == '127.0.0.1'),
      isEmpty,
    );
  });

  test('a remote session pulls an attachment back through the tunnel', () async {
    // A responder answers a pushed attachment over a *separate* connection to
    // the initiator's own listener — the session's connection points the wrong
    // way. On a remote session that reverse connection must itself go through
    // the tailcat transport; a LAN-shaped dial would treat `tcat:...` as a
    // hostname, never reach the peer, and leave the picture a permanently
    // pending blob that only a push can repair.
    const addressA = 'test-remote-address-a';
    const addressB = 'test-remote-address-b';
    final aTransport = _LoopbackTailcatTransport();
    final bTransport = _LoopbackTailcatTransport();
    final a = _Side('a', transport: aTransport);
    final b = _Side('b', transport: bTransport);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    aTransport.addresses[addressB] = b.port;
    bTransport.addresses[addressA] = a.port;
    // Each side advertises its own remote endpoint, so b learns where to dial a
    // back from a's hello — that candidate is what the reverse pull uses.
    a.engine.extraAdvertisedHosts = [tailcatHost(addressA)];
    b.engine.extraAdvertisedHosts = [tailcatHost(addressB)];

    // Pair a -> b over the tunnel: b's record of a is then a `tcat:` endpoint
    // with no loopback address to fall back on.
    final pin = b.engine.openPairing();
    await a.engine.pairWith(
      host: tailcatHost(addressB),
      port: kTailcatRemotePort,
      pin: pin,
      advertisedAddresses: [tailcatHost(addressA)],
    );

    await _writeBlob(a, 'images/remote.png', 'a picture across networks');
    await _seedConversationWithImage(
      a,
      id: 'conv-remote-image',
      uri: 'kelivo-file:///images/remote.png',
    );

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);
    expect(await _conversationIds(b), contains('conv-remote-image'));

    // The bytes arrived, not only the row that references them: the pull is the
    // step that makes an attachment an attachment rather than a broken image.
    expect(
      await _assetPathsFor(b, 'conv-remote-image-m0'),
      contains('kelivo-file:///images/remote.png'),
    );
    final landed = File('${b.dir.path}/images/remote.png');
    expect(await landed.exists(), isTrue);
    expect(await landed.readAsString(), 'a picture across networks');
    // b's own report carries the moved blob; a failed reverse dial would have
    // recorded a miss instead (and the push fallback would be the repair).
    final responder = (await b.peer(a)).lastReport!;
    expect(responder.blobsMoved, 1);
    expect(responder.blobsMissing, 0);

    // The pull went back through the tunnel: b's transport is the only thing
    // that rewrites a stored `tcat:` endpoint, and only it reaches a's listener.
    expect(
      bTransport.dialed,
      isNotEmpty,
      reason: 'the responder dialled back through the tailcat transport',
    );
    expect(
      bTransport.dialed.every(
        (uri) => uri.host == '127.0.0.1' && uri.port == a.port,
      ),
      isTrue,
      reason:
          'every reverse dial resolved the tcat endpoint to a loopback peer '
          'listener',
    );
    // The reverse connection does not teach b a loopback address for a: the
    // remote arrival is not a LAN endpoint.
    final bPeer = await b.peer(a);
    expect(
      bPeer.endpoints.where((endpoint) => endpoint.host == '127.0.0.1'),
      isEmpty,
    );
  });

  test(
    'a paged remote session opens no reverse tunnel for a page with nothing to pull',
    () async {
      // A push beat is one page since master's paging, and on a remote session
      // opening the responder's reverse connection is a tunnel dial plus a ping.
      // A text-only transfer has nothing to bring back, so the pages after the
      // first — the only one that runs the workspace walk and skill planning —
      // must not pay that per page.
      const addressA = 'test-paged-address-a';
      const addressB = 'test-paged-address-b';
      const tinyPage = 1500;
      final aTransport = _LoopbackTailcatTransport();
      final bTransport = _LoopbackTailcatTransport();
      final a = _Side('a', transport: aTransport, pageBytes: tinyPage);
      final b = _Side('b', transport: bTransport);
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      aTransport.addresses[addressB] = b.port;
      bTransport.addresses[addressA] = a.port;
      a.engine.extraAdvertisedHosts = [tailcatHost(addressA)];
      b.engine.extraAdvertisedHosts = [tailcatHost(addressB)];

      final pin = b.engine.openPairing();
      await a.engine.pairWith(
        host: tailcatHost(addressB),
        port: kTailcatRemotePort,
        pin: pin,
        advertisedAddresses: [tailcatHost(addressA)],
      );

      // Six rows past a 1.5 kB page: the push crosses in several beats.
      await _seedConversation(
        a,
        id: 'conv-paged',
        contents: [for (var i = 0; i < 6; i++) 'row $i ${'x' * 900}'],
      );
      final reverseDialsBefore = bTransport.dialed.length;
      final report = await a.engine.syncWithPeer(await a.peer(b));
      expect(report.success, isTrue, reason: report.summary);
      expect(await _messageIds(b, 'conv-paged'), hasLength(6));
      expect(
        bTransport.dialed.sublist(reverseDialsBefore),
        isEmpty,
        reason:
            'no page carried a blob or a workspace file to pull back, so '
            'the responder had nothing to open a tunnel for',
      );
    },
  );

  test(
    'a LAN session exchanges the tailcat endpoints both ways, once',
    () async {
      // A pair made on the LAN becomes remote-capable the first time the two
      // sessions meet: the initiator's hello advertises its tailcat endpoint
      // beside its LAN addresses, the answer carries the responder's in the
      // same optional field, and each side keeps what it is told. No second
      // pairing step, no remote connection here — both sides dial 127.0.0.1.
      const addressA = 'test-address-a';
      const addressB = 'test-address-b';
      final (a, b) = await pair();

      a.engine.extraAdvertisedHosts = [tailcatHost(addressA)];
      b.engine.extraAdvertisedHosts = [tailcatHost(addressB)];

      // b initiates, so b's hello advertises b's remote endpoint to a, and a's
      // answering hello advertises a's to b.
      final first = await b.engine.syncWithPeer(await b.peer(a));
      expect(first.success, isTrue, reason: first.summary);

      final aOfB = await a.peer(b);
      expect(
        aOfB.endpointFor(tailcatHost(addressB), kTailcatRemotePort),
        isNotNull,
        reason:
            'the responder keeps the remote endpoint the initiator advertised',
      );
      final bOfA = await b.peer(a);
      expect(
        bOfA.endpointFor(tailcatHost(addressA), kTailcatRemotePort),
        isNotNull,
        reason: 'the initiator keeps the remote endpoint the answer advertised',
      );

      // A repeated session is a read, not a write: the same advertisement must
      // not add the endpoint a second time.
      final aBefore = aOfB.endpoints.length;
      final bBefore = bOfA.endpoints.length;
      final second = await b.engine.syncWithPeer(await b.peer(a));
      expect(second.success, isTrue, reason: second.summary);
      final aAfter = await a.peer(b);
      final bAfter = await b.peer(a);
      expect(aAfter.endpoints.length, aBefore);
      expect(bAfter.endpoints.length, bBefore);
      expect(
        aAfter.endpoints.where(
          (endpoint) => endpoint.host == tailcatHost(addressB),
        ),
        hasLength(1),
      );
      expect(
        bAfter.endpoints.where(
          (endpoint) => endpoint.host == tailcatHost(addressA),
        ),
        hasLength(1),
      );

      // Additive: a peer that stops advertising (remote sync switched off) does
      // not lose the memory — the pair can still reach it if it comes back.
      a.engine.extraAdvertisedHosts = const [];
      b.engine.extraAdvertisedHosts = const [];
      final third = await b.engine.syncWithPeer(await b.peer(a));
      expect(third.success, isTrue, reason: third.summary);
      expect(
        (await a.peer(
          b,
        )).endpointFor(tailcatHost(addressB), kTailcatRemotePort),
        isNotNull,
      );
      expect(
        (await b.peer(
          a,
        )).endpointFor(tailcatHost(addressA), kTailcatRemotePort),
        isNotNull,
      );
    },
  );

  test('a mismatched fingerprint aborts before the PIN is spent', () async {
    final a = _Side('a');
    final b = _Side('b');
    final c = _Side('c'); // only a source of a wrong fingerprint
    await a.start(root);
    await b.start(root);
    await c.start(root);
    sides.addAll([a, b, c]);

    final pin = b.engine.openPairing();
    await expectLater(
      a.engine.pairWith(
        host: '127.0.0.1',
        port: b.port,
        pin: pin,
        expectedDeviceId: c.identity.deviceId,
      ),
      throwsA(
        isA<SyncClientException>().having(
          (error) => error.message,
          'message',
          'pair_fingerprint_mismatch',
        ),
      ),
    );
    expect(await a.store.findPeer(b.identity.deviceId), isNull);
    expect(
      b.engine.isPairingOpen,
      isTrue,
      reason: 'the handshake never completed, so nothing was spent here',
    );

    // The very same PIN still pairs once the fingerprint is the right one:
    // the refusal cost the joiner nothing but the attempt.
    await a.engine.pairWith(
      host: '127.0.0.1',
      port: b.port,
      pin: pin,
      expectedDeviceId: b.identity.deviceId,
    );
    expect(await a.store.findPeer(b.identity.deviceId), isNotNull);
  });

  test('five wrong PINs close the pairing window', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);

    final pin = b.engine.openPairing();
    final wrong = pin == '000000' ? '111111' : '000000';
    for (var attempt = 0; attempt < 5; attempt++) {
      await expectLater(
        a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: wrong),
        throwsA(isA<Exception>()),
      );
      expect(
        b.engine.isPairingOpen,
        attempt < 4,
        reason: 'attempt ${attempt + 1}',
      );
    }
    // A fresh window resets the counter and mints a new PIN.
    final reopened = b.engine.openPairing();
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: reopened);
    expect(await a.peer(b), isNotNull);
  });

  test('re-pairing repairs the endpoint and rotates the secret', () async {
    final (a, b) = await pair();

    // Pretend the peer moved: A's remembered endpoint is stale.
    final drifted = await a.peer(b);
    final staleSecret = drifted.secret;
    _onlyEndpoint(drifted, '10.255.255.1', 1);
    await a.store.savePeer(drifted);

    final pin = b.engine.openPairing();
    await a.engine.pairWith(
      host: '127.0.0.1',
      port: b.port,
      pin: pin,
      expectedDeviceId: b.identity.deviceId,
    );

    final refreshed = await a.peer(b);
    expect(refreshed.primaryEndpoint?.host, '127.0.0.1');
    expect(
      refreshed.primaryEndpoint?.port,
      b.port,
      reason: 'the drifted endpoint is repaired',
    );
    expect(refreshed.secret, isNot(staleSecret), reason: 'a fresh secret');

    // The secret the old pairing minted is dead on the responder.
    final stale = SyncPeerRecord(
      deviceId: b.identity.deviceId,
      certPem: b.identity.certPem,
      secret: staleSecret,
      name: b.label,
      platform: 'test',
      endpoints: [SyncPeerEndpoint(host: '127.0.0.1', port: b.port)],
    );
    final report = await a.engine.syncWithPeer(stale);
    expect(report.success, isFalse);
    expect(report.summary, contains('not_paired'));
    // A dead secret must land as a *refusal*, not as a raw transport error:
    // the card renders the localized "no longer paired" line from this field,
    // and an unparsed 401 would leave the user staring at an exception string.
    expect(report.refusal, SyncRefusalReason.notPaired);
    final persisted = (await a.store.findPeer(b.identity.deviceId))!;
    expect(persisted.lastReport?.refusal, SyncRefusalReason.notPaired);
  });

  test('a re-pair remembers the network the pair left', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    final provider = await a.startProvider();
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);
    expect((await a.peer(b)).endpoints.map((e) => e.port), [b.port]);

    // The pair moves: nothing answers at the addresses both sides remember —
    // the drift-repair journey's opening state. The address each side holds for
    // the other stands in for the network they left.
    final leftBehindOnA = await _unusedPort();
    final movedA = await a.peer(b);
    _onlyEndpoint(movedA, '127.0.0.1', leftBehindOnA);
    await a.store.savePeer(movedA);
    final leftBehindOnB = await _unusedPort();
    final movedB = await b.peer(a);
    _onlyEndpoint(movedB, '127.0.0.1', leftBehindOnB);
    await b.store.savePeer(movedB);

    // The repair gesture: pair again at the address that works now.
    final secondPin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: secondPin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    final repaired = await a.peer(b);
    expect(
      repaired.primaryEndpoint?.port,
      b.port,
      reason: 'the address the pairing proved is the head',
    );
    expect(
      repaired.endpoints.map((e) => e.port),
      contains(leftBehindOnA),
      reason:
          'the network the pair left is still remembered as a hint behind '
          'the new one — otherwise alternating two networks costs a re-scan '
          'every time',
    );
    expect(
      repaired.endpoints.where((e) => e.port == leftBehindOnA).length,
      1,
      reason: 'carried once, not duplicated',
    );
    // The responder keeps its own half of the memory: where this device last
    // reached it.
    expect(
      (await b.peer(a)).endpoints.map((e) => e.port),
      contains(leftBehindOnB),
      reason: 'both sides of a pairing keep the networks they met',
    );
  });

  test('a QR payload skips a dead endpoint and pairs on the live one', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);
    final provider = await a.startProvider();

    final deadPort = await _unusedPort();
    final pin = b.engine.openPairing();
    final payload = SyncPairQrPayload(
      deviceId: b.identity.deviceId,
      name: b.label,
      endpoints: [('127.0.0.1', deadPort), ('127.0.0.1', b.port)],
      pin: pin,
    );

    final result = await provider.pairWithQr(payload);
    expect(result.outcome.success, isTrue, reason: result.outcome.errorDetail);
    expect(result.wasKnownPeer, isFalse);

    final peer = provider.peers.single;
    expect(peer.deviceId, b.identity.deviceId);
    expect(
      peer.primaryEndpoint?.port,
      b.port,
      reason: 'the live candidate won',
    );
    // The endpoint that lost is remembered behind the winner: it is the
    // candidate a later round tries when this network goes away.
    expect(
      peer.endpoints.map((e) => e.port),
      contains(deadPort),
      reason: 'the dead candidate was kept as a hint',
    );
    // The joiner advertised its own listener, so the responder can dial back.
    expect((await b.peer(a)).primaryEndpoint?.port, provider.port);

    // The first pairing kicked its own session (see [SyncProvider]): pairing
    // again while that session is still beating drops the responder's secret
    // rotation into the middle of it, and under load the pair itself can then
    // come back as a failure even though the peer has already rotated. Let the
    // kick settle — this assertion is about the re-pair, not that overlap.
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // Scanning a fresh code for the same device is the drift-repair journey,
    // and the UI says so instead of pretending it is a first pairing.
    final secondPin = b.engine.openPairing();
    final second = await provider.pairWithQr(
      SyncPairQrPayload(
        deviceId: b.identity.deviceId,
        name: b.label,
        endpoints: [('127.0.0.1', b.port)],
        pin: secondPin,
      ),
    );
    expect(second.outcome.success, isTrue, reason: second.outcome.errorDetail);
    expect(second.wasKnownPeer, isTrue);
    expect(
      provider.peers.length,
      1,
      reason: 'the record is updated, not added',
    );
  });

  test('a QR payload with only dead endpoints reports unreachable', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);
    final provider = await a.startProvider();

    final pin = b.engine.openPairing();
    final result = await provider.pairWithQr(
      SyncPairQrPayload(
        deviceId: b.identity.deviceId,
        name: b.label,
        endpoints: [('127.0.0.1', await _unusedPort())],
        pin: pin,
      ),
    );
    expect(result.outcome.success, isFalse);
    expect(result.outcome.errorCode, 'unreachable');
    expect(provider.peers, isEmpty);
    expect(b.engine.isPairingOpen, isTrue, reason: 'nothing reached the peer');
  });

  test(
    'a QR pairing moves past an endpoint answering with the wrong certificate',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      final c = _Side('c'); // a live listener that is not the scanned device
      await a.start(root, withEngine: false);
      await b.start(root);
      await c.start(root);
      sides.addAll([a, b, c]);
      final provider = await a.startProvider();

      final pin = b.engine.openPairing();
      // The scanned code lists another device's address first: a recycled lease,
      // or a machine that happens to answer on the sync port. The fingerprint in
      // the code is B's, so that address is refused inside the handshake — and
      // B's own address is right behind it.
      final payload = SyncPairQrPayload(
        deviceId: b.identity.deviceId,
        name: b.label,
        endpoints: [('127.0.0.1', c.port), ('127.0.0.1', b.port)],
        pin: pin,
      );

      final result = await provider.pairWithQr(payload);

      expect(
        result.outcome.success,
        isTrue,
        reason: result.outcome.errorDetail,
      );
      final peer = provider.peers.single;
      expect(peer.deviceId, b.identity.deviceId);
      expect(
        peer.primaryEndpoint?.port,
        b.port,
        reason: 'the endpoint that actually presented the scanned certificate',
      );
      // A wrong certificate disqualifies the address, not the pairing: the
      // refusal happened before any request byte, so nothing arrived at C, and
      // the window B spent is the one this pairing used.
      expect(await c.store.findPeer(a.identity.deviceId), isNull);
      expect(b.engine.isPairingOpen, isFalse, reason: 'the PIN was spent on B');
    },
  );

  test('a QR payload whose every endpoint answers as another device reports '
      'fingerprint_mismatch', () async {
    final a = _Side('a');
    final b = _Side('b'); // the scanned device, on none of the endpoints
    final c = _Side('c');
    final d = _Side('d');
    await a.start(root, withEngine: false);
    await b.start(root);
    await c.start(root);
    await d.start(root);
    sides.addAll([a, b, c, d]);
    final provider = await a.startProvider();

    final pin = b.engine.openPairing();
    final result = await provider.pairWithQr(
      SyncPairQrPayload(
        deviceId: b.identity.deviceId,
        name: b.label,
        endpoints: [('127.0.0.1', c.port), ('127.0.0.1', d.port)],
        pin: pin,
      ),
    );

    expect(result.outcome.success, isFalse);
    expect(
      result.outcome.errorCode,
      'fingerprint_mismatch',
      reason:
          'addresses answered, and none of them was the scanned device — '
          'a re-scan is the fix, not a retry',
    );
    expect(provider.peers, isEmpty);
    expect(b.engine.isPairingOpen, isTrue, reason: 'nothing reached B');
  });

  test('a session falls through a stale endpoint to the live one', () async {
    final (a, b) = await pair();

    // The peer moved: the remembered head is an address this device has left,
    // and the one it is actually reachable at sits behind it in the set.
    final drifted = await a.peer(b);
    _onlyEndpoint(drifted, '127.0.0.1', await _unusedPort());
    drifted.rememberEndpointCandidates([('127.0.0.1', b.port)]);
    await a.store.savePeer(drifted);
    expect(drifted.endpoints.length, 2);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    // The candidate that worked is promoted, so the next round starts there
    // instead of paying for the stale address again.
    final refreshed = await a.peer(b);
    expect(refreshed.primaryEndpoint?.port, b.port);
    expect(
      refreshed.endpoints.map((e) => e.port),
      contains(drifted.endpoints.last.port),
      reason: 'the stale endpoint is kept as a hint, not forgotten',
    );
  });

  test(
    'a session falls through an endpoint answering with the wrong certificate',
    () async {
      final (a, b) = await pair();
      // A live sync listener that is not the peer: a recycled lease a second
      // install now holds, or a machine that happens to answer on the sync port.
      final c = _Side('c');
      await c.start(root);
      sides.add(c);

      final drifted = await a.peer(b);
      // The dial order is forced to meet the stranger first without depending on
      // the prober's ordering: this device stands on 127.0.0.1, so the address
      // sharing that subnet is dialed before the peer's ::1 one.
      _onlyEndpoint(drifted, '::1', b.port);
      drifted.rememberEndpointCandidates([('127.0.0.1', c.port)]);
      await a.store.savePeer(drifted);
      a.engine.localAddresses = [(name: 'en0', address: '127.0.0.1')];

      final report = await a.engine.syncWithPeer(await a.peer(b));

      // The peer was live right behind the stranger, so the session must have
      // reached it: a refused certificate is a verdict on the address, not on
      // the peer. Anything else ends the walk with the peer still untried.
      expect(
        report.success,
        isTrue,
        reason: '${report.summary} ${report.failure}',
      );

      // And the address that answered as another device is neither promoted
      // over the endpoint that reached the peer, nor stamped as one that
      // worked — nothing there ever answered as the peer.
      final refreshed = await a.peer(b);
      expect(refreshed.primaryEndpoint?.host, '::1');
      expect(refreshed.primaryEndpoint?.port, b.port);
      final stranger = refreshed.endpoints.firstWhere((e) => e.port == c.port);
      expect(stranger.lastSuccessAt, isNull);
    },
  );

  test('a session whose every address answers as another device reports '
      'unreachable', () async {
    final (a, b) = await pair();
    final c = _Side('c');
    final d = _Side('d');
    await c.start(root);
    await d.start(root);
    sides.addAll([c, d]);

    // Both remembered addresses are live listeners that are not the peer. The
    // walk tries both and can then only report that nothing reached the peer;
    // the addresses stay as hints, because the peer may sit behind one of them
    // again after the next DHCP lease.
    final drifted = await a.peer(b);
    _onlyEndpoint(drifted, '127.0.0.1', c.port);
    drifted.rememberEndpointCandidates([('127.0.0.1', d.port)]);
    await a.store.savePeer(drifted);

    final report = await a.engine.syncWithPeer(await a.peer(b));

    expect(report.success, isFalse);
    expect(report.failure, SyncFailureReason.unreachable);
    expect((await a.peer(b)).endpoints.length, 2);
  });

  test('a peer that remembers no address asks for one, not for a retry', () async {
    final (a, b) = await pair();

    // The record is real, its endpoint set is not: a peer paired without an
    // address at all. Nothing was dialed, so "unreachable" would send the user
    // to check the other device's power state instead of the missing address —
    // which is the thing they can actually fix.
    final record = await a.peer(b);
    record.endpoints.clear();
    await a.store.savePeer(record);

    final report = await a.engine.syncWithPeer(await a.peer(b));
    expect(report.success, isFalse);
    expect(report.summary, 'no_endpoint');
    expect(report.failure, SyncFailureReason.noEndpoint);

    // Persisted like every other outcome: the card renders `lastReport`, so a
    // failure left out of the record would keep the previous success on screen.
    final persisted = (await a.store.findPeer(b.identity.deviceId))!;
    expect(persisted.lastReport?.failure, SyncFailureReason.noEndpoint);
  });

  test('a hand-typed pairing names the device it paired with', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);
    final provider = await a.startProvider();

    final pin = b.engine.openPairing();
    final outcome = await provider.pairWith(
      host: '127.0.0.1',
      port: b.port,
      pin: pin,
    );
    expect(outcome.success, isTrue, reason: outcome.errorCode);

    // The manual form has no payload to read a device name out of, which is why
    // this path used to announce nothing. The record the pairing wrote carries
    // the name its card shows, so the announcement names that device.
    expect(outcome.peerName, b.label);
    expect(outcome.peerDeviceId, b.identity.deviceId);
  });

  test('pairing hands the responder the joiner addresses', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);
    final provider = await a.startProvider();

    // Deterministic advertisement: the addresses a peer is told about. The
    // provider's own enumeration is asynchronous, so the machine's real
    // interface list is not a stable expectation inside a test.
    provider.localAddresses = [
      (name: 'wlan0', address: '10.9.8.7'),
      (name: 'eth0', address: '10.9.8.8'),
    ];

    final pin = b.engine.openPairing();
    final result = await provider.pairWithQr(
      SyncPairQrPayload(
        deviceId: b.identity.deviceId,
        name: b.label,
        endpoints: [('127.0.0.1', b.port)],
        pin: pin,
      ),
    );
    expect(result.outcome.success, isTrue, reason: result.outcome.errorDetail);

    // The responder remembers the address the pairing came from as the proven
    // one, then the joiner's own advertised addresses behind it — the network
    // knowledge that lets a peer which later roams keep syncing.
    final bPeer = await b.peer(a);
    expect(bPeer.primaryEndpoint?.host, '127.0.0.1');
    expect(bPeer.primaryEndpoint?.port, provider.port);
    expect(bPeer.endpoints.skip(1).map((endpoint) => endpoint.label).toList(), [
      '10.9.8.7:${provider.port}',
      '10.9.8.8:${provider.port}',
    ], reason: 'only advertised candidates join the set, after the proven one');
  });

  test('a foreground round syncs paired peers, then throttles', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);
    final provider = await a.startProvider();

    // Nothing paired: the round is a no-op rather than an error.
    await provider.autoSyncRound();
    expect(provider.peers, isEmpty);

    final pin = b.engine.openPairing();
    await provider.pairWithQr(
      SyncPairQrPayload(
        deviceId: b.identity.deviceId,
        name: b.label,
        endpoints: [('127.0.0.1', b.port)],
        pin: pin,
      ),
    );

    // Pairing kicks its own first session (see the test below), so wait for it
    // to settle: this test is about the round, and a round that lands while the
    // pair is busy is skipped by design.
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    await _seedConversation(b, id: 'conv-b', contents: ['b1']);
    await provider.autoSyncRound();
    expect(await _conversationIds(a), contains('conv-b'));

    // A second round inside the interval is skipped — the new conversation
    // the peer just wrote stays put until the interval elapses or the user
    // presses sync now.
    await _seedConversation(b, id: 'conv-later', contents: ['b2']);
    await provider.autoSyncRound();
    expect(await _conversationIds(a), isNot(contains('conv-later')));

    final report = await provider.syncNow(b.identity.deviceId);
    expect(report?.success, isTrue, reason: report?.summary);
    expect(await _conversationIds(a), contains('conv-later'));
  });

  test(
    'an arrival is announced for an automatic session that brought data',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root, withEngine: false);
      await b.start(root);
      sides.addAll([a, b]);

      await _seedConversation(b, id: 'conv-seed', contents: ['seed']);
      final provider = await a.startProvider();
      final arrivals = <SyncArrival>[];
      final subscription = provider.autoSyncArrivals.listen(arrivals.add);
      addTearDown(subscription.cancel);

      // Pairing kicks the first session, which carries the seed over —
      // silently: the kick is not a quiet round, and the user is mid-pairing.
      final pin = b.engine.openPairing();
      await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
      await _waitUntil(
        () async => (await _conversationIds(a)).contains('conv-seed'),
      );
      await _waitUntil(() async => provider.busyDeviceIds.isEmpty);
      expect(arrivals, isEmpty, reason: 'the pairing kick is not announced');

      // Converged devices: an automatic round that brings nothing says nothing —
      // a toast per quiet round would train the user to dismiss toasts.
      await provider.syncNow(b.identity.deviceId, automatic: true);
      expect(arrivals, isEmpty, reason: 'nothing arrived, nothing to announce');

      // New data on the peer: the same round announces exactly one arrival.
      await _seedConversation(b, id: 'conv-new', contents: ['new']);
      final report = await provider.syncNow(
        b.identity.deviceId,
        automatic: true,
      );
      expect(report?.success, isTrue, reason: report?.summary);
      expect(arrivals, hasLength(1));
      expect(arrivals.single.peerName, b.identity.name);
      expect(arrivals.single.report.conversationsReceived, 1);

      // A manual sync that brings data does not announce: the card already
      // snackbar'd it, and its user is on the panel.
      await _seedConversation(b, id: 'conv-manual', contents: ['manual']);
      await provider.syncNow(b.identity.deviceId);
      expect(arrivals, hasLength(1), reason: 'the manual press owns its toast');
    },
  );

  test('a mounted sync panel silences the arrival announcement', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    final provider = await a.startProvider();
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    final arrivals = <SyncArrival>[];
    final subscription = provider.autoSyncArrivals.listen(arrivals.add);
    addTearDown(subscription.cancel);

    provider.panelOpened();
    await _seedConversation(b, id: 'conv-panel', contents: ['panel']);
    await provider.syncNow(b.identity.deviceId, automatic: true);
    expect(
      arrivals,
      isEmpty,
      reason: 'the panel shows the same news on its card',
    );

    provider.panelClosed();
    await _seedConversation(b, id: 'conv-away', contents: ['away']);
    await provider.syncNow(b.identity.deviceId, automatic: true);
    expect(arrivals, hasLength(1));
  });

  test(
    'a session the peer ran against this device announces its arrival',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root, withEngine: false);
      await b.start(root);
      sides.addAll([a, b]);

      final provider = await a.startProvider();
      final pin = b.engine.openPairing();
      await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
      await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

      final arrivals = <SyncArrival>[];
      final subscription = provider.autoSyncArrivals.listen(arrivals.add);
      addTearDown(subscription.cancel);

      // The phone's own address is what it remembers of this device; pin it to
      // the loopback this test dials on, so the inbound session is about the
      // announcement, not about address discovery.
      final inbound = await b.peer(a);
      _onlyEndpoint(inbound, '127.0.0.1', a.port);
      await b.store.savePeer(inbound);

      // Nothing new on either side: the peer runs its session, this device
      // answers, and a session that brought nothing here still says nothing.
      await b.engine.syncWithPeer(inbound);
      expect(arrivals, isEmpty, reason: 'nothing arrived, nothing to announce');

      // New data on the peer — and the *peer* runs the session this time. This
      // device starts nothing, the data lands on it anyway, and the user is away
      // from the panel: without the responder announcing too, the most common
      // arrival of all (the phone's round landing on the desktop) was silent.
      await _seedConversation(b, id: 'conv-inbound', contents: ['in']);
      await b.engine.syncWithPeer(inbound);
      expect(await _conversationIds(a), contains('conv-inbound'));
      expect(arrivals, hasLength(1));
      expect(arrivals.single.peerName, b.identity.name);
      expect(arrivals.single.report.conversationsReceived, 1);

      // The panel gate covers inbound arrivals too: a mounted panel is already
      // showing the same news on its cards.
      provider.panelOpened();
      await _seedConversation(b, id: 'conv-muted', contents: ['muted']);
      await b.engine.syncWithPeer(inbound);
      expect(await _conversationIds(a), contains('conv-muted'));
      expect(
        arrivals,
        hasLength(1),
        reason: 'the mounted panel shows it already',
      );
      provider.panelClosed();
    },
  );

  test('a round that only pushes business rows does not announce', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    final provider = await a.startProvider();
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    final arrivals = <SyncArrival>[];
    final subscription = provider.autoSyncArrivals.listen(arrivals.add);
    addTearDown(subscription.cancel);

    // A synced preference this device just wrote: the peer owes nothing back,
    // so the session moves rows in one direction only — out. The report still
    // carries them (the card's "moved" chip counts both directions, which is
    // right for a chip and wrong for an arrival), so the gate must not read
    // that aggregate: nothing arrived here, and a toast would say otherwise.
    await a.businessPreferences.setString('user_name', 'Alice');
    final sent = await provider.syncNow(b.identity.deviceId, automatic: true);
    expect(sent?.success, isTrue, reason: sent?.summary);
    expect(
      sent!.entityRows + sent.preferenceRows,
      greaterThan(0),
      reason: 'rows went out, so the report is not empty',
    );
    expect(
      arrivals,
      isEmpty,
      reason: 'a session that only sent announces nothing',
    );

    // The mirror is the case the announcement exists for: the same kind of row
    // arriving *here* — the peer's round landing a new assistant — is an
    // arrival, and must survive the gate tightening.
    final inbound = await b.peer(a);
    _onlyEndpoint(inbound, '127.0.0.1', a.port);
    await b.store.savePeer(inbound);
    await _setAssistants(b, [(id: 'assistant-b', name: 'From the phone')]);
    final received = await b.engine.syncWithPeer(inbound);
    expect(received.success, isTrue, reason: received.summary);
    expect(await _assistantsOf(a), contains('assistant-b'));
    expect(arrivals, hasLength(1));
    expect(arrivals.single.peerName, b.identity.name);
    expect(arrivals.single.report.entityRows, greaterThan(0));
  });

  test(
    'pairing starts the first session instead of waiting for a round',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root, withEngine: false);
      await b.start(root);
      sides.addAll([a, b]);

      // A's own history: this is the payload the first session carries, and what
      // a full first sync is made of.
      await _seedConversation(a, id: 'conv-first', contents: ['first sync']);
      final provider = await a.startProvider();

      await provider.pairWithQr(
        SyncPairQrPayload(
          deviceId: b.identity.deviceId,
          name: b.label,
          endpoints: [('127.0.0.1', b.port)],
          pin: b.engine.openPairing(),
        ),
      );

      // No round, no button: pairing itself is what proves the peer is reachable
      // *now* — both apps are open — which is the window a first sync needs.
      expect(
        provider.busyDeviceIds,
        contains(b.identity.deviceId),
        reason: 'the session is running before the pairing call even returns',
      );
      await _waitUntil(
        () async => (await _conversationIds(b)).contains('conv-first'),
      );
      // And it has to be over before teardown removes the temp directory.
      await _waitUntil(() async => provider.busyDeviceIds.isEmpty);
    },
  );

  test(
    'the probe is asked about the card addresses, and a busy peer is left alone',
    () async {
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root, withEngine: false);
      await b.start(root);
      sides.addAll([a, b]);

      final probed = <(String, int)>[];
      // The peer is up, so the probe answers — the ordinary state a busy peer
      // is in: someone is mid-session while the address keeps working.
      final provider = await a.startProvider(
        endpointProbe: (host, port) async => probed.add((host, port)),
      );

      final pin = b.engine.openPairing();
      await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
      await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

      await provider.refreshPresence();
      expect(probed.last, (
        '127.0.0.1',
        b.port,
      ), reason: 'the dot is about the addresses the card shows and dials');

      // A peer mid-session is not probed again: the session files its own
      // verdict when it lands, so the probe has nothing to add while it runs.
      provider.busyDeviceIds.add(b.identity.deviceId);
      final probesBefore = probed.length;
      await provider.refreshPresence();
      expect(probed.length, probesBefore, reason: 'nothing left to probe');

      // The dot stays green — the busy flag itself is not evidence, but the
      // pairing session answered seconds ago, which is.
      expect(provider.isPeerOnline(b.identity.deviceId), isTrue);
    },
  );

  test('a round in flight is an attempt, not an answer', () async {
    final a = _Side('a');
    await a.start(root, withEngine: false);
    sides.add(a);

    final probed = <(String, int)>[];
    final provider = await a.startProvider(
      endpointProbe: (host, port) async {
        probed.add((host, port));
        throw const SocketException('probe refused');
      },
    );

    // A peer with no session history, so no verdict holds the dot either way:
    // exactly what an automatic round sees first.
    await a.store.savePeer(
      SyncPeerRecord(
        deviceId: 'peer-busy',
        certPem: 'pem',
        secret: 'secret',
        name: 'Studio desktop',
        platform: 'android',
        endpoints: [SyncPeerEndpoint(host: '10.0.0.9', port: 9527)],
      ),
    );
    await provider.refreshPeers();

    provider.busyDeviceIds.add('peer-busy');
    await provider.refreshPresence();
    expect(probed, isEmpty, reason: 'a mid-session peer is not probed');
    expect(
      provider.isPeerOnline('peer-busy'),
      isFalse,
      reason:
          'the old rule painted this green: a running round "was" proof, '
          'but its dial had not reached anything yet',
    );
  });

  test(
    'an automatic round does not paint the dot green while it dials',
    () async {
      final a = _Side('a');
      await a.start(root, withEngine: false);
      sides.add(a);

      final provider = await a.startProvider(
        endpointProbe: (host, port) async =>
            throw const SocketException('probe refused'),
      );
      // A loopback port nothing listens on, so the dial fails fast instead of
      // spending its whole budget — the assertion that matters runs before it.
      final deadPort = await _unusedPort();
      await a.store.savePeer(
        SyncPeerRecord(
          deviceId: 'peer-dead',
          certPem: 'pem',
          secret: 'secret',
          name: 'Studio desktop',
          platform: 'android',
          endpoints: [SyncPeerEndpoint(host: '127.0.0.1', port: deadPort)],
        ),
      );
      await provider.refreshPeers();

      final session = provider.syncNow('peer-dead');
      // `syncNow` runs to its first await synchronously, so this is the moment
      // the round starts — the exact point the optimistic green used to appear.
      expect(provider.busyDeviceIds.contains('peer-dead'), isTrue);
      expect(
        provider.isPeerOnline('peer-dead'),
        isFalse,
        reason: 'a round that has merely started has reached nothing',
      );

      final report = await session;
      expect(report?.failure, SyncFailureReason.unreachable);
      expect(
        provider.isPeerOnline('peer-dead'),
        isFalse,
        reason: 'and the failed dial leaves no evidence behind',
      );
    },
  );

  test('resuming re-enumerates this device addresses', () async {
    final a = _Side('a');
    await a.start(root, withEngine: false);
    sides.add(a);
    var source = <LanAddress>[(name: 'wlan0', address: '10.9.0.5')];
    final provider = await a.startProvider(addressSource: () async => source);
    await pumpEventQueue();

    expect(
      provider.localAddresses.single.address,
      '10.9.0.5',
      reason: 'the address source is read on start',
    );
    expect(
      provider.engine!.localAddresses.single.address,
      '10.9.0.5',
      reason: 'the dial orders candidates by the list the screen shows',
    );

    // The device moved to another network while it was in the background: the
    // list it advertises — and the list the dial reads — has to describe where
    // it is now.
    source = [(name: 'wlan0', address: '192.168.44.9')];
    provider.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();

    expect(provider.localAddresses.single.address, '192.168.44.9');
    expect(provider.engine!.localAddresses.single.address, '192.168.44.9');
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
      await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
      await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);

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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);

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

      final session = a.engine.client.openSession(
        aPeer,
        host: '127.0.0.1',
        port: b.port,
      );
      final hello = await session.hello(
        SyncHello(
          protocolVersion: kSyncProtocolVersion,
          schemaVersion: a.dataPlane.schemaVersion,
          deviceId: a.identity.deviceId,
          deviceName: a.label,
          platform: 'test',
          manifest: await a.dataPlane.buildManifest(),
          listenPort: a.port,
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

  test('a peer deleting a plugin does not uninstall it here', () async {
    // The record carries existence, and a record's absence is a deletion — but
    // a plugin is also a folder with the user's own data in it, so the peer
    // removing its copy must not reach across and delete this one. Keeping it
    // is also what the next scan does with an orphan folder: it re-adopts it as
    // installed, which is the behaviour this test pins.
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
      await b.pluginFile('cpl-wordbook', 'data/words.json'),
      contains('serendipity'),
      reason: "the peer's uninstall must not reach into this device's folder",
    );
  });

  test('a plugin travels as its row and its folder, together', () async {
    // The compound unit again, one kind over: a plugin is a business row plus a
    // directory, and the peer needs both — a row without the folder names
    // something that cannot run, a folder without the row is a plugin the
    // receiver's own scan would adopt as new.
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

    // The responder cannot reach the initiator's listener — the state the ADR
    // documents for a Windows host whose firewall rule needed elevation. The
    // body can only travel the other way.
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
      await a.engine.pairWith(host: "127.0.0.1", port: b.port, pin: pin);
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
    'the responder can initiate a session with the backfilled endpoint',
    () async {
      final (a, b) = await pair();
      await _seedConversation(b, id: 'conv-b', contents: ['b1']);

      // b was the responder during pairing; its record for a carries the
      // endpoint it learned there.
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
        workspaceId: 'w1',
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
        workspaceId: 'w1',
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
        workspaceId: 'w1',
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
        '${a.dir.path}/sync/checkpoints/${b.identity.deviceId}.json.gz',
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
      // A advertises a listener nothing answers on. That is the whole shape of a
      // NAT'd peer — an Android emulator is the everyday one: A reaches B, B
      // cannot reach A, so the only direction a file can travel in is the one A
      // opened. Before slice 23 the file simply never moved, while both reports
      // called the session a success.
      a.engine.advertisedListenPort = await closedPort();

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
      // plain LAN pair must never start shipping every file a second time.
      expect(report.summary, isNot(contains('workspace files pushed')));
      final responder = (await b.peer(a)).lastReport!;
      expect(responder.workspaceFiles, 1);
      expect(responder.workspaceFilesMissing, 0);
    },
  );

  test('a pushed file is written only for the version the session asked for', () async {
    final (a, b) = await pair();
    await _putWorkspace(b, id: 'w1', kind: 'managed');
    const stamp = WorkspaceFileStamp(size: 2, mtimeMs: 1000000);

    // A's hello carries no listener port at all, so B has nothing to dial back;
    // the push it takes carries only A's file table. B therefore plans the file,
    // cannot fetch it, and asks for it — the request set that authorizes the
    // write, built from what A itself advertised.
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
    expect(ack.workspaceRequests, hasLength(1));
    expect(ack.workspaceRequests.single.workspaceId, 'w1');
    expect(ack.workspaceRequests.single.relPath, 'a.txt');
    expect(ack.workspaceRequests.single.stamp, stamp);

    Future<bool> push(String relPath, int size, String body) =>
        b.engine.handlePutWorkspaceFile(
          a.identity.deviceId,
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
      await b.engine.handlePutWorkspaceFile(
        a.identity.deviceId,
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
    expect(ledger['w1']?['a.txt']?.mine.size, 2, reason: 'the bytes B landed');
    expect(
      ledger['w1']?['a.txt']?.peer.size,
      2,
      reason: 'the version asked for',
    );
    final responder = (await b.peer(a)).lastReport!;
    expect(responder.workspaceFiles, 1);
    expect(responder.workspaceFilesMissing, 0);
  });

  test('a put in flight is a beat: an idle sweep cannot kill the session', () async {
    var clock = DateTime(2026, 1, 1, 12);
    final a = _Side('a');
    final b = _Side('b', now: () => clock);
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    await _putWorkspace(b, id: 'w1', kind: 'managed');
    const stamp = WorkspaceFileStamp(size: 2, mtimeMs: 1000000);

    // B plans two files it cannot fetch — A's hello advertises no listener port
    // — so the push beat asks for both. That request set authorizes the writes
    // the upload phase is about to spend.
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
    expect(ack.workspaceRequests, hasLength(2));

    // The first file's body is still arriving when more than the idle window
    // passes and this device runs one of its own rounds. A put that is merely
    // traffic is invisible to that sweep: it dropped the session mid-upload,
    // the second file had no session to land on, and the fetch beat that
    // finalises the ledger failed with `sessionMissing`.
    final body = StreamController<List<int>>();
    final firstPut = b.engine.handlePutWorkspaceFile(
      a.identity.deviceId,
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
      await b.engine.handlePutWorkspaceFile(
        a.identity.deviceId,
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
  });

  test('a responder does not remember its own address as the peer', () async {
    final (a, b) = await pair();
    // B is told 127.0.0.1 is one of *its* addresses, which is exactly what a NAT
    // rewrite makes true of the address a caller appears to connect from. The
    // session must not turn that into an endpoint for A: dialling it reaches B
    // itself, which is how the panel grew an address that could only fail.
    b.engine.localAddresses = const [(name: 'loopback', address: '127.0.0.1')];
    final record = await b.peer(a);
    record.endpoints.clear();
    await b.store.savePeer(record);

    final report = await a.engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue, reason: report.summary);
    expect(
      (await b.peer(a)).endpoints,
      isEmpty,
      reason: 'a source address of this device is never where the peer is',
    );
  });

  // ---- slice 24: the blob a peer cannot fetch is pushed to it ----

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
      // direction an attachment can travel in is the one A opened. Before slice
      // 24 the rows arrived and the picture never did, while both reports said
      // the session succeeded.
      a.engine.advertisedListenPort = await closedPort();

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
    expect(first.workspaceRequests, isEmpty);

    // The session's next page is another push beat, not a refused replay.
    final second = await b.engine.handleApplySubtrees(
      a.identity.deviceId,
      batch,
      admission: b.gate(),
    );
    expect(second.workspaceRequests, isEmpty);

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
      a.engine.advertisedListenPort = await closedPort();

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
      expect(report.summary, contains('workspaces omitted 1'));
    },
  );

  test(
    'the panel switch persists the choice and re-counts the folder',
    () async {
      final a = _Side('a');
      await a.start(root, withEngine: false);
      final provider = await a.startProvider(
        addressSource: () async => const [],
      );
      sides.add(a);

      await _putWorkspace(a, id: 'w1', kind: 'managed');
      // The provider's plane resolves roots through `AppDirectories`, which the
      // two-device harness cannot use (it would hand both peers one directory) —
      // so this test writes where *production* puts a workspace's files.
      final file = File('${root.path}/workspaces/w1/files/a.txt');
      await file.parent.create(recursive: true);
      await file.writeAsString('aa', flush: true);
      await provider.refreshWorkspaceContent();

      final summaries = provider.workspaceSummaries!;
      expect(summaries.single.id, 'w1');
      expect(summaries.single.enabled, isTrue, reason: 'on by default');
      expect(summaries.single.fileCount, 1);
      expect(summaries.single.totalBytes, 2);

      await provider.setWorkspaceContentEnabled('w1', false);
      expect(provider.workspaceSummaries!.single.enabled, isFalse);
      expect(await SyncStore(a.dir).readWorkspaceContentDisabled(), {
        'w1',
      }, reason: 'the choice is what the next session reads');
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

    // And it stays gone: no checkpoint entry survives to re-adopt it.
    await a.engine.syncWithPeer(await a.peer(b));
    expect((await _assistantsOf(b)).keys, {'assistant-1'});
  });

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
    // `iDelete` for the row the user just recovered. The window is narrow by
    // construction: the business checkpoint *drops* its entry on
    // `peerDeletes` (unlike the conversation face, which keeps it), so it takes
    // this device deleting and restoring, and the peer deleting the same row,
    // all before one session runs.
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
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
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);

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
    await a.engine.pairWith(
      host: '127.0.0.1',
      port: b.port,
      pin: pin,
      expectedDeviceId: b.identity.deviceId,
    );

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
    );
    controller.dispose();
  });

  test('the dot needs two probe misses before it goes gray', () async {
    final a = _Side('a');
    await a.start(root, withEngine: false);
    sides.add(a);

    final probed = <(String, int)>[];
    var reachable = true;
    final provider = await a.startProvider(
      endpointProbe: (host, port) async {
        probed.add((host, port));
        if (!reachable) throw const SocketException('probe refused');
      },
    );
    // A peer with no session history, so the probe is the only evidence: a fresh
    // session verdict deliberately outranks it (the tests below assert that).
    await a.store.savePeer(
      SyncPeerRecord(
        deviceId: 'peer-device',
        certPem: 'pem',
        secret: 'secret',
        name: 'Studio desktop',
        platform: 'android',
        endpoints: [SyncPeerEndpoint(host: '10.0.0.9', port: 9527)],
      ),
    );
    await provider.refreshPeers();

    await provider.refreshPresence();
    expect(probed.last, (
      '10.0.0.9',
      9527,
    ), reason: 'the dot is about the addresses the card shows and dials');
    expect(provider.isPeerOnline('peer-device'), isTrue);
    expect(provider.peerPresenceSource('peer-device'), PresenceSource.probe);

    // A single miss is a race — a Wi-Fi waking up, a probe that landed while
    // the peer was mid-answer — so it must not flicker the dot.
    reachable = false;
    await provider.refreshPresence();
    expect(
      provider.isPeerOnline('peer-device'),
      isTrue,
      reason: 'one lost probe is not a peer that went away',
    );

    await provider.refreshPresence();
    expect(
      provider.isPeerOnline('peer-device'),
      isFalse,
      reason: 'the second miss in a row is the answer',
    );
    expect(provider.peerPresenceSource('peer-device'), PresenceSource.unknown);

    // And one success is enough to come back.
    reachable = true;
    await provider.refreshPresence();
    expect(provider.isPeerOnline('peer-device'), isTrue);
  });

  test('a session with nothing to dial does not leave the dot green', () async {
    final a = _Side('a');
    await a.start(root, withEngine: false);
    sides.add(a);

    // The presence rounds are held open, so nothing but the session's own
    // bookkeeping can move the dot while this test asserts — that is the state
    // the peer is left in when the round that would correct it is in flight.
    final presenceGate = Completer<void>();
    addTearDown(() {
      if (!presenceGate.isCompleted) presenceGate.complete();
    });
    final provider = await a.startProvider(
      endpointProbe: (host, port) async {
        await presenceGate.future;
        throw const SocketException('probe refused');
      },
    );

    // A peer recorded without an address: the state the card exists to let the
    // user repair, and the one where a session has nothing to dial. No session
    // has run against it, so no verdict is holding the dot either way.
    await a.store.savePeer(
      SyncPeerRecord(
        deviceId: 'peer-no-address',
        certPem: 'pem',
        secret: 'secret',
        name: 'Studio desktop',
        platform: 'android',
      ),
    );
    await provider.refreshPeers();

    final report = await provider.syncNow('peer-no-address');
    expect(report?.failure, SyncFailureReason.noEndpoint);

    // A session that dialed nothing proved nothing, and the dot must not say
    // otherwise: no beat past a dial ever happened, and with no endpoint no
    // probe will ever supply evidence either.
    expect(
      provider.isPeerOnline('peer-no-address'),
      isFalse,
      reason: 'a session that dialed nothing proved nothing',
    );
    expect(
      provider.peerPresenceSource('peer-no-address'),
      PresenceSource.unknown,
    );
  });

  test(
    'the beat past the dial is what marks a running session online',
    () async {
      final a = _Side('a');
      await a.start(root, withEngine: false);
      sides.add(a);

      // The probe never finds anything, so any green below can only come from
      // the beat.
      final provider = await a.startProvider(
        endpointProbe: (host, port) async =>
            throw const SocketException('probe refused'),
      );
      final engine = provider.engine!;
      provider.busyDeviceIds.add('peer-live');

      // Seed the engine's live progress map and fire the callback a real
      // `_setProgress` would — a loopback session crosses these beats in
      // microseconds, so racing it with a polling wait would only ever observe
      // the verdict that follows. The dial beat alone must not mark the peer:
      engine.initiatorProgress['peer-live'] = const SyncSessionProgress(
        SyncSessionPhase.connecting,
        address: '10.0.0.9:9527',
      );
      engine.onProgressChanged!();
      expect(
        provider.isPeerOnline('peer-live'),
        isFalse,
        reason: 'still dialing — nothing has answered yet',
      );

      // ...while `exchanging` means both hello manifests came back: the peer
      // answered, bytes flowed, and the dot can say so while the session runs.
      engine.initiatorProgress['peer-live'] = const SyncSessionProgress(
        SyncSessionPhase.exchanging,
      );
      engine.onProgressChanged!();
      expect(provider.isPeerOnline('peer-live'), isTrue);
      expect(provider.peerPresenceSource('peer-live'), PresenceSource.session);
    },
  );

  test('a failed session clears the dot, an answering probe restores it', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    // The probe's verdict is what the address really does. It used to be a bare
    // TCP connect, which could answer while every session failed; now it is an
    // authenticated request, so the two can only disagree while the peer is
    // changing state between them.
    var reachable = true;
    final provider = await a.startProvider(
      endpointProbe: (host, port) async {
        if (!reachable) throw const SocketException('probe refused');
      },
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);
    expect(provider.isPeerOnline(b.identity.deviceId), isTrue);

    // The peer goes away, and the address goes with it.
    reachable = false;
    await b.engine.stop();
    final report = await provider.syncNow(b.identity.deviceId);
    expect(report?.success, isFalse);
    expect(report?.failure, SyncFailureReason.unreachable);

    expect(
      provider.isPeerOnline(b.identity.deviceId),
      isFalse,
      reason: 'a session asked for a handshake and got nothing',
    );
    expect(
      provider.peerPresenceSource(b.identity.deviceId),
      PresenceSource.session,
      reason:
          'and the card can say the answer came from a session, not a probe',
    );

    // The probe runs right after the session and agrees: the dot stays gray.
    await provider.refreshPresence();
    expect(
      provider.isPeerOnline(b.identity.deviceId),
      isFalse,
      reason: 'the address does not answer either',
    );

    // ...and when the address answers again, the authenticated probe is enough:
    // success means reachable *and* the pairing secret is still good, which is
    // the pair of facts a session would need.
    //
    // Waited for as a *state*, not as one call: the session's tail started a
    // presence round of its own (`unawaited`), and a call raised while a round is
    // in flight is coalesced rather than queued (see `refreshPresence`) — so the
    // round that reports the answer may be the one already running.
    reachable = true;
    await _waitUntil(() async {
      await provider.refreshPresence();
      return provider.isPeerOnline(b.identity.deviceId);
    });
    expect(provider.isPeerOnline(b.identity.deviceId), isTrue);
    expect(
      provider.peerPresenceSource(b.identity.deviceId),
      PresenceSource.probe,
      reason: 'the fresh address evidence is what the dot reports now',
    );
  });

  test('a mixed round does not darken the dot for a peer that answered', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    // The real address answers at first, so the dot is green on real evidence.
    // Then it goes to "not now" — a 503, which arrives over the *pinned*
    // handshake, so the device at that address proved it is this peer and then
    // declined to be judged — while a second remembered address stays silent.
    // That round is a *mix*, and requiring the whole round to be no-verdict made
    // it a miss: two of them darkened the dot for a peer that had just answered.
    const silentPort = 1;
    var busy = false;
    final provider = await a.startProvider(
      endpointProbe: (host, port) async {
        if (port == silentPort) throw const SocketException('silent');
        if (busy) throw const SyncClientException('ping_busy');
      },
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);
    await provider.addPeerEndpoint(
      b.identity.deviceId,
      '127.0.0.1',
      silentPort,
    );
    await _waitUntil(
      () async =>
          provider.probeResultFor(
            b.identity.deviceId,
            '127.0.0.1',
            silentPort,
          ) !=
          null,
    );

    await provider.refreshPresence();
    expect(
      provider.isPeerOnline(b.identity.deviceId),
      isTrue,
      reason:
          'the address that answers is the dot, before the listener saturates',
    );

    busy = true;
    // Two *full* rounds, through the one path that runs them: a full round walks
    // the silent tail as well as the warm address, so it is the only shape in
    // which "not now" and silence share one round. (A plain tick asks just the
    // warm address, which is a round made of nothing but no-verdicts and so is
    // suppressed by either rule.)
    for (final probePort in [2, 3]) {
      await provider.addPeerEndpoint(
        b.identity.deviceId,
        '127.0.0.1',
        probePort,
      );
      await _waitUntil(
        () async =>
            provider.probeResultFor(
              b.identity.deviceId,
              '127.0.0.1',
              probePort,
            ) !=
            null,
      );
    }
    expect(
      provider.isPeerOnline(b.identity.deviceId),
      isTrue,
      reason:
          'a "not now" over the pinned handshake is presence, and it outranks '
          'the silence of a memory beside it',
    );
    expect(
      provider.peerPresenceSource(b.identity.deviceId),
      PresenceSource.probe,
    );
  });

  test('a saturated listener does not erase a working measurement', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    // The probe answers for the real address and is told "not now" (503,
    // `ping_busy`) for a second remembered one — a listener that is too loaded
    // to judge, which is not a verdict about that address.
    const saturatedPort = 1;
    var busyEverywhere = false;
    final provider = await a.startProvider(
      endpointProbe: (host, port) async {
        if (busyEverywhere || port == saturatedPort) {
          throw const SyncClientException('ping_busy');
        }
      },
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // Through the provider's own "an address was added" path: that is the
    // evidence-changing moment a *full* round exists for — the ten-second tick
    // alone would only ask the address that already answered.
    await provider.addPeerEndpoint(
      b.identity.deviceId,
      '127.0.0.1',
      saturatedPort,
    );
    await _waitUntil(
      () async =>
          provider.probeResultFor(
            b.identity.deviceId,
            '127.0.0.1',
            saturatedPort,
          ) !=
          null,
    );

    final answered = provider.probeResultFor(
      b.identity.deviceId,
      '127.0.0.1',
      b.port,
    );
    final saturated = provider.probeResultFor(
      b.identity.deviceId,
      '127.0.0.1',
      saturatedPort,
    );
    expect(answered?.answered, isTrue);
    expect(saturated?.noVerdict, isTrue);
    expect(saturated?.answered, isFalse);

    // A round that answers "not now" for the very address whose figure is known
    // must leave that figure alone — and leave its *age* alone too, which is
    // what makes a kept measurement honest rather than a stale one dressed as
    // fresh.
    busyEverywhere = true;
    await provider.refreshPresence();
    final after = provider.probeResultFor(
      b.identity.deviceId,
      '127.0.0.1',
      b.port,
    );
    expect(
      after?.answered,
      isTrue,
      reason: 'a 503 is not a verdict about the address',
    );
    expect(after?.measuredAt, answered?.measuredAt);
    expect(after?.latency, answered?.latency);

    // The busy answer is kept as "no opinion", so a later round cannot paint
    // the address offline and the *persisted* figures must not move either:
    // `recordProbe(answered: false, latency: null)` would clear a latency and
    // stamp a fresh "last measured" for an address nothing was learned about.
    await provider.syncNow(b.identity.deviceId);
    final stored = provider.peers.firstWhere(
      (candidate) => candidate.deviceId == b.identity.deviceId,
    );
    expect(
      stored.endpointFor('127.0.0.1', saturatedPort)?.lastProbedAt,
      isNull,
      reason: 'a 503 is not a measurement, so it does not stamp one',
    );
    expect(
      stored.endpointFor('127.0.0.1', b.port)?.lastLatencyMs,
      isNotNull,
      reason: 'the address that answered keeps its figure',
    );
  });

  test('a session own probe round cannot erase a working figure', () async {
    // The review's fourth finding: "a 503 is not a verdict" had two call sites —
    // the tick and the round a session runs for itself — and the rule lived on
    // one of them. The other overwrote the latency *and* its age, so a peer with
    // enough addresses to make the probe matter would show "unjudged" for every
    // address it had just answered from.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    final provider = await a.startProvider(
      endpointProbe: (host, port) async {},
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);
    await provider.refreshPresence();
    final before = provider.probeResultFor(
      b.identity.deviceId,
      '127.0.0.1',
      b.port,
    );
    expect(before?.answered, isTrue);

    // The engine's own round, as the provider sees it: the consumer the engine
    // was handed is invoked with a 503 for the address that just answered. That
    // is the same call the session's fallback round makes (the network half of it
    // is `syncEndpointProbe`'s, and is not what this rule is about).
    final engine = provider.engine!;
    engine.onProbes!(b.identity.deviceId, [
      EndpointProbeResult(
        host: '127.0.0.1',
        port: b.port,
        answered: false,
        authenticated: false,
        measuredAt: DateTime.now(),
        errorCode: 'ping_busy',
        noVerdict: true,
      ),
    ]);

    final after = provider.probeResultFor(
      b.identity.deviceId,
      '127.0.0.1',
      b.port,
    );
    expect(
      after?.answered,
      isTrue,
      reason: 'a saturated listener is not a verdict on either path',
    );
    expect(
      after?.measuredAt,
      before?.measuredAt,
      reason: 'and it does not re-stamp a figure nothing was learned about',
    );

    // The other direction, so the guard cannot pass by never storing anything: a
    // silent answer *is* a verdict and does replace the figure.
    engine.onProbes!(b.identity.deviceId, [
      EndpointProbeResult(
        host: '127.0.0.1',
        port: b.port,
        answered: false,
        authenticated: false,
        measuredAt: DateTime.now(),
      ),
    ]);
    expect(
      provider
          .probeResultFor(b.identity.deviceId, '127.0.0.1', b.port)
          ?.answered,
      isFalse,
      reason: 'silence about an address is evidence about it',
    );
  });

  test('a peer at the address cap refuses one more, and says so', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    final provider = await a.startProvider(
      endpointProbe: (host, port) async =>
          throw const SocketException('probe refused'),
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // Fill the set through the provider's own add path — the one the card's
    // add-address affordance drives. One address (the pairing one) is there
    // already.
    for (var i = 1; i < kMaxPeerEndpoints; i++) {
      expect(
        await provider.addPeerEndpoint(b.identity.deviceId, '10.0.0.$i', 9527),
        SyncEndpointAdd.added,
      );
    }
    expect(
      provider.peers.single.endpoints,
      hasLength(kMaxPeerEndpoints),
      reason: 'the set is exactly full, not silently trimmed below it',
    );

    expect(
      await provider.addPeerEndpoint(b.identity.deviceId, '10.0.0.99', 9527),
      SyncEndpointAdd.full,
      reason: 'the cap is a refusal the caller can see, not a silent trim',
    );
    expect(
      provider.peers.single.endpointFor('10.0.0.99', 9527),
      isNull,
      reason: 'the thirteenth address is not remembered',
    );
    expect(
      (await SyncStore(a.dir).readPeer(b.identity.deviceId))!.endpoints,
      hasLength(kMaxPeerEndpoints),
      reason: 'and nothing over the cap reached the file either',
    );
    expect(
      provider.peers.single.endpointFor('127.0.0.1', b.port),
      isNotNull,
      reason: 'a refused add does not displace the address that works',
    );
  });

  test('a crossing arms one retry instead of waiting for the next round', () async {
    // The pair whose rounds land in the same instant: each side yields to the
    // other's hello, so neither client drives either session and both rounds end
    // `superseded`. Nothing used to arm a retry for that, so the pair sat on a
    // refused dial until the next automatic trigger a minute later — and if the
    // two triggers kept landing together, forever.
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);
    final provider = await a.startProvider(
      addressSource: () async => const [],
      endpointProbe: (host, port) async {},
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // A listener that completes the handshake and never answers a hello: A's
    // round is in flight and provably unanswered.
    final silent = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      b.identity.buildContext(),
      requestClientCertificate: false,
    );
    try {
      final drifted = await a.peer(b);
      _onlyEndpoint(drifted, '127.0.0.1', silent.port);
      await a.store.savePeer(drifted);
      await provider.refreshPeers();

      final pending = provider.syncNow(b.identity.deviceId);
      final engine = provider.engine!;
      await _waitUntil(
        () async => engine.initiatorProgress.containsKey(b.identity.deviceId),
      );

      // B's hello lands while that dial is unanswered: A yields and answers.
      expect(
        await engine.handleHello(
          b.identity.deviceId,
          b.hello(),
          admission: a.gate(),
        ),
        isA<SyncHello>(),
      );
      await silent.close(force: true);
      final report = await pending;
      expect(report?.refusal, SyncRefusalReason.superseded);

      expect(
        provider.hasPendingRetry(b.identity.deviceId),
        isTrue,
        reason: 'the pair recovers by itself, not a minute later',
      );
    } finally {
      await silent.close(force: true);
    }
  });

  test(
    'a probe that proved nothing guesses the address that answered last',
    () async {
      // The freshness rule keeps a minute-old measurement from *ordering* the
      // dial, but the address it names is not a bad bet — and when the probe
      // proved nothing, the raw head of the order is the memory's first address,
      // which may be one that has never answered while the address that worked
      // last time sits behind it. The single guess is the round's only chance to
      // reach the peer before the next trigger, so it goes to the one with an
      // answer on record.
      final a = _Side('a');
      final b = _Side('b');
      await a.start(root);
      await b.start(root);
      sides.addAll([a, b]);
      await pairSides(a, b);

      final decoy = await closedPort();
      final peer = await a.peer(b);
      // Memory order puts the never-answered address first.
      _onlyEndpoint(peer, '127.0.0.1', decoy);
      peer.addEndpoint('127.0.0.1', b.port);
      await a.store.savePeer(peer);

      a.engine.endpointProbes = {
        b.identity.deviceId: [
          // Fresh silence for the decoy: enough to order the dial, so the round
          // does not probe for itself and the fallback is what decides.
          EndpointProbeResult(
            host: '127.0.0.1',
            port: decoy,
            answered: false,
            authenticated: false,
            measuredAt: DateTime.now(),
          ),
          // The address that works, measured a minute ago: no longer fresh
          // enough to order by, still the best thing known about it.
          EndpointProbeResult(
            host: '127.0.0.1',
            port: b.port,
            answered: true,
            authenticated: true,
            latency: const Duration(milliseconds: 1),
            measuredAt: DateTime.now().subtract(const Duration(minutes: 1)),
          ),
        ],
      };

      final report = await a.engine.syncWithPeer(await a.peer(b));

      expect(
        report.success,
        isTrue,
        reason: 'the guess is the address with an answer, not the memory head',
      );
    },
  );

  test('a measurement older than the freshness window is not reused', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root);
    await b.start(root);
    sides.addAll([a, b]);
    await pairSides(a, b);

    // Two remembered addresses, so the dial has an order to build — and a
    // snapshot whose only figure was measured a minute ago. The provider keeps
    // the answers for endpoints a tick did not visit, so a snapshot is not
    // young just because it was published young, and that figure must not
    // decide this dial (nor bound its connect budget).
    final peer = await a.peer(b);
    _onlyEndpoint(peer, '127.0.0.1', b.port);
    peer.addEndpoint('127.0.0.1', 1);
    await a.store.savePeer(peer);

    var probed = 0;
    a.engine.onProbes = (deviceId, results) => probed += results.length;
    a.engine.endpointProbes = {
      b.identity.deviceId: [
        EndpointProbeResult(
          host: '127.0.0.1',
          port: b.port,
          answered: true,
          authenticated: true,
          latency: const Duration(milliseconds: 1),
          measuredAt: DateTime.now().subtract(const Duration(minutes: 1)),
        ),
      ],
    };

    final stale = await a.engine.syncWithPeer(await a.peer(b));
    expect(stale.success, isTrue, reason: stale.summary);
    expect(
      probed,
      greaterThan(0),
      reason:
          'a minute-old figure is not evidence about this network, so the '
          'dial asks again instead of ordering by it',
    );

    // The same snapshot, measured just now, is spent rather than re-bought.
    probed = 0;
    a.engine.endpointProbes = {
      b.identity.deviceId: [
        EndpointProbeResult(
          host: '127.0.0.1',
          port: b.port,
          answered: true,
          authenticated: true,
          latency: const Duration(milliseconds: 1),
          measuredAt: DateTime.now(),
        ),
      ],
    };
    final fresh = await a.engine.syncWithPeer(await a.peer(b));
    expect(fresh.success, isTrue, reason: fresh.summary);
    expect(probed, 0, reason: 'a fresh measurement is not paid for twice');
  });

  test('a refusal is an answer: the peer is there', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    // The probe never finds anything, so every green here has to come from the
    // session itself.
    final provider = await a.startProvider(
      endpointProbe: (host, port) async =>
          throw const SocketException('probe refused'),
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // A secret the peer no longer knows: it answers, and refuses.
    final stale = await a.peer(b);
    stale.secret = 'stale-secret';
    await a.store.savePeer(stale);
    await provider.refreshPeers();

    final report = await provider.syncNow(b.identity.deviceId);
    expect(report?.refusal, SyncRefusalReason.notPaired);

    expect(
      provider.isPeerOnline(b.identity.deviceId),
      isTrue,
      reason: 'being refused proves the peer answered',
    );
    expect(
      provider.peerPresenceSource(b.identity.deviceId),
      PresenceSource.session,
    );
  });

  test('a session the peer ran here is presence evidence too', () async {
    final a = _Side('a');
    final b = _Side('b');
    await a.start(root, withEngine: false);
    await b.start(root);
    sides.addAll([a, b]);

    // The probe never finds anything, so every green below has to come from a
    // session — the strongest evidence there is.
    final provider = await a.startProvider(
      endpointProbe: (host, port) async =>
          throw const SocketException('probe refused'),
    );
    final pin = b.engine.openPairing();
    await provider.pairWith(host: '127.0.0.1', port: b.port, pin: pin);
    await _waitUntil(() async => provider.busyDeviceIds.isEmpty);

    // Park this device's dial on a port nothing listens on: the next round it
    // starts cannot talk, which is the gray the dot has to show. The peer's own
    // record of this device is untouched, so it can still dial in.
    final parked = await a.peer(b);
    _onlyEndpoint(parked, '127.0.0.1', await _unusedPort());
    await a.store.savePeer(parked);
    await provider.refreshPeers();

    final silent = await provider.syncNow(b.identity.deviceId);
    expect(silent?.failure, SyncFailureReason.unreachable);
    expect(
      provider.peerPresenceSource(b.identity.deviceId),
      PresenceSource.session,
      reason: 'the round this device started reached nothing',
    );

    // Now the peer runs the session and this device answers it, starting
    // nothing of its own — so the responder path is the only place a verdict
    // can come from. Without one the dot stays gray right after a session that
    // demonstrably got an answer.
    final inbound = await b.peer(a);
    _onlyEndpoint(inbound, '127.0.0.1', a.port);
    await b.store.savePeer(inbound);
    final received = await b.engine.syncWithPeer(inbound);
    expect(received.success, isTrue, reason: received.summary);

    expect(
      provider.peerPresenceSource(b.identity.deviceId),
      PresenceSource.session,
    );
    expect(provider.isPeerOnline(b.identity.deviceId), isTrue);
  });

  test('a dial names the address it dials, and never a rank', () async {
    // The beat that can hang is the dial, so the label has to say *which*
    // address is hanging — otherwise a stuck address is indistinguishable from
    // a stuck comparison. It never says which *number* candidate it is: the
    // probe ranked every address in parallel, and the dial only spends that
    // answer.
    final (a, b) = await pair();
    final seen = <SyncSessionProgress>[];
    late final SyncEngine engine;
    engine = SyncEngine(
      identity: a.identity,
      store: a.store,
      dataPlane: a.dataPlane,
      onStateChanged: () {
        final progress = engine.initiatorProgress[b.identity.deviceId];
        if (progress != null) seen.add(progress);
      },
    );

    final report = await engine.syncWithPeer(await a.peer(b));
    expect(report.success, isTrue, reason: report.summary);

    final dials = seen.where(
      (p) => p.phase == SyncSessionPhase.connecting && p.address != null,
    );
    expect(
      dials.map((p) => p.address),
      contains('127.0.0.1:${b.port}'),
      reason: 'the card shows the address being dialed',
    );

    // "Comparing data" may only appear once the peer actually answered: the
    // hello round trip is where a silent address spends its whole budget.
    final order = seen.map((p) => p.phase).toList();
    expect(
      order.indexOf(SyncSessionPhase.exchanging),
      greaterThan(order.lastIndexOf(SyncSessionPhase.connecting)),
      reason: 'the dial beat must come first, or the label lies about the wait',
    );
  });

  test('a probe that proved nothing buys one dial, not a walk', () async {
    // The probe asks every remembered address at once, and the dial spends that
    // answer: an address the probe found silent is not dialed. The old
    // behaviour walked the whole set one address at a time — which spent a
    // connect budget per address and is what put "the second of three" on the
    // card. Two refused addresses make the difference countable: this run takes
    // one dial and used to take two.
    final a = _Side('a');
    await a.start(root);
    sides.add(a);

    // A second engine on the same side, purely to read the beats: the side's own
    // engine reports progress through counters, not content.
    final seen = <SyncSessionProgress>[];
    late final SyncEngine engine;
    engine = SyncEngine(
      identity: a.identity,
      store: a.store,
      dataPlane: a.dataPlane,
      onStateChanged: () {
        final progress = engine.initiatorProgress['peer-dead'];
        if (progress != null) seen.add(progress);
      },
    );

    // A closed loopback port refuses instantly, so both addresses are silent
    // without a timeout, and the one guess the dial is allowed fails just as
    // fast. Distinct by construction: the count below only means anything if the
    // two addresses really are two.
    final headPort = await _unusedPort();
    var tailPort = await _unusedPort();
    while (tailPort == headPort) {
      tailPort = await _unusedPort();
    }
    final peer = SyncPeerRecord(
      deviceId: 'peer-dead',
      certPem: 'pem',
      secret: 'secret',
      name: 'Studio desktop',
      platform: 'android',
      endpoints: [
        SyncPeerEndpoint(host: '127.0.0.1', port: headPort),
        SyncPeerEndpoint(host: '127.0.0.1', port: tailPort),
      ],
    );
    await a.store.savePeer(peer);

    final report = await engine.syncWithPeer(peer);
    expect(report.failure, SyncFailureReason.unreachable);

    // One dial emits its beat more than once — every state notification while
    // that beat is live re-reads it — so the run is counted by *changes* of
    // address, not by emissions.
    final dials = <String>[];
    for (final progress in seen) {
      final address = progress.phase == SyncSessionPhase.connecting
          ? progress.address
          : null;
      if (address == null) continue;
      if (dials.isNotEmpty && dials.last == address) continue;
      dials.add(address);
    }
    expect(
      dials,
      ['127.0.0.1:$headPort'],
      reason:
          'the probe proved nothing, so one guess is spent — on the head of the '
          'set — and walking the rest would re-ask, serially, what the probe '
          'just asked in parallel',
    );
  });

  test('a peer dial is always direct, never through a proxy', () async {
    // Dart's default `findProxy` is `findProxyFromEnvironment`, and the addresses
    // a real pairing remembers — a NAT'd public one, an IPv6 one — are not in a
    // typical NO_PROXY, which lists private ranges only. `HttpClient.findProxy`
    // is write-only, so the rule cannot be asserted as a value; what is
    // assertable is the behaviour it exists for, with the environment that would
    // swallow the dial *installed* instead of hoped for. Relying on the machine
    // running the test to export a proxy made this pass on CI whether or not the
    // rule was there, which guards nothing.
    final side = _Side('a');
    sides.add(side);
    await side.start(root);

    final deadProxy = await _unusedPort();
    final proxyEnvironment = <String, String>{
      'http_proxy': 'http://127.0.0.1:$deadProxy',
      'https_proxy': 'http://127.0.0.1:$deadProxy',
      'all_proxy': 'socks5://127.0.0.1:$deadProxy',
    };
    // The environment under test is one the SDK would really dial through, so a
    // green subject case below cannot be an empty environment in disguise.
    expect(
      HttpClient.findProxyFromEnvironment(
        Uri.parse('https://183.173.213.34:9527/sync/hello'),
        environment: proxyEnvironment,
      ),
      isNot('DIRECT'),
    );

    final socket = await ServerSocket.bind(InternetAddress('127.0.0.2'), 0);
    try {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _ProxiedEnvironment(proxyEnvironment);
      addTearDown(() => HttpOverrides.global = previousOverrides);

      Future<int> dial(HttpClient client) async {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.2:${socket.port}/sync/hello'),
        );
        // The request waits for a response, so it is answered by hand below. A
        // raw socket is the point: what is asserted is *which* endpoint the
        // bytes reached — a proxied dial connects to the proxy's port instead
        // and leaves the accept() below to time out.
        final response = await request.close();
        return response.statusCode;
      }

      // The control half, and what makes the subject half mean anything: a client
      // built the plain way — which is what the code would be if the rule were
      // dropped — is handed to the proxy and never reaches the listener.
      final plain = HttpClient();
      addTearDown(() => plain.close(force: true));
      await expectLater(
        dial(plain),
        throwsA(isA<SocketException>()),
        reason: 'the installed environment really does swallow a plain dial',
      );

      // The subject: the one factory every peer dial goes through.
      final direct = SyncClient.directClient(side.identity.buildContext());
      addTearDown(() => direct.close(force: true));
      final pending = dial(direct);
      final connection = await socket.first.timeout(const Duration(seconds: 5));
      connection.write('HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n');
      await connection.flush();
      expect(await pending, HttpStatus.ok);
      connection.destroy();
    } finally {
      await socket.close();
    }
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
    final drifted = await a.peer(b);
    _onlyEndpoint(drifted, '10.255.255.1', 1);
    await a.store.savePeer(drifted);

    final pin = b.engine.openPairing();
    await a.engine.pairWith(host: '127.0.0.1', port: b.port, pin: pin);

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
    late final SyncEngine engine;
    engine = SyncEngine(
      identity: a.identity,
      store: a.store,
      dataPlane: a.dataPlane,
      onStateChanged: () {
        final progress = engine.initiatorProgress[b.identity.deviceId];
        if (progress != null) seen.add(progress.phase);
      },
    );

    final report = await engine.syncWithPeer(await a.peer(b));

    expect(report.success, isTrue);
    expect(
      seen,
      containsAllInOrder([
        SyncSessionPhase.connecting,
        SyncSessionPhase.exchanging,
        SyncSessionPhase.sending,
        SyncSessionPhase.receiving,
        SyncSessionPhase.applying,
      ]),
      reason: 'the card names the beat instead of showing a bare spinner',
    );
    expect(
      engine.initiatorProgress,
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
}
