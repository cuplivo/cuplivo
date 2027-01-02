import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../utils/app_directories.dart';
import '../database/business_preferences.dart';
import '../database/business_repository.dart';
import '../database/chat_database_repository.dart';
import '../services/app_exit_flush.dart';
import '../services/business_state_reloader.dart';
import '../services/chat/chat_service.dart';
import '../services/recycle/recycle_service.dart';
import '../services/skills/skill_directory_sync.dart';
import '../services/sync/sync_client.dart';
import '../services/sync/sync_data_plane.dart';
import '../services/sync/sync_device_name.dart';
import '../services/sync/sync_engine.dart';
import '../services/sync/sync_identity.dart';
import '../services/sync/sync_limits.dart';
import '../services/sync/sync_models.dart';
import '../services/sync/sync_service.dart';
import '../services/sync/sync_session_log.dart';
import '../services/sync/sync_store.dart';
import '../services/sync/sync_transport.dart';
import '../services/sync/tailcat_pair_qr.dart';
import '../services/sync/sync_file_plane.dart';
import '../services/sync/sync_file_root_sources.dart';
import '../services/sync/workspace_content_index.dart';

/// Outcome of a pairing attempt, with a stable error code the UI maps to a
/// localized message (`invalid_pin`, `busy`, `unreachable`,
/// `remote_unavailable`, `invalid_remote_address`, `unknown`).
///
/// The vocabulary was trimmed with the transport: `no_certificate`,
/// `id_mismatch`, `fingerprint_mismatch` and `no_endpoint_in_qr` described the
/// LAN pairing walk and its certificate pin, and neither exists any more — the
/// tunnel authenticates the peer and the scanned deviceId is checked by the
/// pair answer (ADR-0022).
class SyncPairOutcome {
  final bool success;
  final String? errorCode;
  final String? errorDetail;

  /// The device that was paired, on success: the record's own name and id, so a
  /// caller can announce *which* device it just paired with. The engine returns
  /// the record it wrote, so this is the same name that device's card shows —
  /// not a second spelling assembled from the request.
  final String? peerName;
  final String? peerDeviceId;

  const SyncPairOutcome.success({this.peerName, this.peerDeviceId})
    : success = true,
      errorCode = null,
      errorDetail = null;

  const SyncPairOutcome.failure(this.errorCode, [this.errorDetail])
    : success = false,
      peerName = null,
      peerDeviceId = null;
}

/// Result of pairing from a scanned QR: the pair outcome plus whether the
/// scanned device was already paired (re-scanning overwrites the stored tailcat
/// address and rotates the secret — the drift-repair journey).
class SyncPairQrOutcome {
  final SyncPairOutcome outcome;
  final bool wasKnownPeer;
  const SyncPairQrOutcome(this.outcome, this.wasKnownPeer);
}

/// The tailcat path to one peer, as the card draws it: peer to peer or through
/// a relay, and what the probe measured.
///
/// This is the tailcat-native replacement for the deleted per-endpoint LAN probe
/// figures: the tunnel's own `discoPing` gives both the path shape and the round
/// trip, and neither is persisted — a stored figure would age into a lie the
/// card cannot tell apart from a fresh one (ADR-0022).
class SyncPeerPath {
  const SyncPeerPath({
    required this.isDirect,
    required this.latencyMs,
    required this.measuredAt,
    this.relayRegion,
  });

  /// Whether packets travel peer to peer rather than through a relay.
  final bool isDirect;

  /// Round-trip time the path probe measured.
  final int latencyMs;

  /// The relay region code (such as `nyc`) when the path is relayed.
  final String? relayRegion;

  /// When this measurement was taken, in this launch only.
  final DateTime measuredAt;
}

/// Minimum spacing between two automatic sync rounds; a manual "sync now"
/// is never throttled.
/// The quiet round's cadence (see [kSyncAutoRoundInterval]).
const autoSyncInterval = kSyncAutoRoundInterval;

/// How often presence is refreshed while the app is visible.
///
/// Each tick makes two measurements per reachable peer: one authenticated
/// `/sync/ping` (is the peer there and still paired?) and one tailcat
/// `discoPing` (is the path direct or relayed, at what latency?). The ping is a
/// bare status line; the path probe is the native tunnel measurement that
/// replaced the per-endpoint LAN latency figures. Ten seconds is a pace a person
/// can watch, and the probes are cheap compared with a session.
const presenceRefreshInterval = Duration(seconds: 10);

/// Where a peer's current online/offline answer came from.
enum PresenceSource {
  /// Nothing has an opinion yet: no probe has landed and no session has run.
  /// The card draws the gray dot, which is the honest default.
  unknown,

  /// A session — this device's or the peer's — was the last thing to speak to
  /// the peer (a refusal counts, it is an answer). Whether that answer was
  /// "here" or "silence" is [SyncProvider.isPeerOnline], not this: a session
  /// that found nothing is `session` beside a grey dot.
  session,

  /// No session evidence since the last probe; the last authenticated ping
  /// answered over the peer's tailcat address.
  probe,
}

/// One successful automatic-round session that brought data to this device —
/// what the app-level announcer turns into a toast the user sees away from
/// the sync panel. The peer's name rides along because the record (and its
/// possible rename) is read at emit time.
class SyncArrival {
  const SyncArrival(this.peerName, this.report);

  final String peerName;
  final SyncSessionReport report;
}

/// One managed workspace as the panel's workspace section shows it.
///
/// Assembled here rather than in the widget because two very different costs
/// meet in this row: the workspace list is a database read, and the file count
/// is a stat walk of a folder that may hold thousands of files. The provider
/// does the walk once per refresh, off the UI isolate, and the panel renders
/// whatever landed.
class SyncWorkspaceSummary {
  const SyncWorkspaceSummary({
    required this.id,
    required this.name,
    required this.fileCount,
    required this.totalBytes,
    required this.truncated,
    required this.enabled,
    this.unreadable = false,
    this.issues = const [],
    this.caseCollisionCount = 0,
    this.readErrorCount = 0,
  });

  final String id;
  final String name;

  /// How many files ride, or — when [truncated] — how many the walk had seen
  /// when it passed the cap. A lower bound either way, which is why the panel
  /// writes it with a plus.
  final int fileCount;
  final int totalBytes;

  /// Over the file cap: this workspace's content is not synced at all,
  /// and its figures are lower bounds.
  final bool truncated;

  /// Part of the folder could not be read, so this device is not sharing it
  /// this session: a table missing those files would tell the peer to delete
  /// them (see `WorkspaceContentIndex.incomplete`).
  final bool unreadable;

  /// Concrete read errors and case-folding collisions captured during the walk.
  final List<WorkspaceContentIssue> issues;

  /// Total case-folding path collisions found during the walk.
  final int caseCollisionCount;

  /// Total root/directory/file read failures found during the walk.
  final int readErrorCount;

  /// Whether at least one case-folding path collision paused this workspace.
  bool get hasCaseConflict => caseCollisionCount > 0;

  /// Whether this workspace has any diagnostic issue pausing content sync.
  bool get hasIssues => unreadable || hasCaseConflict;

  /// How many issues were omitted beyond the retained [issues] cap.
  int get omittedIssueCount {
    final total = caseCollisionCount + readErrorCount;
    final omitted = total - issues.length;
    return omitted > 0 ? omitted : 0;
  }

  /// The device-local switch. Off means this device neither uploads nor
  /// downloads this workspace's files; its record still syncs, because a row
  /// this device stopped publishing would be read by the peer as a deletion.
  final bool enabled;

  /// Whether the section counts this workspace as one that is syncing content.
  bool get syncing => enabled && !truncated && !hasIssues;

  SyncWorkspaceSummary copyWith({bool? enabled}) => SyncWorkspaceSummary(
    id: id,
    name: name,
    fileCount: fileCount,
    totalBytes: totalBytes,
    truncated: truncated,
    unreadable: unreadable,
    issues: issues,
    caseCollisionCount: caseCollisionCount,
    readErrorCount: readErrorCount,
    enabled: enabled ?? this.enabled,
  );
}

/// Whether a session changed what this device shows: anything that arrived
/// here — conversations, message edits or deletions, business rows, files,
/// skills. A session that only sent (the peer got the news) or moved nothing
/// is not an arrival; announcing it would train the user to dismiss toasts.
///
/// Every counter read here is the *incoming* half of its pair. Business rows
/// are the trap: [SyncSessionReport.entityRows]/`preferenceRows` add both
/// directions, because the card's "moved" chip wants the total, so only the
/// received counters may be consulted here.
bool syncBroughtDataHere(SyncSessionReport report) {
  return report.conversationsReceived > 0 ||
      report.messagesUpserted > 0 ||
      report.messagesDeleted > 0 ||
      report.conversationsDeletedLocally > 0 ||
      report.entityRowsReceived > 0 ||
      report.preferenceRowsReceived > 0 ||
      report.blobsMoved > 0 ||
      report.skillsUpdated > 0 ||
      // Workspace files are data this device now shows in a file manager, and a
      // file the peer deleted is the same news in reverse.
      report.workspaceFiles > 0 ||
      report.workspaceFilesRemoved > 0 ||
      // Plugin folders are the same promise in a different place: a plugin that
      // arrived, or one whose folder the peer deleted. Protocol 15 counted them
      // as blobs; protocol 16 moved them onto the file plane and this gate
      // stopped seeing them, so installing a plugin toasted nothing.
      report.pluginFiles > 0 ||
      report.pluginFilesRemoved > 0 ||
      report.pluginFilesMerged > 0;
}

/// The auto-round cadence decision, pure so tests can cover it: run when
/// there is no previous round, or when the interval has fully elapsed.
bool shouldAutoSyncNow(DateTime now, DateTime? lastRoundAt) {
  if (lastRoundAt == null) return true;
  return now.difference(lastRoundAt) >= autoSyncInterval;
}

/// UI-facing state of the sync engine.
///
/// tailcat is the only transport now (ADR-0022): the LAN listener, the endpoint
/// set, the certificate pin, the Windows firewall rule and the "remote" second
/// mode were deleted, and the [SyncListenerService] — a tailcat server with its
/// fixed keys, plus the client half of the tunnel — is the whole connection
/// layer. The engine is transport + session logic; this provider owns its
/// lifecycle: start the tailcat listener with the app, keep the peer list the
/// panels show in sync with the store, mediate the pairing window, measure
/// presence and path, and run one quiet sync round whenever the app comes back
/// to the foreground.
///
/// Pairing is the opt-in — there is no master switch and the listener simply
/// runs while the app does (the pairing window is closed by default; `/pair`
/// refuses then). A device that has never paired keeps its listener down at
/// launch rather than minting keys and registering with a relay just because the
/// app opened; opening the panel, resuming, or the pairing dialog brings it up.
class SyncProvider extends ChangeNotifier with WidgetsBindingObserver {
  SyncProvider({
    required ChatService chatService,
    required ChatDatabaseRepository repository,
    required BusinessRepository businessRepository,
    required BusinessPreferences businessPreferences,
    required BusinessStateReloader reloader,
    RecycleService? recycle,
    required Future<Directory> Function() syncDirectory,
    SyncListenerService Function(Directory directory)? serviceFactory,
    SyncStore Function(Directory directory)? storeFactory,
    DateTime Function()? now,
  }) : // Public injection names intentionally omit the private-field prefix
       // (same convention as ChatService's own dependencies).
       // ignore: prefer_initializing_formals
       _chatService = chatService,
       // ignore: prefer_initializing_formals
       _repository = repository,
       // ignore: prefer_initializing_formals
       _businessRepository = businessRepository,
       // ignore: prefer_initializing_formals
       _businessPreferences = businessPreferences,
       // ignore: prefer_initializing_formals
       _reloader = reloader,
       // ignore: prefer_initializing_formals
       _recycle = recycle,
       // ignore: prefer_initializing_formals
       _syncDirectory = syncDirectory,
       _storeFactory = storeFactory ?? SyncStore.new,
       _serviceFactory = serviceFactory ?? _createTailcatSyncService,
       _now = now ?? DateTime.now;

  final ChatService _chatService;
  final ChatDatabaseRepository _repository;
  final BusinessRepository _businessRepository;
  final BusinessPreferences _businessPreferences;
  final BusinessStateReloader _reloader;

  /// The device-local recycle bin, when the app attached one. A workspace file
  /// this device replaces or removes during a sync round is staged here first
  /// (ADR-0016) — the one loss that used to have no net under it at all.
  final RecycleService? _recycle;
  final Future<Directory> Function() _syncDirectory;

  /// Builds the tailcat listener/client seam. Injected so a provider test can
  /// hand in a fake without the native library; production is
  /// [_createTailcatSyncService].
  final SyncListenerService Function(Directory) _serviceFactory;

  /// Builds the store over the resolved sync directory. Injected for the same
  /// reason as [_serviceFactory]: the panel's peer refresh is fire-and-forget,
  /// and a test needs a store whose reads fail to prove that failure stays off
  /// the unhandled-error path ([refreshPeers]). Production is [SyncStore.new].
  final SyncStore Function(Directory) _storeFactory;

  /// This provider's wall clock, read where an in-memory measurement has to be
  /// aged: the path chip's TTL. Never for a record — those stamps come from the
  /// write path. A parameter only so a test can move time instead of waiting
  /// [kSyncPathReadingTtl] out; production never passes it.
  final DateTime Function() _now;

  /// The listener lifecycle the engine serves on. Null before [start] and after
  /// [stop]: the transport lives exactly as long as the service, and the engine
  /// holds that transport instance, so the two are created and torn down
  /// together.
  SyncListenerService? _service;

  SyncEngine? _engine;
  SyncDeviceIdentity? _identity;
  SyncStore? _store;

  /// The store, created once and shared by the engine and the panel.
  ///
  /// Deliberately not owned by [start]: a row's "keep it on this device" choice
  /// is persisted whether or not the listener has ever run, and a *second*
  /// [SyncStore] over the same directory would carry its own write queue — two
  /// serialized writers that are not serialized with each other, which is
  /// exactly how one of two toggles is lost.
  ///
  /// A **failed** open is not cached: the future is dropped so the next caller
  /// tries again. Keeping it would turn one unresolvable directory into a
  /// permanent failure of the whole retry path (`start` after a start error
  /// hands every caller the same rejected future).
  ///
  /// [directory] is honoured only while no store exists — the first caller's
  /// root is the one this provider uses, deliberately: two roots would mean two
  /// write queues over one file.
  Future<SyncStore> _ensureStore({Directory? directory}) async {
    final pending = _storeFuture;
    if (pending != null) return pending;
    final created = _openStore(directory);
    _storeFuture = created;
    try {
      return await created;
    } catch (_) {
      if (identical(_storeFuture, created)) _storeFuture = null;
      rethrow;
    }
  }

  /// [directory] is the root `start` already resolved for the identity: the
  /// store and the identity must name one directory, not two resolutions of it.
  Future<SyncStore> _openStore(Directory? directory) async {
    final store = _storeFactory(directory ?? await _syncDirectory());
    _store = store;
    return store;
  }

  Future<SyncStore>? _storeFuture;

  /// The workspace content plane: the panel's rows come from here (the index
  /// walk and the device-local switch), and the engine reads the same plane
  /// during a session.
  SyncFilePlane? _workspaceContent;
  SyncFilePlane? _sessionOutputsContent;
  SyncFilePlane? _pluginFolderContent;

  /// The plugin-folder source the plane is built on, kept because the row-side
  /// delete path resolves a plugin's folder through the same source.
  PluginFolderRootSource? _pluginFolders;

  /// Single-flight setup and single-flight listening, for the two reasons a
  /// caller may repeat either: a resume and a panel opening both repair a
  /// stopped listener, and the pairing dialogs call `start()` themselves.
  Future<void>? _setupFuture;
  Future<void>? _listenFuture;

  /// True while [resetKeys] replaces the keys. A start requested during that
  /// window would race the service's own stop/start cycle, so it is dropped:
  /// the reset itself ends with the listener up (or with [startError]), and the
  /// next trigger repairs from a consistent state.
  bool _resetInFlight = false;

  /// Whether the launch start has been asked for yet.
  ///
  /// The launch call and every later one differ by what they are allowed to do
  /// to a device that has never paired: the launch may not mint keys (an app
  /// opening is not an opt-in), while every later caller — a retried start, a
  /// panel, a pairing dialog, a resume — is a moment a human asked for sync.
  /// A process-lifetime flag, not a per-attempt one: a setup that failed still
  /// means the launch already happened, and the retry must be able to repair.
  bool _launchStartSeen = false;

  /// Bumped by [stop] and [dispose]. A start that is already awaiting a relay
  /// round trip when the service stops must not resurrect anything afterwards:
  /// every step of [_listen] compares the generation it began with and closes
  /// what it opened when it no longer matches.
  int _generation = 0;

  bool _initialized = false;
  bool _disposed = false;
  bool _observingLifecycle = false;
  bool _shutdownRegistered = false;

  /// Notifies the listeners, unless this provider is already disposed.
  ///
  /// Several paths start work that finishes after the widget tree is gone: a
  /// tailcat start that outlives the settings page, a session that outlives the
  /// screen it was started from. Each of them ends in a notification, and
  /// `ChangeNotifier` asserts on a notification after `dispose` — an assertion
  /// that surfaces as an *unhandled* async error, so it is reported against
  /// whatever test (or frame) happens to be running when it lands rather than
  /// against the code that disposed the provider.
  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  bool started = false;
  bool starting = false;
  String? startError;

  List<SyncPeerRecord> peers = const [];

  /// Peers this device is in a session with right now, in either role.
  ///
  /// Derived from the engine's one progress map rather than tracked here: the
  /// answering side and the initiating side used to have a set each (the
  /// provider's, written only by [syncNow], and the engine's internal counters),
  /// which is how a device that was being *dialled* showed an idle card and a
  /// "Sync now" button while its own session was running. A peer whose session
  /// has published no beat yet is not in the map, and that is correct: the
  /// engine publishes `preparing` synchronously before its first await.
  Set<String> get busyDeviceIds =>
      _engine?.sessionProgress.keys.toSet() ?? const <String>{};

  SyncSessionReport? lastReport;

  /// Peers the current evidence says are online: an authenticated ping that
  /// reached the peer over its tailcat address, or a session in flight past its
  /// dial. Absent means offline-or-not-yet-checked; the card renders both as a
  /// gray dot until evidence lands. Never fed by an attempt alone — a dial in
  /// flight proves nothing.
  final Set<String> onlineDeviceIds = {};

  /// Peers whose probe failed most recently. A single miss does not clear the
  /// dot: a ping can lose a race against a tunnel that is still traversing NAT,
  /// or fire while the network is moving — and a green dot that flickers gray
  /// every ten seconds is worse than one that is a tick stale. Two misses in a
  /// row mean it.
  final Set<String> _probeMisses = {};

  /// The last successful tailcat path measurement per peer, in memory only. It
  /// is the card's path chip (`Direct · 12 ms` / `Relay nyc · 48 ms`) and it is
  /// deliberately never written to the record: the path is a live fact about the
  /// tunnel, not a property of the pairing.
  ///
  /// An entry outlives a failed probe by [kSyncPathReadingTtl] and no longer:
  /// [peerPath] keeps it through a miss and drops it once it is old.
  final Map<String, SyncPeerPath> _peerPaths = {};

  /// Peers a session has answered for. The dot prefers "a session talked to
  /// it" over "a ping answered", because that is the stronger statement — and
  /// the panel's tooltip says which one it is reporting.
  final Set<String> _sessionEvidence = {};

  Timer? _presenceTimer;
  final _probes = <String, _PeerProbe>{};
  final _pathProbes = <String, Future<void>>{};
  int _peerRead = 0;

  /// Successful automatic-round arrivals, for the app-level announcer. The
  /// provider emits; the announcer decides what a toast looks like. Broadcast,
  /// because several listeners may exist.
  final StreamController<SyncArrival> _arrivals =
      StreamController<SyncArrival>.broadcast();

  Stream<SyncArrival> get autoSyncArrivals => _arrivals.stream;

  /// How many sync panels are *visible* (the mobile page and the desktop pane
  /// render the same body). While one is, the user is looking at the cards,
  /// which say everything a toast would; arrivals are not announced.
  int _panelViewers = 0;

  /// The panel's workspace rows, or null before this device has read them.
  ///
  /// Null and empty mean different things: null is "nothing has been walked
  /// yet" (the section stays out of the panel rather than showing a row it
  /// cannot fill), while an empty list is "this device has no managed
  /// workspaces" — the same fact, once known.
  List<SyncWorkspaceSummary>? workspaceSummaries;

  bool _workspaceRefreshRunning = false;

  /// This device's stable identity (peer records, checkpoints and the merge
  /// tie-break key on it) and the name peers see. Available as soon as setup has
  /// read it, before the listener runs, because the panel's own row and the
  /// pairing QR need it.
  String? get deviceId => _identity?.deviceId;
  String? get deviceName => _identity?.name;

  /// The tailcat address peers dial while the listener runs, or null. A secret:
  /// only the pairing dialogs show it, never a panel and never a log.
  String? get remoteAddress => _service?.address;

  /// The engine this provider drives, for tests that have to observe what was
  /// pushed *into* it. Null while the listener is down.
  @visibleForTesting
  SyncEngine? get engine => _engine;

  bool get isPairingOpen => _engine?.isPairingOpen ?? false;
  String? get pairingPin => _engine?.pairingPin;
  DateTime? get pairingExpiresAt => _engine?.pairingExpiresAt;

  /// Starts sync. Idempotent; safe to call repeatedly.
  ///
  /// The **first** call is the launch path: it resolves the sync directory, the
  /// identity and the tailcat service, then starts the listener only if the
  /// device already has tailcat keys. A device that has never paired stays idle
  /// — minting keys and joining the relay network just because the app opened is
  /// not something a user who has not opted into sync should pay for.
  ///
  /// Every **later** call is the repair/ensure path and brings the listener up
  /// even on a first-time device: the pairing dialogs await `start()` and then
  /// need a live listener (a PIN window and an address to show in the QR), and a
  /// resume or a panel opening calls it to repair a listener that is down.
  Future<void> start() async {
    if (kIsWeb || _disposed || _resetInFlight) return;
    final isLaunchStart = !_launchStartSeen;
    _launchStartSeen = true;
    if (!_initialized) {
      final pending = _setupFuture ?? _beginSetup();
      // Publishing the setup future *before* `_setup` runs is what makes a
      // reentrant caller safe: `_setup` notifies its listeners before its first
      // `await`, and one of those listeners may call `start()` from inside that
      // notification. It must join this setup, not resolve the directory and
      // mint a second service of its own.
      await pending;
      if (_disposed || !_initialized) return;
      // Only the launch call may leave a never-paired device idle; a later
      // caller (or the retry of a failed launch) is the opt-in and mints the
      // keys if the device has none.
      if (isLaunchStart && !await _hasIdentity()) return;
      await _listenNow();
      return;
    }
    await _listenNow();
  }

  /// Starts the one setup this provider ever runs, and publishes its future
  /// before the body's first notification so a reentrant [start] joins it.
  Future<void> _beginSetup() {
    final completer = Completer<void>();
    final published = completer.future;
    _setupFuture = published;
    unawaited(() async {
      try {
        await _setup();
      } catch (_) {
        // [_setup] reports its failure through [startError]; joined callers
        // read it from there instead of seeing an unhandled async error.
      } finally {
        if (identical(_setupFuture, published)) _setupFuture = null;
        if (!completer.isCompleted) completer.complete();
      }
    }());
    return published;
  }

  /// Starts the listener when it is down and nothing is already trying.
  ///
  /// The app is usable whether or not the listener is up, so this is a no-op in
  /// the normal case and the repair path otherwise: a tray restore and a panel
  /// opening are the two moments the user would otherwise see "listener not
  /// running" with no way back short of restarting the app (#1036). Unlike the
  /// resume path, this *does* start a listener on a device that has never
  /// paired: the panel is where the pairing QR is opened, and it is the user's
  /// opt-in.
  Future<void> ensureListening() async {
    if (kIsWeb || _disposed || _resetInFlight) return;
    if (!_initialized) {
      await start();
      if (_disposed || !_initialized || started) return;
    }
    await _listenNow();
  }

  Future<void> _setup() async {
    final generation = _generation;
    starting = true;
    startError = null;
    _notify();
    try {
      final directory = await _syncDirectory();
      if (_disposed || generation != _generation) return;
      // The name a peer will show for this device is copied when the two pair,
      // so the identity has to be created with the real one: the hostname is
      // `localhost` on Android, and there is no later moment that fixes it.
      final fallbackName = await suggestSyncDeviceName();
      if (_disposed || generation != _generation) return;
      _identity ??= await SyncDeviceIdentity.loadOrCreate(
        directory,
        fallbackName: fallbackName,
      );
      if (_disposed || generation != _generation) return;
      final store = await _ensureStore(directory: directory);
      await store.ensureDirectories();
      if (_disposed || generation != _generation) return;
      _workspaceContent ??= SyncFilePlane(
        source: WorkspaceFileRootSource(
          businessRepository: _businessRepository,
          store: store,
          rootOf: AppDirectories.workspaceFilesDir,
        ),
        store: store,
        recycle: _recycle,
      );
      // A conversation's outputs ride the same plane (#1160). The roots are its
      // file sessions — the conversation itself, or a subagent's parent — and
      // every one is resolved through a *local* conversation: a root id off the
      // wire never becomes a path on its own.
      _sessionOutputsContent ??= SyncFilePlane(
        source: SessionOutputFileRootSource(
          owners: _repository.syncFileSessionOwners,
          owns: _repository.syncOwnsFileSession,
          sessionsRoot: AppDirectories.getSessionsDirectory,
          sessionRoot: AppDirectories.sessionDir,
        ),
        store: store,
        recycle: _recycle,
      );
      // An installed plugin's folder rides the same plane (protocol 16). The
      // roots are the plugin rows — a row that arrived from a peer *is* an
      // install, even before any of its files have landed — and a plugin held
      // local-only has no root at all, so its folder never leaves this device.
      _pluginFolders ??= PluginFolderRootSource(
        businessRepository: _businessRepository,
        store: store,
        rootOf: AppDirectories.pluginDir,
      );
      _pluginFolderContent ??= SyncFilePlane(
        source: _pluginFolders!,
        store: store,
        // A plugin file loses its previous version to a plain replace: the
        // bin's plugin entry is a whole folder with a folder's restore path, so
        // there is nothing a single file could be put back into.
        recycle: null,
      );
      _service = _serviceFactory(directory);
      _initialized = true;
    } catch (error) {
      if (!_disposed && generation == _generation) {
        startError = _scrubError(error);
      }
    } finally {
      if (generation == _generation) {
        starting = false;
        _notify();
      }
    }
  }

  /// Whether this device has ever started tailcat (its fixed key file exists).
  /// A failure to read it is a start error, not a silent "no keys": the retry
  /// path then tries again rather than pretending the device is unpaired.
  Future<bool> _hasIdentity() async {
    final service = _service;
    if (service == null) return false;
    try {
      return await service.hasIdentity();
    } catch (error) {
      if (!_disposed) {
        startError = _scrubError(error);
        _notify();
      }
      return false;
    }
  }

  Future<void> _listenNow() {
    if (_resetInFlight) return Future<void>.value();
    final pending = _listenFuture;
    if (pending != null) return pending;
    // Published before `_listen` runs, for the same reason `_beginSetup` is:
    // `_listen` notifies first and only then awaits, and a listener that reacts
    // by asking for a start again must join this attempt rather than open a
    // second engine on the same socket.
    final completer = Completer<void>();
    final published = completer.future;
    _listenFuture = published;
    unawaited(() async {
      try {
        await _listen();
      } catch (_) {
        // [_listen] reports its failure through [startError]; a listener's
        // fire-and-forget request must not surface as an unhandled error.
      } finally {
        if (identical(_listenFuture, published)) _listenFuture = null;
        if (!completer.isCompleted) completer.complete();
      }
    }());
    return published;
  }

  Future<void> _listen() async {
    if (_disposed || started) return;
    final service = _service;
    if (service == null) return;
    final generation = _generation;
    starting = true;
    startError = null;
    _notify();
    SyncEngine? engine;
    try {
      // The service owns the tunnel: its start opens the server socket the
      // engine serves on, and its transport is what the engine dials peers
      // through. Nothing above this line knows tailcat exists.
      await service.start();
      if (!_stillCurrent(generation)) {
        await _abandonStartedService(service);
        return;
      }
      if (!service.isRunning) {
        throw StateError(
          service.startError ?? 'the tailcat listener did not start',
        );
      }
      final listener = await service.listen();
      if (!_stillCurrent(generation)) {
        await _abandonStartedService(service);
        return;
      }
      engine = await _buildEngine(service);
      if (!_stillCurrent(generation)) {
        await engine.stop();
        await _abandonStartedService(service);
        return;
      }
      await engine.start(listener);
      if (!_stillCurrent(generation)) {
        await engine.stop();
        await _abandonStartedService(service);
        return;
      }
      // The pairing request advertises this address so the responder can dial
      // back; the engine hands it to the client for every `/pair` it sends.
      engine.localAddress = service.address;
      _engine = engine;
      final store = _store;
      peers = store == null
          ? const <SyncPeerRecord>[]
          : await store.listPeers();
      if (!_stillCurrent(generation)) {
        // The attempt lost its listener between assigning the engine and
        // reading peers; the engine has not been marked started, so it has to
        // be stopped here. The service is left to whoever bumped the
        // generation (a stop already stopped it; a reset owns its cycle).
        if (identical(_engine, engine)) _engine = null;
        await engine.stop();
        return;
      }
      started = true;
      startError = null;
      _notify();
      _onListenerStarted();
    } catch (error) {
      if (!_stillCurrent(generation)) {
        // The attempt was abandoned mid-flight; whatever it had built must not
        // outlive it.
        final built = engine;
        if (built != null) {
          try {
            await built.stop();
          } catch (_) {
            // Best effort: the attempt is already being discarded.
          }
        }
        return;
      }
      // The service reports a scrubbed reason (a native exception may echo a
      // key); the raw error would only add its type twice.
      startError = service.startError ?? _scrubError(error);
      started = false;
      _engine = null;
      final built = engine;
      if (built != null) {
        try {
          await built.stop();
        } catch (_) {
          // Best effort: the start already failed and is being rolled back;
          // the caller reads [startError], not this throw.
        }
      }
      try {
        await service.stop();
      } catch (_) {
        // Same rollback.
      }
      _notify();
    } finally {
      if (generation == _generation) {
        starting = false;
        _notify();
      }
    }
  }

  bool _stillCurrent(int generation) => !_disposed && generation == _generation;

  /// Stops a service this attempt started when the attempt was abandoned.
  ///
  /// Skipped while [resetKeys] runs: the reset owns the service's stop/start
  /// cycle, and stopping it from here would race the rotation it is performing.
  Future<void> _abandonStartedService(SyncListenerService service) async {
    if (_resetInFlight) return;
    try {
      await service.stop();
    } catch (_) {
      // Best effort: the abandoned attempt has nobody left to report to.
    }
  }

  /// One engine per listening epoch. The engine holds the service's transport
  /// instance, and a stopped service closes it and a restarted one creates a new
  /// one — so an engine never outlives the listener it was built for.
  Future<SyncEngine> _buildEngine(SyncListenerService service) async {
    final identity = _identity;
    final store = _store;
    final workspaceContent = _workspaceContent;
    final sessionOutputs = _sessionOutputsContent;
    final pluginFolders = _pluginFolderContent;
    if (identity == null || store == null || workspaceContent == null) {
      throw StateError('sync is not set up');
    }
    return SyncEngine(
      identity: identity,
      store: store,
      dataPlane: await _dataPlaneFor(
        store: store,
        workspaceContent: workspaceContent,
        sessionOutputs: sessionOutputs,
        pluginFolders: pluginFolders,
      ),
      transport: service.transport,
      // Session records: the log viewer's sync tab reads what this writes. Every
      // session contributes a `started` and an `ended` line; a session with only
      // the first is the trace of a process that died (ADR-0023).
      sessionLog: SyncSessionFileLogger(),
      onStateChanged: _onEngineStateChanged,
      // A beat can mark a peer online (see [_onEngineProgressChanged]); a beat
      // cannot have changed a peer record, and the blob pull fires one per file.
      onProgressChanged: _onEngineProgressChanged,
      // The answered half of a session is a session this device never started,
      // so its arrival reaches the user only if the engine hands it over (see
      // [_onEngineResponderSession]).
      onResponderSession: _onEngineResponderSession,
    );
  }

  /// The engine's data plane: the stores, the kind-holding callbacks, and the
  /// two content planes whose roots only the app knows.
  Future<SyncDataPlane> _dataPlaneFor({
    required SyncStore store,
    required SyncFilePlane workspaceContent,
    required SyncFilePlane? sessionOutputs,
    required SyncFilePlane? pluginFolders,
  }) async {
    final recycle = _recycle;
    return SyncDataPlane(
      repository: _repository,
      chatService: _chatService,
      businessRepository: _businessRepository,
      businessPreferences: _businessPreferences,
      reloader: _reloader,
      // Skill bodies ride sync as directory blobs (slice 3); the root is the
      // same one the skills service installs into. A body a peer's version
      // replaces is handed to the same bin the deletion paths use, so a swap is
      // undoable like any other loss (ADR-0016).
      skillDirectories: SkillDirectorySync(
        await AppDirectories.getSkillsDirectory(),
        preserveBody: (skillId, displaced) async {
          if (recycle == null) return false;
          final entry = await recycle.stageSkillBody(
            skillId: skillId,
            source: displaced,
            origin: RecycleOrigin.remote,
            reason: RecycleReason.overwritten,
          );
          return entry != null;
        },
      ),
      // Plugin folders, for the row-side delete path: a peer's uninstall removes
      // the code, so the row and the folder have to resolve through one source.
      pluginFolders: _pluginFolders,
      // Every file root this build has a plane for: the managed workspace
      // folders (slice 18), each conversation's outputs (#1160) and every
      // installed plugin's folder (protocol 16). The root resolvers are the same
      // ones the workspace provider and the chat links use, so a file that lands
      // here is one the app can open.
      filePlanes: {
        SyncFileRootKind.workspace: workspaceContent,
        if (sessionOutputs != null)
          SyncFileRootKind.sessionOutputs: sessionOutputs,
        if (pluginFolders != null) SyncFileRootKind.pluginFolder: pluginFolders,
      },
      // A skill record a peer deletes takes its body into the bin with it.
      recycle: recycle,
    );
  }

  /// Everything a listener that just came up owes the app: lifecycle hooks, the
  /// presence tick, and the launch round.
  void _onListenerStarted() {
    if (!_observingLifecycle) {
      _observingLifecycle = true;
      WidgetsBinding.instance.addObserver(this);
    }
    if (!_shutdownRegistered) {
      _shutdownRegistered = true;
      AppShutdown.register(stop);
    }
    // The app is visible while it starts, so the dots start refreshing now; a
    // lifecycle `resumed` would otherwise not fire until a refocus.
    _startPresenceTimer();
    if (_panelViewers > 0) unawaited(refreshWorkspaceContent());
    // Foreground rounds: one right after start ("opened the app" is the pickup
    // journey), then one per resume, throttled by [autoSyncInterval].
    unawaited(autoSyncRound());
    unawaited(refreshPresence());
  }

  /// Stops the listener. Idempotent; the provider stays startable afterwards.
  ///
  /// Registered with [AppShutdown], not the exit-flush registry: this is
  /// process teardown, and an exit *request* is not proof that the process is
  /// going away — a close that only hides to the tray asks the same question. The
  /// generation bump makes any start still in flight abandon what it opened.
  Future<void> stop() async {
    _generation++;
    _stopPresenceTimer();
    _cancelBusyRetries();
    final engine = _engine;
    final service = _service;
    _engine = null;
    _service = null;
    _initialized = false;
    started = false;
    starting = false;
    startError = null;
    _notify();
    await engine?.stop();
    await service?.stop();
    final listening = _listenFuture;
    if (listening != null) {
      try {
        await listening;
      } catch (_) {
        // [stop] waits for an in-flight listen so nothing starts behind it; a
        // failure there is already on [startError].
      }
    }
    _notify();
  }

  /// Repairs a listener that is down, but only for a device that has tailcat
  /// keys: a resume must not mint keys on a device that never opted into sync
  /// (that is what opening the panel and the pairing dialog are for).
  Future<void> _repairListener() async {
    if (_disposed || started) return;
    if (!_initialized) {
      await start();
      return;
    }
    if (!await _hasIdentity()) return;
    await _listenNow();
  }

  /// Re-reads the peer records the panels draw their cards from.
  ///
  /// This is a refresh, not a job: the engine's state callback fires it on
  /// session progress beats (in either role), a finished round refreshes it in
  /// passing, and the pairing and unpair paths call it too. A store that cannot
  /// be read at this moment — the directory was replaced, a volume is gone, a
  /// test tore its tree down — therefore must keep the cards showing the list
  /// they already have: an empty list is the *claim* that this device has no
  /// peers, which is a different answer from "I could not read them". It must
  /// also still notify, and end there: an unawaited refresh that throws is an
  /// unhandled async error, reported against whatever test happens to be
  /// running when it lands.
  ///
  /// One choke point on purpose: every refresh goes through here, so the
  /// engine callback, the panel and the pairing dialogs all get the same
  /// treatment rather than each carrying its own catch.
  Future<void> refreshPeers() async {
    final store = _store;
    if (store == null) return;
    try {
      final read = ++_peerRead;
      final generation = _generation;
      final records = await store.listPeers();
      if (!_stillCurrent(generation) || read != _peerRead) return;
      for (final old in peers) {
        if (!records.any((next) => _samePairing(old, next))) {
          _forgetPresence(old.deviceId);
        }
      }
      peers = records;
    } on IOException catch (error) {
      debugPrint('sync: reading the peer list failed: $error');
    }
    _notify();
  }

  // ---- pairing ----

  /// Opens the one-shot pairing window and returns the PIN to show. Null when
  /// the listener is not up: the QR carries the device's tailcat address, which
  /// exists only while the service runs.
  String? openPairing() {
    final engine = _engine;
    if (engine == null) return null;
    return engine.openPairing();
  }

  void cancelPairing() {
    _engine?.cancelPairing();
  }

  /// Pairs with the device at [address] showing [pin].
  ///
  /// The address is the peer's whole reachability (a capability, not a guess),
  /// so pairing is one dial: there is no candidate walk to run and no LAN
  /// prober to try. [expectedDeviceId] is the scanned QR's device identity; the
  /// pair answer must name the same device, which is what keeps a scanned code
  /// bound to one device.
  Future<SyncPairOutcome> pairWithAddress({
    required String address,
    required String pin,
    String? expectedDeviceId,
  }) async {
    final normalized = normalizeTailcatAddress(address);
    if (!looksLikeTailcatAddress(normalized)) {
      return const SyncPairOutcome.failure('invalid_remote_address');
    }
    // The pairing request advertises this device's own address so the responder
    // can dial back for the pull half of a session; a listener that is not up
    // cannot pair. This is also the first-pairing path on a fresh device: it
    // mints the keys and starts the tunnel.
    await ensureListening();
    final engine = _engine;
    if (engine == null) {
      return SyncPairOutcome.failure('remote_unavailable', startError);
    }
    try {
      final record = await engine.pairWithAddress(
        address: normalized,
        pin: pin,
        expectedDeviceId: expectedDeviceId,
      );
      await refreshPeers();
      // The first sync starts here, not at the next resume: the joiner is the
      // device in hand right now, its app is in the foreground, and the peer
      // that just showed its QR is still running. See [_kickInitialSync].
      _kickInitialSync(record);
      return SyncPairOutcome.success(
        peerName: record.displayName,
        peerDeviceId: record.deviceId,
      );
    } on SyncClientException catch (error) {
      return mapPairError(error);
    } on TimeoutException catch (error) {
      return SyncPairOutcome.failure('unreachable', _scrubError(error));
    } on IOException catch (error) {
      return SyncPairOutcome.failure('unreachable', _scrubError(error));
    } catch (error) {
      // The dialog renders this detail, so a type name is all it may carry: a
      // raw exception can name the peer's tailcat address.
      return SyncPairOutcome.failure('unknown', error.runtimeType.toString());
    }
  }

  /// Pairs from a scanned QR payload. The scanned deviceId is the pin: the
  /// address answered as a different device ends the attempt as a mismatch
  /// rather than being retried.
  Future<SyncPairQrOutcome> pairWithQr(TailcatPairQrPayload payload) async {
    final wasKnownPeer = peers.any((peer) => peer.deviceId == payload.deviceId);
    final outcome = await pairWithAddress(
      address: payload.address,
      pin: payload.pin,
      expectedDeviceId: payload.deviceId,
    );
    return SyncPairQrOutcome(outcome, wasKnownPeer);
  }

  /// The first sync after a pairing, fired without waiting: pairing just proved
  /// the peer is reachable, which is the window a first full transfer needs, and
  /// the caller is a dialog that has to close. Failures report themselves on the
  /// peer's card.
  void _kickInitialSync(SyncPeerRecord peer) {
    // The session itself proves reachability. Avoid opening a second
    // connection for a heartbeat that the first progress frame would retire.
    // Fire-and-forget, and it reports its own failures on the card. An
    // exception escaping here would surface as an unhandled async error
    // attributed to whatever ran next.
    unawaited(syncNow(peer.deviceId).catchError((Object _) => null));
  }

  /// The pairing form's failure table: a wire refusal code to the outcome the
  /// form renders.
  ///
  /// Public so a test can drive it: every code here is produced by a *listener*
  /// this device does not own, and one of them (`pair_busy`) is the listener
  /// saying "I answered, and I am full" — reporting that as `unreachable` sends
  /// the user to check an address that just worked.
  static SyncPairOutcome mapPairError(SyncClientException error) {
    switch (error.message) {
      case 'invalid_pin':
        return SyncPairOutcome.failure(
          'invalid_pin',
          error.statusCode?.toString(),
        );
      case 'pair_busy':
        // The peer's pairing lane was full: it answered, and it is busy. The
        // request is worth retrying, and nothing about the address is wrong.
        return const SyncPairOutcome.failure('busy');
      case 'pair_listener_unavailable':
        // This device's own listener is not up, so the request could not
        // advertise an address for the responder to dial back. The dialog says
        // "listener unavailable" rather than blaming the peer.
        return const SyncPairOutcome.failure('remote_unavailable');
      case 'pair_identity_mismatch':
        // The address answered as a different device than the scanned code
        // named. That is not a retry, and the trimmed vocabulary has no
        // dedicated line for it: the generic line carries the code as detail.
        return const SyncPairOutcome.failure(
          'unknown',
          'pair_identity_mismatch',
        );
      default:
        return SyncPairOutcome.failure(
          'unreachable',
          '${error.message}${error.statusCode == null ? '' : ' (${error.statusCode})'}',
        );
    }
  }

  // ---- peers ----

  /// Renames a peer *on this device*. The override rides the record as
  /// `customName` and survives re-pairing; an empty answer keeps the current
  /// name rather than blanking the card.
  Future<void> renamePeer(String deviceId, String name) async {
    final store = _store;
    final trimmed = name.trim();
    if (store == null) return;
    // Merged into the record on disk, not written onto the copy this list holds:
    // a session may have written its own outcome to that record since, and a
    // whole-record write from an older copy would erase it (see `mutatePeer`).
    await store.mutatePeer(deviceId, (peer) {
      if (trimmed.isEmpty) return false;
      peer.customName = trimmed;
      return true;
    });
    await refreshPeers();
  }

  /// Removes this device's pairing with [deviceId].
  ///
  /// The record is deleted even when the listener is down: a pairing is local
  /// state, and an unpair the user asked for must not be answered with "nothing
  /// happened" because tailcat happens not to be running. With a live engine
  /// the peer is also told (best effort), and its address is never dialed
  /// again.
  Future<void> unpair(String deviceId) async {
    final engine = _engine;
    if (engine != null) {
      await engine.unpair(deviceId);
    } else {
      await _store?.deletePeer(deviceId);
    }
    _forgetPresence(deviceId);
    await refreshPeers();
    _notify();
  }

  /// Forgets every pairing after the address changed. A record whose address
  /// names the old keys can never be reached again, so it must not sit on the
  /// panel looking paired; its checkpoint goes with it.
  Future<void> _deleteAllPeers(SyncStore store) async {
    for (final peer in await store.listPeers()) {
      await store.deletePeer(peer.deviceId);
    }
    onlineDeviceIds.clear();
    _probeMisses.clear();
    _sessionEvidence.clear();
    _peerPaths.clear();
    lastReport = null;
    peers = await store.listPeers();
  }

  /// Replaces this device's tailcat keys; its address changes.
  ///
  /// This is the documented revocation path, so it is also an unpair of every
  /// device: every peer record holds an address that names the old keys, and a
  /// record this device cannot reach must not sit on the panel looking paired.
  /// The reset fails loudly rather than pretending — a key file that cannot be
  /// rotated, or a listener that does not come back, leaves the old capability
  /// live and is reported as a failure, not as a success with a stale listener
  /// still answering.
  ///
  /// The engine is rebuilt after the reset because the service creates a new
  /// transport: an engine holds the old (closed) one.
  Future<void> resetKeys() async {
    final service = _service;
    final store = _store;
    if (kIsWeb || _disposed || service == null || store == null) {
      startError = 'sync is not running';
      _notify();
      throw StateError(startError!);
    }
    final generation = ++_generation;
    _resetInFlight = true;
    _stopPresenceTimer();
    _cancelBusyRetries();
    starting = true;
    startError = null;
    final engine = _engine;
    _engine = null;
    started = false;
    _notify();
    try {
      await engine?.stop();
      // A listener that is already starting shares the service's one start
      // future. Let it settle before rotating: asking the service to reset
      // while that attempt is in flight makes the new start join the old one,
      // which then returns without an address after the key file is gone.
      final listening = _listenFuture;
      if (listening != null) {
        try {
          await listening;
        } catch (_) {
          // The reset owns the service cycle now; a failed in-flight listen is
          // already on startError and must not skip the rotation.
        }
      }
      // Stops the service, deletes the key file and starts it again with a new
      // address. It reports its own scrubbed reason.
      await service.resetKeys();
      if (_disposed || generation != _generation) {
        // A stop/dispose during the rotation owns the service now; a listener
        // this reset brought up must not be left behind.
        await service.stop();
        return;
      }
      if (!service.isRunning) {
        throw StateError(
          service.startError ?? 'the tailcat listener did not start',
        );
      }
      // Every pairing named the old address; none of them can reach this device
      // any more, so the reset is also the unpair of every device. The records
      // are deleted *before* the engine starts: `SyncServer.start` re-reads the
      // peer secrets into memory, and a deletion after it would leave the old
      // pairings authenticating against a listener that no longer matches them.
      await _deleteAllPeers(store);
      final rebuilt = await _buildEngine(service);
      final listener = await service.listen();
      await rebuilt.start(listener);
      if (_disposed || generation != _generation) {
        await rebuilt.stop();
        return;
      }
      rebuilt.localAddress = service.address;
      _engine = rebuilt;
      started = true;
      startError = null;
      _notify();
      // The reset replaced the listening epoch, so everything a listener owes
      // the app is owed again: the lifecycle hooks were possibly never
      // registered (a reset can repair a device whose first start failed), and
      // the auto round now finds no peers left to run against.
      _onListenerStarted();
    } catch (error) {
      if (generation == _generation && !_disposed) {
        if (service.isRunning) {
          // The rotation got as far as a live listener, so the old records are
          // dead even though the engine rebuild failed. Finishing the unpair
          // keeps the panel honest; a cleanup failure must not replace the
          // error being reported.
          try {
            await _deleteAllPeers(store);
          } catch (_) {}
        }
        started = false;
        startError = service.startError ?? _scrubError(error);
        _notify();
      }
      rethrow;
    } finally {
      if (generation == _generation) {
        starting = false;
        _notify();
      }
      _resetInFlight = false;
    }
  }

  /// Runs one session with [deviceId].
  ///
  /// [automatic] marks a session this device started on its own (a foreground
  /// round) rather than one the user pressed for: a manual press already gets
  /// its snackbar from the card, and its user is on the panel — so only an
  /// automatic session that *brought data here* is announced on
  /// [autoSyncArrivals], and only while no panel is visible to show the same
  /// news on its card.
  Future<SyncSessionReport?> syncNow(
    String deviceId, {
    bool automatic = false,
    bool retryAttempt = false,
  }) async {
    if (_disposed || busyDeviceIds.contains(deviceId)) return null;
    if (_engine == null) {
      // The listener may be down (a failed launch start, a service that stopped
      // itself): a manual round is the user asking, so repair before giving up.
      await ensureListening();
      if (_disposed || _engine == null) return null;
    }
    final engine = _engine;
    if (engine == null) return null;
    final peer = peers.where((p) => p.deviceId == deviceId).firstOrNull;
    if (peer == null) return null;
    // No busy mark is written here: the engine publishes the round's first
    // beat (`preparing`) synchronously inside `syncWithPeer`, and
    // [busyDeviceIds] reads that map. A round that never reaches the engine has
    // proved nothing, and a mark this provider wrote would be one more thing to
    // clear in a `finally`.
    // No online mark here either: a round that has merely started has proved
    // nothing — trying to reach a peer is not reaching it, and an automatic
    // round against a sleeping peer used to paint the dot green for exactly
    // the seconds its dial spent failing. The dot follows evidence: the beat
    // past the dial ([_onEngineProgressChanged]) or the session's verdict
    // ([_recordSessionVerdict]).
    _notify();
    try {
      final measured = peerPath(peer.deviceId);
      // A cold path can be measured while the local manifest is built.
      // Only hello establishes reachability for this round.
      if (measured == null) unawaited(_measurePath(engine, peer));
      final report = await engine.syncWithPeer(
        peer,
        path: measured == null
            ? null
            : SyncLoggedPath(
                direct: measured.isDirect,
                relayRegion: measured.relayRegion,
                latencyMs: measured.latencyMs,
              ),
      );
      if (engine != _engine || !peers.any((p) => _samePairing(p, peer))) {
        return null;
      }
      lastReport = report;
      _recordSessionVerdict(deviceId, report);
      // One retry for the two refusals that mean "this pair tried at the same
      // moment" — from *every* caller: the manual button and the post-pairing
      // kick used to get none, so the five-second retry the ADR promises was only
      // ever true of an automatic round. Neither arms another, which is what
      // keeps a pair that keeps colliding from becoming a tight loop.
      //
      // `superseded` is the crossing case: each side's hello landed while its own
      // dial was unanswered, so each yielded and answered, and neither client is
      // left to drive either session — the pair then refuses its own dials until
      // the yielded sessions expire. Nothing here retries *sooner* than that
      // (the base delay is longer than the yielded window); the retry exists so
      // the pair recovers by itself instead of waiting for the next automatic
      // trigger a minute later, and it is salted per attempt so two devices whose
      // rounds keep landing in the same instant drift apart instead of crossing
      // again by construction.
      switch (report.refusal) {
        case SyncRefusalReason.busy:
        case SyncRefusalReason.superseded:
          if (!retryAttempt) {
            _scheduleBusyRetry(
              deviceId,
              decorrelate: report.refusal == SyncRefusalReason.superseded,
            );
          }
        case _:
          break;
      }
      if (automatic &&
          report.success &&
          _panelViewers == 0 &&
          syncBroughtDataHere(report)) {
        _announce(SyncArrival(peer.displayName, report));
      }
      return report;
    } finally {
      // The engine removed its progress entry in its own `finally`, which is
      // what clears [busyDeviceIds]; this provider keeps no second copy.
      await refreshPeers();
      unawaited(refreshPresence());
      // A session is the one thing that changes a workspace's file count
      // without the file manager being involved.
      unawaited(refreshWorkspaceContent());
    }
  }

  /// Stops the session this device has with [deviceId], in either role.
  ///
  /// The engine owns both halves of the meaning (see `SyncEngine.cancelSession`):
  /// an initiating round stops at its nearest await and keeps what the peer
  /// acknowledged; an answered session is marked cancelling, its in-flight beat
  /// finishes, and the peer is told `sync_session_cancelled` so it reports a
  /// cancellation rather than a failure. The provider only forwards — whether to
  /// draw the control is the card/entry's job, and it reads that from
  /// [busyDeviceIds] and [progressFor].
  Future<bool> cancelSync(String deviceId) async =>
      await _engine?.cancelSession(deviceId) ?? false;

  /// The sidebar entry's action: one round over every paired peer, now.
  ///
  /// Not throttled and not quiet, because the user pressed it. Outcomes are not
  /// reported here — a failure lands on the peer's card, and the entry itself
  /// never shows a failure or cancellation (ADR-0023). The reports are returned
  /// for a caller that wants to raise one summary of its own.
  Future<List<SyncSessionReport>> syncAllNow() async {
    final reports = <SyncSessionReport>[];
    if (_disposed) return reports;
    for (final peer in List<SyncPeerRecord>.of(peers)) {
      if (busyDeviceIds.contains(peer.deviceId)) continue;
      try {
        final report = await syncNow(peer.deviceId);
        if (report != null) reports.add(report);
      } catch (_) {
        // syncNow records its own outcome; the round moves on to the next peer.
      }
    }
    return reports;
  }

  /// Files what a finished session proved about reaching [deviceId].
  ///
  /// A session is the strongest thing that can happen to a peer: it either
  /// exchanged bytes (an answer, refusals included) or found nothing that would
  /// talk. The ping probes too, so the two agree much more often — but a session
  /// also proves the *data plane* works, and it is the evidence a device that
  /// started nothing has ([_onEngineResponderSession]).
  void _recordSessionVerdict(String deviceId, SyncSessionReport report) {
    // Not an attempt at all: the peer's own session superseded this round, and
    // that session files its own evidence when it ends.
    if (report.refusal == SyncRefusalReason.superseded ||
        report.cancelled ||
        report.failure == SyncFailureReason.internal) {
      return;
    }
    final answered = switch (report.failure) {
      SyncFailureReason.unreachable || SyncFailureReason.timeout => false,
      SyncFailureReason.peerError || SyncFailureReason.internal || null => true,
    };
    _fileSessionVerdict(deviceId, answered: answered);
  }

  /// Files one session's verdict about reaching [deviceId] and republishes the
  /// dots. A session that got an answer marks the peer online; one that found
  /// silence clears the dot. Either way the *source* is recorded: the card says
  /// the last word came from a session, which is a different statement from a
  /// probe's answer even when both agree.
  void _fileSessionVerdict(String deviceId, {bool answered = true}) {
    _sessionEvidence.add(deviceId);
    if (answered) {
      onlineDeviceIds.add(deviceId);
      _probeMisses.remove(deviceId);
    } else {
      onlineDeviceIds.remove(deviceId);
    }
    _notify();
  }

  // ---- presence (the online dot and the tailcat path chip) ----

  /// Measures every reachable peer and republishes the online set and the path
  /// map.
  ///
  /// Two measurements per peer, because they answer two questions:
  ///
  /// * an authenticated `POST /sync/ping` over the tunnel — reachable *and*
  ///   still paired. This is the online dot. A `ping_busy` (503) is about the
  ///   peer's load, not about the peer, so it is forgiven; a 401 (`not_paired`)
  ///   is still an answer — the peer is there, it just does not recognise this
  ///   pairing any more.
  /// * the tunnel's own `discoPing` — direct or relayed, and the round trip.
  ///   This is the path chip, the tailcat-native replacement for the deleted
  ///   per-endpoint LAN latency figures.
  ///
  /// A peer mid-session is neither probed nor assumed: its session files the
  /// verdict, and until one side answers, "a round is running" is not evidence
  /// the peer is there.
  Future<void> refreshPresence() async {
    final engine = _engine;
    if (_disposed || !started || engine == null) return;
    engine.sweepSessions();
    final pending = <Future<void>>[];
    for (final peer in peers) {
      final id = peer.deviceId;
      if (busyDeviceIds.contains(id)) continue;
      final probe = _probes.putIfAbsent(id, _PeerProbe.new);
      // Join only the measurement that is already running. A slow relay
      // lookup must never suppress the next heartbeat, even for this peer.
      pending.add(probe.ping ??= _refreshPing(engine, peer, probe));
      pending.add(_measurePath(engine, peer));
    }
    _notify();
    await Future.wait(pending);
  }

  static bool _samePairing(SyncPeerRecord a, SyncPeerRecord b) =>
      a.deviceId == b.deviceId &&
      a.address == b.address &&
      a.secret == b.secret;

  void _forgetPresence(String id) {
    _probes.remove(id)?.close();
    _pathProbes.remove(id);
    onlineDeviceIds.remove(id);
    _probeMisses.remove(id);
    _sessionEvidence.remove(id);
    _peerPaths.remove(id);
    _busyRetryTimers.remove(id)?.cancel();
  }

  Future<void> _refreshPing(
    SyncEngine engine,
    SyncPeerRecord peer,
    _PeerProbe probe,
  ) async {
    final id = peer.deviceId;
    final verdict = await _pingPeer(engine, peer, probe);
    probe.ping = null;
    if (_probes[id] != probe || _engine != engine) return;
    if (verdict == _PingVerdict.answered || verdict == _PingVerdict.unpaired) {
      probe.paired = verdict == _PingVerdict.answered;
    }
    _filePing(id, verdict);
    _notify();
  }

  Future<void> _measurePath(SyncEngine engine, SyncPeerRecord peer) {
    final id = peer.deviceId;
    return _pathProbes.putIfAbsent(id, () {
      final measurement = _probePeerPath(engine, peer);
      late final Future<void> pending;
      pending = measurement.then((path) {
        if (_pathProbes[id] != pending) return;
        _pathProbes.remove(id);
        if (_engine != engine) return;
        if (path != null) _peerPaths[id] = path;
        _notify();
      });
      return pending;
    });
  }

  /// The authenticated ping. It is the only measurement that proves the pairing
  /// too: the request carries this device's per-peer secret, so an answer means
  /// "reachable and still paired".
  Future<_PingVerdict> _pingPeer(
    SyncEngine engine,
    SyncPeerRecord peer,
    _PeerProbe probe,
  ) async {
    try {
      final session = probe.client ??= engine.client.openSession(peer);
      await session.ping();
      return _PingVerdict.answered;
    } on SyncClientException catch (error) {
      switch (error.message) {
        case 'ping_busy':
          // The listener said "not now": its load, not the peer's reachability.
          return _PingVerdict.noVerdict;
        case 'not_paired':
          return _PingVerdict.unpaired;
        default:
          return _PingVerdict.miss;
      }
    } catch (_) {
      // A probe classifies a peer; it never aborts the round it belongs to.
      // A tunnel that could not be established is a miss, and the next tick
      // tries again.
      probe.close();
      return _PingVerdict.miss;
    }
  }

  /// The tunnel's own path measurement, or null when this tick could not
  /// measure it.
  ///
  /// A null is not a verdict: [peerPath] keeps the previous reading
  /// while it is younger than [kSyncPathReadingTtl], because one lost
  /// `discoPing` — a tunnel re-traversing NAT — is the same kind of event as one
  /// lost ping, which the dot forgives too.
  Future<SyncPeerPath?> _probePeerPath(
    SyncEngine engine,
    SyncPeerRecord peer,
  ) async {
    try {
      final path = await engine.transport.probePath(peer.address);
      return SyncPeerPath(
        isDirect: path.isDirect,
        latencyMs: path.latencyMs,
        relayRegion: path.relayRegion,
        measuredAt: _now(),
      );
    } catch (_) {
      return null;
    }
  }

  void _filePing(String deviceId, _PingVerdict verdict) {
    switch (verdict) {
      case _PingVerdict.unpaired:
      case _PingVerdict.answered:
        onlineDeviceIds.add(deviceId);
        _probeMisses.remove(deviceId);
        // An answered probe is fresh evidence of the *address*, not of a
        // session, so it replaces the session as the dot's stated source rather
        // than being outranked by it: the tooltip answers "what did we last
        // see?".
        _sessionEvidence.remove(deviceId);
      case _PingVerdict.noVerdict:
        // A listener said "not now" — nothing here may darken the dot.
        break;
      case _PingVerdict.miss:
        if (!_probeMisses.add(deviceId)) {
          // The second miss in a row: the peer is not answering. The session
          // that once proved it is not current evidence either, or the tooltip
          // would say "the last sync could not connect" about a connection that
          // did succeed, while the dot is grey.
          onlineDeviceIds.remove(deviceId);
          _sessionEvidence.remove(deviceId);
        }
    }
  }

  void _startPresenceTimer() {
    _presenceTimer?.cancel();
    _presenceTimer = Timer.periodic(presenceRefreshInterval, (_) {
      unawaited(refreshPresence());
    });
  }

  void _stopPresenceTimer() {
    _presenceTimer?.cancel();
    _presenceTimer = null;
    for (final probe in _probes.values) {
      probe.close();
    }
    _probes.clear();
    _pathProbes.clear();
    onlineDeviceIds.clear();
    _probeMisses.clear();
    _sessionEvidence.clear();
    _peerPaths.clear();
  }

  /// Live progress of the session this device has with [deviceId], in either
  /// role, or null when none is running. Read straight from the engine's map,
  /// which lives exactly as long as the session.
  SyncSessionProgress? progressFor(String deviceId) =>
      _engine?.sessionProgress[deviceId];

  /// Whether the card should draw the green dot.
  bool isPeerOnline(String deviceId) => onlineDeviceIds.contains(deviceId);

  /// The path the presence tick last measured for [deviceId], or null while no
  /// path probe has answered yet.
  SyncPeerPath? peerPath(String deviceId) {
    final path = _peerPaths[deviceId];
    if (path == null ||
        _now().difference(path.measuredAt) > kSyncPathReadingTtl) {
      return null;
    }
    return path;
  }

  /// Null until this pairing has an explicit answer. A busy listener or a
  /// missing packet cannot confirm or revoke the pairing.
  bool? pairingConfirmed(String deviceId) => _probes[deviceId]?.paired;

  bool checkingPresence(String deviceId) =>
      _probes[deviceId]?.ping != null &&
      !onlineDeviceIds.contains(deviceId) &&
      !_sessionEvidence.contains(deviceId) &&
      !_probeMisses.contains(deviceId);

  /// What the dot's answer is based on, so the card can say *why* — a gray dot
  /// beside nothing at all is a different statement from a gray dot the last
  /// session could not talk through.
  PresenceSource peerPresenceSource(String deviceId) {
    if (_sessionEvidence.contains(deviceId)) return PresenceSource.session;
    return onlineDeviceIds.contains(deviceId)
        ? PresenceSource.probe
        : PresenceSource.unknown;
  }

  // ---- workspace content (slice 18) ----

  /// Re-reads every managed workspace and re-counts its files, off the UI
  /// isolate.
  ///
  /// Called when the panel opens and after every session — the two moments the
  /// figures can have changed — rather than on a timer: a workspace folder
  /// holds as many files as the user's project does, and re-walking it on a
  /// tick would spend real IO to redraw a number nobody is looking at.
  Future<void> refreshWorkspaceContent() async {
    final content = _workspaceContent;
    if (content == null || _workspaceRefreshRunning) return;
    _workspaceRefreshRunning = true;
    try {
      final snapshots = await content.snapshots();
      workspaceSummaries = [
        for (final snapshot in snapshots)
          SyncWorkspaceSummary(
            id: snapshot.id,
            name: snapshot.name,
            fileCount: snapshot.index.files.length,
            totalBytes: snapshot.index.totalBytes,
            truncated: snapshot.index.truncated,
            unreadable: snapshot.index.hasReadError,
            issues: snapshot.index.issues,
            caseCollisionCount: snapshot.index.caseCollisionCount,
            readErrorCount: snapshot.index.readErrorCount,
            enabled: snapshot.enabled,
          ),
      ];
      _notify();
    } catch (error) {
      // A workspace whose folder cannot be read must not take the panel down
      // with it: the rows simply keep the figures they had.
      debugPrint('sync: reading workspace content failed: $error');
    } finally {
      _workspaceRefreshRunning = false;
    }
  }

  /// Flips the device-local switch that decides whether one workspace's *files*
  /// ride sync. The record itself always travels: a row this device stopped
  /// publishing would be read by the peer as a deletion.
  ///
  /// [WorkspaceContentSync.setEnabled] is the only writer of the disabled set:
  /// it also drops the advertisement a running session may still be holding for
  /// the workspace being switched off.
  Future<void> setWorkspaceContentEnabled(String id, bool enabled) async {
    final content = _workspaceContent;
    if (content == null) return;
    // The switch is reflected immediately and persisted in the background: the
    // row is what the user just acted on, and the walk below is what pays for
    // the fresh figures.
    final current = workspaceSummaries;
    if (current != null) {
      workspaceSummaries = [
        for (final summary in current)
          summary.id == id ? summary.copyWith(enabled: enabled) : summary,
      ];
      _notify();
    }
    await content.setEnabled(id, enabled);
    await refreshWorkspaceContent();
  }

  // ---- local-only rows ----

  /// The business keys this device holds without offering to peers.
  ///
  /// The file is the truth — a session reads it directly at its hello — and the
  /// forms read it through here because they and the session must share one
  /// [SyncStore].
  Future<Set<String>> readLocalOnlyKeys() async {
    final store = await _ensureStore();
    return store.readLocalOnlyKeys();
  }

  /// Marks one row as held on this device, or releases it. Returns whether the
  /// stored choice changed.
  ///
  /// The row's content is untouched either way: what changes is whether the
  /// pair may exchange it. A held row stops being offered, and the peer stops
  /// reading its absence as a deletion — the announcement on the hello
  /// (`SyncHello.localOnly`) is what carries that second half.
  Future<bool> setLocalOnly(String key, bool localOnly) async {
    if (key.isEmpty) return false;
    final store = await _ensureStore();
    return store.mutateLocalOnlyKeys(
      (keys) => localOnly ? keys.add(key) : keys.remove(key),
    );
  }

  // ---- automatic rounds (foreground) ----

  DateTime? _lastAutoSyncAt;
  bool _autoRoundRunning = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Desktop fires `resumed` on every window focus gain too; the global
    // throttle in [shouldAutoSyncNow] is what keeps that cheap.
    if (state == AppLifecycleState.resumed) {
      // A window that comes back is a window whose listener must be up: a tray
      // restore is the journey #1036 was reported from. Only a device that has
      // keys is repaired here — a first launch must not mint them.
      unawaited(_repairListener());
      if (started) _startPresenceTimer();
      unawaited(autoSyncRound());
      unawaited(refreshPresence());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      // No point probing for peers nobody is looking at; the next resume
      // re-probes immediately.
      _stopPresenceTimer();
    }
  }

  /// One quiet round over every paired peer: no snackbar, results land on the
  /// peer cards as their last report. Skipped entirely while a round is still
  /// running or the throttle window has not elapsed; the manual button is never
  /// throttled.
  ///
  /// A listener that is down does not wedge the round: it is repaired first, and
  /// only a repair that fails leaves the round unrun (the next trigger retries,
  /// and the panel shows the scrubbed reason in the meantime).
  Future<void> autoSyncRound() async {
    if (_disposed || peers.isEmpty || _autoRoundRunning) return;
    if (!shouldAutoSyncNow(DateTime.now(), _lastAutoSyncAt)) return;
    _autoRoundRunning = true;
    try {
      if (!started) {
        await _repairListener();
        if (_disposed || !started) return;
      }
      _lastAutoSyncAt = DateTime.now();
      for (final peer in List<SyncPeerRecord>.of(peers)) {
        if (busyDeviceIds.contains(peer.deviceId)) continue;
        try {
          await syncNow(peer.deviceId, automatic: true);
        } catch (_) {
          // A failed round already shows on the peer card; the round moves on.
        }
      }
    } finally {
      _autoRoundRunning = false;
    }
  }

  /// How long a `busy` (or `superseded`) refusal waits for its one retry.
  ///
  /// A busy refusal means the peer's own session with this device was already
  /// running — the common case when both devices are picked up at the same
  /// moment. The next automatic trigger is a minute away, so waiting for it left
  /// the user looking at "another session is in progress" long after the session
  /// ended; one short retry covers it, and only one, so a pair that keeps
  /// colliding does not become a tight loop.
  ///
  /// Longer than [SyncEngine.kYieldedSessionTtl] on purpose: the crossing case
  /// the retry exists for refuses this device's dial only while the session it
  /// yielded to is still held, so retrying before that window closes would earn
  /// the same `busy` and spend the pair's one retry on nothing.
  static const busyRetryDelay = Duration(seconds: 5);

  /// The extra, per-attempt delay's ceiling for a `superseded` retry.
  ///
  /// The device-id offset below is fixed for a device, so two devices whose
  /// rounds keep landing in the same instant would keep retrying in the same
  /// instant too — the phase-locked collision, where neither symmetry-breaking
  /// rule that reads *stable* facts (ids, topology) can help, because both sides
  /// read the same facts. A fresh random salt per attempt is what actually
  /// decorrelates them. It is deliberately not larger: this is a retry that has
  /// to feel immediate, not a backoff schedule.
  static const kSyncRetrySaltMs = 1200;

  final Random _retryJitter = Random();

  /// The delay before that retry, offset by *this* device's id and by an optional
  /// per-attempt salt (see [kSyncRetrySaltMs]).
  ///
  /// Two devices that collided must not retry in lockstep, or they collide
  /// again and the pair never makes progress. The offset is derived from this
  /// device's own id: both sides know both ids, so a *shared* function of the
  /// pair would hand them the same answer and change nothing. Pure apart from
  /// [saltMs], which the caller draws, so a test can pin it.
  static Duration busyRetryDelayFor(String myDeviceId, {int saltMs = 0}) =>
      busyRetryDelay +
      Duration(milliseconds: _retryOffsetMs(myDeviceId) + saltMs);

  /// FNV-1a over the id, folded into `[0, 1200)` ms. Deliberately not
  /// `String.hashCode`, whose value is only promised to be consistent within a
  /// single run; this one is the same on both devices and across launches.
  static int _retryOffsetMs(String deviceId) {
    var hash = 0x811c9dc5;
    for (final unit in deviceId.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash % 1200;
  }

  final Map<String, Timer> _busyRetryTimers = {};

  /// Whether a one-shot retry is currently pending for [deviceId] — the only
  /// observable the "one retry, and only one" rule has.
  @visibleForTesting
  bool hasPendingRetry(String deviceId) =>
      _busyRetryTimers.containsKey(deviceId);

  /// Arms that one retry. [decorrelate] adds this attempt's random salt, which
  /// only the crossing case needs: a device-id offset already separates two
  /// devices, but it is the same offset every time, so a pair whose rounds keep
  /// landing together would keep landing together.
  void _scheduleBusyRetry(String deviceId, {bool decorrelate = false}) {
    if (_busyRetryTimers.containsKey(deviceId)) return;
    final engine = _engine;
    if (engine == null) return;
    final saltMs = decorrelate ? _retryJitter.nextInt(kSyncRetrySaltMs) : 0;
    _busyRetryTimers[deviceId] = Timer(
      busyRetryDelayFor(engine.identity.deviceId, saltMs: saltMs),
      () {
        _busyRetryTimers.remove(deviceId);
        if (!started || busyDeviceIds.contains(deviceId)) return;
        unawaited(syncNow(deviceId, automatic: true, retryAttempt: true));
      },
    );
  }

  void _cancelBusyRetries() {
    for (final timer in _busyRetryTimers.values) {
      timer.cancel();
    }
    _busyRetryTimers.clear();
  }

  // ---- panel visibility ----

  /// Called by the panel body when it becomes visible and hidden again — not on
  /// mount: the desktop pane stays mounted in the home page's `IndexedStack`
  /// after the user leaves the settings tab. The counter (not a bool) is what
  /// keeps an odd dispose order from silencing a live panel.
  void panelOpened() {
    _panelViewers++;
    // A panel the user opened is the last place "listener not running" should be
    // readable: if the listener is down, start it rather than waiting for the
    // next resume. Scheduled, not called: the panel opens this from
    // `didChangeDependencies`, which is the build phase, and `start()` notifies
    // before its first `await` — notifying an ancestor provider from inside a
    // build is the one shape `markNeedsBuild` refuses. A microtask drains only
    // after the frame, so the start lands outside it (and unlike a post-frame
    // callback it does not need a frame, which the provider's own tests have no
    // way to produce).
    //
    // The user is looking at the cards, so the same microtask measures them —
    // as the repair's *successor*, not its companion: a probe fired against a
    // provider whose listener is still down measures nothing, and the panel then
    // shows grey cards with only the next tick to fix them.
    scheduleMicrotask(() async {
      await ensureListening();
      unawaited(refreshPresence());
    });
    // And the moment to count the workspaces: the walk is a stat scan whose
    // result is only ever read by this panel.
    unawaited(refreshWorkspaceContent());
  }

  void panelClosed() {
    if (_panelViewers > 0) _panelViewers--;
  }

  // ---- engine callbacks ----

  void _onEngineStateChanged() {
    // Peer records mutate as sessions finish on either side; refresh them so
    // the panels' cards reflect last-sync outcomes without manual reload.
    // The notify is immediate: engine state also covers the session *progress*
    // beats, which change far more often than the peer files.
    _notify();
    unawaited(refreshPeers());
  }

  /// A progress beat of a running session, in either role.
  ///
  /// The engine records an answer independently of phase. `exchanging` is published
  /// only once both hello manifests are in hand, and the answering side starts
  /// at `receiving` with the caller's plan — so it is online evidence of
  /// the strongest kind: bytes are flowing right now. This is what keeps a
  /// minutes-long first sync green while it runs, without extending that green
  /// to the dial itself (the seconds an automatic round spends failing against
  /// a sleeping peer). The session's own verdict settles the dot when it ends.
  void _onEngineProgressChanged() {
    final progress = _engine?.sessionProgress;
    if (progress != null) {
      for (final entry in progress.entries) {
        // A late heartbeat cannot override hello. Path readings are independent.
        _probes.remove(entry.key)?.close();
        if (!entry.value.peerAnswered) continue;
        onlineDeviceIds.add(entry.key);
        _sessionEvidence.add(entry.key);
        _probeMisses.remove(entry.key);
      }
    }
    _notify();
  }

  /// Publishes one arrival, unless this provider is already disposed — the same
  /// rule [_notify] follows, and for the same reason: a session can outlive the
  /// tree that started it, and the listener keeps answering after `dispose`
  /// closed this stream. `add` on a closed controller throws, and on the
  /// responder path that throw reaches the peer as a 500 *after* the data was
  /// applied — a failed round reported for a session that actually worked.
  void _announce(SyncArrival arrival) {
    if (_disposed) return;
    _arrivals.add(arrival);
  }

  /// A session some peer ran against this device's listener just finished —
  /// the arrival [syncNow] never sees, because this device started nothing:
  /// the phone's round that lands while the desktop sits here quietly. The
  /// gates are the arrival's own: the session must have brought data here
  /// ([syncBroughtDataHere]), and no sync panel may be showing the same news
  /// on its cards.
  ///
  /// The presence verdict is filed first and unconditionally: those gates say
  /// what the *user* is told, not whether the peer answered, and this session is
  /// the only evidence a device that started nothing can have. A session that
  /// moved nothing — the common case — would otherwise leave the dot to the
  /// probe, which can show gray right after an answer.
  void _onEngineResponderSession(
    SyncPeerRecord peer,
    SyncSessionReport report,
  ) {
    _fileSessionVerdict(peer.deviceId);
    // The answering side started nothing, so the presence tick is its only other
    // clock — and that is up to ten seconds of a peer card with no path chip
    // right after a session that just crossed the very tunnel the chip
    // describes. The session's end is the strongest moment to measure, so the
    // probe is kicked here; the tick's own round keeps it fresh afterwards.
    unawaited(refreshPresence());
    // A session this device answered moved files too, and nobody else will
    // re-count them.
    unawaited(refreshWorkspaceContent());
    if (_panelViewers > 0 || !syncBroughtDataHere(report)) return;
    _announce(SyncArrival(peer.displayName, report));
  }

  /// Scrubs an error before it reaches [startError] or a pairing outcome: the
  /// address is a capability, and an `HttpException`/native exception string can
  /// carry one. [redactSyncText] knows the shapes this code base itself writes;
  /// the peer addresses are scrubbed here because they are the secrets this
  /// provider holds.
  String _scrubError(Object error) {
    var text = redactSyncText(
      error is StateError ? error.message.toString() : error.toString(),
    );
    for (final peer in peers) {
      if (peer.address.isNotEmpty) {
        text = text.replaceAll(peer.address, '<redacted>');
      }
    }
    final address = _service?.address;
    if (address != null && address.isNotEmpty) {
      text = text.replaceAll(address, '<redacted>');
    }
    return text;
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _stopPresenceTimer();
    _cancelBusyRetries();
    final engine = _engine;
    final service = _service;
    _engine = null;
    _service = null;
    if (engine != null) unawaited(engine.stop().catchError((Object _) {}));
    if (service != null) unawaited(service.stop().catchError((Object _) {}));
    _arrivals.close();
    WidgetsBinding.instance.removeObserver(this);
    AppShutdown.unregister(stop);
    super.dispose();
  }
}

/// Owned by one pairing until a session, pause or unpair retires it.
/// Keep the HTTP connection warm between foreground heartbeats.
class _PeerProbe {
  bool? paired;
  SyncClientSession? client;
  Future<void>? ping;

  void close() {
    client?.close();
    client = null;
  }
}

/// Reachability and pairing evidence from an authenticated ping.
enum _PingVerdict {
  /// Reachable and still paired.
  answered,

  /// Reachable, but the peer rejected this pairing.
  unpaired,

  /// The listener said "not now" (`ping_busy`): its load, not the peer.
  noVerdict,

  /// Nothing answered.
  miss,
}

/// The production tailcat runtime: the dependency is created here so the
/// provider's field has one construction site and a test can replace it.
SyncListenerService _createTailcatSyncService(Directory directory) =>
    TailcatSyncService(directory: directory);
