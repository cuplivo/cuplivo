import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'blob_sync.dart';
import 'sync_admission.dart';
import 'sync_budget.dart';
import 'sync_client.dart';
import 'sync_data_plane.dart';
import 'sync_family_registry.dart';
import 'sync_identity.dart';
import 'sync_limits.dart';
import 'sync_merge.dart';
import 'sync_models.dart';
import 'sync_server.dart';
import 'sync_session_log.dart';
import 'sync_store.dart';
import 'sync_transport.dart';
import 'sync_file_plane.dart';
import 'workspace_path_key.dart';

/// One beat of an initiator session, for the card's progress line.
enum SyncSessionPhase {
  /// Opening the tunnel to the peer's address.
  connecting,

  /// Hello: exchanging manifests and planning.
  exchanging,

  /// Reading the local manifest or packing the pages selected by the plan.
  /// Distinct from [exchanging] because that is a network round trip and this is
  /// local work over the whole library — the two used to share one label, which
  /// made the heaviest stretch of a session look like a stalled comparison.
  preparing,

  /// Pushing this device's changes.
  sending,

  /// Fetching the peer's changes.
  receiving,

  /// Pulling file/skill blobs, counting [SyncSessionProgress.done] of [total].
  files,

  /// Applying what arrived to the local database.
  applying,
}

/// What the panel shows while this device initiates a session with a peer.
/// Transient by design — it lives exactly as long as the session.
class SyncSessionProgress {
  const SyncSessionProgress(
    this.phase, {
    this.done = 0,
    this.total = 0,
    this.bytes = 0,
    this.startedAt,
    this.cancelling = false,
    this.peerAnswered = false,
  });

  final SyncSessionPhase phase;

  /// How many of [total] items the phase has finished — conversations for
  /// [SyncSessionPhase.sending] and [SyncSessionPhase.receiving], files for
  /// [SyncSessionPhase.files].
  final int done;
  final int total;

  /// Bytes this phase has moved so far.
  ///
  /// Always a measured number and never an estimate: a page's size is the exact
  /// length of the JSON that carries it (the send path encodes it to gzip it),
  /// and a file's size is its manifest entry. There is deliberately no
  /// percentage: how much is left is not known before the plan is read, and a
  /// progress bar that moves to a made-up denominator is a lie the user can see.
  final int bytes;

  /// When the session this beat belongs to started, stamped once and carried
  /// by every later beat of the same session. The card and the sidebar entry
  /// read it for "elapsed", which is the honest signal while a phase has no
  /// denominator. Null only for a progress object a caller built itself.
  final DateTime? startedAt;

  /// Whether the session is on its way out: the user stopped it and the last
  /// beat is still finishing. The phase fields keep the last real beat, so a
  /// surface can still say what was happening; the cancel control goes away and
  /// the line says "cancelling" until this entry disappears.
  final bool cancelling;

  /// Preparing a manifest locally proves nothing about the remote device.
  /// The same phase after hello already has an authenticated answer.
  final bool peerAnswered;

  double? get fraction => total <= 0 ? null : (done / total).clamp(0.0, 1.0);
}

/// Outcome of one session, for the peer card and the sync report.
class SyncSessionReport {
  final bool success;

  /// Whether the user stopped the session. Not a failure and not a success: the
  /// pages the peer acknowledged are kept (their checkpoint is written on the
  /// way out), the page in flight is not, and the next round retries it. The
  /// card must say "cancelled" rather than paint an error.
  final bool cancelled;

  final String summary;
  final SyncRefusalReason? refusal;

  /// Why the session failed when it was not a refusal — the structured form
  /// the panel localizes. A raw exception never leaves the engine: it carries
  /// the peer's address, and it is not a sentence.
  final SyncFailureReason? failure;
  final int conversationsSent;
  final int conversationsReceived;
  final int messagesUpserted;
  final int messagesDeleted;
  final int deferred;
  final int conversationsDeletedLocally;

  /// Deletions that were planned and then not executed, because the local copy
  /// had changed since the plan was computed. Nothing else on the card can say
  /// so: the row is still here, which looks exactly like "there was nothing to
  /// delete".
  final int deletedBlocked;

  /// Business rows exchanged in either direction (entities + preferences).
  /// One number per face: the card says how much business state moved, and the
  /// per-row detail lives in the logs.
  final int entityRows;
  final int preferenceRows;

  /// Business rows this device *received* — the incoming half alone, where
  /// [entityRows]/[preferenceRows] add both directions because "how much moved"
  /// is what a card wants to say. An arrival gate must not read the aggregate:
  /// a session that only pushed rows to the peer changed nothing here.
  final int entityRowsReceived;
  final int preferenceRowsReceived;

  /// Blobs this device received and landed (slice 3), the bytes they carried,
  /// skill bodies that converged, skills whose local content lost the
  /// deterministic conflict rule, and blobs that could not be fetched.
  final int blobsMoved;
  final int blobBytes;
  final int skillsUpdated;
  final int skillConflicts;
  final int blobsMissing;

  /// Business rows whose local version the peer's newer row replaced (slice
  /// 5). The counters exist so an overwritten local edit is never silent.
  final int entityRowsLost;
  final int preferencesLost;

  /// Conversations whose own document the peer's newer copy replaced (D-7):
  /// compression history, image context, compression config — one per
  /// conversation, however many of its documents changed. The same rule as
  /// above — an overwritten local edit is never silent — for the families that
  /// were device-local until this protocol version. Provider artifacts are not
  /// counted: they are continuation state, not the user's work.
  final int conversationsWithDocumentsReplaced;

  /// Conversations this push left behind because they did not fit: the budget
  /// admitted the batch without them, their checkpoints stayed at `prior`, and
  /// the next round retries them.
  ///
  /// File pushes the peer asked for and this session could not deliver, split by
  /// kind. They are owed rather than lost — the peer's ledger keeps the entry
  /// unadvanced and asks again next session — but a transfer that quietly did
  /// nothing used to be the difference between "sync succeeded" and "somebody
  /// can see it did not send the file".
  final int workspacePushFailed;
  final int blobsPushFailed;

  /// Workspace content in either direction (slice 18), counted the same way the
  /// blob face is: what this device itself landed, deleted, lost and could not
  /// apply — plus how many workspaces it shared no content for (turned off, or
  /// over the caps), because silence about those is the one thing this face
  /// must never do.
  final int workspaceFiles;
  final int workspaceBytes;
  final int workspaceFilesRemoved;
  final int workspaceConflicts;
  final int workspaceFilesMissing;
  final int workspacesOmitted;

  /// Why those workspaces shared nothing: over the file cap, over the table cap,
  /// unreadable, or switched off. The count alone is not something a card can
  /// explain, and a folder that is not syncing with no reason named is the one
  /// silence this face must never produce.
  final SyncRootsOmittedReason? workspacesOmittedReason;

  /// Plugin folders that shared no content for the same reasons — the plugin
  /// face's own omission count, because `summary` is not a UI surface: a root
  /// that plans nothing moves nothing, and a report that only mentions it in
  /// machine text leaves the card saying "Up to date".
  final int pluginRootsOmitted;
  final SyncRootsOmittedReason? pluginRootsOmittedReason;

  /// Conversation output roots that shared no content, and why — the third file
  /// kind, and the one without a switch: a conversation whose `outputs/` exceeds
  /// the file cap, whose root overflows the advertised-table cap, or whose
  /// folder cannot be read syncs nothing, and `sessionFilesMissing` cannot say so
  /// (an unadvertised root is not a miss). Reachable reasons are the caps and
  /// unreadability; `SessionOutputFileRootSource` has no per-root switch.
  final int sessionRootsOmitted;
  final SyncRootsOmittedReason? sessionRootsOmittedReason;

  /// Plugin *rows* this device removed because the peer uninstalled the plugin.
  ///
  /// A whole-plugin uninstall is a row deletion, and the folder goes with the
  /// code — but the uninstalling side stops advertising the root, so the file
  /// plane has nothing to count and `pluginFilesRemoved` stays 0. Without this
  /// the card and the toast said "Up to date" for a session that removed a
  /// plugin.
  final int pluginsRemoved;

  /// Files the peer asked for that this session could not deliver, per kind —
  /// the workspace face's `workspacePushFailed` for the other two kinds. A push
  /// that quietly did nothing is the difference between "sync succeeded" and
  /// "somebody can see it did not send the file".
  final int pluginPushFailed;
  final int sessionPushFailed;

  /// Conversation outputs (#1160) in either direction: what this device landed
  /// or pushed, what it still owes, and what it delivered over the push the
  /// responder asked for. The workspace counters' three-number shape, on the
  /// second root kind the same file plane serves.
  final int sessionFiles;
  final int sessionFilesMissing;
  final int sessionFilesPushed;

  /// Plugin folders, the third root kind the file plane serves — and the one
  /// an arrival gate used to miss entirely: protocol 15 carried these as blobs
  /// ("blobs N"), protocol 16 moved them onto the file plane, and a session that
  /// installed a plugin then moved nothing the report could see.
  ///
  /// [pluginFiles] is what this session moved for the user (landed here, or
  /// pushed to the peer — the same rule [workspaceFiles] follows), [pluginBytes]
  /// the bytes it carried, and the rest are the four things a card must never
  /// leave silent: a deletion, a merge, a replacement and a file that could not
  /// be applied.
  final int pluginFiles;
  final int pluginBytes;
  final int pluginFilesRemoved;
  final int pluginFilesMerged;
  final int pluginFilesReplaced;
  final int pluginFilesMissing;

  /// Managed workspace *folders* this device kept on disk after the peer deleted
  /// their row: the user had switched content sync off for them, or the folder
  /// holds a file the two sides never agreed on and removing it would have
  /// destroyed that edit with nothing in the bin to bring it back.
  ///
  /// The row is gone either way; this counts the folders something protected, so
  /// that protection is a fact on the report rather than something the user has
  /// to discover in a file manager.
  final int workspaceFoldersKept;

  /// Signed clock divergence observed at hello, in milliseconds — present
  /// only beyond [kClockSkewWarnMs]. The session succeeded anyway.
  final int? clockSkewMs;

  const SyncSessionReport({
    required this.success,
    this.cancelled = false,
    required this.summary,
    this.refusal,
    this.failure,
    this.conversationsSent = 0,
    this.conversationsReceived = 0,
    this.messagesUpserted = 0,
    this.messagesDeleted = 0,
    this.deferred = 0,
    this.conversationsDeletedLocally = 0,
    this.deletedBlocked = 0,
    this.entityRows = 0,
    this.preferenceRows = 0,
    this.entityRowsReceived = 0,
    this.preferenceRowsReceived = 0,
    this.blobsMoved = 0,
    this.blobBytes = 0,
    this.skillsUpdated = 0,
    this.skillConflicts = 0,
    this.blobsMissing = 0,
    this.entityRowsLost = 0,
    this.preferencesLost = 0,
    this.conversationsWithDocumentsReplaced = 0,
    this.workspaceFiles = 0,
    this.workspaceBytes = 0,
    this.workspaceFilesRemoved = 0,
    this.workspaceConflicts = 0,
    this.workspaceFilesMissing = 0,
    this.workspaceFoldersKept = 0,
    this.workspacesOmitted = 0,
    this.workspacesOmittedReason,
    this.pluginsRemoved = 0,
    this.pluginPushFailed = 0,
    this.sessionPushFailed = 0,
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
    this.workspacePushFailed = 0,
    this.blobsPushFailed = 0,
    this.clockSkewMs,
  });

  /// The persistable, localizable form stored on the peer record.
  SyncPeerReport toPeerReport() => SyncPeerReport(
    success: success,
    cancelled: cancelled,
    sent: conversationsSent,
    received: conversationsReceived,
    upsertedMessages: messagesUpserted,
    deletedMessages: messagesDeleted,
    deletedConversations: conversationsDeletedLocally,
    deletedBlocked: deletedBlocked,
    deferred: deferred,
    entityRows: entityRows,
    preferenceRows: preferenceRows,
    blobsMoved: blobsMoved,
    blobBytes: blobBytes,
    skillsUpdated: skillsUpdated,
    skillConflicts: skillConflicts,
    blobsMissing: blobsMissing,
    entityRowsLost: entityRowsLost,
    preferencesLost: preferencesLost,
    conversationsWithDocumentsReplaced: conversationsWithDocumentsReplaced,
    workspaceFiles: workspaceFiles,
    workspaceBytes: workspaceBytes,
    workspaceFilesRemoved: workspaceFilesRemoved,
    workspaceConflicts: workspaceConflicts,
    workspaceFilesMissing: workspaceFilesMissing,
    workspaceFoldersKept: workspaceFoldersKept,
    workspacesOmitted: workspacesOmitted,
    workspacesOmittedReason: workspacesOmittedReason,
    pluginRootsOmitted: pluginRootsOmitted,
    pluginRootsOmittedReason: pluginRootsOmittedReason,
    sessionRootsOmitted: sessionRootsOmitted,
    sessionRootsOmittedReason: sessionRootsOmittedReason,
    sessionFiles: sessionFiles,
    sessionFilesMissing: sessionFilesMissing,
    sessionFilesPushed: sessionFilesPushed,
    pluginsRemoved: pluginsRemoved,
    pluginPushFailed: pluginPushFailed,
    sessionPushFailed: sessionPushFailed,
    pluginFiles: pluginFiles,
    pluginBytes: pluginBytes,
    pluginFilesRemoved: pluginFilesRemoved,
    pluginFilesMerged: pluginFilesMerged,
    pluginFilesReplaced: pluginFilesReplaced,
    pluginFilesMissing: pluginFilesMissing,
    workspacePushFailed: workspacePushFailed,
    blobsPushFailed: blobsPushFailed,
    clockSkewMs: clockSkewMs,
    refusal: refusal,
    failure: success || cancelled || refusal != null ? null : failure,
  );
}

/// Orchestrates sync sessions over the tailcat tunnel (ADR-0022).
///
/// What a session *does* — manifests, plans, pages, checkpoints, merge — is the
/// content half of ADR-0003 and is unchanged. What changed is how a peer is
/// reached: the address is a tailcat capability, the dial crosses the tunnel,
/// and there is exactly one of them per pair.
///
/// The engine owns both roles. As the initiator it drives the six-beat session;
/// as the responder it implements [SyncServerHandler], keeping one bounded
/// session per initiator so `hello`, the incoming apply and the outgoing
/// subtree fetch share a single plan and checkpoint.
class SyncEngine implements SyncServerHandler {
  /// The family a sent payload's message rows travel under, named because the
  /// checkpoint entry is built from exactly those rows.
  static final SyncFamily _messageFamily = syncFamilyOfTable('message_rows');

  SyncEngine({
    required this.identity,
    required this.store,
    required this.dataPlane,
    required this.transport,
    required this.onStateChanged,
    this.onProgressChanged,
    this.onResponderSession,
    this.sessionLog,
    this.sessionIdleTtl = kSessionIdleTtl,
    this.yieldedSessionTtl = kYieldedSessionTtl,
    Duration? sessionStallWindow,
    this.pageBytes = kSyncPageBytes,
    this.maxWorkspaceRequestsPerSession = kMaxWorkspaceRequestsPerSession,
    int Function()? clockUs,
    DateTime Function()? now,
  }) : sessionStallWindow = sessionStallWindow ?? kSyncSessionStallWindow,
       clockUs = clockUs ?? (() => DateTime.now().microsecondsSinceEpoch),
       now = now ?? DateTime.now;

  final SyncDeviceIdentity identity;
  final SyncStore store;
  final SyncDataPlane dataPlane;

  /// The client half of the tunnel (ADR-0022). The engine hands it to
  /// [SyncClient], which owns dialing; the engine itself never speaks tailcat.
  final SyncTransport transport;

  /// This device's own tailcat address while its listener runs. Set by the
  /// provider whenever the service starts or stops; the pairing request
  /// advertises it so the responder can dial back.
  String? localAddress;

  /// Where session records go. Null in tests and harnesses: a file on disk is
  /// noise there, and every call site guards on it.
  final SyncSessionLogger? sessionLog;

  /// How long an accepted session may go *untouched* before it is swept.
  ///
  /// Idle time, not age: the clock starts at the peer's last beat (or at the
  /// hello, for a session that has never been beaten), which is what
  /// [_dropIdleSessions] measures. A parameter only so a test can shrink the
  /// window instead of sleeping through the production one.
  final Duration sessionIdleTtl;

  /// How long a session accepted by yielding this device's own dial waits for
  /// the peer's first beat before it is dropped (see [kYieldedSessionTtl]).
  /// A parameter only so a test can shrink the window instead of sleeping
  /// through the production one; production never passes it.
  final Duration yieldedSessionTtl;

  /// How long a session may go **without progress** before it is ended (see
  /// [kSyncSessionStallWindow]).
  ///
  /// Not a cap on how long a session may run: a multi-page first sync outlives
  /// this and is healthy as long as its frames keep moving. The initiator's round
  /// is closed by a timer comparing its last published frame against this window;
  /// the answering side's sweep does the same with the session's own stamp. A
  /// parameter so a test can prove both without waiting the production window
  /// out; production never passes it.
  final Duration sessionStallWindow;

  /// How many workspace files one session may ask this device to push. A
  /// parameter only so a test can pin the truncation without a fixture of
  /// thousands of files; production never passes it.
  final int maxWorkspaceRequestsPerSession;

  /// How many bytes one page of a transfer may carry.
  ///
  /// A parameter only so a test can pin the paging state table with pages of a
  /// few hundred bytes instead of fixtures of megabytes; production never passes
  /// it, and the relation between it and the server's body cap is asserted in
  /// `sync_limits_test.dart`. There is no per-conversation ceiling beside it: a
  /// conversation's size decides how many pages it takes, never whether it may
  /// cross.
  final int pageBytes;

  /// This engine's wall clock. Read for every session timestamp — the hello
  /// stamp, a session's start, each beat — so a test can drive the clocks a
  /// session sweep is defined by without waiting for real minutes to pass.
  ///
  /// The checkpoint's own row clocks do not come from here: those are written by
  /// the database on the write path.
  final DateTime Function() now;

  /// The wall clock stamped into hellos, so tests can manufacture a skew. It
  /// feeds nothing else — row clocks keep coming from the write path.
  final int Function() clockUs;

  /// Called whenever engine-visible state changes (pairing window, peer list,
  /// session start and end) so the UI can rebuild.
  final void Function() onStateChanged;

  /// Called for the beats *inside* a running session, the file counter above
  /// all: it advances once per pulled blob. A consumer that reloads peer
  /// records on [onStateChanged] must not do it here — a beat cannot have
  /// changed a record, and a first sync pulls hundreds of blobs. Defaults to
  /// [onStateChanged], which is always correct and only costs that reload.
  final void Function()? onProgressChanged;

  /// Called when a session this device *answered* completes, with the peer as
  /// this engine last saved it and the report of what that session moved —
  /// the responder's counterpart to the report [syncWithPeer] returns. This
  /// device started nothing, so nothing else can tell the consumer the data
  /// arrived; whether that deserves a user-facing announcement is the
  /// consumer's decision, not the engine's.
  final void Function(SyncPeerRecord peer, SyncSessionReport report)?
  onResponderSession;

  late final SyncServer server = SyncServer(
    store: store,
    handler: this,
    onDisconnect: _onDisconnect,
  );

  void _onDisconnect(SyncHello hello) {
    final session = _sessions[hello.deviceId];
    // A normal fetch already released its session. A late close must never
    // release a replacement session, even if it has the same peer id.
    if (session == null || !identical(session.initiatorHello, hello)) return;
    session.cancelling = true;
    _endSession(
      hello.deviceId,
      session,
      cancelled: false,
      summary: 'disconnected',
    );
  }

  late final SyncClient client = SyncClient(
    identity: identity,
    transport: transport,
  );

  final Random _random = Random.secure();
  final Map<String, _ResponderSession> _sessions = {};

  /// Peers whose answering session this device cancelled, with when. The
  /// session is gone, but the peer has not heard yet: its next beat is answered
  /// `sync_session_cancelled` (instead of `sync_session_missing`) so it can
  /// report "cancelled by the other device" rather than a generic failure. A
  /// new hello from that peer clears the entry; [_sweepSessions] drops one that
  /// nobody came back for.
  final Map<String, DateTime> _cancelledPeers = {};

  /// Peers this device is currently initiating *to*. Together with [_sessions]
  /// it is the single-flight lock for a pair: both roles write the same
  /// checkpoint file, so they must never run at once (see [syncWithPeer]).
  ///
  /// A round is cancellable only until it hears the peer's hello: at that point
  /// it is a live session and the pair's real outcome is already forming. Before
  /// that it has proved nothing, which is why an arriving hello defeats it
  /// ([_InitiatorRound]).
  final Map<String, _InitiatorRound> _initiatorRounds = {};

  /// Live progress of every session this device takes part in, by peer id —
  /// whichever role it runs ([SyncSessionPhase] beats are published by the
  /// initiator's push/fetch and by the answering side's apply/serve). The
  /// provider surfaces it on the peer cards *and* derives "this device is busy
  /// with that peer" from it, so the card's spinner, the disabled button, the
  /// automatic round's skip list and the presence probe's target list all read
  /// one fact instead of each writing their own.
  ///
  /// Entries live exactly as long as the session: an initiator round removes its
  /// own in [syncWithPeer]'s `finally`, an answered session is cleared by
  /// [_forgetSession] when it ends, is cancelled, or is swept.
  final Map<String, SyncSessionProgress> sessionProgress = {};

  /// Which session owns each entry in [sessionProgress].
  ///
  /// A progress entry is a fact about *one* session, and a pair can have more
  /// than one thing claiming the same key for a moment: an initiating round that
  /// a hello superseded, a session the sweep dropped while its last beat still
  /// runs. Publishing and removing therefore check this identity first — an
  /// owner that is no longer the session cannot bring a progress entry back, and
  /// cannot take one away from its successor. Without it, "remove on the way
  /// out" and "publish on the next frame" race across two microtasks and leave a
  /// busy state nobody owns.
  final Map<String, _ProgressOwner> _progressOwners = {};

  /// Publishes one progress beat. A phase change is one line of UI; the file
  /// count is the only sub-beat worth a rebuild.
  ///
  /// [owner] is the session the beat belongs to. A frame from a session that is
  /// no longer the owner — a round a hello superseded, a beat still running for a
  /// session the sweep dropped — is dropped here, at the one place every beat
  /// goes through. Otherwise it would recreate an entry that nobody owns and the
  /// pair would show "syncing" for ever.
  void _setProgress(
    _ProgressOwner owner,
    String deviceId,
    SyncSessionPhase phase, {
    int done = 0,
    int total = 0,
    int bytes = 0,
  }) {
    if (!identical(_progressOwners[deviceId], owner)) return;
    final at = now();
    owner.lastProgressAt = at;
    owner.notePhase(phase, at);
    // The session's start is stamped once, by its first beat, and carried by
    // every later one: "elapsed" belongs to the session and not to the phase.
    // The cancelling flag is read from the owner, never passed in: a beat that
    // lands after the user stopped the session must not overwrite the
    // "cancelling" frame with a plain one.
    sessionProgress[deviceId] = SyncSessionProgress(
      phase,
      done: done,
      total: total,
      bytes: bytes,
      startedAt: sessionProgress[deviceId]?.startedAt ?? owner.startedAt,
      cancelling: owner.progressCancelling,
      peerAnswered:
          owner is _ResponderSession ||
          (owner is _InitiatorRound && owner.answered),
    );
    (onProgressChanged ?? onStateChanged)();
  }

  /// Makes [owner] the one session whose frames count for [deviceId]. Called
  /// where a session is installed, before its first frame.
  void _claimProgress(String deviceId, _ProgressOwner owner) {
    _progressOwners[deviceId] = owner;
    owner.lastProgressAt = now();
  }

  /// Removes [deviceId]'s progress entry only if [owner] still holds it.
  ///
  /// The condition is the whole point: a superseded initiator's `finally` must
  /// not take the progress of the answered session that replaced it, and a
  /// dropped session must not take a newer one's.
  void _releaseProgress(String deviceId, _ProgressOwner owner) {
    if (!identical(_progressOwners[deviceId], owner)) return;
    _progressOwners.remove(deviceId);
    sessionProgress.remove(deviceId);
  }

  /// Publishes "cancelling" over the session's last real beat, keeping its
  /// counters: the surfaces do not lose what they were showing while the
  /// session unwinds.
  void _markCancelling(String deviceId) {
    final owner = _progressOwners[deviceId];
    final current = sessionProgress[deviceId];
    if (owner == null || current == null) return;
    _setProgress(
      owner,
      deviceId,
      current.phase,
      done: current.done,
      total: current.total,
      bytes: current.bytes,
    );
  }

  /// A random 128-bit id, the join key between a session's two log lines.
  String _newSessionId() => List<int>.generate(
    16,
    (_) => _random.nextInt(256),
  ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Writes the session's `started` line and returns the trace that carries its
  /// id to the end. Null when logging is off.
  SyncSessionTrace? _openSessionLog({
    required String peerId,
    required String peerName,
    required String role,
    required DateTime startedAt,
    SyncLoggedPath? path,
  }) {
    final log = sessionLog;
    if (log == null) return null;
    final trace = SyncSessionTrace(
      id: _newSessionId(),
      peerId: peerId,
      peerName: peerName,
      role: role,
      startedAt: startedAt,
      path: path,
    );
    log.started(trace);
    return trace;
  }

  /// Writes the session's `ended` line — once. A session ended twice (a
  /// finalize racing a sweep) must not produce two records, so the trace is
  /// cleared before the write.
  void _closeSessionLog(_ProgressOwner owner, SyncSessionReport report) {
    final log = sessionLog;
    final trace = owner.trace;
    if (log == null || trace == null) return;
    owner.trace = null;
    final at = now();
    final stoppedAt = owner.closePhases(at);
    log.ended(
      trace,
      report: report,
      phases: Map<SyncSessionPhase, Duration>.of(owner.phaseDurations),
      stoppedAt: stoppedAt,
      at: at,
    );
  }

  /// What this device published for a manifest, by content hash: files are
  /// served straight from their canonical path, skill directories are zipped
  /// on demand. Populated whenever a manifest is built or received, so a blob
  /// pending from an earlier session in this launch is still servable.
  final Map<String, File> _publishedBlobs = {};
  final Map<String, String> _publishedSkillIds = {};

  String? _pairingPin;
  DateTime? _pairingExpiresAt;
  int _pairingFailures = 0;

  /// Earliest instant the next pairing attempt is answered on its merits.
  ///
  /// A wrong PIN costs the next attempt a delay, so a client cannot spend the
  /// whole five-minute window guessing at wire speed: the five-guess close
  /// bounds how many guesses a window is worth, and this bounds how fast they
  /// can arrive. Null means "no wrong attempt has been made in this window".
  DateTime? _pairingNextAttemptAt;

  SyncSessionReport? lastReport;

  static const _pairingWindow = Duration(minutes: 5);

  /// Wrong PINs a window tolerates before it closes. Reopening mints a fresh
  /// PIN and resets the counter.
  static const _pairingMaxFailures = 5;

  /// The first wrong PIN costs the next attempt half a second, and each further
  /// one adds the same again.
  static const _pairingRetryBaseMs = 500;

  /// The delay never exceeds this, whatever the failure count.
  ///
  /// It cannot bind while [_pairingMaxFailures] is 5 (five guesses are 2.5 s of
  /// summed delay), and that is the point of deriving the wait from a count
  /// whose own limit closes the window: raising the tolerance must not turn a
  /// legitimate retry after a typo into an unbounded stall.
  static const _pairingRetryCap = Duration(seconds: 5);

  /// How long the next pairing attempt must wait after [failures] wrong PINs:
  /// 500 ms x the failures, capped.
  static Duration pairingRetryDelay(int failures) => Duration(
    milliseconds: min(
      _pairingRetryBaseMs * failures,
      _pairingRetryCap.inMilliseconds,
    ),
  );

  /// How long an accepted session may go untouched before it is swept. Two
  /// minutes is far longer than any healthy beat, and short enough that a
  /// session abandoned by a peer that vanished does not hold the pair's single
  /// session slot for the rest of the launch.
  ///
  /// It is a *liveness* bound on an idle session, never on a session that is
  /// working: a beat in flight is activity, however long it runs (a first sync
  /// of a large library is one push beat lasting minutes), and the sweep reads
  /// the session's own state to know that ([_ResponderSession.beatsInFlight]).
  /// Measuring age from the hello instead — which this rule used to do — kills
  /// the very session that is transferring, and the peer's next beat then fails
  /// against a session the sweep removed underneath it.
  static const kSessionIdleTtl = Duration(minutes: 2);

  /// How long a session this device accepted by **yielding** its own dial waits
  /// for the peer's first beat before it is treated as abandoned.
  ///
  /// Yielding is a bet: an arriving hello proves the peer reaches this device,
  /// so the round it superseded is dropped and this side answers instead. In a
  /// crossing dial *both* sides make that bet, so neither client is left to
  /// drive either session — each side then holds a session nobody will push to
  /// and refuses its own dials as busy. A yielded session with no beat after
  /// this window is therefore dropped rather than believed, and the pair's next
  /// attempt gets through. The window is short on purpose: the peer that
  /// yielded to us pushes within milliseconds of its hello, so a yielded
  /// session that has never been touched is not a slow session.
  static const kYieldedSessionTtl = Duration(seconds: 4);

  /// Whether this device currently holds an accepted session for [deviceId].
  ///
  /// The state the sweep rules are about, exposed so a test can assert on the
  /// session itself. A refusal is not a substitute: `busy` is produced by a held
  /// session *and* by a peer that is mid-session of its own, so a test that reads
  /// only the refusal cannot tell "the sweep kept my session" from "the peer
  /// refused me".
  @visibleForTesting
  bool hasResponderSession(String deviceId) => _sessions.containsKey(deviceId);

  /// How many beats are in flight on [deviceId]'s session here, or 0 when there
  /// is no session.
  @visibleForTesting
  int beatsInFlightFor(String deviceId) =>
      _sessions[deviceId]?.beatsInFlight ?? 0;

  bool get isPairingOpen =>
      _pairingPin != null &&
      _pairingExpiresAt != null &&
      DateTime.now().isBefore(_pairingExpiresAt!);

  String? get pairingPin => isPairingOpen ? _pairingPin : null;

  DateTime? get pairingExpiresAt => isPairingOpen ? _pairingExpiresAt : null;

  /// Whether an attempt right now would be refused by the pairing throttle
  /// rather than judged on its PIN.
  @visibleForTesting
  bool get isPairingThrottled {
    final nextAttemptAt = _pairingNextAttemptAt;
    return isPairingOpen &&
        nextAttemptAt != null &&
        DateTime.now().isBefore(nextAttemptAt);
  }

  /// Starts serving on [listener], the socket the tailcat service opened.
  ///
  /// The listener is created by the transport, not here: the engine has no
  /// business opening sockets any more, and the port is a protocol constant
  /// (`kSyncTunnelPort`) rather than a preference.
  Future<void> start(ServerSocket listener) async {
    await store.ensureDirectories();
    // Transfer scratch and served-zip caches are reproducible, so a launch
    // starts from an empty cache instead of accumulating stale archives.
    await store.clearBlobCache();
    await dataPlane.clearSkillBlobCache();
    await server.start(listener);
  }

  Future<void> stop() async {
    // A session this engine is driving must not outlive the listener it runs
    // on: closing each round is the same stop a user cancel performs, so the
    // initiator's own unwind runs (keeping what it had acknowledged) instead of
    // leaving an await on a socket nobody serves.
    // A service stop is a cancellation, not a crash: every live session gets its
    // `ended` line here, with the phase it was in, so the log never reports an
    // orderly stop as a killed process.
    for (final round in _initiatorRounds.values) {
      _closeSessionLog(round, _cancelledInitiatorReport(round));
      round.cancel();
    }
    for (final session in _sessions.values) {
      session.closeReverse();
      _closeSessionLog(session, _cancelledReport());
    }
    _initiatorRounds.clear();
    await server.stop();
    _sessions.clear();
    _cancelledPeers.clear();
    sessionProgress.clear();
    _progressOwners.clear();
    _publishedBlobs.clear();
    _publishedSkillIds.clear();
    _pairingPin = null;
    _pairingExpiresAt = null;
    _pairingFailures = 0;
    _pairingNextAttemptAt = null;
    await sessionLog?.close();
  }

  /// Opens a one-shot pairing window and returns the PIN to type on the other
  /// device.
  String openPairing() {
    final pin = List.generate(6, (_) => _random.nextInt(10)).join();
    _pairingPin = pin;
    _pairingExpiresAt = DateTime.now().add(_pairingWindow);
    _pairingFailures = 0;
    _pairingNextAttemptAt = null;
    onStateChanged();
    return pin;
  }

  void cancelPairing() {
    _pairingPin = null;
    _pairingExpiresAt = null;
    _pairingNextAttemptAt = null;
    onStateChanged();
  }

  /// Pairs with the device at [address] showing [pin].
  ///
  /// One dial, no walk: the address is the peer's whole reachability, and the
  /// PIN is the human authorization of the capability it names. A device that
  /// answers as a different identity than [expectedDeviceId] is refused by the
  /// client, which is what keeps a scanned QR bound to one device.
  Future<SyncPeerRecord> pairWithAddress({
    required String address,
    required String pin,
    String? expectedDeviceId,
  }) async {
    final normalized = normalizeTailcatAddress(address);
    // The request advertises this device's own address so the responder can
    // dial back; the provider keeps it current whenever the listener starts or
    // stops.
    client.myAddress = localAddress;
    final answer = await client.pair(
      address: normalized,
      pin: pin,
      expectedDeviceId: expectedDeviceId,
    );
    final peer = SyncPeerRecord(
      deviceId: answer.deviceId,
      secret: answer.secret,
      address: normalized,
      name: answer.deviceName.isEmpty ? answer.deviceId : answer.deviceName,
      platform: answer.platform,
    );
    final existing = await store.findPeer(answer.deviceId);
    _carryPairingFacts(peer, existing);
    await store.savePeer(peer);
    // This listener must accept the peer too: pairing may have been initiated
    // from this side, in which case the answer (not a request) carried the
    // secret.
    server.rememberPeer(peer);
    onStateChanged();
    return peer;
  }

  /// Removes a pairing from this device, and — best effort — tells the peer to
  /// forget us too. The remote call is fire-and-forget with the secret we
  /// still hold: unpairing must not wait on a peer that may be gone, and any
  /// failure leaves the fallback intact (the peer's next session ends as a
  /// localized `not_paired` refusal instead of a raw error).
  ///
  /// The notice goes to the peer's one address: it is a courtesy within a
  /// short budget, and a peer it cannot reach refuses this device's next
  /// session as unpaired anyway.
  Future<void> unpair(String deviceId) async {
    // A session in flight is this pairing's; it must end before the record it
    // reads is gone. The initiator's round stops at its next await and keeps
    // what was acknowledged; an answered session is dropped, which the peer
    // reads as the pairing going away.
    await cancelSession(deviceId);
    forgetPeer(deviceId);
    final peer = await store.findPeer(deviceId);
    if (peer != null) {
      unawaited(client.revoke(peer: peer).catchError((_) {}));
    }
    await store.deletePeer(deviceId);
    server.forgetPeer(deviceId);
    // The pairing is gone, so the files this device advertised for it are not
    // promised to anyone any more.
    dataPlane.clearFilePublication(deviceId);
    onStateChanged();
  }

  /// The other half of unpairing: a paired peer proved its identity and asks
  /// this device to drop the pairing. Only the caller's own record goes — the
  /// per-peer secret is what authenticated the request, so no third device
  /// can revoke someone else's pairing.
  @override
  Future<void> handleRevoke(
    String peerDeviceId, {
    required SyncAdmission admission,
  }) async {
    // One commit: the session, the publication, the record on disk and the
    // in-memory secret. Checked before the first of them, so a revoke the
    // deadline abandoned leaves the pairing exactly as it was — the peer's next
    // session finds it too and revokes again.
    admission.check();
    await cancelSession(peerDeviceId);
    forgetPeer(peerDeviceId);
    dataPlane.clearFilePublication(peerDeviceId);
    await store.deletePeer(peerDeviceId);
    server.forgetPeer(peerDeviceId);
    onStateChanged();
  }

  /// Drops every fact this engine still holds about [deviceId].
  ///
  /// A pairing can end while a session or a round for it is still unwinding,
  /// and those are keyed by the device id — which a re-pair does **not** change.
  /// Leaving them behind is how the new pairing inherits the old one's state: a
  /// progress entry nobody owns is the provider's `busyDeviceIds`, so the card
  /// spins and the button stays disabled until the app is restarted, and a
  /// tombstone sends the new session's first beat to `session_cancelled`.
  ///
  /// Called by [unpair] and [handleRevoke] once the session has been cancelled
  /// and before the record is deleted. A live answered session is ended through
  /// [_endSession] rather than discarded, so its log line and its counters are
  /// not lost; everything else is dropped outright, because a pairing that no
  /// longer exists owns no state.
  ///
  /// That live session is a race, not a misuse: [unpair] awaits the cancel's own
  /// peer-record write, and the peer — which does not know yet that the pairing
  /// is going — can land a fresh hello inside that window, installing a session
  /// for the same device id. It ends here exactly as a cancel would have ended
  /// it, because by this point the pairing it belongs to no longer exists.
  void forgetPeer(String deviceId) {
    final session = _sessions[deviceId];
    if (session != null) {
      _endSession(deviceId, session, cancelled: true, summary: 'cancelled');
    }
    _sessions.remove(deviceId);
    _initiatorRounds.remove(deviceId);
    _progressOwners.remove(deviceId);
    sessionProgress.remove(deviceId);
    _cancelledPeers.remove(deviceId);
    onStateChanged();
  }

  /// Runs one session against a paired peer. This is the initiator role.
  ///
  /// One session per pair at a time, in both roles. Two sessions for the same
  /// peer (this device initiating while it also answers the peer's hello) would
  /// write the same checkpoint file from two call sites, each computed from the
  /// checkpoint it read at its own hello, so the later write would discard the
  /// other advance. The marker is taken before the first await — Dart's single
  /// isolate makes that the whole lock — and a peer initiating at the same
  /// moment is refused instead of interleaved.
  ///
  /// The peer is reached through its one stored tailcat address. There is no
  /// candidate walk to run: the address is a capability, not a guess, so a dial
  /// that fails *is* the reachability verdict — the peer is off, its relay path
  /// is down, or it has reset its keys. A second address does not exist to try,
  /// and the card's action is a retry or a re-pair, never "try the other one".
  Future<SyncSessionReport> syncWithPeer(
    SyncPeerRecord peer, {
    SyncLoggedPath? path,
  }) async {
    // Before the refusal below: an abandoned session held for this peer is what
    // would refuse this round, so it has to be reconsidered first (see
    // [_sweepSessions]).
    _sweepSessions();
    if (_sessions.containsKey(peer.deviceId) ||
        _initiatorRounds.containsKey(peer.deviceId)) {
      return await _finish(
        const SyncSessionReport(
          success: false,
          summary: 'refused:busy',
          refusal: SyncRefusalReason.busy,
        ),
        peer: peer,
      );
    }
    final round = _InitiatorRound(startedAt: now(), now: now);
    // Taken before the first await: Dart's single isolate makes the insertion
    // the whole lock, so a hello arriving during the dial either finds this
    // round or finds nothing.
    _initiatorRounds[peer.deviceId] = round;
    round.path = path;
    _claimProgress(peer.deviceId, round);
    // One record, whichever path this round leaves by: a session that reached
    // the peer gets its two lines; an attempt that never did contributes a
    // foldable failure line instead (the "unreachable" row, not a session).
    Future<SyncSessionReport> finish(SyncSessionReport report) async {
      if (round.trace == null) {
        final reason = resultOf(report);
        if (reason != null && SyncLogResult.isFoldable(reason)) {
          sessionLog?.failed(
            peerId: peer.deviceId,
            peerName: peer.displayName,
            reason: reason,
            at: now(),
          );
        }
      } else {
        _closeSessionLog(round, report);
      }
      return report;
    }

    // The stall backstop, not a transfer cap: a timer that asks whether the
    // round has published anything for [sessionStallWindow]. A timer rather than
    // a `.timeout` on the body: the body's own unwind has to run (the
    // partial-send checkpoint, the session close, the provider's derived busy
    // set), and only [round] knows where the nearest await is. It polls at a
    // quarter of the window, so a healthy multi-page sync outlives the old
    // whole-session cap while a wedged one still ends inside the window. The
    // `finally` cancels it.
    final stall = Timer.periodic(sessionStallWindow ~/ 4, (_) {
      if (syncSessionStalled(
        lastActivityAt: round.lastProgressAt,
        now: now(),
        window: sessionStallWindow,
      )) {
        round.expire();
      }
    });
    try {
      _setProgress(round, peer.deviceId, SyncSessionPhase.preparing);
      final report = await _syncWithPeerAt(peer, round: round);
      // A report means the session reached its end: the user's stop either
      // arrived before that (the body returned null) or too late to change what
      // crossed, in which case the completed outcome is the honest one.
      if (report != null) return await finish(report);
      switch (round.stop) {
        case _RoundStop.superseded:
          return await finish(_superseded(peer));
        case _RoundStop.cancelled:
          return await finish(
            await _finish(_cancelledInitiatorReport(round), peer: peer),
          );
        case _RoundStop.expired:
          // The normal failure path: the card says the session timed out, and
          // the provider's `finally` clears whatever this round still held.
          return await finish(
            await _finish(
              const SyncSessionReport(
                success: false,
                summary: 'timeout',
                failure: SyncFailureReason.timeout,
              ),
              peer: peer,
            ),
          );
        case _RoundStop.running:
          break;
      }
      return await finish(
        await _finish(
          const SyncSessionReport(
            success: false,
            summary: 'unreachable',
            failure: SyncFailureReason.unreachable,
          ),
          peer: peer,
        ),
      );
    } finally {
      stall.cancel();
      if (identical(_initiatorRounds[peer.deviceId], round)) {
        _initiatorRounds.remove(peer.deviceId);
      }
      // Only if this round still owns the entry: a hello that superseded it
      // handed the same key to the answered session, whose progress must survive
      // this round's exit.
      _releaseProgress(peer.deviceId, round);
      onStateChanged();
    }
  }

  /// The report of an answered session the engine stopped before its end: not a
  /// failure, and not a success, with no beats of its own to count. The
  /// initiator's half is [_cancelledInitiatorReport], which has a round's
  /// progress to report and must not say "kept nothing" while the checkpoint
  /// holds the pages the peer acknowledged.
  SyncSessionReport _cancelledReport() => const SyncSessionReport(
    success: false,
    cancelled: true,
    summary: 'cancelled',
  );

  /// The report of an initiator round that stopped early, built from what the
  /// round actually proved.
  ///
  /// The uncounted version is the contradiction this replaces: the log wrote
  /// `sent 0 · received 0` for a session whose detail page said it stopped in
  /// `sending`, while [_persistPartialSend] had just written the acknowledged
  /// pages into the checkpoint. `kept = received + sent` then read "Nothing
  /// confirmed" beside a stop point that proves the opposite. What crossed
  /// before the stop is exactly what the round accumulated: the conversations
  /// with at least one acknowledged page, the apply outcomes, and the blob and
  /// workspace counters.
  SyncSessionReport _cancelledInitiatorReport(_InitiatorRound round) {
    final progress = round.progress;
    return _report(
      sent: progress.conversationsSent,
      received: progress.outcomes.length,
      outcomes: progress.outcomes,
      deferred: progress.deferred,
      deletedLocally: progress.deletedLocally,
      cancelled: true,
      business: progress.business,
      receivedBusiness: progress.receivedBusiness,
      appliedBusiness: progress.appliedBusiness,
      blobPull: progress.blobPull,
      files: progress.files,
      pushes: progress.filePushes,
      blobsPushed: progress.blobsPushed,
      blobBytesPushed: progress.blobBytesPushed,
      blobsPushFailed: progress.blobsPushFailed,
      clockSkewMs: progress.clockSkewMs,
    );
  }

  /// Stops the session this device has with [deviceId], in whichever role it
  /// runs. Returns whether there was one — the cancel control disappears with
  /// the progress entry, so a second press races a session that already ended.
  ///
  /// The answering session is checked first: a round the peer's hello superseded
  /// lingers for a few milliseconds while its socket unwinds, and the session
  /// that superseded it is the one the user is looking at.
  ///
  /// The initiator half flags its round: the flag is read at the nearest await
  /// (and the session's socket is closed, so an await that never returns still
  /// unwinds), the acknowledged pages are written to the checkpoint on the way
  /// out, and the report says "cancelled" rather than painting a failure. Its
  /// progress beat is marked [SyncSessionProgress.cancelling] so the surfaces
  /// say "cancelling" during the short unwind.
  ///
  /// The answering half has no round to flag — the peer drives the beats — so it
  /// is ended here, locally, in this call. Cancelling is not a verdict about the
  /// peer and does not wait for it: the session is written off, its progress
  /// entry is released (that entry *is* the card's "cancelling" line) and its
  /// tombstone is left so the peer's next beat is answered
  /// `sync_session_cancelled` — which it reports as cancelled rather than as a
  /// failure. The beat that was in flight keeps running against a dead session;
  /// it cannot be interrupted inside a transaction, and every frame it publishes
  /// afterwards is dropped by ownership ([_setProgress]) while its commit points
  /// refuse to run ([_ResponderSession.cancelling]).
  Future<bool> cancelSession(String deviceId) async {
    // The live session first, then this device's round. A round the peer's hello
    // superseded can still sit in [_initiatorRounds] for the few milliseconds
    // its socket takes to unwind, while the answered session that superseded it
    // is the one on the card. Reading the round first cancelled a dead round,
    // marked nothing (the round no longer owns the progress entry) and returned
    // true while the live session ran on.
    final session = _sessions[deviceId];
    if (session != null) {
      session.cancelling = true;
      // Not "until the last beat ends": a beat inside an apply can run for as
      // long as the peer keeps one transaction open, and the user's cancel is
      // not about that beat. The session leaves [_sessions] in this call, which
      // is also why there is no cancel deadline to sweep: the only thing left to
      // unwind is the beat's own body, and it holds its own reference.
      await _finalizeCancelledSession(deviceId, session);
      return true;
    }
    final round = _initiatorRounds[deviceId];
    if (round != null) {
      round.cancel();
      _markCancelling(deviceId);
      return true;
    }
    return false;
  }

  /// Ends an answering session the user cancelled and records it.
  ///
  /// Called from [cancelSession] in the same call, not from the beat that was in
  /// flight. The report has the same shape a finished session writes, with
  /// `cancelled` set: the card says what the user did, not that the peer failed.
  /// The tombstone stays for a short window so the peer's next beat is told
  /// *why* it is refused.
  Future<void> _finalizeCancelledSession(
    String deviceId,
    _ResponderSession session,
  ) async {
    final report = _endSession(
      deviceId,
      session,
      cancelled: true,
      summary: 'cancelled',
    );
    if (report == null) return;
    await _finish(report, peer: await store.findPeer(deviceId));
  }

  /// The one place an answering session ends: a cancel, a sweep, and the
  /// unpair that clears a pairing all leave through this door.
  ///
  /// It writes the terminal report, removes the session and *its own* progress
  /// entry (by identity — a newer session for the same peer keeps its entry),
  /// closes the log line, and leaves the cancelled-peer tombstone when the user
  /// is the reason. One `onStateChanged` follows, because the card's "syncing"
  /// line and its disabled button are both derived from those two maps.
  ///
  /// [cancelled] decides the report: a user stop keeps the counters the session
  /// actually reached, while a swept session proved nothing and says [summary]
  /// with a timeout. The tombstone is likewise only for a cancel — that is the
  /// verdict the peer's next beat has to hear.
  ///
  /// Returns the report it wrote, or null when this session had already ended
  /// ([_ResponderSession.ended]). A beat that unwinds after its session was
  /// cancelled therefore produces no second report, and an unpair that clears a
  /// pairing the cancel had already ended does not record it twice.
  SyncSessionReport? _endSession(
    String deviceId,
    _ResponderSession session, {
    required bool cancelled,
    required String summary,
  }) {
    if (session.ended) return null;
    session.ended = true;
    session.closeReverse();
    final report = cancelled
        ? _report(
            cancelled: true,
            sent: 0,
            received: session.outcomes.length,
            outcomes: session.outcomes.values,
            deferred: session.outcomes.values
                .where((out) => out.deferred)
                .length,
            deletedLocally: 0,
            business: session.pushedBusiness,
            receivedBusiness: session.receivedBusiness,
            appliedBusiness: session.businessOutcome,
            blobPull: session.blobPull,
            files: session.fileOutcomes,
            pushes: session.filePushes,
            clockSkewMs: session.clockSkewMs,
          )
        : SyncSessionReport(
            success: false,
            summary: summary,
            failure: SyncFailureReason.timeout,
          );
    if (identical(_sessions[deviceId], session)) {
      _sessions.remove(deviceId);
    }
    _releaseProgress(deviceId, session);
    _closeSessionLog(session, report);
    if (cancelled) _cancelledPeers[deviceId] = now();
    onStateChanged();
    return report;
  }

  /// The session a beat belongs to, or the refusal that says why it has none.
  ///
  /// The tombstone is checked before the generic miss: a peer whose session this
  /// side cancelled is told *that*, so its report says "cancelled by the other
  /// device" instead of a generic failure. The cancelled session itself is
  /// already out of [_sessions] by then ([_endSession] removes it in the call),
  /// so there is no "marked cancelling" state to test for here.
  _ResponderSession _liveSession(String peerDeviceId) {
    final session = _sessions[peerDeviceId];
    if (session != null) return session;
    if (_cancelledPeers.remove(peerDeviceId) != null) {
      throw const SyncRequestRefusal.sessionCancelled();
    }
    throw const SyncRequestRefusal.sessionMissing();
  }

  /// The report of a round that yielded to the peer's own session. It is not a
  /// failure and not a refusal by the peer, so it is recorded nowhere: the
  /// pair's real outcome arrives from the answered side, and a "busy" line on
  /// the card for a session that is about to succeed would be a lie.
  SyncSessionReport _superseded(SyncPeerRecord peer) {
    debugPrint(
      'sync: ${peer.deviceId} superseded by the peer\'s own session with us',
    );
    onStateChanged();
    return const SyncSessionReport(
      success: false,
      summary: 'superseded',
      refusal: SyncRefusalReason.superseded,
    );
  }

  /// The business keys this device holds without offering, split by *why*,
  /// announced in the hello as `localOnly` and `heldNotOffered`.
  ///
  /// The split is the whole of #1152's second half: a row the user chose to keep
  /// here is bilateral (neither offered nor accepted), while a row no user has
  /// written yet is send-side only — this device does not offer it, but it must
  /// still adopt the peer's copy. The manifest subtracts both; only the manual
  /// set is subtracted from an incoming payload.
  Future<({Set<String> manual, Set<String> factory})>
  _heldBusinessKeys() async => (
    manual: await store.readLocalOnlyKeys(),
    factory: await dataPlane.withheldBusinessKeys(),
  );

  /// Runs the session body against the peer's tailcat address. Returns the
  /// report, or null when the tunnel never carried the hello — the caller then
  /// records the peer as unreachable.
  ///
  /// An [IOException] is that null, on purpose: the tunnel is the only route,
  /// so a failed dial or a dropped socket is the reachability verdict rather
  /// than an internal error, and the card should say "unreachable" instead of
  /// painting a bug.
  Future<SyncSessionReport?> _syncWithPeerAt(
    SyncPeerRecord peer, {
    required _InitiatorRound round,
  }) async {
    onStateChanged();
    if (round.cancelled) return null;
    final SyncClientSession session;
    try {
      session = client.openSession(peer);
    } on IOException catch (error) {
      // Opening the session is where the stored address is parsed. A closed
      // transport or an address this build cannot parse is the same verdict as
      // a dial that fails below: the peer is unreachable, not an internal
      // error, so the round must not throw out of here.
      debugPrint(
        'sync: opening a session with ${peer.deviceId} failed: '
        '${redactSyncText('$error')}',
      );
      return null;
    }
    // Published on the round so a hello arriving while this one is in flight
    // can break it: a round that yields must not keep a socket, a request or a
    // checkpoint write alive behind the session that superseded it.
    round.session = session;
    try {
      // Read before the manifest, because the manifest is what the sets
      // subtract: a row this device holds without offering is not offered at
      // all, and the hello's two lists are what stop the peer reading that
      // absence as a deletion. They stay separate because only the manual set is
      // bilateral.
      final myHeld = await _heldBusinessKeys();
      final myManifest = await dataPlane.buildManifest(
        withheldKeys: {...myHeld.manual, ...myHeld.factory},
      );
      if (round.cancelled) return null;
      final myClockUs = clockUs();
      // Read before the hello, as one pair: the checkpoint carries what this
      // device owes itself from last session (applies it had to defer), and the
      // peer needs that in the hello to tell "never delivered" from "deleted
      // here". The epoch comes first inside that pair, or a replacement landing
      // between the two reads slips past the closing save — see
      // [SyncStore.loadSession].
      final opened = await store.loadSession(peer.deviceId);
      final previous = opened.previous;
      final myEpoch = opened.epoch;
      if (round.cancelled) return null;
      // HttpClient opens the tunnel lazily, when hello is sent.
      _setProgress(round, peer.deviceId, SyncSessionPhase.connecting);
      final SyncHelloOutcome hello;
      try {
        hello = await session.hello(
          SyncHello(
            protocolVersion: kSyncProtocolVersion,
            schemaVersion: dataPlane.schemaVersion,
            deviceId: identity.deviceId,
            deviceName: identity.name,
            platform: platformTag(),
            manifest: myManifest,
            clockUs: myClockUs,
            unappliedConversations: previous.unappliedConversations,
            unappliedBusiness: previous.unappliedBusiness,
            // Deletions this device has not seen confirmed by the peer.
            deletedConversations: _deletionsToAnnounce(previous, myManifest),
            // This device's data epoch: a bulk replacement since the last session
            // tells the peer not to read this device's missing rows as deletions.
            epoch: myEpoch,
            // ...and the rows it holds without offering, which the peer must
            // not read as deletions either. Sorted, because the store writes it
            // that way and a stable list is one less thing to diff. Two lists:
            // the user's own held rows are bilateral, the factory ones are only
            // ever withheld on this side.
            localOnly: myHeld.manual.toList(growable: false),
            heldNotOffered: myHeld.factory.toList(growable: false),
          ),
        );
      } on TimeoutException catch (error) {
        // The tunnel took the connection but nothing came back inside the
        // hello budget: not reachable enough to sync, whatever the cause.
        debugPrint(
          'sync: ${peer.deviceId} timed out: ${redactSyncText('$error')}',
        );
        return null;
      } on IOException catch (error) {
        // A tailcat dial failure, a refused/closed socket or a dropped tunnel.
        // The peer is unreachable, not a bug in this session.
        debugPrint(
          'sync: ${peer.deviceId} unreachable: '
          '${redactSyncText('$error')}',
        );
        return null;
      }
      // The peer answered *this* round, so it is a live session: from here on a
      // hello from the peer is refused as busy instead of superseding us. The
      // flag is set synchronously when the await resumes, so a hello handled
      // after this point cannot race it.
      round.answered = true;
      if (round.cancelled) return null;
      // A refusal is not a session: the peer answered but no session began, so
      // it is recorded as a folded failure (identity, not-paired, schema) rather
      // than as a start/end pair.
      if (hello.refusal != null) {
        return await _finish(
          SyncSessionReport(
            success: false,
            summary: 'refused:${hello.refusal!.reason.wire}',
            refusal: hello.refusal!.reason,
          ),
          peer: peer,
        );
      }
      final peerHello = hello.hello!;
      // Yellow-flag clock divergence (slice 5): informational only, the
      // session proceeds regardless.
      final clockSkewMs = _clockSkewMs(myClockUs, peerHello.clockUs);
      round.progress.clockSkewMs = clockSkewMs;
      // Symmetric version gate, our half: refuse a peer whose schema we do not
      // know (the peer enforces its half before answering).
      if (peerHello.schemaVersion > dataPlane.schemaVersion) {
        return await _finish(
          const SyncSessionReport(
            success: false,
            summary: 'refused:peer_schema_newer',
            refusal: SyncRefusalReason.peerSchemaNewer,
          ),
          peer: peer,
        );
      }
      // The responder's self-reported name, mirrored the same way its own hello
      // handler mirrors ours (see [handleHello]): the stored record follows what
      // the peer says it is called, while a `customName` the user set stays the
      // card's title. This is the half that repairs an existing pairing, whose
      // copy was taken when the two paired and was never asked again.
      final refreshedPeer = await _refreshPeerName(
        peer.deviceId,
        peerHello.deviceName,
      );
      // The peer accepted: a real session begins here, and a process that dies
      // after this line leaves the `started` with no `ended` — the trace this
      // log exists to keep.
      round.trace = _openSessionLog(
        peerId: peer.deviceId,
        // The record as the refresh left it: this session is the one that
        // documents the repair, so its log entry must not name the peer by the
        // value the record held before it.
        peerName: (refreshedPeer ?? peer).displayName,
        role: 'initiator',
        startedAt: round.startedAt,
        path: round.path,
      );
      // Both manifests are in hand and the peer answered: this is the beat the
      // label can honestly call "comparing data". It must not be set any
      // earlier — the hello round trip is where a silent address spends its
      // whole budget, and showing that as "comparing data" is what made a
      // hanging dial look like a hung comparison.
      _setProgress(round, peer.deviceId, SyncSessionPhase.exchanging);

      // Conversations the peer says it could not apply: its copy is stale or
      // absent, so re-send rather than read its silence as a deletion. Its
      // announced deletions are the mirror image and take precedence: they name
      // deletions rather than absences.
      final peerUnapplied = peerHello.unappliedConversations.toSet();
      // A different epoch means the peer's database was bulk-replaced: rows it
      // lacks were dropped by that replacement, not deleted, so no absence of
      // its may justify a deletion here.
      final peerReplaced = peerHello.epoch != previous.peerEpoch;
      // The rows either side holds without offering. Only the *manual* holds
      // are bilateral — neither offered nor accepted — so only they are
      // subtracted from what arrives here. The two factory sets go to the plan
      // separately: this device's factory row may still be replaced by the
      // peer's real one, and the peer's factory row by this device's.
      final manualSkipKeys = {...myHeld.manual, ...peerHello.localOnly};
      var plan = composeConversationPlan(
        mine: myManifest,
        peers: peerHello.manifest,
        checkpoint: previous,
        peerUnapplied: peerUnapplied,
        announced: peerHello.deletedConversations,
        peerReplaced: peerReplaced,
      );
      var businessPlan = _keepRowsPeerMayNeverHaveSeen(
        planBusinessSync(
          mine: myManifest,
          peers: peerHello.manifest,
          checkpoint: previous,
          localOnly: manualSkipKeys,
          mineNotOffered: myHeld.factory,
          peersNotOffered: peerHello.heldNotOffered.toSet(),
        ),
        peerHello.unappliedBusiness,
      );
      if (peerReplaced) businessPlan = _keepInsteadOfDelete(businessPlan);
      final skillPlan = planSkillContentSync(
        mine: myManifest,
        peers: peerHello.manifest,
        checkpoint: previous,
        skillWire: SyncDataPlane.skillWire,
      );
      // Skill directory hashes as they stand *before* anything is applied:
      // both the outgoing manifest and the content verdict are read from here.
      final mySkillHashes = await dataPlane.skillDirHashes();

      // The plan is fixed; what follows is this device's own work — reading its
      // rows and packing pages — so the label says so. It used to stay on
      // "comparing data" for the whole of it, which is the longest stretch of a
      // session over a large library.
      _setProgress(round, peer.deviceId, SyncSessionPhase.preparing);
      final sendable = [
        for (final item in plan)
          if (item.action == SyncConvAction.iSend ||
              item.action == SyncConvAction.bothSend)
            item.conversationId,
      ];

      // Business rows this device owes the peer. Read before the budget is
      // measured: they travel in the same body and belong to no conversation.
      final outgoingEntityIds = <String, Set<String>>{};
      final outgoingPreferenceKeys = <String>{};
      for (final item in businessPlan) {
        if (item.action != SyncConvAction.iSend &&
            item.action != SyncConvAction.bothSend) {
          continue;
        }
        if (item.kindWire == kSyncPreferenceWire) {
          outgoingPreferenceKeys.add(item.id);
        } else {
          (outgoingEntityIds[item.kindWire] ??= <String>{}).add(item.id);
        }
      }
      final outgoingRead = await dataPlane.readBusinessRows(
        entityIds: outgoingEntityIds,
        preferenceKeys: outgoingPreferenceKeys,
      );
      final outgoingBusiness = outgoingRead.payload;
      round.progress.business = outgoingBusiness;
      // A row the manifest promised but the read did not deliver (deleted in
      // between) is not sent, and must not advance the checkpoint.
      final sentBusiness = outgoingRead.keys;

      // File content: the tables travel in the body too, so every kind's walk has
      // to happen before the budget is measured. The publish stays just before
      // the push, because the responder fetches whatever it decides it needs
      // *inside* that beat: a file this device has not advertised and published
      // by then cannot be served.
      final fileSnapshots = <SyncFileRootKind, List<SyncFileRootSnapshot>>{};
      final fileTables = <SyncFileRootKind, SyncWorkspaceFileTables>{};
      final droppedRoots = <SyncFileRootKind, int>{};
      for (final kind in dataPlane.filePlanes.keys) {
        // A root the ledger still remembers is advertised even when it now holds
        // nothing, so the peer's copy of a file this device deleted is deleted
        // too instead of being read as "no opinion".
        final snapshots = await dataPlane.fileSnapshots(
          kind,
          includeRoots: _ledgerOf(previous, kind).keys.toSet(),
        );
        final advertised = dataPlane.fileTables(kind, snapshots);
        fileSnapshots[kind] = snapshots;
        fileTables[kind] = advertised.tables;
        droppedRoots[kind] = advertised.droppedRoots;
      }
      final advertisedTables =
          fileTables[SyncFileRootKind.workspace] ??
          const <String, SyncWorkspaceFileTable>{};
      final advertisedSessionTables =
          fileTables[SyncFileRootKind.sessionOutputs] ??
          const <String, SyncWorkspaceFileTable>{};
      final advertisedPluginTables =
          fileTables[SyncFileRootKind.pluginFolder] ??
          const <String, SyncWorkspaceFileTable>{};

      // Only the skill bodies this push actually carries advertise a hash.
      final sentSkillIds =
          outgoingEntityIds[SyncDataPlane.skillWire] ?? const <String>{};
      // The body hashes that travel with this payload. Named because the
      // checkpoint entry for a skill has to name the hash the peer was *told*
      // about, and a second read at advance time could describe a directory
      // nobody advertised.
      final pushedSkillHashes = {
        for (final id in sentSkillIds)
          if (mySkillHashes[id] != null) id: mySkillHashes[id]!,
      };
      // The fixed part of the first page: business rows, skill hashes and every
      // root kind's tables. Measured, never capped (ADR-0003) — and it rides
      // page 0 only, so the session pays for it once rather than once per page.
      final firstPageEnvelope = pushEnvelopeBytes(
        business: outgoingBusiness,
        assets: const [],
        skillHashes: pushedSkillHashes,
        workspaceFiles: advertisedTables,
        sessionFiles: advertisedSessionTables,
        pluginFiles: advertisedPluginTables,
      );
      // A quarter of a page is held back for the asset manifest, which can only
      // be built from the page's own rows: the old code measured one manifest
      // over every planned conversation, and a conversation is no longer the
      // unit a push is planned in.
      final assetReserve = pageBytes ~/ 4;

      // Published before the first beat, because the responder decides what it
      // needs *inside* that beat: a file this device has not advertised and
      // published by then cannot be served.
      for (final mapEntry in fileSnapshots.entries) {
        dataPlane.publishFiles(peer.deviceId, mapEntry.key, mapEntry.value);
      }

      final skippedSends = <String>{};
      final sent = <String, _TransferProgress>{};
      // The live map, for the report a cancel needs while this body is still
      // unwinding (see [_InitiatorProgress]).
      round.progress.sent = sent;
      // Every acknowledgement of this session asks for something: the responder
      // pulls its blobs and files inside each push beat, so its asks arrive with
      // the page it made them on. One set per kind, because a page that asks
      // twice for the same file would otherwise push it twice.
      final fileRequests = <String, SyncFileRequest>{};
      final blobRequests = <String, SyncBlobEntry>{};
      // What the responder acknowledged about this push: a conversation it
      // deferred is *not* state the peer holds, and an entry advanced as if it
      // were would turn the peer's older copy into a deletion next session.
      var peerDeferred = const <String>{};
      var peerBusinessDeferred = false;
      var peerDeferredSkills = const <String>{};
      // The rows the responder says it holds from this push. The receipt for an
      // `iSend`: a peer that dropped a row (a key its build does not sync) names
      // it in neither this list nor its next manifest, so nothing here records
      // an agreement the peer never took.
      var peerAcceptedBusiness = const <String>{};
      var firstPush = true;
      var bytesSent = 0;

      _setProgress(
        round,
        peer.deviceId,
        SyncSessionPhase.sending,
        total: sendable.length,
      );

      try {
        for (final id in sendable) {
          // Thrown rather than returned: the catch below is where the pages
          // acknowledged so far are written to the checkpoint, and a silent
          // return would drop them. Nothing is acked before the loop starts, so
          // this only matters after at least one page crossed.
          if (round.cancelled) throw const _SessionStopped();
          if (await dataPlane.isStreaming(id)) {
            skippedSends.add(id);
            continue;
          }
          // A conversation the previous session left half-sent resumes where that
          // session stopped proving, not where it stopped reading: the cursor is
          // the last page the peer acknowledged.
          final prior = previous.conversations[id];
          final cursor = prior?.cursor;
          var after = cursor != null && cursor.sending ? cursor.after : null;
          final progress = _TransferProgress();
          // A resumed transfer starts from what the last one proved: those rows
          // were sent and acknowledged, so they belong to this transfer's payload.
          // Seeding them keeps the completion entry honest, and keeps them out of
          // the "late rows" set — which would otherwise re-read and re-encode
          // every row before the cursor on the last page.
          if (after != null) progress.seed(prior!.rows);
          sent[id] = progress;
          while (true) {
            if (round.cancelled) throw const _SessionStopped();
            final envelope = firstPush ? firstPageEnvelope : 0;
            // What this page's rows may occupy: the page, minus the fixed part the
            // same body carries and minus the manifest allowance below.
            final rowBudget = pageRowBudget(
              pageBytes: pageBytes,
              envelopeBytes: envelope + assetReserve,
            );
            final page = await dataPlane.readSubtreePage(
              id,
              after: after,
              rowBudget: rowBudget,
              pageBytes: rowBudget,
              sentIds: progress.rows.keys.toSet(),
            );
            if (page == null) {
              skippedSends.add(id);
              sent.remove(id);
              break;
            }
            final payload = page.payload;
            final assets = await _advertiseBlobs(
              subtrees: [payload],
              business: firstPush
                  ? outgoingBusiness
                  : const SyncBusinessPayload(),
            );
            final batch = SyncDeltaBatch(
              [payload],
              business: firstPush
                  ? outgoingBusiness
                  : const SyncBusinessPayload(),
              assets: assets,
              skillHashes: firstPush ? pushedSkillHashes : const {},
              workspaceFiles: firstPush ? advertisedTables : const {},
              sessionFiles: firstPush ? advertisedSessionTables : const {},
              pluginFiles: firstPush ? advertisedPluginTables : const {},
            );
            // The guard the arithmetic in `sync_budget_test.dart` cannot give:
            // this measures the very batch `pushDelta` sends, so an edit that
            // packs one set and sends another fails here — where the sender can
            // still say so — instead of as a 413 on the peer. Debug and test
            // builds only; release strips it.
            assert(() {
              // The page's *rows* are what the budget bounds. The manifest is the
              // part this pass cannot price before reading them, so it gets the
              // reserve as a sub-budget and this is the guard that the reserve is
              // enough; `overflow` is the part of one unsplittable row that could
              // not fit, which must not fail a round release would have sent.
              final assetBytes = wireBytesOf([
                for (final entry in assets) entry.toJson(),
              ]);
              if (assetBytes > assetReserve) {
                throw StateError(
                  'asset manifest $assetBytes B exceeds the $assetReserve B '
                  'reserve',
                );
              }
              final movable = conversationWireBytes(payload);
              final limit = rowBudget + page.overflow;
              if (movable > limit) {
                throw StateError(
                  'page rows $movable B exceed the $limit B page',
                );
              }
              return true;
            }());
            // The page's own wire size, measured before it is sent: the number
            // the card shows while the peer is applying it. Waiting for the
            // acknowledgement is what made a healthy push read "Sending 0 B"
            // for as long as the peer's apply took — and that apply is where the
            // receiver lands the page, pulls its blobs and walks its workspace.
            final pageWireBytes = conversationWireBytes(payload);
            bytesSent += pageWireBytes;
            _setProgress(
              round,
              peer.deviceId,
              SyncSessionPhase.sending,
              done: sent.values.where((entry) => entry.complete).length,
              total: sendable.length,
              bytes: bytesSent,
            );
            final ack = await session.pushDelta(batch);
            // One choke point for both ask lists (see [mergeCappedRequests]):
            // the acknowledgement is peer input, and each entry costs this side
            // a push. Truncated entries stay owed on the peer's ledger.
            mergeCappedRequests(
              fileRequests,
              _fileRequestsOf(ack.fileRequests),
              maxWorkspaceRequestsPerSession,
            );
            mergeCappedRequests(blobRequests, {
              for (final entry in ack.blobRequests)
                '${entry.kind}\u0000${entry.key}\u0000'
                        '${entry.contentHash}':
                    entry,
            }, kMaxBlobRequestsPerSession);
            if (ack.deferred.contains(id)) {
              // Accepted and not applied — a generation is writing there. The
              // cursor stays at the last page the peer did take, which is exactly
              // where the next session resumes.
              peerDeferred = {...peerDeferred, id};
              break;
            }
            progress.addPage(payload, after: page.nextAfter);
            after = page.nextAfter;
            if (firstPush) {
              peerBusinessDeferred = ack.businessDeferred;
              peerDeferredSkills = ack.deferredSkills;
              peerAcceptedBusiness = ack.businessAccepted;
              firstPush = false;
            }
            _setProgress(
              round,
              peer.deviceId,
              SyncSessionPhase.sending,
              done: sent.values.where((entry) => entry.complete).length,
              total: sendable.length,
              bytes: bytesSent,
            );
            if (progress.complete) break;
          }
        }
        // The phase converges when the loop ends, whichever way a conversation
        // left it: skipped (a live generation), gone (the row was deleted) or
        // deferred by the peer is *settled* for this phase, and the report names
        // it. Leaving the last frame at `0/1` is what made a session that had
        // moved on to its file beats look like a stuck send.
        _setProgress(
          round,
          peer.deviceId,
          SyncSessionPhase.sending,
          done: sendable.length,
          total: sendable.length,
          bytes: bytesSent,
        );
        // The push beat always runs, even with nothing to push. It is where the
        // responder executes its own blob pull — including the retries its
        // checkpoint still owes — and where its plan runs; skipping it would both
        // lose that retry and persist the empty pull outcome over the pending
        // list.
        if (firstPush) {
          // The manifest still has to be advertised on a push that carries no
          // conversation: a skill's body is a blob, and the receiver registers the
          // reference from this advertisement — without it the record arrives and
          // the body is never planned.
          final assets = await _advertiseBlobs(
            subtrees: const [],
            business: outgoingBusiness,
          );
          final batch = SyncDeltaBatch(
            const [],
            business: outgoingBusiness,
            assets: assets,
            skillHashes: pushedSkillHashes,
            workspaceFiles: advertisedTables,
            sessionFiles: advertisedSessionTables,
            pluginFiles: advertisedPluginTables,
          );
          assert(() {
            assertPushFits(batch, pageBytes, envelopeBytes: firstPageEnvelope);
            return true;
          }());
          final ack = await session.pushDelta(batch);
          peerBusinessDeferred = ack.businessDeferred;
          peerDeferredSkills = ack.deferredSkills;
          peerAcceptedBusiness = ack.businessAccepted;
          mergeCappedRequests(
            fileRequests,
            _fileRequestsOf(ack.fileRequests),
            maxWorkspaceRequestsPerSession,
          );
          mergeCappedRequests(blobRequests, {
            for (final entry in ack.blobRequests)
              '${entry.kind}\u0000${entry.key}\u0000${entry.contentHash}':
                  entry,
          }, kMaxBlobRequestsPerSession);
          firstPush = false;
        }

        // Files the responder could not fetch for itself (slice 23). It asked for
        // them in the acknowledgement, and this connection is the direction the
        // pair is known to have; pushing here — before the fetch beat — means the
        // responder's own file walk, taken while it answers that beat, already
        // sees them, so its reply describes what it holds rather than what it
        // hoped to.
        //
        // Both push loops publish the `files` beat. They used to run with the
        // card frozen on the last `sending` frame: no counters, no bytes, a peer
        // that could not be dialled back receiving up to 2,000 files in silence.
        var pushDone = 0;
        final pushTotal = fileRequests.length + blobRequests.length;
        var pushBytes = 0;
        void publishPushProgress() {
          if (pushTotal == 0) return;
          _setProgress(
            round,
            peer.deviceId,
            SyncSessionPhase.files,
            done: pushDone,
            total: pushTotal,
            bytes: pushBytes,
          );
        }

        publishPushProgress();
        final pushed = await _pushRequestedFiles(
          session: session,
          peerDeviceId: peer.deviceId,
          requests: fileRequests.values.toList(growable: false),
          onPushed: (bytes) {
            pushDone++;
            pushBytes += bytes;
            publishPushProgress();
          },
        );
        for (final entry in pushed.entries) {
          _recordPush(round.progress.filePushes, entry.key, entry.value);
        }

        // The blobs the responder could not fetch for itself (slice 24), for the
        // same reason and in the same place: a message's image, an avatar or a
        // skill body reaches a peer that cannot be dialled back only because the
        // side that holds it sends it, and sending it before the fetch beat means
        // the responder's own walk — taken while it answers that beat — already
        // describes what it holds.
        final pushedBlobs = await _pushRequestedBlobs(
          session: session,
          peerDeviceId: peer.deviceId,
          requests: blobRequests.values.toList(growable: false),
          onPushed: (bytes) {
            pushDone++;
            pushBytes += bytes;
            publishPushProgress();
          },
        );
        round.progress.blobsPushed = pushedBlobs.blobs;
        round.progress.blobBytesPushed = pushedBlobs.bytes;
        round.progress.blobsPushFailed = pushedBlobs.failed;

        final requested = [
          for (final item in plan)
            if (item.action == SyncConvAction.peerSends ||
                item.action == SyncConvAction.bothSend)
              item.conversationId,
        ];
        final requestedEntityIds = <String, Set<String>>{};
        final requestedPreferenceKeys = <String>{};
        for (final item in businessPlan) {
          if (item.action != SyncConvAction.peerSends &&
              item.action != SyncConvAction.bothSend) {
            continue;
          }
          if (item.kindWire == kSyncPreferenceWire) {
            requestedPreferenceKeys.add(item.id);
          } else {
            (requestedEntityIds[item.kindWire] ??= <String>{}).add(item.id);
          }
        }

        final outcomes = <String, SyncSubtreeApplyOutcome>{};
        final missingIncoming = <String>{};
        // The fetch beat always runs, even with an empty request: it is where the
        // responder executes its own plan — the deletions it must apply, its
        // checkpoint advance and its report. Skipping it when this device wants
        // nothing would leave a conversation this device deleted alive on an
        // unmodified peer, which the dropped checkpoint entry then re-adopts.
        _setProgress(
          round,
          peer.deviceId,
          SyncSessionPhase.receiving,
          total: requested.length,
        );
        final incoming = await session.fetchSubtrees(
          SyncFetchRequest(
            conversationIds: requested,
            entityIds: {
              for (final entry in requestedEntityIds.entries)
                entry.key: entry.value.toList(growable: false),
            },
            preferenceKeys: requestedPreferenceKeys.toList(growable: false),
          ),
        );
        _rememberPublished(incoming.assets);

        // Blob beat: what this device must pull from the peer, in one pass —
        // the files the incoming rows reference, any skill body whose content
        // arc says the peer wins, and whatever a previous session still owes.
        final adoptions = _planSkillAdoptions(
          plan: skillPlan,
          mine: myManifest,
          peers: peerHello.manifest,
          peerSkillHashes: incoming.skillHashes,
          mySkillHashes: mySkillHashes,
          myDeviceId: identity.deviceId,
          peerDeviceId: peer.deviceId,
        );
        final neededAssets = await dataPlane.neededFileBlobs(incoming.assets);
        final wanted = _foldBlobWanted([
          ...neededAssets,
          ...adoptions.wanted,
        ], previous.pendingBlobs.values);
        final pulled = await _pullBlobs(
          wanted.values.toList(),
          session,
          onProgress: (done, total) => _setProgress(
            round,
            peer.deviceId,
            SyncSessionPhase.files,
            done: done,
            total: total,
          ),
        );
        round.progress.blobPull = pulled;
        final deferredSkills = {
          ...adoptions.deferred,
          for (final id in adoptions.wantedSkillIds)
            if (!pulled.landedSkillIds.contains(id)) id,
        };

        final delivered = {
          for (final subtree in incoming.subtrees)
            subtree.conversation['id'] as String,
        };
        missingIncoming.addAll(
          requested.where((id) => !delivered.contains(id)),
        );
        _setProgress(
          round,
          peer.deviceId,
          SyncSessionPhase.receiving,
          done: incoming.subtrees.length,
          total: requested.length,
          bytes: incoming.subtrees.fold<int>(
            0,
            (sum, subtree) => sum + conversationWireBytes(subtree),
          ),
        );
        _setProgress(round, peer.deviceId, SyncSessionPhase.applying);
        outcomes.addAll(
          await dataPlane.applySubtrees(
            incoming.subtrees,
            myDeviceId: identity.deviceId,
            peerDeviceId: peer.deviceId,
            // A conversation the peer reported as unapplied is one whose rows it
            // may never have seen: the merge must not treat this device's local
            // rows as rows the peer deleted.
            checkpointRowsByConversation: _rowsOf(
              previous,
              // A replaced peer's absences prove nothing about this device's
              // rows: its old copy never carried them at all.
              peerReplaced ? const <String>{} : delivered,
              unconfirmed: peerUnapplied,
            ),
          ),
        );
        round.progress.outcomes = outcomes.values.toList(growable: false);
        // Registration keys off the peer's whole advertisement, not what the
        // pull landed: a blob whose fetch failed still gets its reference now,
        // so the retry that lands it in a later session is already protected.
        await dataPlane.registerLandedAssets(
          subtrees: incoming.subtrees,
          outcomes: outcomes,
          advertisedByUri: {
            for (final entry in incoming.assets) entry.key: entry,
          },
        );

        // A body that did not converge is deferred rather than installed: a
        // skill record without its directory would leave a row naming code this
        // device does not hold — and, worse, would record for the peer a digest
        // built from a body the peer never advertised.
        final applicableBusiness = dataPlane.withoutDeferredBodies(
          incoming.business,
          {SyncDataPlane.skillWire: deferredSkills},
        );
        final receivedBusiness = dataPlane.businessKeysOf(applicableBusiness);
        final businessOutcome = await dataPlane.applyBusiness(
          applicableBusiness,
          myDeviceId: identity.deviceId,
          peerDeviceId: peer.deviceId,
          // A *manually* held row is never written here: the peer's plan does
          // not send it, and this is the last gate in case some later path ever
          // does. A factory-held row is not in this set — the apply's LWW is what
          // lets the peer's real row replace it.
          skipKeys: manualSkipKeys,
        );
        round.progress.receivedBusiness = applicableBusiness;
        round.progress.appliedBusiness = businessOutcome;
        // A swapped-in or deleted body changes what the skills service and the
        // plugin list expose even when the record rows did not move, and a
        // replaced plugin folder is code a page may be running already.
        await _reloadAfterLandedBlobs(pulled);

        // Workspace files (slice 18). The peer's table arrived with the fetch
        // response, and the responder published its own files before answering
        // it, so everything this device decides it needs is servable right now
        // over the connection that is already open.
        //
        // The walk is taken *here*, after the business apply, and deliberately not
        // reused from the pre-push one: a workspace record that just arrived is
        // what makes its folder this device's to populate, and it is absent from a
        // list walked before the apply — so the whole direction would wait a
        // session for content the peer is advertising right now. The pre-push walk
        // stays what it is for (what this device serves inside the push beat), and
        // the responder walks twice per session in exactly the same way.
        final fileOutcomes = <SyncFileRootKind, SyncFileOutcome>{};
        for (final kind in dataPlane.filePlanes.keys) {
          final planningSnapshots = await dataPlane.fileSnapshots(
            kind,
            includeRoots: {
              ..._ledgerOf(previous, kind).keys,
              ..._peerTablesOf(incoming, kind).keys,
            },
          );
          fileOutcomes[kind] = await dataPlane.applyFiles(
            kind: kind,
            myDeviceId: identity.deviceId,
            peerDeviceId: peer.deviceId,
            mine: planningSnapshots,
            peerTables: _peerTablesOf(incoming, kind),
            ledger: _ledgerOf(previous, kind),
            // A bulk-replaced peer's missing files prove nothing: they were
            // dropped, not deleted, so they are re-offered rather than removed
            // here.
            allowDeletes: !peerReplaced,
            fetch: (rootId, relPath, destination) => session.fetchFile(
              kind: kind,
              rootId: rootId,
              relPath: relPath,
              destination: destination,
            ),
            // A file walk is the initiator's longest silent stretch: it runs
            // between this fetch response and the apply, file after file, and
            // without a frame per file a media-heavy root looks exactly like a
            // wedged round to the stall timer.
            onProgress: (done, total, bytes) => _setProgress(
              round,
              peer.deviceId,
              SyncSessionPhase.files,
              done: done,
              total: total,
              bytes: bytes,
            ),
          );
        }
        round.progress.files = fileOutcomes;

        // A plugin folder some of whose files landed here is a folder a running
        // page never loaded, and a list that now describes an older folder: the
        // ids are what lets the reloader drop exactly those pages. A landed root
        // *is* the bookkeeping now — there is no folder blob to have landed.
        final landedPluginRoots =
            fileOutcomes[SyncFileRootKind.pluginFolder]?.landedRoots ??
            const <String>{};
        if (landedPluginRoots.isNotEmpty) {
          await dataPlane.reloadBusiness(
            landedPluginFolders: landedPluginRoots,
          );
        }

        final deleted = <String>{};
        final failedDeletes = <String>{};
        final blockedDeletes = <String>{};
        for (final item in plan) {
          if (item.action != SyncConvAction.iDelete) continue;
          if (!await _conversationDeletionStillStands(
            item.conversationId,
            previous,
            peerHello.deletedConversations,
          )) {
            // Booked as a deletion that did not happen, so the checkpoint keeps
            // the entry it read, and counted on its own so the card can say why
            // the row is still here.
            blockedDeletes.add(item.conversationId);
            failedDeletes.add(item.conversationId);
            continue;
          }
          final ok = await dataPlane.deleteConversation(item.conversationId);
          (ok ? deleted : failedDeletes).add(item.conversationId);
        }
        if (deleted.isNotEmpty) await dataPlane.reload();

        // The folder hashes this device holds for the plan's rows, read once:
        // the deletion guard and the checkpoint advance both ask "is the copy I
        // would record or delete still the agreed one?", and each of these reads
        // sweeps the folder store.
        final localDirectoryHashes = await dataPlane.readDirectoryHashesByKey(
          _directoryRowsOf(businessPlan),
        );
        final deletedBusiness = <String>{};
        final blockedBusinessDeletes = <String>{};
        final deletedSkillIds = <String>{};
        var keptWorkspaceFolders = 0;
        var removedPluginRows = 0;
        for (final item in businessPlan) {
          if (item.action != SyncConvAction.iDelete) continue;
          final key = syncBusinessKey(item.kindWire, item.id);
          if (!await _businessDeletionStillStands(
            item.kindWire,
            item.id,
            previous,
            localDirectoryHashes,
          )) {
            blockedBusinessDeletes.add(key);
            continue;
          }
          final outcome = await dataPlane.deleteBusinessRow(
            item.kindWire,
            item.id,
            agreedFiles:
                previous.workspaceFiles[item.id] ??
                const <String, SyncAgreedFile>{},
          );
          if (outcome.removed) deletedBusiness.add(key);
          if (outcome.folderKept) keptWorkspaceFolders++;
          if (outcome.removed && item.kindWire == SyncDataPlane.skillWire) {
            deletedSkillIds.add(item.id);
          }
          // A plugin is a row plus a folder, and the row is what makes it exist.
          // The file plane cannot count a whole-plugin uninstall — the
          // uninstalling side stops advertising the root, so there is no table
          // left to see the absence in — so the deletion is counted here.
          if (outcome.removed && item.kindWire == SyncDataPlane.pluginWire) {
            removedPluginRows++;
          }
        }
        // A deletion writes through the repository, not through
        // BusinessPreferences, so the in-memory view the providers read has to be
        // refreshed here — the apply path only refreshes when it wrote something.
        if (deletedBusiness.isNotEmpty) await dataPlane.reloadBusiness();

        // The last facts the report needs are fixed once every delete loop has
        // run; a cancel from here to the checkpoint write keeps them.
        round.progress.deletedLocally = deleted.length;
        round.progress.deferred = {
          ...skippedSends,
          ...missingIncoming,
          ...peerDeferred,
        }.length;

        final next = await _advanceCheckpoint(
          myManifest: myManifest,
          previous: previous,
          plan: plan,
          outcomes: outcomes,
          deletedIds: deleted,
          failedDeletes: failedDeletes,
          peerDeferredConversations: peerDeferred,
          sentTransfers: sent,
          receivedTransfers: {
            for (final subtree in incoming.subtrees)
              subtree.conversation['id'] as String: _TransferProgress()
                ..addPage(subtree, after: null),
          },
        );
        final nextBusiness = await _advanceBusinessCheckpoint(
          previous: previous,
          plan: businessPlan,
          sentKeys: sentBusiness,
          sentBusiness: outgoingBusiness,
          // One table for every kind whose digest covers a folder: the predicate
          // decides which advertised table applies, so a kind added to it cannot
          // reach the sent arms without its folder hash.
          sentDirectoryHashes: SyncDataPlane.directoryHashesByKey({
            SyncDataPlane.skillWire: pushedSkillHashes,
          }),
          localDirectoryHashes: localDirectoryHashes,
          receivedKeys: receivedBusiness,
          peerAdvertised: _manifestEntries(peerHello.manifest),
          peerAcceptedKeys: peerAcceptedBusiness,
          applyDeferred: businessOutcome.deferred,
          peerApplyDeferred: peerBusinessDeferred,
          // A skill whose body never landed was stripped on the peer, so the
          // push delivered nothing for it: keep the entry and re-send.
          peerDeferredSkillIds: peerDeferredSkills,
        );
        // Read back after every apply: on both sides the local hash *is* the
        // converged value once the exchange succeeded. A skill the peer deferred
        // keeps its previous baseline for the same reason its row does.
        final nextSkillHashes = await _advanceSkillHashes(
          previous: previous,
          plan: skillPlan,
          deferredSkills: {...deferredSkills, ...peerDeferredSkills},
          deletedSkills: deletedSkillIds,
          localHashes: await dataPlane.skillDirHashes(),
        );
        await store.saveCheckpointUnlessReplaced(
          peer.deviceId,
          epochAtHello: myEpoch,
          checkpoint: SyncCheckpoint(
            next.conversations,
            entities: nextBusiness.entities,
            preferences: nextBusiness.preferences,
            pendingBlobs: pulled.failed,
            skillHashes: nextSkillHashes,
            // What both sides now demonstrably hold of every root's files. The
            // content plan reads it next session, and it is the only thing that
            // lets a missing file be read as a deletion.
            workspaceFiles:
                fileOutcomes[SyncFileRootKind.workspace]?.ledger ?? const {},
            sessionFiles:
                fileOutcomes[SyncFileRootKind.sessionOutputs]?.ledger ??
                const {},
            pluginFiles:
                fileOutcomes[SyncFileRootKind.pluginFolder]?.ledger ?? const {},
            // What this device could not apply is owed to the peer as a report
            // on the next hello: it is the only way the peer can tell "never
            // delivered" from "deleted on the other device".
            unappliedConversations: [
              for (final entry in outcomes.entries)
                if (entry.value.deferred) entry.key,
            ],
            unappliedBusiness: businessOutcome.deferred,
            peerEpoch: peerHello.epoch,
          ),
        );
        return await _finish(
          _report(
            sent: sent.length,
            received: outcomes.length,
            outcomes: outcomes.values,
            // One conversation, one row. Deferred is what a live generation held
            // back on either side, or what the fetch did not deliver. A page the
            // peer accepted and did not apply belongs here too: from the card's
            // point of view the conversation did not land, and it must not read as
            // if it had.
            deferred: {
              ...skippedSends,
              ...missingIncoming,
              ...peerDeferred,
            }.length,
            deletedLocally: deleted.length,
            deletedBlocked:
                blockedDeletes.length + blockedBusinessDeletes.length,
            business: outgoingBusiness,
            receivedBusiness: applicableBusiness,
            appliedBusiness: businessOutcome,
            blobPull: pulled,
            skillConflicts: adoptions.conflicts.length,
            deferredSkills: deferredSkills.length,
            files: fileOutcomes,
            pushes: round.progress.filePushes,
            workspaceFoldersKept: keptWorkspaceFolders,
            removedPluginRows: removedPluginRows,
            // The tables this device advertised are the ones it could have dropped
            // a shared root from: the peer then reads that root as "not shared"
            // and plans nothing, so this is where the silence has to be counted.
            workspacesDroppedByCap: droppedRoots,
            blobsPushed: pushedBlobs.blobs,
            blobBytesPushed: pushedBlobs.bytes,
            blobsPushFailed: pushedBlobs.failed,
            clockSkewMs: clockSkewMs,
          ),
          peer: peer,
        );
      } on Object {
        // A page that was acknowledged is a page the peer holds, and the proof
        // outlives whichever beat failed next — the empty push, the blob pull,
        // the fetch, an apply. Without this write every way of ending a session
        // other than "cleanly" would discard that proof and restart the
        // conversation from page one, so a conversation larger than one
        // uninterrupted session could never finish. A round that yielded to the
        // peer's own session proves nothing and is left alone; a round the user
        // cancelled or the budget expired keeps its proof, because the pages the
        // peer acknowledged really did cross.
        if (!round.superseded) {
          await _persistPartialSend(
            peerDeviceId: peer.deviceId,
            epoch: myEpoch,
            previous: previous,
            sent: sent,
          );
        }
        rethrow;
      }
    } catch (error, stack) {
      // A round that yielded does not report: the socket it had is being torn
      // down under it, so every exception from here on is the consequence of
      // that decision, not evidence about the peer. Persisting one would put a
      // failure on the card for a session that is about to succeed elsewhere.
      // A cancelled or expired round is classified by [syncWithPeer] from the
      // round's own stop reason, not from whatever the closed socket threw.
      if (round.cancelled) return null;
      // The other side stopped *its* session: that is a cancellation, not a
      // failure, and it is reported as one. Everything the peer acknowledged
      // before stopping stays; the rest retries next round.
      if (error is SyncClientException &&
          error.message == 'sync_session_cancelled') {
        return await _finish(_cancelledInitiatorReport(round), peer: peer);
      }
      // The machine summary stays for the logs; the card and the persisted
      // record get the classified reason instead, so no exception text (with
      // the peer's address) is ever rendered.
      debugPrint(
        'sync: session with ${peer.deviceId} failed: '
        '${redactSyncText('$error')}\n$stack',
      );
      return await _finish(
        SyncSessionReport(
          success: false,
          summary: 'error:$error',
          failure: _failureReason(error),
        ),
        peer: peer,
      );
    } finally {
      session.close();
      if (identical(round.session, session)) round.session = null;
      // The round is over, so the files it advertised for the peer are no longer
      // promised to anyone: the peer's own reverse pulls inside this round are
      // done by now (they run inside the push beat, before this device's fetch
      // beat), and a table that outlived the round would answer a later request
      // from a walk taken before the user switched the workspace off.
      dataPlane.clearFilePublication(peer.deviceId);
      onStateChanged();
    }
  }

  // ---- responder role (SyncServerHandler) ----

  @override
  Future<Object> handleHello(
    String peerDeviceId,
    SyncHello initiatorHello, {
    required SyncAdmission admission,
  }) async {
    _sweepSessions();
    // The peer is starting a new session: whatever it was told about the last
    // one being cancelled is history, and the next beat must belong to this one.
    _cancelledPeers.remove(peerDeviceId);
    // A new session replaces the previous session's advertisement: it was
    // published *inside* that session and is not this one's promise. Cleared at
    // the hello rather than at the beat that published it, because the initiator
    // pulls the files this device advertised *after* the fetch response — a table
    // dropped when that response was written would 404 the very pull it exists
    // for.
    dataPlane.clearFilePublication(peerDeviceId);
    // The authenticated identity is the only one this session may act as:
    // [peerDeviceId] is the device whose per-peer secret authenticated the
    // request, and a hello body naming some other paired device would
    // otherwise look up, plan against and store the session under that
    // device's checkpoint — substituting the caller's plan into the named
    // peer's next fetch beat and holding the single session slot under a
    // foreign name.
    if (initiatorHello.deviceId != peerDeviceId) {
      return const SyncHelloRefusal(
        SyncRefusalReason.identityMismatch,
        'The hello names a device other than the authenticated caller.',
      );
    }
    if (initiatorHello.protocolVersion != kSyncProtocolVersion) {
      return const SyncHelloRefusal(
        SyncRefusalReason.protocolUnknown,
        'This device speaks a different sync protocol. Update it first.',
      );
    }
    if (initiatorHello.schemaVersion > dataPlane.schemaVersion) {
      return const SyncHelloRefusal(
        SyncRefusalReason.peerSchemaNewer,
        'The other device has a newer database schema. Update this device '
        'before syncing.',
      );
    }
    final peerRecord = await store.findPeer(initiatorHello.deviceId);
    if (peerRecord == null) {
      return const SyncHelloRefusal(
        SyncRefusalReason.notPaired,
        'This device is not paired with the caller.',
      );
    }
    final active = _sessions.isEmpty ? null : _sessions.keys.first;
    if (active != null && active != initiatorHello.deviceId) {
      return const SyncHelloRefusal(
        SyncRefusalReason.busy,
        'Another sync session is already running.',
      );
    }
    // This device is initiating to the caller right now. Answering would give
    // the pair two sessions, each advancing the same checkpoint file from the
    // copy it read, so the later write would discard the other's advance — but
    // only once the local round is a *session*. A round that has not heard the
    // peer's hello has proved nothing, while this hello just proved the peer
    // reaches this device: when only one direction is reachable, refusing it made
    // both devices fail forever while the reachable direction sat idle (the
    // local dial times out, and every retry collides with the same refusal).
    // The arriving hello therefore wins over a round that is still dialing, and
    // the local round is cancelled before this handler awaits anything. The
    // session this builds is then a *yielded* one: it is a bet that the peer's
    // own client is still there to drive it, which is why one that is never
    // touched is dropped again (see [kYieldedSessionTtl]).
    final round = _initiatorRounds[initiatorHello.deviceId];
    final yielded = round != null && !round.answered;
    if (round != null) {
      if (round.answered) {
        return const SyncHelloRefusal(
          SyncRefusalReason.busy,
          'This device is already syncing with you.',
        );
      }
      // Superseded, not cancelled: the peer's own session with this device is
      // taking over, so this round reports nothing ([_superseded]) and must not
      // be painted as a user cancel or count as the pair's outcome.
      round.supersede();
    }

    // The caller's self-reported name, mirrored onto the record before the plan
    // is built: without this the pairing keeps whichever name it took at the
    // handshake — the placeholder, on a phone paired before this build. The
    // initiator mirrors our name through `_refreshPeerName` in its own half of
    // the same session. A user's `customName` is never touched.
    final refreshedPeer = await _refreshPeerName(
      initiatorHello.deviceId,
      initiatorHello.deviceName,
    );

    // Read before the manifest: the rows this device withholds are what the
    // manifest leaves out, and what the response hello has to announce so the
    // caller does not read their absence as a deletion.
    final myHeld = await _heldBusinessKeys();
    final myManifest = await dataPlane.buildManifest(
      withheldKeys: {...myHeld.manual, ...myHeld.factory},
    );
    // One pair, epoch first: see [SyncStore.loadSession].
    final opened = await store.loadSession(initiatorHello.deviceId);
    final checkpoint = opened.previous;
    final myClockUs = clockUs();
    final myEpoch = opened.epoch;
    // What the initiator reports it could not apply decides whether its silence
    // about a conversation or a business row means "deleted there" or "never
    // arrived there".
    final peerUnapplied = initiatorHello.unappliedConversations.toSet();
    // A different epoch means the caller's database was bulk-replaced: its
    // missing rows were dropped, not deleted, so none of its absences may
    // justify a deletion here.
    final peerReplaced = initiatorHello.epoch != checkpoint.peerEpoch;
    // The manual holds of both sides: bilateral, so the session keeps them —
    // the fetch beat and the skill pairing apply rows long after this plan was
    // made, and an incoming row for one of these keys is never written. The
    // factory sets are not kept this way: they are send side only, and the
    // apply's LWW is what lets a real row replace one.
    final manualSkipKeys = {...myHeld.manual, ...initiatorHello.localOnly};
    var plan = composeConversationPlan(
      mine: myManifest,
      peers: initiatorHello.manifest,
      checkpoint: checkpoint,
      peerUnapplied: peerUnapplied,
      announced: initiatorHello.deletedConversations,
      peerReplaced: peerReplaced,
    );
    var businessPlan = _keepRowsPeerMayNeverHaveSeen(
      planBusinessSync(
        mine: myManifest,
        peers: initiatorHello.manifest,
        checkpoint: checkpoint,
        localOnly: manualSkipKeys,
        mineNotOffered: myHeld.factory,
        peersNotOffered: initiatorHello.heldNotOffered.toSet(),
      ),
      initiatorHello.unappliedBusiness,
    );
    if (peerReplaced) businessPlan = _keepInsteadOfDelete(businessPlan);
    final session = _ResponderSession(
      initiatorHello: initiatorHello,
      plan: plan,
      businessPlan: businessPlan,
      skillPlan: planSkillContentSync(
        mine: myManifest,
        peers: initiatorHello.manifest,
        checkpoint: checkpoint,
        skillWire: SyncDataPlane.skillWire,
      ),
      myManifest: myManifest,
      checkpoint: checkpoint,
      epochAtHello: myEpoch,
      businessSkipKeys: manualSkipKeys,
      startedAt: now(),
      clockSkewMs: _clockSkewMs(myClockUs, initiatorHello.clockUs),
      peerReplaced: peerReplaced,
      yielded: yielded,
    );
    // The commit: installing the session is what makes every later beat of this
    // exchange possible, so it is the point past which a cancelled hello must
    // not go. Everything above it is planning; everything below it is that
    // plan being promised to the peer.
    admission.check();
    _sessions[initiatorHello.deviceId]?.closeReverse();
    _sessions[initiatorHello.deviceId] = session;
    // This session now owns the peer's progress entry: the round it superseded
    // may still be unwinding, and its exit must not take this entry with it.
    _claimProgress(initiatorHello.deviceId, session);
    session.trace = _openSessionLog(
      peerId: initiatorHello.deviceId,
      // The record as the refresh left it (see `_refreshPeerName`): the entry
      // that records this session should carry the name the caller just
      // reported, not the one the record held before the hello.
      peerName: (refreshedPeer ?? peerRecord).displayName,
      role: 'responder',
      startedAt: session.startedAt,
    );
    _assertSessionInvariants();
    // The called side publishes its own beats too (S2a): the provider reads
    // this map for both roles, so the card that shows "the phone is syncing
    // with me" is the same map that shows "I am syncing with the phone". The
    // total is what the caller's plan says it will push here, so the count runs
    // instead of a bare spinner. `receiving` and not `exchanging`: the plan is
    // made, and this side is now waiting for the caller's rows.
    _setProgress(
      session,
      initiatorHello.deviceId,
      SyncSessionPhase.receiving,
      total: session.incomingConversations,
    );
    return SyncHello(
      protocolVersion: kSyncProtocolVersion,
      schemaVersion: dataPlane.schemaVersion,
      deviceId: identity.deviceId,
      deviceName: identity.name,
      platform: platformTag(),
      manifest: myManifest,
      clockUs: myClockUs,
      // The responder answers with the same report: it too may have deferred
      // an apply, and the initiator needs it before it plans.
      unappliedConversations: checkpoint.unappliedConversations,
      unappliedBusiness: checkpoint.unappliedBusiness,
      deletedConversations: _deletionsToAnnounce(checkpoint, myManifest),
      epoch: myEpoch,
      // The caller has to know which of this device's rows are held rather
      // than deleted: it plans from this hello, and one of its absences here is
      // a row this device chose to keep. The factory rows are announced
      // separately because they are only send-side withheld.
      localOnly: myHeld.manual.toList(growable: false),
      heldNotOffered: myHeld.factory.toList(growable: false),
    );
  }

  @override
  Future<SyncApplyAck> handleApplySubtrees(
    String peerDeviceId,
    SyncDeltaBatch batch, {
    required SyncAdmission admission,
  }) async {
    final session = _liveSession(peerDeviceId);
    // A push arrives once per page, so this beat is not exclusive: the rule the
    // fetch beat enforces is "a push came first", not "one push only". A page is
    // idempotent (its rows apply by clock), and the session's counters
    // accumulate across pages by construction.
    // The peer's client is alive and pushing: a session this device accepted by
    // yielding its own dial is no longer a bet (see [kYieldedSessionTtl]), and a
    // beat in flight means the idle sweep must leave this session alone however
    // long it runs.
    _beginBeat(session);
    try {
      return await _applyPushedBatch(peerDeviceId, session, batch, admission);
    } finally {
      _endBeat(session);
      _assertSessionInvariants();
    }
  }

  Future<SyncApplyAck> _applyPushedBatch(
    String peerDeviceId,
    _ResponderSession session,
    SyncDeltaBatch batch,
    SyncAdmission admission,
  ) async {
    // The fetch beat answers the same peer on the same session, and it reads the
    // ledger this beat produces. Marked before any await, so a fetch that
    // arrives while the push is still running is refused rather than answered
    // from a half-written session.
    session.pushSeen = true;
    _rememberPublished(batch.assets);
    // The session-level work — skill hashes, the business apply, the workspace
    // walk and the ledger it produces — runs once per session, on the first push
    // beat. Every page applies its own rows, but a later page must not run the
    // tail again: the ledger it would recompute is the one the checkpoint saves,
    // and recomputing it against that page's empty tables throws the first
    // beat's agreement away.
    //
    // Keyed on the beat rather than on what the beat carries: a session whose
    // push holds nothing but conversations still has a tail to run (an empty
    // one), and it is the first beat that runs it.
    final firstBeat = session.pushBeats == 0;
    session.pushBeats++;

    // Blob beat, responder side. The initiator pushed rows before the fetch
    // beat, so anything those rows reference has to arrive now — and the only
    // way here is back over the initiator's own listener, whose address this
    // device stored when the pair was made. A refused connection is not fatal:
    // the blobs go pending and the rows still apply (a skill record waits).
    final mySkillHashes = firstBeat
        ? await dataPlane.skillDirHashes()
        : const <String, String>{};
    // Skills travel on the session's first beat only. A later page carries no
    // hashes to judge them against, and a plan made from nothing would defer
    // every skill the first beat had already installed.
    final adoptions = firstBeat
        ? _planSkillAdoptions(
            plan: session.skillPlan,
            mine: session.myManifest,
            peers: session.initiatorHello.manifest,
            peerSkillHashes: batch.skillHashes,
            mySkillHashes: mySkillHashes,
            myDeviceId: identity.deviceId,
            peerDeviceId: peerDeviceId,
          )
        : _SkillAdoptionPlan();
    final neededAssets = await dataPlane.neededFileBlobs(batch.assets);
    final wanted = _foldBlobWanted([
      ...neededAssets,
      ...adoptions.wanted,
    ], session.checkpoint.pendingBlobs.values);
    // The write lane serializes pages. Share one reverse dial across blobs and
    // all file root kinds, opening it lazily on the first actual pull.
    final reverse = wanted.isEmpty
        ? null
        : await _reverseConnection(peerDeviceId, session);
    var outcomes = const <String, SyncSubtreeApplyOutcome>{};
    // The bytes are counted as the page arrives, before the apply: the apply is
    // the slow half of this beat, and a count that only moved afterwards would
    // be the same "0 B while it thinks" the initiator's label was fixed for.
    session.receivedBytes += batch.subtrees.fold<int>(
      0,
      (sum, subtree) => sum + conversationWireBytes(subtree),
    );
    _setProgress(
      session,
      peerDeviceId,
      SyncSessionPhase.receiving,
      done: session.outcomes.length,
      total: session.incomingConversations,
      bytes: session.receivedBytes,
    );
    try {
      final beatPull = reverse == null
          ? _unreachableBlobPull(wanted.values.toList())
          : await _pullBlobs(
              wanted.values.toList(),
              reverse,
              cancelled: () => !admission.alive,
              onProgress: (done, total) => _setProgress(
                session,
                peerDeviceId,
                SyncSessionPhase.files,
                done: done,
                total: total,
              ),
            );
      if (firstBeat) {
        session.blobPull = beatPull;
      } else {
        // A later page's references still have to be pulled, and a failure
        // still has to become a pending blob: what must not happen is the
        // first page's outcome being replaced by this one's.
        session.blobPull.absorb(beatPull);
      }
      session.deferredSkills = {
        // A body that landed on this beat stops being deferred; the plain
        // union would keep it deferred for a session, and assigning alone
        // would drop what an earlier page deferred.
        ...session.deferredSkills.difference(beatPull.landedSkillIds),
        ...adoptions.deferred,
        for (final id in adoptions.wantedSkillIds)
          if (!session.blobPull.landedSkillIds.contains(id)) id,
      };
      // Only the first beat judges skills, so only the first beat may name
      // conflicts: assigning an empty plan's verdict here erases the set the beat
      // that actually compared them produced, and the report then says a lost
      // local skill body was nothing.
      if (firstBeat) {
        session.skillConflicts = adoptions.conflicts;
      }

      // Kept for the checkpoint advance one beat later: a `peerSends` entry
      // describes the payload that arrived, never the local state the merge
      // leaves behind (which also carries rows written here mid-session), and
      // the fetch beat no longer has this batch in hand. A conversation that
      // arrives in several pages accumulates here, because the entry needs every
      // row the transfer carried — not only the last page's.
      for (final subtree in batch.subtrees) {
        final id = subtree.conversation['id'] as String;
        final progress = session.receivedTransfers[id] ??= _TransferProgress();
        final prior = session.checkpoint.conversations[id];
        // A cursor on the entry is the earlier session's proof; without its
        // rows this transfer would record only what arrived after it.
        if (!progress.seeded && prior?.cursor != null) {
          progress.seed(prior!.rows);
        }
        progress.addPage(subtree, after: null);
      }

      outcomes = await dataPlane.applySubtrees(
        batch.subtrees,
        myDeviceId: identity.deviceId,
        peerDeviceId: peerDeviceId,
        // The apply is the one place a push beat can run long: one transaction
        // per conversation. The check is between transactions (never inside
        // one), so a cancelled beat finishes the conversation it is on and
        // starts none after it.
        cancelled: () => !admission.alive,
        // The responder's entries are composed from the payload that arrived,
        // never from this digest, and computing it reads every family of the
        // conversation — the whole content, per page.
        composeDigest: false,
        checkpointRowsByConversation: _rowsOf(
          session.checkpoint,
          // A replaced caller's absences prove nothing about this device's rows.
          session.peerReplaced
              ? const <String>{}
              : {
                  for (final subtree in batch.subtrees)
                    subtree.conversation['id'] as String,
                },
          // Same protection as on the initiator's side: a conversation the
          // caller said it could not apply proves nothing about the caller's
          // rows.
          unconfirmed: session.initiatorHello.unappliedConversations.toSet(),
        ),
      );
      session.outcomes.addAll(outcomes);
      _setProgress(
        session,
        peerDeviceId,
        SyncSessionPhase.receiving,
        done: session.outcomes.length,
        total: session.incomingConversations,
        bytes: session.receivedBytes,
      );
      // Same rule as the initiator's side: the advertisement (not the pull
      // outcome) owns the reference set, scoped to revisions this apply wrote.
      await dataPlane.registerLandedAssets(
        subtrees: batch.subtrees,
        outcomes: outcomes,
        advertisedByUri: {for (final entry in batch.assets) entry.key: entry},
      );
      // Business rows arrive in the same push; the responder's own plan already
      // decided what it needs from the initiator, so this is purely an apply.
      // One push per session, so the payload is kept as-is for the checkpoint
      // and the report.
      final applicable = dataPlane.withoutDeferredBodies(batch.business, {
        SyncDataPlane.skillWire: session.deferredSkills,
      });
      // Kept un-stripped beside it: a skill body the initiator pushes after the
      // acknowledgement arrives with its record already filtered out here, and
      // the push has to be able to put it back (slice 24).
      if (firstBeat) {
        // Kept un-stripped beside it: a skill body the initiator pushes after
        // the acknowledgement arrives with its record already filtered out
        // here, and the push has to be able to put it back (slice 24).
        session.pushedBusiness = batch.business;
        session.receivedBusiness = applicable;
      }
      admission.check();
      if (firstBeat) {
        session.businessOutcome = await dataPlane.applyBusiness(
          applicable,
          myDeviceId: identity.deviceId,
          peerDeviceId: peerDeviceId,
          // The caller's plan already leaves out what either side withholds;
          // this is the gate that keeps a row this device holds from being
          // written over if some later path ever pushes one anyway.
          skipKeys: session.businessSkipKeys,
        );
      }
      await _reloadAfterLandedBlobs(session.blobPull);

      // Workspace files (slice 18), this side of the push beat. The walk runs
      // after the business apply because a workspace record that just arrived
      // is what makes its folder this device's to populate — and its index is
      // then empty, which is exactly what tells the plan to fetch everything
      // the caller advertised.
      if (firstBeat) {
        for (final kind in dataPlane.filePlanes.keys) {
          final snapshots = await dataPlane.fileSnapshots(
            kind,
            includeRoots: {
              ..._ledgerOf(session.checkpoint, kind).keys,
              ..._peerTablesOf(batch, kind).keys,
            },
          );
          session.fileOutcomes[kind] = await dataPlane.applyFiles(
            kind: kind,
            myDeviceId: identity.deviceId,
            peerDeviceId: peerDeviceId,
            mine: snapshots,
            peerTables: _peerTablesOf(batch, kind),
            ledger: _ledgerOf(session.checkpoint, kind),
            allowDeletes: !session.peerReplaced,
            // Per file, because that is the commit: a landing that has not
            // started is not owed once the beat is cancelled, while one already
            // landing is atomic (staging, then a rename).
            cancelled: () => !admission.alive,
            // Lazy and single-flight across all three file root kinds and
            // concurrent workers: settled roots open no reverse dial, and a
            // failed dial switches remaining pulls to forward pushes.
            fetch: (session.reverseAttempted && session.reverse == null)
                ? null
                : (rootId, relPath, destination) async {
                    final conn = await _reverseConnection(
                      peerDeviceId,
                      session,
                    );
                    if (conn == null) {
                      throw const SocketException(
                        'reverse connection unavailable',
                      );
                    }
                    return conn.fetchFile(
                      kind: kind,
                      rootId: rootId,
                      relPath: relPath,
                      destination: destination,
                    );
                  },
            // The same per-file beat the initiator publishes on its own walk:
            // this device's walk fetches the caller's files one at a time inside
            // the push beat, and a media-heavy root can hold it open for longer
            // than the stall window.
            onProgress: (done, total, bytes) => _setProgress(
              session,
              peerDeviceId,
              SyncSessionPhase.files,
              done: done,
              total: total,
              bytes: bytes,
            ),
          );
        }
        // A plugin folder whose files landed on this beat is code no page here
        // has loaded: same reload as the initiator's side, one kind over.
        final landedPluginRoots =
            session.fileOutcomes[SyncFileRootKind.pluginFolder]?.landedRoots ??
            const <String>{};
        if (landedPluginRoots.isNotEmpty) {
          await dataPlane.reloadBusiness(
            landedPluginFolders: landedPluginRoots,
          );
        }
      }
      // Whatever this beat could not land becomes the ask the initiator answers
      // before its fetch beat (slice 23). Every pair named here was advertised
      // in `batch`, so this set is exactly, and only, the writes this session
      // may accept — see [handlePutWorkspaceFile].
      if (firstBeat) {
        // One bounded list, built once: the ask is peer input as soon as it
        // leaves this device (see [kMaxWorkspaceRequestsPerSession]). An entry
        // that falls off is simply not asked for this session; its ledger entry
        // stays unadvanced and the next session asks again.
        final asks = <String, SyncFileRequest>{};
        for (final kindEntry in session.fileOutcomes.entries) {
          final plane = dataPlane.filePlane(kindEntry.key);
          if (plane == null) continue;
          for (final root in kindEntry.value.unlanded.entries) {
            for (final file in root.value.entries) {
              asks[plane.serveKey(root.key, file.key)] = SyncFileRequest(
                kind: kindEntry.key,
                rootId: root.key,
                relPath: file.key,
                stamp: file.value,
              );
            }
          }
        }
        mergeCappedRequests(
          session.fileRequests,
          asks,
          maxWorkspaceRequestsPerSession,
        );
      }
      // Which of those requests, if they land, will *replace a local edit*
      // (`peerWins`). Only the plan knows — the request carries the version, not
      // the action — and the landing is the moment the edit is actually lost, so
      // the set is kept until then and the report counts what landed.
      if (firstBeat) {
        for (final outcome in session.fileOutcomes.values) {
          session.fileReplacements.addAll(outcome.replacedUnlanded);
        }
      }
    } catch (_) {
      session.closeReverse();
      rethrow;
    }
    // The acknowledgement the initiator's checkpoint advance needs: which
    // conversations were accepted but not applied, whether the business
    // apply as a whole was deferred, and which skill records were stripped
    // because their body did not land.
    final deferredSkills = {
      for (final row
          in batch.business.entities[SyncDataPlane.skillWire] ?? const [])
        if (row['id'] is String &&
            session.deferredSkills.contains(row['id'] as String))
          row['id'] as String,
    };
    // Everything this beat planned and could not land becomes the ask the
    // initiator answers over the connection it already holds (slice 24). The
    // set is built from the manifest the initiator itself sent — or asked for in
    // an earlier session and still owes — so it is exactly, and only, the blobs
    // this session may accept. See [handlePutBlob].
    session.blobRequests.addAll({
      for (final entry in session.blobPull.failed.values) entry.target: entry,
    });
    return SyncApplyAck(
      applied: outcomes.length,
      deferred: {
        for (final entry in outcomes.entries)
          if (entry.value.deferred) entry.key,
      },
      businessDeferred: session.businessOutcome?.deferred ?? false,
      // What this device holds from the push. The initiator's checkpoint treats
      // this as the receipt for a row it sent: the apply is otherwise blind to
      // per-key rejection, and a row dropped here would look, one session later,
      // exactly like a row the initiator deleted.
      businessAccepted: session.businessOutcome?.acceptedKeys ?? const {},
      deferredSkills: deferredSkills,
      // Files this side wanted and could not take: the initiator pushes them
      // over the connection it already holds, which is the direction that is
      // known to work.
      fileRequests: session.fileRequests.values.toList(growable: false),
      // The same for blobs, which is what carries a message's images to the
      // side that cannot be dialled back.
      blobRequests: session.blobRequests.values.toList(growable: false),
    );
  }

  /// Probe only once, lazily on the first actual blob or file pull.
  /// Concurrent workers share the in-flight probe. A failed probe switches
  /// subsequent pulls to the authenticated push fallback until the next hello.
  /// No writes are retried.
  Future<SyncClientSession?> _reverseConnection(
    String peerDeviceId,
    _ResponderSession session,
  ) {
    if (session.reverseAttempted) return Future.value(session.reverse);
    return session._reversePending ??= _dialReverse(peerDeviceId, session);
  }

  Future<SyncClientSession?> _dialReverse(
    String peerDeviceId,
    _ResponderSession session,
  ) async {
    try {
      if (session.ended || session.cancelling) return null;
      final peer = await store.findPeer(peerDeviceId);
      if (peer == null ||
          session.ended ||
          session.cancelling ||
          !identical(_sessions[peerDeviceId], session)) {
        return null;
      }
      final opened = client.openSession(peer);
      session.reverse = opened;
      await opened.ping();
      if (session.ended ||
          session.cancelling ||
          !identical(_sessions[peerDeviceId], session)) {
        session.closeReverse();
        return null;
      }
      return session.reverse;
    } catch (error) {
      debugPrint(
        'sync: dialling back $peerDeviceId failed: '
        '${redactSyncText('$error')}',
      );
      session.closeReverse();
      return null;
    } finally {
      session.reverseAttempted = true;
      session._reversePending = null;
    }
  }

  /// Everything a peer owes this device when it cannot be dialed back: every
  /// wanted blob stays pending (the rows still apply — a conversation is still
  /// a conversation without its picture), and no workspace file can move,
  /// which the content plan records by keeping every ledger entry.
  _BlobPullOutcome _unreachableBlobPull(List<SyncBlobEntry> wanted) {
    final outcome = _BlobPullOutcome();
    for (final entry in wanted) {
      outcome.failed[entry.target] = entry;
    }
    return outcome;
  }

  @override
  Future<SyncDeltaBatch> handleFetchSubtrees(
    String peerDeviceId,
    SyncFetchRequest request, {
    required SyncAdmission admission,
  }) async {
    final session = _liveSession(peerDeviceId);
    // The fetch beat is the second half of one push: the initiator pushes, then
    // asks for what it lacks. A fetch that arrives first is not a session, and
    // answering it would persist a checkpoint built on nothing — the responder's
    // workspace ledger is produced by the push, so this beat would write an empty
    // one, and the next session would read "we never agreed about these files"
    // and re-transfer, or read a file that was deleted here as one the peer never
    // had.
    if (!session.pushSeen) throw const SyncRequestRefusal.pushRequired();
    _beginBeat(session);
    try {
      return await _serveFetchSubtrees(
        peerDeviceId,
        session,
        request,
        admission,
      );
    } finally {
      _endBeat(session);
      _assertSessionInvariants();
    }
  }

  Future<SyncDeltaBatch> _serveFetchSubtrees(
    String peerDeviceId,
    _ResponderSession session,
    SyncFetchRequest request,
    SyncAdmission admission,
  ) async {
    // The fetch beat is this side's *sending* half: it reads its own rows and
    // packs them into the response. Published with the same vocabulary as the
    // initiator's push, so the card that shows "Sending 4/12" means the same
    // thing whichever device started the session.
    _setProgress(session, peerDeviceId, SyncSessionPhase.preparing);
    final outgoing = <SyncSubtreePayload>[];
    final skipped = <String>{};
    var servedBytes = 0;
    for (final id in request.conversationIds) {
      if (await dataPlane.isStreaming(id)) {
        skipped.add(id);
        continue;
      }
      final subtree = await dataPlane.readSubtree(id);
      if (subtree == null) {
        skipped.add(id);
        continue;
      }
      outgoing.add(subtree);
      servedBytes += conversationWireBytes(subtree);
      _setProgress(
        session,
        peerDeviceId,
        SyncSessionPhase.sending,
        done: outgoing.length,
        total: request.conversationIds.length,
        bytes: servedBytes,
      );
    }
    final delivered = {
      for (final subtree in outgoing) subtree.conversation['id'] as String,
    };
    final missing = request.conversationIds.toSet().difference(delivered);

    final businessRead = await dataPlane.readBusinessRows(
      entityIds: {
        for (final entry in request.entityIds.entries)
          entry.key: entry.value.toSet(),
      },
      preferenceKeys: request.preferenceKeys.toSet(),
      // A row the *user* holds is not served, however it was asked for: the
      // request names what the peer wants, and the peer is not the one deciding
      // what leaves this machine. A factory-held row is not served either — the
      // business store's own read filter keeps it back.
      skipKeys: session.businessSkipKeys,
    );

    // The last stretch of the session is its own writes: deletions, the
    // checkpoint, the report. The same phase word the initiator uses.
    _setProgress(session, peerDeviceId, SyncSessionPhase.applying);
    final deleted = <String>{};
    final failedDeletes = <String>{};
    final blockedDeletes = <String>{};
    // The deletion loops are the last stretch of state changes before the
    // checkpoint, and each deletion is idempotent against the plan that asked
    // for it ("still stands" re-reads the row), so one check before the loop is
    // the boundary: a beat cancelled here removes nothing further and records
    // the rest as failed, which the next session re-plans.
    final deletionsAllowed = admission.alive;
    for (final item in session.plan) {
      if (!deletionsAllowed) break;
      if (item.action != SyncConvAction.iDelete) continue;
      if (!await _conversationDeletionStillStands(
        item.conversationId,
        session.checkpoint,
        session.initiatorHello.deletedConversations,
      )) {
        blockedDeletes.add(item.conversationId);
        failedDeletes.add(item.conversationId);
        continue;
      }
      final ok = await dataPlane.deleteConversation(item.conversationId);
      (ok ? deleted : failedDeletes).add(item.conversationId);
    }
    if (deleted.isNotEmpty) await dataPlane.reload();

    // The same one-read batch as the initiator's side: the deletion guard and
    // the checkpoint advance ask the same question about the same rows.
    final localDirectoryHashes = await dataPlane.readDirectoryHashesByKey(
      _directoryRowsOf(session.businessPlan),
    );
    final deletedBusiness = <String>{};
    final blockedBusinessDeletes = <String>{};
    final deletedSkillIds = <String>{};
    var keptWorkspaceFolders = 0;
    var removedPluginRows = 0;
    for (final item in session.businessPlan) {
      if (!deletionsAllowed) break;
      if (item.action != SyncConvAction.iDelete) continue;
      final key = syncBusinessKey(item.kindWire, item.id);
      if (!await _businessDeletionStillStands(
        item.kindWire,
        item.id,
        session.checkpoint,
        localDirectoryHashes,
      )) {
        blockedBusinessDeletes.add(key);
        continue;
      }
      final outcome = await dataPlane.deleteBusinessRow(
        item.kindWire,
        item.id,
        agreedFiles:
            session.checkpoint.workspaceFiles[item.id] ??
            const <String, SyncAgreedFile>{},
      );
      if (outcome.removed) deletedBusiness.add(key);
      if (outcome.folderKept) keptWorkspaceFolders++;
      if (outcome.removed && item.kindWire == SyncDataPlane.skillWire) {
        deletedSkillIds.add(item.id);
      }
      // The row is what makes a plugin exist; see the initiator's loop.
      if (outcome.removed && item.kindWire == SyncDataPlane.pluginWire) {
        removedPluginRows++;
      }
    }
    // Deletions bypass BusinessPreferences, so refresh the in-memory view the
    // providers read; the apply above only refreshes when it wrote a row.
    if (deletedBusiness.isNotEmpty) await dataPlane.reloadBusiness();

    final next = await _advanceCheckpoint(
      myManifest: session.myManifest,
      previous: session.checkpoint,
      plan: session.plan,
      outcomes: session.outcomes,
      deletedIds: deleted,
      failedDeletes: failedDeletes,
      // The initiator's report covers its own deferred applies, which must not
      // advance unconfirmed state here either.
      peerDeferredConversations: session.initiatorHello.unappliedConversations
          .toSet(),
      // What the initiator pushed, for the arms that record an arrival.
      receivedTransfers: session.receivedTransfers,
      // The fetch response is never acknowledged, so a conversation this beat
      // sends back is not state the peer holds. Advancing it would make the
      // next session read the peer's missing copy as a deletion and destroy
      // the only remaining one; the entry appears one session later, when both
      // manifests agree (`none`).
      sendsConfirmed: false,
    );
    // The skill body hashes that travel with the response, read once. The
    // checkpoint entry for a skill has to name the hash the initiator was told
    // about, and a second read further down would let a directory edit land
    // between the two and record a hash no peer ever heard of.
    final sentSkillIds = {
      for (final row
          in businessRead.payload.entities[SyncDataPlane.skillWire] ?? const [])
        if (row['id'] is String) row['id'] as String,
    };
    final mySkillHashes = await dataPlane.skillDirHashes();
    final responseSkillHashes = {
      for (final id in sentSkillIds)
        if (mySkillHashes[id] != null) id: mySkillHashes[id]!,
    };
    final nextBusiness = await _advanceBusinessCheckpoint(
      previous: session.checkpoint,
      plan: session.businessPlan,
      // What this device actually packed into the response; a row the plan
      // promised but the read did not deliver stays at its previous entry.
      sentKeys: businessRead.keys,
      sentBusiness: businessRead.payload,
      sentDirectoryHashes: SyncDataPlane.directoryHashesByKey({
        SyncDataPlane.skillWire: responseSkillHashes,
      }),
      localDirectoryHashes: localDirectoryHashes,
      receivedKeys: dataPlane.businessKeysOf(session.receivedBusiness),
      peerAdvertised: _manifestEntries(session.initiatorHello.manifest),
      // The initiator never acknowledges the fetch response, so this beat's
      // sends have no receipt at all — `sendsConfirmed: false` already keeps
      // their entries where they are.
      peerAcceptedKeys: const {},
      applyDeferred: session.businessOutcome?.deferred ?? false,
      peerApplyDeferred: session.initiatorHello.unappliedBusiness,
      // The fetch response is not acknowledged: this beat's sends stay
      // unconfirmed and are healed by `none` once the peer's manifest shows
      // them.
      sendsConfirmed: false,
    );
    final skillHashes = await _advanceSkillHashes(
      previous: session.checkpoint,
      plan: session.skillPlan,
      deferredSkills: session.deferredSkills,
      deletedSkills: deletedSkillIds,
      localHashes: mySkillHashes,
    );
    // The response batch carries this side's blob manifest for exactly what it
    // is sending, so the initiator can pull the same way this device just did.
    final responseAssets = await _advertiseBlobs(
      subtrees: outgoing,
      business: businessRead.payload,
    );
    // Workspace content, this side of the fetch beat (slice 18). The walk is
    // fresh here — after the push beat's own transfers landed — because this
    // table is what tells the initiator what this device now holds: a stale one
    // would leave its ledger permanently behind, and it would re-offer the same
    // files every session.
    final fileTables = <SyncFileRootKind, SyncWorkspaceFileTables>{};
    final droppedRoots = <SyncFileRootKind, int>{};
    for (final kind in dataPlane.filePlanes.keys) {
      final snapshots = await dataPlane.fileSnapshots(
        kind,
        includeRoots: _ledgerOf(session.checkpoint, kind).keys.toSet(),
      );
      dataPlane.publishFiles(peerDeviceId, kind, snapshots);
      final advertised = dataPlane.fileTables(kind, snapshots);
      fileTables[kind] = advertised.tables;
      droppedRoots[kind] = advertised.droppedRoots;
    }
    final responseBatch = SyncDeltaBatch(
      outgoing,
      business: businessRead.payload,
      assets: responseAssets,
      skillHashes: responseSkillHashes,
      workspaceFiles:
          fileTables[SyncFileRootKind.workspace] ??
          const <String, SyncWorkspaceFileTable>{},
      sessionFiles:
          fileTables[SyncFileRootKind.sessionOutputs] ??
          const <String, SyncWorkspaceFileTable>{},
      pluginFiles:
          fileTables[SyncFileRootKind.pluginFolder] ??
          const <String, SyncWorkspaceFileTable>{},
    );
    // The user stopped this session while the beat was in flight. Nothing below
    // may promise the peer a completed session: no success report and no
    // last-synced stamp. The refusal ends the beat, [_endBeat] finalizes it as
    // cancelled and leaves the tombstone, and the initiator reports a
    // cancellation instead of a failure.
    if (session.cancelling) {
      throw const SyncRequestRefusal.sessionCancelled();
    }
    // The last commit of the session, and the only one that must never happen
    // after the deadline: the checkpoint is what both sides plan their next
    // session from, so a cancelled beat that wrote it would advance state the
    // peer was told (504) never arrived. Everything after this point is one
    // unwind — the peer record, the report and the session removal describe the
    // outcome the file now holds.
    // A plugin folder files were *pushed* into this session: those landings
    // happen after the push beat's own apply, so the reload is owed here, one
    // kind over from the fetch-side one.
    final pushedPluginRoots = <String>{
      ...?session.pushedFiles[SyncFileRootKind.pluginFolder]?.keys,
      ...?session.pushedWriteRoots[SyncFileRootKind.pluginFolder],
    };
    if (pushedPluginRoots.isNotEmpty) {
      await dataPlane.reloadBusiness(landedPluginFolders: pushedPluginRoots);
    }
    admission.check();
    await store.saveCheckpointUnlessReplaced(
      peerDeviceId,
      epochAtHello: session.epochAtHello,
      checkpoint: SyncCheckpoint(
        next.conversations,
        entities: nextBusiness.entities,
        preferences: nextBusiness.preferences,
        pendingBlobs: session.blobPull.failed,
        skillHashes: skillHashes,
        // What this session's file plane demonstrably agreed, finalised here
        // because this beat is the last place every transfer is known: the push
        // beat's ledger, plus every file the initiator pushed after it could not
        // be fetched (slice 23).
        //
        // The rule is that the side which *lands* a file advances its entry —
        // not the side that sends it, which cannot know whether its bytes
        // arrived, and not the beat that ran before the file existed.
        //
        // The push is the only producer of the ledger's base, and this beat is
        // refused without it (`push_required`), so the outcome is not optional:
        // `?? const {}` here would erase everything both sides had agreed — the
        // review's second finding — and an empty ledger reads as "never agreed",
        // not as "nothing to say".
        workspaceFiles: _finalFileLedger(session, SyncFileRootKind.workspace),
        sessionFiles: _finalFileLedger(
          session,
          SyncFileRootKind.sessionOutputs,
        ),
        pluginFiles: _finalFileLedger(session, SyncFileRootKind.pluginFolder),
        // The responder answers the initiator with the same report on its next
        // hello: an apply it deferred here must not read as a deletion there.
        unappliedConversations: [
          for (final entry in session.outcomes.entries)
            if (entry.value.deferred) entry.key,
        ],
        unappliedBusiness: session.businessOutcome?.deferred ?? false,
        peerEpoch: session.initiatorHello.epoch,
      ),
    );
    // A cancellation that arrived while the checkpoint was being written: what
    // landed stays (the next session plans from it), but the session is not a
    // success and the peer is told so.
    if (session.cancelling) {
      throw const SyncRequestRefusal.sessionCancelled();
    }
    final report = _report(
      sent: outgoing.length,
      received: session.outcomes.length,
      outcomes: session.outcomes.values,
      // One conversation, one row: a conversation this side skipped *and* the
      // initiator never received crossed in neither direction, but it is still
      // one conversation.
      deferred: {...skipped, ...missing}.length,
      deletedLocally: deleted.length,
      deletedBlocked: blockedDeletes.length + blockedBusinessDeletes.length,
      business: businessRead.payload,
      receivedBusiness: session.receivedBusiness,
      appliedBusiness: session.businessOutcome,
      blobPull: session.blobPull,
      skillConflicts: session.skillConflicts.length,
      deferredSkills: session.deferredSkills.length,
      files: session.fileOutcomes,
      // The responder is the side that can record a miss and then watch a push
      // repair it; the initiator's own misses are never repaired this way, and
      // the `peerWins` replacements this beat's pushes performed are counted
      // here because the fetch's own counter never saw them arrive.
      pushes: session.filePushes,
      workspaceFoldersKept: keptWorkspaceFolders,
      removedPluginRows: removedPluginRows,
      workspacesDroppedByCap: droppedRoots,
      clockSkewMs: session.clockSkewMs,
    );
    // Merged into the record as it stands now, not written onto the copy read
    // before this beat ran: the panel may have renamed the peer while the push
    // was in flight, and a whole-record write would drop it.
    final peer = await store.mutatePeer(peerDeviceId, (current) {
      current.lastSyncedAt = DateTime.now();
      current.lastReport = report.toPeerReport();
      return true;
    });
    _closeSessionLog(session, report);
    _forgetSession(session);
    onStateChanged();
    if (peer != null) {
      onResponderSession?.call(peer, report);
    }
    return responseBatch;
  }

  @override
  Future<SyncPairAnswer?> handlePair(
    SyncPairRequest request, {
    required SyncAdmission admission,
  }) async {
    if (!isPairingOpen) return null;
    // A wrong PIN just cost the next attempt a delay. The refusal is the one a
    // wrong PIN already gets — the wire has no "too fast" code, and telling an
    // attacker that it was throttled (rather than wrong) is free information.
    // A throttled attempt is not a guess: it does not advance the failure
    // count, because counting it would let an attacker close the window the
    // user is standing in front of with five requests it never had to answer.
    final nextAttemptAt = _pairingNextAttemptAt;
    if (nextAttemptAt != null && DateTime.now().isBefore(nextAttemptAt)) {
      return null;
    }
    if (!syncSecretsMatch(_pairingPin!, request.pin)) {
      // A 6-digit PIN is brute-forceable inside the window unless wrong
      // guesses cost something: five of them close the window (reopening
      // resets the counter and mints a fresh PIN), and each one delays the
      // next attempt so a client cannot spend the window at wire speed.
      final failures = ++_pairingFailures;
      if (failures >= _pairingMaxFailures) {
        _pairingPin = null;
        _pairingExpiresAt = null;
        _pairingNextAttemptAt = null;
        onStateChanged();
      } else {
        _pairingNextAttemptAt = DateTime.now().add(pairingRetryDelay(failures));
      }
      return null;
    }
    _pairingNextAttemptAt = null;
    // Before the PIN is spent: a pairing the deadline abandoned must not close a
    // window the user is standing in front of. (A cancellation that lands after
    // this point but before the write below loses the PIN without installing
    // anything; one that lands *inside* the write leaves the record — see the
    // note at the commit.)
    admission.check();
    // One-shot: a PIN is spent on first success.
    _pairingPin = null;
    _pairingExpiresAt = null;
    // The per-peer secret binds later sessions to this pairing: the tunnel
    // authenticates the peer's node, but this is what proves the *pairing* on
    // every `/sync/*` request (see [SyncServer]).
    final secret = _newSecret();
    final peer = SyncPeerRecord(
      deviceId: request.deviceId,
      secret: secret,
      address: request.address,
      name: request.deviceName.isEmpty ? request.deviceId : request.deviceName,
      platform: request.platform,
    );
    // Same carry-over as the initiator's side: this responder may hold the
    // older (and richer) record of the pair.
    final existing = await store.findPeer(request.deviceId);
    _carryPairingFacts(peer, existing);
    // The commit: from here the pair exists on this side, and a pairing
    // abandoned at the deadline must stop before it — the initiator never gets
    // the answer that carries [secret], and this device would list a peer whose
    // every request it refuses 401.
    //
    // The check is as close to the write as the shape allows, and it is a
    // check *then* write: a deadline that lands inside `savePeer` still leaves
    // the record. That window is the write's own duration (one file, chained
    // behind the peer's other writes), and what heals it is the initiator's
    // re-pair — the one it performs because it got a 504 in place of the
    // secret. Making it atomic would need the store to refuse a commit on a
    // gate it does not know about, which is a wider change than this one.
    admission.check();
    await store.savePeer(peer);
    // The pairing request arrived on this listener, so the peer is known here
    // already; the initiator learns the same secret from the answer.
    server.rememberPeer(peer);
    onStateChanged();
    return SyncPairAnswer(
      deviceId: identity.deviceId,
      deviceName: identity.name,
      platform: platformTag(),
      secret: secret,
    );
  }

  // ---- internals ----

  /// Advances the per-peer checkpoint. A conversation only gets a *new* entry
  /// once this device knows the peer reached the same state: undelivered sends,
  /// undelivered fetches, deferred applies — this device's own and, per the
  /// push acknowledgement, the peer's — and a peer deletion the peer reported
  /// as failed all keep the previous entry so the next session retries them.
  ///
  /// **A send arm advances only when its payload crossed the wire.** Both send
  /// arms ask the same question of the same two facts — [sentSubtrees] (the
  /// batch this beat actually built) and [sendsConfirmed] — because the
  /// alternative is what made a skipped send look like a delivered one: the
  /// `bothSend` arm used to advance from the peer's apply alone, and an entry
  /// built that way claims the peer holds rows it never received, after which
  /// the next apply deletes them (they are local-only, and their clock is the
  /// one recorded). A conversation this round's budget left behind is in
  /// neither set, so it is retried exactly like one that was generating.
  ///
  /// [peerDeferredConversations] are the conversations the peer accepted but
  /// did not apply; without it "sent" would be indistinguishable from
  /// "received" and the next session would read the peer's older copy as a
  /// deletion of the rows this device had just written.
  ///
  /// [sentSubtrees] is the push payload as it was read. An `iSend` entry is
  /// built from it rather than from a fresh local read, so the entry describes
  /// what actually crossed the wire — a row written while the session was in
  /// flight was never sent, and recording it as peer-seen would make the next
  /// merge delete it here.
  ///
  /// [receivedSubtrees] is the other direction, and it is the same argument:
  /// a `peerSends` entry describes the payload that arrived, never the local
  /// state the merge left behind, which also carries rows written here while
  /// the session ran. `bothSend` is the one arm that cannot be described by a
  /// single payload; see the case below for what it does instead.
  ///
  /// The `none` arm is the third writer of an entry and its only source is a
  /// live re-read; see that arm for what makes a refresh admissible.
  ///
  /// [sendsConfirmed] is false for the responder's fetch beat, whose response
  /// is never acknowledged: a conversation this device *sent* back is not
  /// state the peer holds, and advancing it would make the next session read
  /// the peer's silence as a deletion. Such an entry is created by [none] one
  /// session later, when the peer's manifest confirms the transfer.
  Future<SyncCheckpoint> _advanceCheckpoint({
    required SyncManifest myManifest,
    required SyncCheckpoint previous,
    required List<SyncConvPlan> plan,
    required Map<String, SyncSubtreeApplyOutcome> outcomes,
    required Set<String> deletedIds,
    required Set<String> failedDeletes,
    Set<String> peerDeferredConversations = const {},
    Map<String, _TransferProgress> sentTransfers = const {},
    Map<String, _TransferProgress> receivedTransfers = const {},
    bool sendsConfirmed = true,
  }) async {
    final next = <String, SyncCheckpointConversation>{};
    for (final item in plan) {
      final id = item.conversationId;
      final prior = previous.conversations[id];
      switch (item.action) {
        case SyncConvAction.none:
          // Both manifests agree, so local state *is* the shared state: the
          // entry is refreshed rather than kept, healing a stale entry an
          // interrupted session left behind before it can misread a peer
          // deletion as a local edit. The business face has always refreshed
          // here (setFromLocal); this aligns the conversation face with it.
          //
          // The manifest already carries the same digest and row clock, and
          // both are computed from the same rows this refresh would read: when
          // they match the entry, re-reading every message of every settled
          // conversation would rebuild exactly the entry already in hand.
          //
          // A refresh is a *live* read, though, and the manifests attest an
          // older instant: a write in the window is in the refresh and in
          // neither manifest, and recording it would make the next session read
          // the peer's silence as a deletion of it. So the refresh is admitted
          // only when it *is* the attested state — the manifest's digest is the
          // message identity the peer saw (it contributes each row's id and
          // clock), and the row clock is the one field that identity cannot see
          // (the digest covers the families below the root, never the row) and
          // that the delete branch reads to tell an edit from an untouched copy.
          //
          // The comparison is by value, not against a clock of this device's
          // own: a message clock was written by whichever device authored the
          // row, and a peer whose clock runs ahead (the session report names
          // that skew) would make every such row look "newer than this device
          // ever was". Comparing the agreement with itself has no such ruler:
          // a row that merely runs ahead moves neither value.
          final mine = myManifest.conversations[id];
          if (prior != null &&
              mine != null &&
              prior.digest == mine.digest &&
              prior.updatedAtUs == mine.updatedAtUs) {
            next[id] = prior;
            break;
          }
          final entry = await dataPlane.checkpointFromLocal(id);
          final attested =
              entry != null &&
              mine != null &&
              entry.digest == mine.digest &&
              entry.updatedAtUs == mine.updatedAtUs;
          if (attested) {
            next[id] = entry;
          } else if (prior != null) {
            next[id] = prior;
          }
        case SyncConvAction.iSend:
          final sent = sentTransfers[id];
          // A conversation whose transfer stopped early keeps the pages the
          // peer took, even when the stop was a deferral: `sent` is built only
          // from acknowledged pages, so its rows are proven and its `after` is
          // the cursor the next session resumes from. Falling back to `prior`
          // here is what made the resume path unreachable — every way of
          // stopping left a deferred entry or none at all.
          if (!sendsConfirmed || sent == null) {
            if (prior != null) next[id] = prior;
          } else if (!sent.complete) {
            // Half-sent: the peer holds the pages it acknowledged, and nothing
            // about the conversation is agreed. The entry says exactly that —
            // the rows proven so far, the previous digest, and where to resume —
            // and a plan that reads it is forced back into `iSend`.
            next[id] = _halfSentEntry(prior, sent);
          } else {
            // Composed from the payload itself. A re-read would be wrong here:
            // a row written while the session was in flight was never sent, and
            // recording it as peer-seen makes the next merge read the peer's
            // silence as a deletion.
            final entry = _entryFor(sent.toPayload());
            final resumedDigest = sent.seeded
                ? (await dataPlane.checkpointFromLocal(id))?.digest
                : null;
            next[id] = resumedDigest == null
                ? entry
                : SyncCheckpointConversation(
                    updatedAtUs: entry.updatedAtUs,
                    digest: resumedDigest,
                    rows: entry.rows,
                  );
          }
        case SyncConvAction.peerSends || SyncConvAction.bothSend:
          // An entry describes a payload that crossed, never the local state a
          // merge left behind. The apply reads its base inside its own
          // transaction, so a row written here while the session ran — the push
          // beat plus the whole blob pull — is in that snapshot; an entry built
          // from it claims the peer has a row it has never seen, and the next
          // session deletes it here.
          //
          // Which payload a device may claim depends on which half of the
          // session it can show crossed:
          //
          // - `peerSends`, and `bothSend` on the **responder**: this device's own
          //   half is the fetch response, and nothing acknowledges a response.
          //   What it can vouch for is the payload the peer handed it, so that
          //   is what it records. The rows it served itself are not in it: they
          //   may have been lost with the response, and claiming them would make
          //   the peer's later silence a deletion of them. They are recorded one
          //   session later, when both manifests agree and the heal runs.
          // - `bothSend` on the **initiator** whose push crossed (the ack is the
          //   difference): the peer's copy is read after it applied that push,
          //   so the two payloads' merge *is* the peer's copy — except for rows
          //   written here after the read, which `_snapshotOutrunsPeerCopy`
          //   catches by clock.
          // - A `bothSend` whose own push never crossed — a live generation, a
          //   conversation this round's budget left behind — claims nothing new:
          //   keeping the previous entry is what makes the next session retry it
          //   with the peer's older copy still readable as an edit, not a delete.
          final received = receivedTransfers[id];
          final outcome = outcomes[id];
          if (outcome == null ||
              outcome.deferred ||
              peerDeferredConversations.contains(id)) {
            if (prior != null) next[id] = prior;
            break;
          }
          if (received != null && !received.complete) {
            // Half-received: this device holds some of the peer's pages and
            // cannot say which rows the peer no longer has. Forcing `peerSends`
            // is what keeps the partial copy from travelling back — the sender
            // would read the rows it lacks as deletions.
            next[id] = SyncCheckpointConversation(
              updatedAtUs: prior?.updatedAtUs ?? 0,
              digest: prior?.digest ?? '',
              rows: {...?prior?.rows, ...received.rows},
              cursor: const SyncTransferCursor(sending: false),
            );
            break;
          }
          final claimsPeerCopy =
              item.action == SyncConvAction.peerSends ||
              (item.action == SyncConvAction.bothSend && !sendsConfirmed);
          if (claimsPeerCopy) {
            if (received == null) {
              if (prior != null) next[id] = prior;
              break;
            }
            final entry = _entryFor(received.toPayload());
            // A transfer an earlier session started names rows this payload
            // does not describe: the pages before the cursor carried them, and
            // neither their families nor their clocks are here. The entry is
            // then the state this device holds now — after the merge, so both
            // sides compose the same digest — restricted to the ids the
            // transfer named, so a row written here mid-session stays out of it.
            // Only when the payload genuinely cannot describe the transfer:
            // an earlier session's rows are missing, or the page named ids
            // this progress never carried. A page that is merely smaller
            // than the id set is the ordinary last page of a multi-page
            // transfer, and the accumulated progress already holds every
            // page — reading the whole conversation there would put its text
            // back in memory once per transfer, on the receiving side.
            final resumed =
                received.seeded ||
                received.declaredIds.any(
                  (rowId) => !received.rows.containsKey(rowId),
                );
            final local = resumed
                ? await dataPlane.checkpointFromLocal(id)
                : null;
            next[id] = local == null
                ? entry
                : SyncCheckpointConversation(
                    updatedAtUs: local.updatedAtUs,
                    digest: local.digest,
                    rows: {
                      for (final rowId in received.declaredIds)
                        if (local.rows[rowId] != null)
                          rowId: local.rows[rowId]!,
                    },
                  );
            break;
          }
          // `bothSend` on the initiator: only a transfer that actually completed
          // may be recorded, and a conversation the peer deferred has not.
          if (sentTransfers[id]?.complete != true) {
            if (prior != null) next[id] = prior;
            break;
          }
          if (_snapshotOutrunsPeerCopy(outcome, received)) {
            if (prior != null) next[id] = prior;
            break;
          }
          final conversationRow = outcome.conversationRow;
          if (conversationRow == null) {
            if (prior != null) next[id] = prior;
            break;
          }
          // The identity the apply composed inside its own transaction: the state
          // the two sides agreed on, not whatever a writer added afterwards.
          final digest =
              outcome.digest ??
              (await dataPlane.checkpointFromLocal(id))?.digest;
          if (digest != null) {
            next[id] = buildCheckpointConversation(
              conversationRow: conversationRow,
              messageRows: outcome.messageRows,
              digest: digest,
            );
          } else if (prior != null) {
            next[id] = prior;
          }
        case SyncConvAction.iDelete:
          if (failedDeletes.contains(id) && prior != null) next[id] = prior;
        case SyncConvAction.peerDeletes:
          // The peer still holds it and must delete it. The entry must not
          // drop yet: with no entry the next session reads "a conversation
          // the peer has and this device never had" and downloads it back, so
          // a deletion the peer deferred (a generation was writing there)
          // would resurrect the subtree. It is dropped by `bothDeleted`, on
          // the session where the peer's manifest has caught up.
          if (prior != null) next[id] = prior;
        case SyncConvAction.bothDeleted:
          break; // entry drops: neither side has the conversation any more
      }
    }
    return SyncCheckpoint(next);
  }

  /// The checkpoint entry one payload makes: what crossed the wire, nothing
  /// else.
  ///
  /// The sender's `iSend` arm composes the same entry for the same payload, so
  /// the two sides of one transfer record the same agreement — and a row this
  /// device wrote while the session ran is in neither.
  static SyncCheckpointConversation _entryFor(SyncSubtreePayload payload) =>
      buildCheckpointConversation(
        conversationRow: payload.conversation,
        messageRows: payload.rowsOf(_messageFamily),
        digest: composeConversationDigest(identityContributionsOf(payload)),
      );

  /// Whether the apply's post-merge snapshot holds a message row the peer's own
  /// copy does not carry at that clock.
  ///
  /// The apply reads its base inside its own transaction and the merge keeps the
  /// newer copy, so a row written here while the session ran is in the snapshot
  /// at a clock the peer has never seen. A ledger recording that clock makes the
  /// peer's later silence read as "untouched here" — the one reading the
  /// deletion oracle acts on — so the entry waits a round instead: the row is
  /// here, and the next session sends it.
  ///
  /// The comparison is by **clock**, not by id. An id check admits an *edit* of
  /// an existing row, whose id is known and whose clock is new, and an edit is
  /// exactly the write that loses: the snapshot would record it as the
  /// agreement, and a later peer deletion of that row would read as a deletion
  /// of a row nobody touched. The peer's copy is the right witness — it is read
  /// after the responder applied this session's push, so a row that crossed is
  /// in it at the clock it crossed with.

  /// The entry for a transfer that stopped half-way: what the peer
  /// acknowledged, the last agreement's digest, and where to resume.
  static SyncCheckpointConversation _halfSentEntry(
    SyncCheckpointConversation? prior,
    _TransferProgress sent,
  ) => SyncCheckpointConversation(
    updatedAtUs:
        prior?.updatedAtUs ??
        (sent.conversation == null
            ? 0
            : effectiveConversationClock(sent.conversation!)),
    digest: prior?.digest ?? '',
    rows: {...?prior?.rows, ...sent.rows},
    cursor: SyncTransferCursor(sending: true, after: sent.after),
  );

  /// Records what a session proved before it was cut short.
  ///
  /// A page is acknowledged, so the peer holds it; the entry that says so is
  /// otherwise written only when a session reaches its end. Everything that is
  /// not half-sent keeps its previous entry: this is not a checkpoint advance,
  /// it is a note that says "these pages crossed".
  Future<void> _persistPartialSend({
    required String peerDeviceId,
    required int epoch,
    required SyncCheckpoint previous,
    required Map<String, _TransferProgress> sent,
  }) async {
    if (sent.values.every((progress) => progress.complete)) return;
    final next = <String, SyncCheckpointConversation>{
      ...previous.conversations,
    };
    for (final entry in sent.entries) {
      final progress = entry.value;
      if (progress.complete) continue;
      final prior = previous.conversations[entry.key];
      next[entry.key] = _halfSentEntry(prior, progress);
    }
    await store.saveCheckpointUnlessReplaced(
      peerDeviceId,
      epochAtHello: epoch,
      checkpoint: SyncCheckpoint(
        next,
        entities: previous.entities,
        preferences: previous.preferences,
        pendingBlobs: previous.pendingBlobs,
        skillHashes: previous.skillHashes,
        workspaceFiles: previous.workspaceFiles,
        sessionFiles: previous.sessionFiles,
        unappliedConversations: previous.unappliedConversations,
        unappliedBusiness: previous.unappliedBusiness,
        peerEpoch: previous.peerEpoch,
      ),
    );
  }

  static bool _snapshotOutrunsPeerCopy(
    SyncSubtreeApplyOutcome outcome,
    _TransferProgress? received,
  ) {
    if (received == null) return true;
    final peerClocks = received.rows;
    for (final row in outcome.messageRows) {
      if (peerClocks[row['id']] != messageRowMutationUs(row)) return true;
    }
    return false;
  }

  /// The peer-observed row state for the conversations in [conversationIds],
  /// which is what the merge's deletion oracle reads. Ids in [unconfirmed] are
  /// left out: the peer reported that its apply of them never happened, so its
  /// copy proves nothing about rows this device holds on top of it.
  Map<String, Map<String, int>> _rowsOf(
    SyncCheckpoint checkpoint,
    Set<String> conversationIds, {
    Set<String> unconfirmed = const {},
  }) => {
    for (final id in conversationIds)
      if (!unconfirmed.contains(id) && checkpoint.conversations[id] != null)
        id: checkpoint.conversations[id]!.rows,
  };

  /// Conversations the peer reported it could not apply. Its copy of them is
  /// stale or missing, so this device re-sends: the alternative reading (the
  /// peer deleted them) would lose rows the peer never received.
  static List<SyncConvPlan> _reSendUnapplied(
    List<SyncConvPlan> plan,
    Set<String> peerUnapplied,
  ) {
    if (peerUnapplied.isEmpty) return plan;
    return [
      for (final item in plan)
        peerUnapplied.contains(item.conversationId)
            ? SyncConvPlan(item.conversationId, SyncConvAction.iSend)
            : item,
    ];
  }

  /// Deletions to announce on this hello: conversations this device still has a
  /// shared-history record for (it and the peer reached that state) but no
  /// longer carries, with the state both sides agreed on — the digest *and* the
  /// conversation row's clock.
  ///
  /// The alternative — letting the peer infer the deletion from this device's
  /// absent manifest — cannot tell a deletion from a transfer the peer never
  /// confirmed, which is exactly what the fetch-beat rule stopped claiming. The
  /// entry stops being announced once the peer's manifest drops it too.
  static Map<String, SyncAnnouncedDeletion> _deletionsToAnnounce(
    SyncCheckpoint checkpoint,
    SyncManifest manifest,
  ) => {
    for (final entry in checkpoint.conversations.entries)
      if (!manifest.conversations.containsKey(entry.key))
        entry.key: SyncAnnouncedDeletion(
          digest: entry.value.digest,
          updatedAtUs: entry.value.updatedAtUs,
        ),
  };

  /// Applies the peer's announced deletions. A local copy the peer still
  /// remembers as it was is a copy the peer really deleted; a copy that differs
  /// — in its messages or in the conversation row's clock — was written here
  /// since, and an edit beats a delete exactly as it does in the plan table.
  ///
  /// The clock is what makes a restore from the recycle bin an edit: the
  /// messages come back identical and the row keeps the display clock it was
  /// deleted with, so the digest cannot tell the restored copy from the deleted
  /// one and only the re-stamped sync clock can (protocol v8). The comparison is `<=` rather than `!=` on
  /// purpose: deleting too much is recoverable (the copy is staged into the bin
  /// again), while keeping too much resurrects content the peer's user deleted.
  static List<SyncConvPlan> _applyDeletionAnnouncements(
    List<SyncConvPlan> plan,
    Map<String, SyncAnnouncedDeletion> announced,
    SyncManifest mine,
  ) {
    if (announced.isEmpty) return plan;
    return [
      for (final item in plan)
        _announcementKills(
              announced[item.conversationId],
              mine.conversations[item.conversationId],
            )
            ? SyncConvPlan(item.conversationId, SyncConvAction.iDelete)
            : item,
    ];
  }

  /// Whether the peer's announced deletion still describes this device's copy.
  ///
  /// The same question the plan's delete branch asks, so the same function
  /// answers it ([copyWrittenSinceAgreement]): a copy with an identical digest
  /// and a row clock no newer than the announcement is the copy the peer
  /// deleted. The comparison is `<=` rather than `!=` on purpose: deleting too
  /// much is recoverable (the copy is staged into the bin again), while keeping
  /// too much resurrects content the peer's user deleted.
  ///
  /// An announcement without a clock is the v7 shape: the version gate refuses
  /// such a pair, and if one ever slipped through the digest alone is the old —
  /// narrower — rule rather than a wrong one.
  static bool _announcementKills(
    SyncAnnouncedDeletion? announced,
    SyncManifestEntry? mine,
  ) {
    if (announced == null || mine == null) return false;
    return !copyWrittenSinceAgreement(
      digest: mine.digest,
      agreedDigest: announced.digest,
      clock: mine.updatedAtUs,
      agreedClock: announced.updatedAtUs,
    );
  }

  /// Whether a planned conversation deletion still describes the copy it would
  /// delete, asked again at the moment the deletion runs.
  ///
  /// The plan's verdict was computed from the manifest walk, and the deletion
  /// executes beats later — after an apply and a push. Two thirds of the premise
  /// travel and may not be re-read: the peer's manifest arrived with this
  /// session's hello, and the checkpoint was read from disk at its start. The
  /// remaining third is exactly the thing that can move underneath, so the local
  /// copy is read again here and the same function is asked the same question.
  ///
  /// An answer that is no longer `iDelete` means an edit has beaten the deletion
  /// here just as it would have beaten it at walk time
  /// ([SyncConvAction.iDelete] is only reachable through
  /// [copyWrittenSinceAgreement] answering "unchanged"), and deleting the copy
  /// the user just wrote into would destroy the only version of it.
  Future<bool> _conversationDeletionStillStands(
    String conversationId,
    SyncCheckpoint checkpoint,
    Map<String, SyncAnnouncedDeletion> announced,
  ) async {
    final mine = await dataPlane.checkpointFromLocal(conversationId);
    // Already gone: there is no copy for an edit to protect, and the deletion
    // is the no-op it was before this re-read existed.
    if (mine == null) return true;
    // An announced deletion states its own premise, so it is re-asked against
    // that one: the version the peer says it deleted, which travelled in this
    // session's hello. The checkpoint is not that premise and often has no entry
    // here at all — a row this device pushed is only recorded once the peer's
    // manifest shows it, so a deletion announced *of* such a row would otherwise
    // be blocked for having nothing to agree with.
    final announcement = announced[conversationId];
    if (announcement != null) {
      return !copyWrittenSinceAgreement(
        digest: mine.digest,
        agreedDigest: announcement.digest,
        clock: mine.updatedAtUs,
        agreedClock: announcement.updatedAtUs,
      );
    }
    final agreed = checkpoint.conversations[conversationId];
    return planRowSync(
          mineDigest: mine.digest,
          // Carried, never re-read: the peer's manifest named no such conversation,
          // which is the whole of what made this a deletion.
          peerDigest: null,
          checkpointDigest: agreed?.digest,
          mineClock: mine.updatedAtUs,
          checkpointClock: agreed?.updatedAtUs,
        ) ==
        SyncConvAction.iDelete;
  }

  /// The business-row face of [_conversationDeletionStillStands], with the same
  /// premise split: the peer's absence and the agreement are carried, the row is
  /// read here.
  ///
  /// A skill's digest covers its body directory, so the row's re-read is the
  /// body's too: a skill whose files changed under a planned deletion is an edit
  /// and the deletion does not run.
  Future<bool> _businessDeletionStillStands(
    String kindWire,
    String id,
    SyncCheckpoint checkpoint,
    Map<String, String> localDirectoryHashes,
  ) async {
    final mine = await dataPlane.checkpointBusinessFromLocal(
      kindWire,
      id,
      directoryHash: localDirectoryHashes[syncBusinessKey(kindWire, id)],
    );
    if (mine == null) return true;
    final agreed = kindWire == kSyncPreferenceWire
        ? checkpoint.preferences[id]
        : checkpoint.entities[kindWire]?[id];
    return planRowSync(
          mineDigest: mine.digest,
          peerDigest: null,
          checkpointDigest: agreed?.digest,
          mineClock: mine.updatedAtUs,
          checkpointClock: agreed?.updatedAtUs,
        ) ==
        SyncConvAction.iDelete;
  }

  /// Business rows a peer's deferred apply makes ambiguous. A row that peer
  /// lacks may have been deleted there or may simply never have arrived (a
  /// restore held its write fence), and only the second reading is safe: the
  /// row stays here, and the peer requests it in its own plan.
  static List<SyncBusinessPlanItem> _keepRowsPeerMayNeverHaveSeen(
    List<SyncBusinessPlanItem> plan,
    bool peerUnappliedBusiness,
  ) {
    if (!peerUnappliedBusiness) return plan;
    return [
      for (final item in plan)
        item.action == SyncConvAction.iDelete
            ? SyncBusinessPlanItem(
                item.kindWire,
                item.id,
                SyncConvAction.none,
                withheld: item.withheld,
                notOffered: item.notOffered,
              )
            : item,
    ];
  }

  /// A peer whose database was bulk-replaced lost rows that were never deleted,
  /// so nothing it lacks may make this device delete its own copy. Deleting to
  /// match the peer becomes re-sending to restore it; a deletion this device
  /// made itself is unaffected, because that plans `peerDeletes` (carried to
  /// the peer by the announcement), not `iDelete`.
  static List<SyncConvPlan> _reSendInsteadOfDelete(List<SyncConvPlan> plan) {
    if (!plan.any((item) => item.action == SyncConvAction.iDelete)) return plan;
    return [
      for (final item in plan)
        item.action == SyncConvAction.iDelete
            ? SyncConvPlan(item.conversationId, SyncConvAction.iSend)
            : item,
    ];
  }

  /// The conversation plan, composed in the one order that keeps the two
  /// overrides from eating each other.
  ///
  /// `peerUnapplied` and the announcements both say something about an absence
  /// the table would otherwise read as a deletion, and the epoch override says
  /// something about all absences at once. Order matters: the epoch override
  /// rewrites every `iDelete`, and an announced deletion *is* an `iDelete`, so
  /// applying announcements first would have the epoch convert a deletion the
  /// peer really made back into a re-send of the row it deleted. Announcements
  /// go last: they name a deletion, where the epoch speaks only about absences.
  @visibleForTesting
  static List<SyncConvPlan> composeConversationPlan({
    required SyncManifest mine,
    required SyncManifest peers,
    required SyncCheckpoint checkpoint,
    required Set<String> peerUnapplied,
    required Map<String, SyncAnnouncedDeletion> announced,
    required bool peerReplaced,
  }) {
    var plan = _resumeUnfinishedTransfers(
      _reSendUnapplied(
        planSync(mine: mine, peers: peers, checkpoint: checkpoint),
        peerUnapplied,
      ),
      checkpoint: checkpoint,
      mine: mine,
      peers: peers,
    );
    if (peerReplaced) plan = _reSendInsteadOfDelete(plan);
    return _applyDeletionAnnouncements(plan, announced, mine);
  }

  /// A conversation whose transfer was cut short is not decided by the digests.
  ///
  /// Its checkpoint entry carries a [SyncTransferCursor], which says which side
  /// owes the rows — and that is the only plan the pair can finish from. A
  /// half-sent conversation must be finished here (`iSend`); a half-received one
  /// must be finished by the peer (`peerSends`). Without this the receiving side
  /// plans `bothSend` — its local digest differs from the peer's because it only
  /// holds part of the copy — and pushing that partial copy is the one thing
  /// that must never happen: the sender's deletion oracle would read the rows it
  /// lacks as rows the receiver deleted.
  ///
  /// The forcing yields to the local reality: a conversation this device no
  /// longer has cannot be sent because an old cursor says so.
  static List<SyncConvPlan> _resumeUnfinishedTransfers(
    List<SyncConvPlan> plan, {
    required SyncCheckpoint checkpoint,
    required SyncManifest mine,
    required SyncManifest peers,
  }) {
    if (!checkpoint.conversations.values.any((entry) => entry.cursor != null)) {
      return plan;
    }
    return [
      for (final item in plan)
        switch (checkpoint.conversations[item.conversationId]?.cursor) {
          final SyncTransferCursor cursor
              when cursor.sending
                  ? mine.conversations.containsKey(item.conversationId)
                  : peers.conversations.containsKey(item.conversationId) =>
            SyncConvPlan(
              item.conversationId,
              cursor.sending ? SyncConvAction.iSend : SyncConvAction.peerSends,
            ),
          _ => item,
        },
    ];
  }

  /// The business face of [_reSendInsteadOfDelete].
  static List<SyncBusinessPlanItem> _keepInsteadOfDelete(
    List<SyncBusinessPlanItem> plan,
  ) {
    if (!plan.any((item) => item.action == SyncConvAction.iDelete)) return plan;
    return [
      for (final item in plan)
        item.action == SyncConvAction.iDelete
            ? SyncBusinessPlanItem(
                item.kindWire,
                item.id,
                SyncConvAction.iSend,
                withheld: item.withheld,
                notOffered: item.notOffered,
              )
            : item,
    ];
  }

  /// Every row a manifest advertises, keyed by [syncBusinessKey]: the evidence
  /// that a row the peer *lacks* is one it could have taken, and — for a kind
  /// whose digest covers a folder — the only honest source of the digest this
  /// device may record for it (the peer's own folder is not here to re-read).
  static Map<String, SyncCheckpointEntry> _manifestEntries(
    SyncManifest manifest,
  ) {
    final entries = <String, SyncCheckpointEntry>{
      for (final entry in manifest.entities.entries)
        for (final row in entry.value.entries)
          syncBusinessKey(entry.key, row.key): SyncCheckpointEntry(
            updatedAtUs: row.value.updatedAtUs,
            digest: row.value.digest,
          ),
    };
    for (final row in manifest.preferences.entries) {
      entries[syncBusinessKey(
        kSyncPreferenceWire,
        row.key,
      )] = SyncCheckpointEntry(
        updatedAtUs: row.value.updatedAtUs,
        digest: row.value.digest,
      );
    }
    return entries;
  }

  /// The rows in [plan] whose digest covers a folder, grouped by kind: the batch
  /// a session reads once ([SyncDataPlane.readDirectoryHashesByKey]) and hands
  /// to both the deletion guard and the checkpoint advance.
  static Map<String, Set<String>> _directoryRowsOf(
    Iterable<SyncBusinessPlanItem> plan,
  ) {
    final ids = <String, Set<String>>{};
    for (final item in plan) {
      if (!SyncDataPlane.digestCoversDirectory(item.kindWire)) continue;
      (ids[item.kindWire] ??= <String>{}).add(item.id);
    }
    return ids;
  }

  /// Advances the business half of the checkpoint. The rule mirrors
  /// conversations: an entry moves to the current shared state (read back from
  /// local, which *is* the shared state once the exchange succeeded) only when
  /// both sides demonstrably reached it; anything skipped, undelivered or
  /// deferred — here or, per the push acknowledgement, on the peer — keeps its
  /// previous entry so the next session retries it. A row gone on both sides
  /// drops its entry — and that is the *only* thing that drops one: an entry
  /// for a row one side deleted outlives the session that applied the deletion,
  /// because the entry is what still says which side deleted it (see the two
  /// delete arms).
  ///
  /// **A row this device sent counts as agreed only on a receipt.** The
  /// acknowledgement's counts are blind to per-key rejection: a peer on an older
  /// build drops a key it does not sync at apply and answers success
  /// (`business_repository.dart`: `if (!BusinessKeyRegistry.isSynced(key))
  /// continue;`). Recording that as agreement is what let the *second* session
  /// read the peer's silence as a deletion and remove the value here — the row
  /// was absent there because it never arrived, not because anyone deleted it.
  /// There are two honest receipts and either will do: the acknowledgement names
  /// the rows the peer now holds ([peerAcceptedKeys], same session), and the
  /// peer's manifest advertises them ([peerAdvertised], from the session
  /// after it stores them). Until one of them names the row this device keeps
  /// offering it — idempotent, and the plan turns into `none` on its own once
  /// the peer can take it.
  Future<SyncCheckpoint> _advanceBusinessCheckpoint({
    required SyncCheckpoint previous,
    required List<SyncBusinessPlanItem> plan,
    required Set<String> sentKeys,
    required Set<String> receivedKeys,

    /// What the peer's manifest says it holds, per [syncBusinessKey] — digest
    /// and clock. The digest is what an agreement is made of, and for a kind
    /// whose digest covers a folder it is the only value this device can
    /// honestly record: the peer's folder is not here to re-read.
    required Map<String, SyncCheckpointEntry> peerAdvertised,
    required Set<String> peerAcceptedKeys,

    /// The payload this device packed for the peer, and the folder hashes that
    /// travelled with it ([SyncDataPlane.directoryHashesByKey]). An entry for a
    /// row this device *sent* describes that payload, not a re-read of what is
    /// here now — see [SyncDataPlane.checkpointBusinessFromSent].
    required SyncBusinessPayload sentBusiness,
    Map<String, String> sentDirectoryHashes = const {},

    /// This device's own folder hashes for the plan's rows, read once for the
    /// session ([SyncDataPlane.readDirectoryHashesByKey]): the deletion guard
    /// and the entry a `none`/`peerSends` arm records ask the same question,
    /// and a per-row read would sweep the folder store twice per key.
    Map<String, String> localDirectoryHashes = const {},
    required bool applyDeferred,
    bool peerApplyDeferred = false,
    bool sendsConfirmed = true,
    Set<String> peerDeferredSkillIds = const {},
  }) async {
    // A skill the peer stripped (its body never landed) delivered nothing, so
    // its row must keep the previous entry exactly as a deferred apply does.
    final peerDeferredKeys = {
      for (final id in peerDeferredSkillIds)
        syncBusinessKey(SyncDataPlane.skillWire, id),
    };
    final entities = <String, Map<String, SyncCheckpointEntry>>{
      for (final entry in previous.entities.entries)
        entry.key: Map<String, SyncCheckpointEntry>.of(entry.value),
    };
    final preferences = <String, SyncCheckpointEntry>{...previous.preferences};

    for (final item in plan) {
      final key = syncBusinessKey(item.kindWire, item.id);
      final prior = item.kindWire == kSyncPreferenceWire
          ? preferences[item.id]
          : entities[item.kindWire]?[item.id];
      // Two receipts, either enough: the acknowledgement of *this* push names
      // the rows the peer now holds, and the peer's manifest covers a row it
      // already had (and every session an older build answers with no list at
      // all). Neither names a row the peer dropped.
      final peerHoldsRow =
          peerAcceptedKeys.contains(key) || peerAdvertised.containsKey(key);

      /// Records [entry] as the agreement for this row, or drops it when the row
      /// is gone from here.
      void store(SyncCheckpointEntry? entry) {
        if (item.kindWire == kSyncPreferenceWire) {
          if (entry == null) {
            preferences.remove(item.id);
          } else {
            preferences[item.id] = entry;
          }
          return;
        }
        final rows = entities[item.kindWire] ??=
            <String, SyncCheckpointEntry>{};
        if (entry == null) {
          rows.remove(item.id);
        } else {
          rows[item.id] = entry;
        }
      }

      void keepPrior() {
        if (prior == null) return;
        if (item.kindWire == kSyncPreferenceWire) {
          preferences[item.id] = prior;
        } else {
          (entities[item.kindWire] ??=
                  <String, SyncCheckpointEntry>{})[item.id] =
              prior;
        }
      }

      void drop() {
        if (item.kindWire == kSyncPreferenceWire) {
          preferences.remove(item.id);
        } else {
          entities[item.kindWire]?.remove(item.id);
        }
      }

      /// The row is here and nobody sent it: `none`, or a peer row this device
      /// just applied. Re-reading is correct because the local row *is* the
      /// agreed state — except for a kind whose digest covers a folder.
      ///
      /// There the row can be here while the peer's *folder* is not: a blob
      /// that never converged (over its size cap, or a per-file merge that kept
      /// this device's newer copy) leaves a digest built from *this* device's
      /// folder, and the peer never advertised it. The deletion branch reads that
      /// recorded digest as the agreement, so the peer's surviving copy looked
      /// newer than an agreement the two sides never had — which is how "deleted
      /// here" turned into "adopt it back" while the holder deleted its only
      /// copy. An entry is a claim about what the *peer* holds, so when the two
      /// differ the peer's own advertised entry is the honest one.
      Future<void> setFromLocal() async {
        final entry = await dataPlane.checkpointBusinessFromLocal(
          item.kindWire,
          item.id,
          directoryHash: localDirectoryHashes[key],
        );
        final advertised = peerAdvertised[key];
        if (entry != null &&
            advertised != null &&
            SyncDataPlane.digestCoversDirectory(item.kindWire) &&
            entry.digest != advertised.digest) {
          store(advertised);
          return;
        }
        store(entry);
      }

      /// The row travelled from here: the entry describes what crossed the wire.
      ///
      /// A payload that does not carry the row proves nothing arrived, so the
      /// previous entry stays and the next session offers the row again. The
      /// same holds for the *folder* of a kind whose digest covers one: the
      /// acknowledgement names the row, never the blob, so a peer that advertised
      /// another digest has not reported holding this one. Recording it anyway
      /// claims an agreement nobody made — and it is the entry the deletion
      /// branch reads, which is how a folder that never converges turned a
      /// deletion into an adoption.
      void setFromSent() {
        final entry = dataPlane.checkpointBusinessFromSent(
          sent: sentBusiness,
          kindWire: item.kindWire,
          id: item.id,
          directoryHash: sentDirectoryHashes[key],
        );
        if (entry == null) {
          keepPrior();
          return;
        }
        final advertised = peerAdvertised[key];
        if (advertised != null &&
            SyncDataPlane.digestCoversDirectory(item.kindWire) &&
            entry.digest != advertised.digest) {
          keepPrior();
          return;
        }
        store(entry);
      }

      // A withheld key is not an agreement. Nothing crossed, so there is
      // nothing to record — and refreshing the entry from the local row
      // (`none`'s own arm) would be worse than useless: it would claim the peer
      // holds this version, which turns the first session after the user
      // un-withholds the row from "the table's last-write-wins settles it" into
      // "this device's copy wins", silently.
      //
      // The same holds for a factory-held `none`: neither side sent anything,
      // so there is no agreement to record, and the local row is not even one
      // this device offers — reading it back would name a placeholder as the
      // shared state. A factory key that *did* move is not affected: it plans
      // `iSend`/`peerSends` and records through the normal arms, by which point
      // the apply has made the received row this device's own.
      if (item.withheld ||
          (item.notOffered && item.action == SyncConvAction.none)) {
        keepPrior();
        continue;
      }

      switch (item.action) {
        case SyncConvAction.none:
          await setFromLocal();
        case SyncConvAction.iSend:
          if (sendsConfirmed &&
              sentKeys.contains(key) &&
              peerHoldsRow &&
              !peerApplyDeferred &&
              !peerDeferredKeys.contains(key)) {
            // What the peer holds is what was pushed, which is not necessarily
            // what the row says by the time this runs.
            setFromSent();
          } else {
            keepPrior();
          }
        case SyncConvAction.peerSends:
          if (applyDeferred || !receivedKeys.contains(key)) {
            keepPrior();
          } else {
            await setFromLocal();
          }
        case SyncConvAction.bothSend:
          if (applyDeferred ||
              peerApplyDeferred ||
              !sentKeys.contains(key) ||
              !receivedKeys.contains(key)) {
            keepPrior();
          } else {
            // The evidence face here, but only because of what it costs when it
            // is wrong, not because the payload is the converged row. It is that
            // on the responder, which reads it after its own apply; the initiator
            // reads it *before* its apply and before the push, so its entry for a
            // `bothSend` names its pre-apply row — which may be the row-level LWW
            // loser.
            //
            // That understates the agreement rather than inventing one, and it
            // heals itself: an entry naming the loser makes the next session plan
            // `peerSends`/`iSend` again, and the `none` arm corrects the entry once
            // both manifests agree on the winner. Reading the post-apply row here
            // (setFromLocal) would instead record an edit made *after* the apply —
            // the window this whole slice exists to close.
            setFromSent();
          }
        case SyncConvAction.iDelete:
          // The delete ran; the agreement it rested on is not spent by running
          // it. That entry is the only thing that still says "this row was
          // deleted here", and dropping it is what made a later session read
          // the peer's surviving copy as a row this device never had
          // (`peerSends`) and adopt it back — the resurrection, whenever the
          // peer's own delete had not landed (offline, deferred, a refused
          // write). The conversation face keeps its `peerDeletes` entry for the
          // same reason, but there a hello announcement can also carry the
          // deletion; a business row has no announcement, so both arms hold it.
          // Both manifests lacking the key is what spends it.
          keepPrior();
        case SyncConvAction.peerDeletes:
          // The same entry from the other side: this device deleted and the
          // peer still holds the agreed copy. With no entry the peer's copy
          // reads as `peerSends`, which resurrects the row here instead of
          // leaving the peer the session it needs to apply the deletion.
          keepPrior();
        case SyncConvAction.bothDeleted:
          drop();
      }
    }

    // A kind whose rows all disappeared would otherwise leave an empty map
    // behind and grow the checkpoint file for no reason.
    entities.removeWhere((_, rows) => rows.isEmpty);
    return SyncCheckpoint(
      previous.conversations,
      entities: entities,
      preferences: preferences,
    );
  }

  // ---- blobs (slice 3) ----

  /// Advances the per-peer skill-content baseline. The rule is the row rule
  /// applied to bodies: a skill the session resolved converges on the local
  /// hash (which *is* the shared value once the exchange succeeded), a deleted
  /// skill drops its entry, and a deferred body keeps the previous baseline so
  /// the next session re-plans it.
  Future<Map<String, String>> _advanceSkillHashes({
    required SyncCheckpoint previous,
    required List<SkillContentPlan> plan,
    required Set<String> deferredSkills,
    required Set<String> deletedSkills,
    required Map<String, String> localHashes,
  }) async {
    final next = <String, String>{...previous.skillHashes};
    for (final item in plan) {
      final id = item.skillId;
      if (deletedSkills.contains(id)) {
        next.remove(id);
        continue;
      }
      if (deferredSkills.contains(id)) continue; // keep the prior baseline
      switch (item.action) {
        case SyncConvAction.iDelete:
        case SyncConvAction.peerDeletes:
        case SyncConvAction.bothDeleted:
          next.remove(id);
        case SyncConvAction.none:
        case SyncConvAction.iSend:
        case SyncConvAction.peerSends:
        case SyncConvAction.bothSend:
          final hash = localHashes[id];
          if (hash == null) {
            next.remove(id);
          } else {
            next[id] = hash;
          }
      }
    }
    return next;
  }

  /// What the skill plan means for this device's content: the peer bodies to
  /// pull, the records that cannot be verified yet, and the local edits the
  /// deterministic rule discards (reported, never silent).
  _SkillAdoptionPlan _planSkillAdoptions({
    required List<SkillContentPlan> plan,
    required SyncManifest mine,
    required SyncManifest peers,
    required Map<String, String> peerSkillHashes,
    required Map<String, String> mySkillHashes,
    required String myDeviceId,
    required String peerDeviceId,
  }) {
    final out = _SkillAdoptionPlan();
    final mineRows =
        mine.entities[SyncDataPlane.skillWire] ??
        const <String, SyncManifestEntry>{};
    final peerRows =
        peers.entities[SyncDataPlane.skillWire] ??
        const <String, SyncManifestEntry>{};
    for (final item in plan) {
      final bothChanged = item.action == SyncConvAction.bothSend;
      final adopt = switch (item.action) {
        SyncConvAction.peerSends => true,
        // Both bodies changed: the record clock decides, exactly as it does
        // for a row, and both peers reach the same verdict independently.
        SyncConvAction.bothSend => incomingBusinessRowWins(
          localUpdatedAtUs: mineRows[item.skillId]?.updatedAtUs ?? 0,
          incomingUpdatedAtUs: peerRows[item.skillId]?.updatedAtUs ?? 0,
          myDeviceId: myDeviceId,
          peerDeviceId: peerDeviceId,
        ),
        _ => false,
      };
      if (!adopt) continue;
      // Adopting the peer's body means the local edit is gone; that is the
      // "loser" the report must name.
      if (bothChanged) out.conflicts.add(item.skillId);
      final peerHash = peerSkillHashes[item.skillId];
      if (peerHash == null) {
        // A record arrived whose body hash did not: nothing can be verified,
        // so the record waits for a session that carries the hash.
        out.deferred.add(item.skillId);
        continue;
      }
      if (mySkillHashes[item.skillId] == peerHash) {
        continue; // already identical
      }
      out.wanted.add(
        SyncBlobEntry(
          kind: SyncBlobEntry.kindSkillDir,
          key: item.skillId,
          contentHash: peerHash,
        ),
      );
      out.wantedSkillIds.add(item.skillId);
    }
    return out;
  }

  /// The blob set one session will try to land: what this side's plan wants
  /// ([fresh]), plus what earlier sessions still owe ([pending]) — and a fresh
  /// entry always wins.
  ///
  /// A blob's target is `(kind, key)`, so re-referencing an attachment or
  /// editing a skill body keeps the target and changes the hash. The retry set
  /// is keyed by target too and holds the hash that was *pending* — exactly the
  /// hash a fresh advertisement supersedes. Folding it in last would make this
  /// side ask, session after session, for a hash the peer no longer backs, while
  /// the peer skips it as "no longer backed": a permanent stall for that file,
  /// reported by neither side. The initiator and the responder fold one set, so
  /// they fold it the same way — the second implementation is the bug.
  static Map<String, SyncBlobEntry> _foldBlobWanted(
    Iterable<SyncBlobEntry> fresh,
    Iterable<SyncBlobEntry> pending,
  ) {
    final wanted = <String, SyncBlobEntry>{
      for (final entry in fresh) entry.target: entry,
    };
    for (final entry in pending) {
      wanted.putIfAbsent(entry.target, () => entry);
    }
    return wanted;
  }

  /// Pulls and applies every wanted blob over [session], returning what landed
  /// and what must be retried. One blob's failure never aborts the session: a
  /// conversation is still a conversation without its picture, and a skill
  /// record is simply deferred. [onProgress] (if given) is called per blob with
  /// how many are done out of the total — the one beat that can take minutes on
  /// a first sync.
  Future<_BlobPullOutcome> _pullBlobs(
    List<SyncBlobEntry> wanted,
    SyncClientSession session, {
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final outcome = _BlobPullOutcome();
    // Nothing to pull is not a beat: publishing "downloading files" for an
    // empty set would flash a phase this session never enters.
    if (wanted.isEmpty) return outcome;
    for (var i = 0; i < wanted.length; i++) {
      final entry = wanted[i];
      if (cancelled?.call() ?? false) {
        // Stop here rather than pull into a beat the peer has already been told
        // is over. The ones not tried are *not* recorded as failed: a cancelled
        // beat writes no checkpoint, so nothing would carry that record — the
        // retry set this beat would have advanced is behind the same gate, and
        // what is still owed comes back from the peer's next manifest.
        break;
      }
      onProgress?.call(i, wanted.length);
      File? temp;
      try {
        temp = await store.newBlobTempFile();
        // The client hashes a file blob into this temp file as it streams, so
        // what `_landStagedBlob` places is bytes this device already verified.
        await session.fetchBlob(entry, temp);
        final landed = await _landStagedBlob(entry, temp);
        if (landed == null) {
          outcome.failed[entry.target] = entry;
        } else {
          _recordLanded(entry, landed, outcome);
        }
      } catch (error) {
        debugPrint(
          'sync blob ${entry.contentHash} failed: '
          '${redactSyncText('$error')}',
        );
        outcome.failed[entry.target] = entry;
      } finally {
        if (temp != null) {
          try {
            if (await temp.exists()) await temp.delete();
          } catch (_) {}
        }
      }
    }
    onProgress?.call(wanted.length, wanted.length);
    return outcome;
  }

  /// Puts one staged blob where its entry says it belongs, returning the bytes
  /// that landed or null when nothing was installed.
  ///
  /// The one place the blob kinds' *placement* lives, shared by the fetch
  /// beat and the push route (slice 24): a file is a managed-root check plus an
  /// atomic rename, a skill directory is extracted and re-hashed before it is
  /// swapped in. A pushed blob and a pulled one must pass the same gates.
  Future<int?> _landStagedBlob(SyncBlobEntry entry, File staged) async {
    if (entry.kind == SyncBlobEntry.kindSkillDir) {
      final applied = await dataPlane.applySkillBlob(
        skillId: entry.key,
        dirHash: entry.contentHash,
        zip: staged,
      );
      return applied ? await staged.length() : null;
    }
    return placeFileBlob(entry, staged, resolve: dataPlane.blobPathResolver);
  }

  /// Books one landed blob into [outcome]: the one place the two kinds'
  /// bookkeeping is written, so a pull and a push cannot count differently.
  void _recordLanded(
    SyncBlobEntry entry,
    int landed,
    _BlobPullOutcome outcome,
  ) {
    if (entry.kind == SyncBlobEntry.kindSkillDir) {
      outcome.landedSkillIds.add(entry.key);
    } else {
      outcome.landedByUri[entry.key] = entry.withSize(landed);
    }
    outcome.bytes += landed;
    outcome.failed.remove(entry.target);
  }

  /// One state reload after a blob beat, on either side of the session.
  ///
  /// A skill body that landed is invisible to the business apply: its record may
  /// already be here (a retried fetch, a body the peer only just grew) and it
  /// carries no content clock of its own. A plugin folder is the same situation
  /// one plane over, and its reload happens where its files land
  /// ([SyncFileOutcome.landedRoots]).
  Future<void> _reloadAfterLandedBlobs(_BlobPullOutcome pulled) async {
    if (pulled.landedSkillIds.isEmpty) return;
    await dataPlane.reloadBusiness();
  }

  /// Pushes the workspace files the responder could not take for itself, over
  /// the connection this round already holds (slice 23).
  ///
  /// The responder only ever asks for pairs it planned to fetch and could not
  /// land — no reverse connection to this device, or a transfer that failed —
  /// and each request names the version this device advertised in the push. A
  /// file that is no longer that version is skipped here: [SyncFilePlane.serve]
  /// re-stats it against the advertised stamp, and pushing bytes the receiver
  /// would refuse only wastes the transfer. A failed push is owed, not fatal:
  /// the file keeps its unadvanced ledger entry and is asked for again next
  /// session.
  ///
  /// Sequential on purpose. The control beats are request/response on one
  /// connection, and a workspace's misses are a handful of files; running them
  /// concurrently would buy nothing and make the failure story per-file
  /// unclear.
  Future<Map<SyncFileRootKind, ({int files, int bytes, int failed})>>
  _pushRequestedFiles({
    required SyncClientSession session,
    required String peerDeviceId,
    required List<SyncFileRequest> requests,
    void Function(int bytes)? onPushed,
  }) async {
    final totals = <SyncFileRootKind, ({int files, int bytes, int failed})>{};
    ({int files, int bytes, int failed}) of(SyncFileRootKind kind) =>
        totals[kind] ?? (files: 0, bytes: 0, failed: 0);
    for (final request in requests) {
      final kind = request.kind;
      final content = dataPlane.filePlane(kind);
      var pushed = 0;
      var landed = false;
      try {
        final file = content == null
            ? null
            : await content.serve(
                peerDeviceId: peerDeviceId,
                rootId: request.rootId,
                relPath: request.relPath,
              );
        if (file == null) {
          // Not a silent skip: the peer asked for this version and it is not
          // servable any more. The peer keeps the entry owed and asks again, so
          // the session is not a failure — but it is a push this session did not
          // deliver, and the report says so.
          debugPrint(
            'sync ${kind.wire}: not pushing ${request.rootId}/'
            '${request.relPath}: it is no longer the advertised version',
          );
        } else {
          await session.pushFile(
            kind: kind,
            rootId: request.rootId,
            relPath: request.relPath,
            source: file,
            advertised: request.stamp,
          );
          landed = true;
          pushed = request.stamp.size;
          debugPrint(
            'sync ${kind.wire}: pushed ${request.rootId}/'
            '${request.relPath} (${request.stamp.size} B) to the peer',
          );
        }
      } catch (error) {
        // Owed, not fatal: the peer's ledger keeps the entry and the next
        // session asks again. Counted so a transfer that moved nothing is not
        // reported as a session that moved everything.
        landed = false;
        debugPrint(
          'sync ${kind.wire}: pushing ${request.rootId}/'
          '${request.relPath} failed: ${redactSyncText('$error')}',
        );
      } finally {
        final prior = of(kind);
        totals[kind] = (
          files: prior.files + (landed ? 1 : 0),
          bytes: prior.bytes + (landed ? pushed : 0),
          failed: prior.failed + (landed ? 0 : 1),
        );
        onPushed?.call(landed ? pushed : 0);
      }
    }
    return totals;
  }

  /// Pushes the blobs the responder could not take for itself, over the
  /// connection this round already holds (slice 24).
  ///
  /// The same shape as [_pushRequestedWorkspaceFiles], and for the same reason:
  /// the peer that cannot be dialled back is the peer whose pictures never
  /// arrive, so the side that holds them has to send them. The responder asks
  /// only for blobs its own plan named, and a blob this device no longer backs
  /// at the requested hash is skipped here — the receiver would refuse those
  /// bytes anyway, and the entry stays owed rather than half-true.
  ///
  /// Sequential on purpose: these are control-beat requests on one connection,
  /// and pushing several large attachments at once would buy nothing while
  /// making a stalled transfer's cause unclear.
  Future<({int blobs, int bytes, int failed})> _pushRequestedBlobs({
    required SyncClientSession session,
    required String peerDeviceId,
    required List<SyncBlobEntry> requests,
    void Function(int bytes)? onPushed,
  }) async {
    if (requests.isEmpty) return (blobs: 0, bytes: 0, failed: 0);
    var blobs = 0;
    var bytes = 0;
    var failed = 0;
    for (final entry in requests) {
      var pushed = 0;
      try {
        final file = await _blobToPush(peerDeviceId, entry);
        if (file == null) {
          failed++;
          debugPrint(
            'sync blob: not pushing ${entry.key}: this device no longer backs '
            '${entry.contentHash}',
          );
          continue;
        }
        final size = await file.length();
        await session.pushBlob(entry: entry, source: file, size: size);
        blobs++;
        pushed = size;
        bytes += size;
        debugPrint('sync blob: pushed ${entry.key} ($size B) to the peer');
      } catch (error) {
        failed++;
        debugPrint(
          'sync blob: pushing ${entry.key} failed: '
          '${redactSyncText('$error')}',
        );
      } finally {
        onPushed?.call(pushed);
      }
    }
    return (blobs: blobs, bytes: bytes, failed: failed);
  }

  /// The local file behind one blob this device is about to push, or null when
  /// it can no longer back that hash.
  ///
  /// Resolution goes through [_servableBlob] — the same authority a `GET`
  /// consults, so the push serves exactly what a fetch would have — plus the
  /// entry's own key: a request the peer carries over from an earlier session
  /// names the URI it was advertised at, and that is the only thing left that
  /// can turn the hash back into a path once the published set is gone. A file
  /// blob is hashed again on top of it: a published mapping is a memory of what
  /// the file *was* at manifest time, and the receiver's digest check would
  /// throw the transfer away. The hasher memoises by (path, length, mtime), so
  /// an unchanged file costs a stat.
  Future<File?> _blobToPush(String peerDeviceId, SyncBlobEntry entry) async {
    final File? file;
    try {
      file = await _servableBlob(
        entry.contentHash,
        // Only a file entry's key is a URI; a skill entry's is the skill id,
        // which the published-skill and live-scan steps already resolve.
        key: entry.kind == SyncBlobEntry.kindFile ? entry.key : null,
      );
    } catch (error) {
      debugPrint('sync: serving blob ${entry.contentHash} failed: $error');
      return null;
    }
    if (file == null) return null;
    if (entry.kind == SyncBlobEntry.kindFile &&
        !await _isContent(file, entry.contentHash)) {
      return null;
    }
    return file;
  }

  /// Builds the blob manifest one advertisement is about to name, and records
  /// what it names — one step, because the two are one promise.
  ///
  /// Every advertisement this device makes goes through here: the page loop, the
  /// empty-push first beat, and the fetch response. What it names the peer is
  /// then expected to pull, and those pulls are answered out of
  /// [_publishedBlobs] — so a manifest built without being remembered is a 404
  /// this device caused, and the peer records the miss and asks again next
  /// session, by which time the advertisement is gone.
  ///
  /// The empty-push branch is where that defect cost a file outright: a push
  /// whose only payload is a business row (a chat background is one) has no
  /// conversation page, so it advertised its blob from that branch, forgot it,
  /// and lost the file for good — the row had already been acknowledged, so
  /// nothing on either side ever asked again.
  Future<List<SyncBlobEntry>> _advertiseBlobs({
    required List<SyncSubtreePayload> subtrees,
    required SyncBusinessPayload business,
  }) async {
    final assets = await dataPlane.buildBlobManifest(
      subtrees: subtrees,
      business: business,
    );
    _rememberPublished(assets);
    return assets;
  }

  /// Remembers what this device can serve for a manifest it just advertised.
  /// The server resolves a blob hash from here first (the common case), then
  /// falls back to the asset registry and a live skill hash scan — which is
  /// what lets a blob pending from an *earlier* session still be served.
  ///
  /// The entries come off the wire, so a file entry is only remembered when it
  /// names a managed blob root — the same allowlist the manifest builder and
  /// the placement path enforce. That bounds *where* a peer may name a file
  /// from; it is not content verification, and it never was — the peer supplies
  /// the digest together with the path, so the digest is checked when the file
  /// is served (see [_servableBlob]), not when it is remembered. Without the
  /// allowlist a peer could name paths under roots this build does not manage at
  /// all, which is a different (and wider) defect.
  void _rememberPublished(List<SyncBlobEntry> entries) {
    for (final entry in entries) {
      if (entry.kind == SyncBlobEntry.kindFile) {
        if (!isAllowedFileBlobUri(entry.key)) continue;
        final resolved = dataPlane.blobPathResolver(entry.key);
        if (resolved != null) {
          _publishedBlobs[entry.contentHash] = File(resolved);
        }
      } else if (entry.kind == SyncBlobEntry.kindSkillDir) {
        _publishedSkillIds[entry.contentHash] = entry.key;
      }
    }
  }

  @override
  Future<File?> handleFetchBlob(
    String peerDeviceId,
    String contentHash, {
    required SyncAdmission admission,
  }) async {
    try {
      // Zipping a skill body is the one read that can take minutes (it walks
      // and archives a directory), so the whole resolution runs under the
      // request's budget: a peer that stopped waiting is not owed a body.
      return await admission.io(() => _servableBlob(contentHash));
    } on SyncAdmissionLost {
      rethrow;
    } catch (error) {
      // A body that changed between the manifest and the fetch is simply not
      // servable: the peer records the miss and retries next session.
      debugPrint('sync: serving blob $contentHash failed: $error');
      return null;
    }
  }

  /// The local file this device can serve for [contentHash], or null.
  ///
  /// One authority for both readers: the same resolution a `GET` consults
  /// (through [handleFetchBlob]), plus the entry's key, which only a push
  /// carries.
  ///
  /// [key] is the URI a file entry was advertised at. The `GET` route is a bare
  /// hash and stays that way on purpose: a fetch names content, and letting a
  /// peer-supplied path into that resolution would be a capability the route
  /// does not need. A push is this device answering an entry the peer still owes
  /// from an earlier session, and what that entry keeps is the URI — the
  /// published map is memory that `stop()` clears, and for a file blob nothing
  /// durable records which local path a hash came from. So the key is honoured
  /// here, gated by the managed-root allowlist, and it is the reason a retry
  /// after a relaunch resolves at all.
  ///
  /// Every branch that returns a *file* proves the file's bytes are the content
  /// [contentHash] names (see [_isContent]). None of those may return on a path
  /// check alone: each is a memory of what a path *was*, and the published map
  /// is written from peer-supplied manifests as well as this device's own. The
  /// two skill branches are exempt by nature, not by oversight: what they serve
  /// is a zip of a directory, no zip hashes to the directory's hash, and they
  /// prove the directory instead — do not put [_isContent] there, it would 404
  /// every skill.
  Future<File?> _servableBlob(String contentHash, {String? key}) async {
    final published = _publishedBlobs[contentHash];
    // The peer-writable branch: `_rememberPublished` runs over an incoming
    // manifest too, and stores the digest the peer sent for the URI it named —
    // resolved against *this* device's roots. So the entry is a claim, not a
    // measurement, and a keyless `GET` for that digest would otherwise hand the
    // peer whatever local file the URI happens to name.
    if (published != null && await _isContent(published, contentHash)) {
      return published;
    }
    // A pending retry from a previous launch, resolved through the URI it
    // carries. The allowlist bounds *where* a peer may name a file from — the
    // same roots the manifest builder and the placement path enforce — and it is
    // not content verification: a peer can still name any file this device holds
    // under those roots. What proves the bytes are the requested content is the
    // digest check below, which is therefore not redundant with the allowlist and
    // must not be dropped: the entry is a request for content, not for whatever
    // now sits at that path.
    if (key != null && isAllowedFileBlobUri(key)) {
      final resolved = dataPlane.blobPathResolver(key);
      if (resolved != null) {
        final file = File(resolved);
        if (await _isContent(file, contentHash)) return file;
      }
    }
    final skillId = _publishedSkillIds[contentHash];
    if (skillId != null) {
      return dataPlane.skillBlobForHash(skillId: skillId, dirHash: contentHash);
    }
    // A pending retry from a previous launch. The content-addressed asset
    // registry is the durable authority for what this device holds.
    final registered = await dataPlane.assetFileForContentHash(contentHash);
    if (registered != null && await _isContent(registered, contentHash)) {
      return registered;
    }
    // A skill body that still hashes to the requested value.
    return dataPlane.skillBlobForContentHash(contentHash);
  }

  /// Whether [file] really is the content [contentHash] names — the one check a
  /// file blob passes before this device serves or pushes it.
  ///
  /// A path check is not it. Every mapping this function consults is a memory of
  /// what a path *was*, and the published map is written from peer-supplied
  /// manifests as well as this device's own: an entry there carries the peer's
  /// digest for the URI it named, so a paired peer could otherwise be handed any
  /// readable file under a managed root by asking for a digest it picked. A
  /// served file is content-addressed, so the bytes have to match. The hasher
  /// memoises by (path, length, mtime), so an unchanged file costs a stat.
  Future<bool> _isContent(File file, String contentHash) async =>
      (await dataPlane.fileHasher.hashOf(file)) == contentHash;

  @override
  Future<File?> handleFetchFile(
    String peerDeviceId,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required SyncAdmission admission,
  }) async {
    final content = dataPlane.filePlane(kind);
    // No plane for this kind in this build (conversation-only tests): the route
    // answers 404 and the caller counts an unapplied file, which is exactly
    // what "this device cannot serve it" means.
    if (content == null) return null;
    return content.serve(
      peerDeviceId: peerDeviceId,
      rootId: rootId,
      relPath: relPath,
    );
  }

  /// Receives one workspace file the initiator pushed because this device could
  /// not fetch it (slice 23).
  ///
  /// Three refusals, in order, before a byte of the body is trusted:
  ///
  /// * the session must exist and have taken its push — a push without one has
  ///   no request set, so it has nothing that could authorize a write;
  /// * the pair must be in that session's request set, which is built from the
  ///   table the initiator itself advertised: a crafted `(workspace, path)` has
  ///   never been advertised and so can never be written;
  /// * the declared size must be the size that was asked for, so a peer cannot
  ///   substitute a different version of the file for the one it offered.
  ///
  /// What is left is the switch and the four landing gates, which the content
  /// plane applies exactly as it does for a fetched file. The landed stamp goes
  /// into the session, not the checkpoint: the ledger is written once, at the
  /// fetch beat, after every file this session moved is known.
  ///
  /// The edit time is not a parameter: it travels in the request set's stamp,
  /// which is the version this device asked for, and that is the only stamp the
  /// landing may put on the file.
  @override
  Future<bool> handlePutFile(
    String peerDeviceId,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  }) async {
    final session = _sessions[peerDeviceId];
    // A cancelled session takes no more bodies: [cancelSession] removed it from
    // the map in the call, so the lookup alone refuses an upload that arrives
    // after the user stopped it — and the peer is told why by its own next beat.
    if (session == null) {
      await _discard(body, size);
      return false;
    }
    // A pushed file is peer work on the session, so it is a beat: the idle sweep
    // must not decide this session is gone while the upload is still arriving.
    // Without this, an upload phase longer than [kSessionIdleTtl] was swept out
    // by this device's own next round — every remaining put then found no
    // session, and the fetch beat that follows failed with `sessionMissing` —
    // which is the long first sync the sweeps exist to protect, killed from the
    // other end.
    _beginBeat(session);
    try {
      return await _receivePutFile(
        session,
        kind,
        rootId,
        relPath,
        size: size,
        body: body,
        admission: admission,
      );
    } finally {
      _endBeat(session);
    }
  }

  /// [handlePutWorkspaceFile]'s body, run inside that put's beat.
  Future<bool> _receivePutFile(
    _ResponderSession session,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  }) async {
    if (!session.pushSeen) {
      await _discard(body, size);
      return false;
    }
    // A request names the file the way the initiator advertised it: this key is
    // wire identity, never the canonical path key, and both the ask and the put
    // that answers it must spell it the same way.
    final key = dataPlane.filePlane(kind)?.serveKey(rootId, relPath);
    final requested = key == null ? null : session.fileRequests[key];
    if (requested == null || requested.stamp.size != size) {
      await _discard(body, size);
      debugPrint(
        'sync ${kind.wire}: refusing a push for $rootId/$relPath: this '
        'session did not ask for that version',
      );
      return false;
    }
    final content = dataPlane.filePlane(kind);
    if (content == null) {
      await _discard(body, size);
      return false;
    }
    File? staged;
    var received = 0;
    try {
      staged = await store.newBlobTempFile();
      final sink = staged.openWrite();
      try {
        await for (final chunk in body) {
          received += chunk.length;
          // The declared length is the contract; a body that exceeds it is a
          // peer bug or a hostile one, and neither gets to fill this disk.
          if (received > size) throw const _PushTooLarge();
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (received != size) {
        debugPrint(
          'sync ${kind.wire}: refusing a push for $rootId/$relPath: '
          '$received bytes arrived, $size were asked for',
        );
        return false;
      }
      // The commit: the rename into the workspace happens inside `acceptPushed`,
      // so a cancel has to land before the call rather than inside it. Staging
      // is not state — the whole body arrived, and it is thrown away either way.
      admission.check();
      final landed = await content.acceptPushed(
        rootId: rootId,
        relPath: relPath,
        staged: staged,
        advertised: requested.stamp,
        // The premise the landing is judged by: what this pairing last agreed
        // about this path, carried from the checkpoint read at session start. A
        // file written here since makes the arrival refuse itself rather than
        // replace the user's edit.
        //
        // The ledger is keyed canonically (a spelling is a fact about one disk,
        // see `workspacePathKey`), while [relPath] is the spelling the pusher
        // advertised. Looking the raw path up here missed every case variant,
        // and the landing then fell back to mtime alone.
        agreed: _ledgerOf(
          session.checkpoint,
          kind,
        )[rootId]?[workspacePathKey(relPath)],
        myDeviceId: identity.deviceId,
        peerDeviceId: session.initiatorHello.deviceId,
      );
      if (landed == null) return false;
      if (landed.kept) {
        // Judged and refused: this device's version won the verdict of a
        // rule-matched pair that cannot be merged as records. Nothing was
        // written, so nothing is recorded — no checkpoint entry, no byte count,
        // no "repaired" push. The request is still answered (the peer's version
        // reached its judge), and the next session plans from the files as they
        // are.
        session.fileRequests.remove(key);
        // Except the miss: the file *was* owed (this session asked for it) and
        // the answer is "you already hold the newer version", so it is no longer
        // owed. Without this, `filesMissing - repaired` kept a miss for a file
        // the same path says is settled, and the keeper's card showed "could not
        // be applied" while it held the winning copy.
        session.filePushes[kind] =
            (session.filePushes[kind] ?? const _FilePush()).plus(repaired: 1);
        return true;
      }
      final written = landed.stamp;
      // The ledger half of this event is canonical for the same reason: this map
      // is merged into the checkpoint by `ledgerWithPushed`, and one file has one
      // entry there whatever either side called it.
      //
      // The pair written is `(what landed here, what the pusher advertised)` —
      // and it is a true *snapshot* of the two disks, not an agreement: the
      // pusher has not computed the union (it pushed because it could not fetch,
      // slice 23, and it merges only when its own fetch beat runs). A plain
      // replace is safe to record that way — the bytes are the pusher's own
      // version at the stamp it named, so the pair describes a state the pusher
      // really holds.
      //
      // A *merged* landing is not: the bytes here are the union, which the pusher
      // does not have. Recording `(union, advertised)` there made the next plan
      // read `mine == agreed.mine` and delete the union when the pusher — who
      // never saw it — removed its own copy. So a merged push advances no entry,
      // exactly as the direct merge arms no longer do; the next session's
      // `mine == peers -> none` arm writes the agreement from evidence.
      (session.pushedWriteRoots[kind] ??= <String>{}).add(rootId);
      if (!landed.merged) {
        session.pushedFiles
            .putIfAbsent(kind, () => {})
            .putIfAbsent(
              rootId,
              () => <String, SyncAgreedFile>{},
            )[workspacePathKey(relPath)] = SyncAgreedFile(
          written,
          requested.stamp,
        );
      }
      session.filePushes[kind] = (session.filePushes[kind] ?? const _FilePush())
          .plus(
            files: 1,
            bytes: written.size,
            // Every file this side pushes is one its own fetch counted missing:
            // the push is the repair, and reporting both would name the same
            // file absent and arrived.
            repaired: 1,
          );
      // A push that lands a `peerWins` is the replacement the fetch could not
      // perform, and the card has to say so: `peerWins` promises "counted, never
      // silent", and this is the one arrival the fetch's own counter never sees.
      //
      // The landing's own verdict counts the same fact from the *write*: a
      // rule-matched path whose documents could not be merged takes the ordinary
      // verdict, and when the incoming version wins that write replaced this
      // device's edit. The fetch's `replacedUnlanded` set only ever named
      // `peerWins`, so a degraded `mergeBoth` push was counted as an arrival and
      // not as the loss it was. One event, one count: the `||` keeps a landing
      // that is both from being counted twice.
      final replacedByLanding =
          !landed.merged &&
          (landed.decided == WorkspaceFileAction.peerWins ||
              landed.decided == WorkspaceFileAction.mergeBoth);
      if (session.fileReplacements.remove(key) || replacedByLanding) {
        session.filePushes[kind] =
            (session.filePushes[kind] ?? const _FilePush()).plus(
              replacements: 1,
            );
      }
      // Asked for and delivered: nothing may write that pair again this
      // session, and the next one re-plans from the ledger this produced.
      session.fileRequests.remove(key);
      return true;
    } on SyncAdmissionLost {
      // Not a failed transfer: the request is over, and the caller must hear
      // 504 rather than the 404 a refused push would mean.
      rethrow;
    } catch (error) {
      debugPrint(
        'sync ${kind.wire}: receiving the pushed $rootId/$relPath failed: '
        '${redactSyncText('$error')}',
      );
      return false;
    } finally {
      try {
        if (staged != null && await staged.exists()) await staged.delete();
      } catch (_) {}
    }
  }

  /// Reads and drops up to [limit] bytes of a request body this device is
  /// refusing.
  ///
  /// A refusal answered while the peer is still writing leaves the socket
  /// half-read until the route deadline — and a peer that pushed a workspace
  /// file has spent the send either way, so the only thing left to choose is
  /// whether the connection is left wedged. Nothing here is trusted: the read
  /// stops at the declared length, and a body that dies mid-flight is the same
  /// answer as one that was never read.
  static Future<void> _discard(Stream<List<int>> body, int limit) async {
    var seen = 0;
    try {
      await for (final chunk in body) {
        seen += chunk.length;
        if (seen >= limit) break;
      }
    } catch (_) {}
  }

  /// Receives one blob the initiator pushed because this device could not fetch
  /// it (slice 24) — the blob plane's half of [handlePutWorkspaceFile].
  ///
  /// Three refusals before a byte is trusted, exactly as for a file:
  ///
  /// * the session must exist and have taken its push — no push beat, no request
  ///   set, and therefore nothing that could authorize a write;
  /// * the `(kind, key)` must be an entry this session asked for, and the
  ///   route's hash must be that entry's hash — a crafted target has never been
  ///   advertised and can never be written (the placement allowlist then keeps
  ///   even an advertised URI inside the managed roots);
  /// * a file blob's declared length must be the size that was asked for, so a
  ///   peer cannot substitute a different version for the one it offered.
  ///
  /// The bytes are then checked by the *receiver*, which is where both
  /// directions put that authority: a file is hashed and compared, a skill's zip
  /// is extracted and its directory re-hashed. A skill body that lands is paired
  /// with its record before this returns — the record was stripped from the
  /// business apply while the body was missing, and a body that sits on disk
  /// without one is adopted by the skills rescan as a fresh default record.
  @override
  Future<bool> handlePutBlob(
    String peerDeviceId,
    String contentHash, {
    required String kind,
    required String key,
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  }) async {
    final session = _sessions[peerDeviceId];
    // Same refusal as the file plane's: the map is the session, and a cancelled
    // one is already gone.
    if (session == null) {
      await _discard(body, size);
      return false;
    }
    // The blob plane's put is a beat for the same reason the file plane's is:
    // a body that takes longer than [kSessionIdleTtl] to arrive is the session
    // being worked on, not the session being abandoned.
    _beginBeat(session);
    try {
      return await _receivePutBlob(
        peerDeviceId,
        session,
        contentHash,
        kind: kind,
        key: key,
        size: size,
        body: body,
        admission: admission,
      );
    } finally {
      _endBeat(session);
    }
  }

  /// [handlePutBlob]'s body, run inside that put's beat.
  Future<bool> _receivePutBlob(
    String peerDeviceId,
    _ResponderSession session,
    String contentHash, {
    required String kind,
    required String key,
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  }) async {
    if (!session.pushSeen) {
      await _discard(body, size);
      return false;
    }
    final requested = session.blobRequests[SyncBlobEntry.targetOf(kind, key)];
    if (requested == null ||
        requested.contentHash != contentHash ||
        requested.kind != kind ||
        requested.key != key ||
        (kind == SyncBlobEntry.kindFile && requested.byteSize != size)) {
      await _discard(body, size);
      debugPrint(
        'sync blob: refusing a push for $kind "$key": this session did not ask '
        'for that version',
      );
      return false;
    }
    File? staged;
    var received = 0;
    try {
      staged = await store.newBlobTempFile();
      final sink = staged.openWrite();
      try {
        await for (final chunk in body) {
          received += chunk.length;
          // A chunked body is refused at the route, so this is the peer lying
          // about its own declaration; a skill's zip has no agreed length, so
          // for it this is a self-consistency check rather than a contract.
          if (received > size) throw const _PushTooLarge();
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (received != size) {
        debugPrint(
          'sync blob: refusing a push for "$key": $received bytes arrived, '
          '$size were declared',
        );
        return false;
      }
      if (kind == SyncBlobEntry.kindFile) {
        final digest = await dataPlane.fileHasher.hashOf(staged);
        if (digest != contentHash) {
          // The peer's file changed since the manifest it published. Nothing is
          // placed, and the entry is asked for again from whoever has it.
          debugPrint(
            'sync blob: refusing a push for "$key": the bytes hash to $digest, '
            'not $contentHash',
          );
          return false;
        }
      }
      // The commit, same rule as the file plane: the placement (a rename, or a
      // verified directory swap) must not start once the request is over.
      admission.check();
      final landed = await _landStagedBlob(requested, staged);
      if (landed == null) {
        debugPrint('sync blob: the pushed $kind "$key" did not verify');
        return false;
      }
      // Landed: it counts as this side's, it is no longer owed, and it may not
      // be written again this session.
      _recordLanded(requested, landed, session.blobPull);
      session.pushedBlobs++;
      session.pushedBlobBytes += landed;
      session.blobRequests.remove(requested.target);
      // A body that landed here arrives *after* the push beat applied — and
      // stripped — its record, so the row has to be deployed now. Both kinds are
      // one rule: a directory without its record is adopted by the next scan as
      // a fresh install.
      final pairedWire = kind == SyncBlobEntry.kindSkillDir
          ? SyncDataPlane.skillWire
          : null;
      if (pairedWire != null) {
        await _pairPushedBody(peerDeviceId, session, pairedWire, key);
      }
      return true;
    } on SyncAdmissionLost {
      rethrow;
    } catch (error) {
      debugPrint(
        'sync blob: receiving the pushed $kind "$key" failed: '
        '${redactSyncText('$error')}',
      );
      return false;
    } finally {
      try {
        if (staged != null && await staged.exists()) await staged.delete();
      } catch (_) {}
    }
  }

  /// Deploys the record of a skill body that just arrived by push.
  ///
  /// The push beat strips the record of every body it could not verify, and a
  /// pushed body lands *after* that apply — so without this the session ends
  /// with a directory and no row. That is not a harmless intermediate state: the
  /// next `catalog.scan()` / `SkillsService` rescan adopts a row-less directory
  /// as a fresh record stamped *now*, with `enabled` from the scan's default,
  /// which then beats the peer's record in the next merge and silently replaces
  /// the user's settings. (A plugin folder no longer arrives as a body: its
  /// files ride the file plane and its row is applied with the push.)
  ///
  /// Only this body's rows travel through [SyncDataPlane.applyBusiness] — the
  /// rest of the push was applied beats ago — and the row joins
  /// [receivedBusiness], which is what the fetch beat's checkpoint advance reads.
  /// So this is also what makes the skill or plugin usable in *this* session
  /// rather than the next one, and the apply is what reloads the providers, so a
  /// page that is open sees the folder it just received.
  Future<void> _pairPushedBody(
    String peerDeviceId,
    _ResponderSession session,
    String kindWire,
    String id,
  ) async {
    final rows = [
      for (final row
          in session.pushedBusiness.entities[kindWire] ??
              const <Map<String, dynamic>>[])
        if (row['id'] == id) row,
    ];
    if (rows.isEmpty) {
      // The body arrived without its record in the push: the next session's
      // plan brings it, and the rescan window is documented in the ADR.
      return;
    }
    final outcome = await dataPlane.applyBusiness(
      SyncBusinessPayload(entities: {kindWire: rows}),
      myDeviceId: identity.deviceId,
      peerDeviceId: peerDeviceId,
      skipKeys: session.businessSkipKeys,
    );
    if (outcome.deferred) {
      // A restore holds the write fence: the record is not ours to write yet,
      // and claiming it in the checkpoint would read as "the peer has it".
      debugPrint(
        'sync blob: the record of the pushed $kindWire $id was deferred',
      );
      return;
    }
    final entities = {
      for (final entry in session.receivedBusiness.entities.entries)
        entry.key: List<Map<String, dynamic>>.of(entry.value),
    };
    entities[kindWire] = [...?entities[kindWire], ...rows];
    session.receivedBusiness = SyncBusinessPayload(
      entities: entities,
      preferences: session.receivedBusiness.preferences,
    );
    if (kindWire == SyncDataPlane.skillWire) {
      // The body is here and its record is applied, so the content plan's
      // verdict for this skill is settled: keeping it deferred would keep the
      // skill baseline (and the record) one session behind for no reason.
      session.deferredSkills.remove(id);
    }
  }

  /// One batch's file table for [kind]. The switch is here so a second kind is
  /// an added arm rather than a second table reader.
  static SyncWorkspaceFileTables _peerTablesOf(
    SyncDeltaBatch batch,
    SyncFileRootKind kind,
  ) => switch (kind) {
    SyncFileRootKind.workspace => batch.workspaceFiles,
    SyncFileRootKind.sessionOutputs => batch.sessionFiles,
    SyncFileRootKind.pluginFolder => batch.pluginFiles,
  };

  /// One kind's ledger out of a checkpoint, for the session that is planning
  /// against it.
  static Map<String, Map<String, SyncAgreedFile>> _ledgerOf(
    SyncCheckpoint checkpoint,
    SyncFileRootKind kind,
  ) => switch (kind) {
    SyncFileRootKind.workspace => checkpoint.workspaceFiles,
    SyncFileRootKind.sessionOutputs => checkpoint.sessionFiles,
    SyncFileRootKind.pluginFolder => checkpoint.pluginFiles,
  };

  /// The acknowledgement's asks as this session's request set, keyed by the
  /// plane's `serveKey`.
  ///
  /// Every entry is a file the initiator advertised in the push this session
  /// accepted, which is what makes the set the write authorization for a pushed
  /// file. An entry whose kind this build has no plane for cannot be served, so
  /// it is dropped here rather than asked for and then refused at the route.
  Map<String, SyncFileRequest> _fileRequestsOf(List<SyncFileRequest> requests) {
    final keyed = <String, SyncFileRequest>{};
    for (final request in requests) {
      final plane = dataPlane.filePlane(request.kind);
      if (plane == null) continue;
      keyed[plane.serveKey(request.rootId, request.relPath)] = request;
    }
    return keyed;
  }

  /// Folds one completed push run into the round's per-kind totals.
  static void _recordPush(
    Map<SyncFileRootKind, _FilePush> into,
    SyncFileRootKind kind,
    ({int files, int bytes, int failed}) pushed, {
    int repaired = 0,
  }) {
    into[kind] = (into[kind] ?? const _FilePush()).plus(
      files: pushed.files,
      bytes: pushed.bytes,
      failed: pushed.failed,
      repaired: repaired,
    );
  }

  /// The file ledger this session ends with: everything the push beat agreed,
  /// plus every file the initiator pushed afterwards.
  ///
  /// One place, at the fetch beat, because a pushed file arrives *after* the
  /// beat that produced the ledger's base — two writers for one checkpoint is
  /// exactly how an advance gets lost.
  Map<String, Map<String, SyncAgreedFile>> _finalFileLedger(
    _ResponderSession session,
    SyncFileRootKind kind,
  ) {
    final ledger =
        session.fileOutcomes[kind]?.ledger ??
        _ledgerOf(session.checkpoint, kind);
    final content = dataPlane.filePlane(kind);
    final pushed = session.pushedFiles[kind];
    if (content == null || pushed == null || pushed.isEmpty) return ledger;
    return content.ledgerWithPushed(ledger, pushed);
  }

  SyncSessionReport _report({
    required int sent,
    required int received,
    required Iterable<SyncSubtreeApplyOutcome> outcomes,
    required int deferred,
    required int deletedLocally,
    bool cancelled = false,
    int deletedBlocked = 0,
    SyncBusinessPayload business = const SyncBusinessPayload(),
    SyncBusinessPayload receivedBusiness = const SyncBusinessPayload(),
    SyncBusinessApplyOutcome? appliedBusiness,
    _BlobPullOutcome? blobPull,
    int skillConflicts = 0,
    int deferredSkills = 0,
    Map<SyncFileRootKind, SyncFileOutcome> files = const {},
    Map<SyncFileRootKind, _FilePush> pushes = const {},
    int workspaceFoldersKept = 0,
    int removedPluginRows = 0,
    Map<SyncFileRootKind, int> workspacesDroppedByCap = const {},
    int blobsPushed = 0,
    int blobBytesPushed = 0,
    int blobsPushFailed = 0,
    int? clockSkewMs,
  }) {
    var upserted = 0;
    var deleted = 0;
    var conversationsWithDocumentsReplaced = 0;
    for (final outcome in outcomes) {
      upserted += outcome.upsertedMessages;
      deleted += outcome.deletedMessages;
      if (outcome.documentReplaced) conversationsWithDocumentsReplaced++;
    }
    final entityRows =
        _entityRowCount(business) + _entityRowCount(receivedBusiness);
    final preferenceRows =
        business.preferences.length + receivedBusiness.preferences.length;
    // The incoming half on its own, for the arrival gate: it cannot use the
    // aggregates above, which are deliberately bidirectional.
    final entityRowsReceived = _entityRowCount(receivedBusiness);
    final preferenceRowsReceived = receivedBusiness.preferences.length;
    final blobsMoved = blobPull?.landedCount ?? 0;
    final blobBytes = blobPull?.bytes ?? 0;
    final skillsUpdated = blobPull?.landedSkillIds.length ?? 0;
    final blobsMissing = blobPull?.failed.length ?? 0;
    final entityRowsLost = appliedBusiness?.entityRowsLost ?? 0;
    final preferencesLost = appliedBusiness?.preferencesLost ?? 0;
    // Everything the file plane moved for one kind, whichever side asked for it:
    // a file this device pulled and one the peer pushed both arrived here, and
    // the count is what the user sees on the card.
    final workspace = files[SyncFileRootKind.workspace];
    final workspacePush =
        pushes[SyncFileRootKind.workspace] ?? const _FilePush();
    final sessionOutputs = files[SyncFileRootKind.sessionOutputs];
    final sessionPush =
        pushes[SyncFileRootKind.sessionOutputs] ?? const _FilePush();
    final workspaceFetched = workspace?.filesLanded ?? 0;
    final workspaceFiles = workspaceFetched + workspacePush.files;
    final workspaceBytes = (workspace?.bytesLanded ?? 0) + workspacePush.bytes;
    // A file the peer pushed is a miss that was repaired: the fetch failed when
    // this device counted it, and the bytes arrived over the other direction.
    // Reporting both would name the same file missing and present in one card,
    // which is worse than either alone. What remains missing is what no
    // direction moved — a deletion the filesystem refused, or a push that never
    // arrived.
    final workspaceMissing = max(
      0,
      (workspace?.filesMissing ?? 0) - workspacePush.repaired,
    );
    // A local edit replaced by the peer's version, however the bytes arrived: the
    // fetch counts what it lands, and the push counts a `peerWins` the fetch
    // could not land and this device asked for instead.
    final workspaceReplaced =
        (workspace?.filesReplaced ?? 0) + workspacePush.replacements;
    // Plugin folders, counted like the other two kinds: protocol 15 reported
    // these as blobs, and protocol 16 moved them onto the file plane, so
    // without a line here a session that installed a plugin read as "nothing
    // moved". A merge is *not* folded into a replacement count — it keeps both
    // sides' content — and a plugin *replacement* is the degraded case (a
    // `union` rule whose documents cannot be merged), which is a real loss and
    // is named as one.
    final pluginFolders = files[SyncFileRootKind.pluginFolder];
    final pluginPush =
        pushes[SyncFileRootKind.pluginFolder] ?? const _FilePush();
    final pluginFiles = (pluginFolders?.filesLanded ?? 0) + pluginPush.files;
    final pluginBytes = (pluginFolders?.bytesLanded ?? 0) + pluginPush.bytes;
    final pluginFilesRemoved = pluginFolders?.filesRemoved ?? 0;
    final pluginFilesMerged = pluginFolders?.filesMerged ?? 0;
    final pluginFilesReplaced =
        (pluginFolders?.filesReplaced ?? 0) + pluginPush.replacements;
    final pluginFilesMissing = max(
      0,
      (pluginFolders?.filesMissing ?? 0) - pluginPush.repaired,
    );
    // A whole-plugin uninstall removes the row and the code, and the folder's
    // files are not the file plane's business any more (the uninstalling side
    // stops advertising the root), so the row count is the only movement there
    // is. `data/` is deliberately kept on this side: the deletion contract
    // preserves it, and the bin has an entry for the code.
    final pluginsRemoved = removedPluginRows;
    // Push failures per kind: a file this device could not deliver is owed to
    // the peer, and a session that "succeeded" while it was still owed must be
    // able to say so.
    final pluginPushFailed = pluginPush.failed;
    final sessionPushFailed = sessionPush.failed;
    // "Shared no content for this session", both reasons in one number: the
    // switch/caps the plan recorded, plus the shared roots the advertised tables
    // had to drop to stay inside their own cap. The second is the reason nobody
    // could see — the peer reads a dropped root as "not shared" and plans
    // nothing — which is exactly the silence this count exists against.
    final workspacesOmitted =
        (workspace?.rootsOmitted ?? 0) +
        (workspacesDroppedByCap[SyncFileRootKind.workspace] ?? 0);
    final workspacesOmittedReason = workspace == null
        ? null
        : _rootsOmittedReason(
            switchedOff: workspace.rootsSwitchedOff,
            overCap: workspace.rootsOverCap,
            unreadable: workspace.rootsUnreadable,
            droppedByCap:
                workspacesDroppedByCap[SyncFileRootKind.workspace] ?? 0,
          );
    // The plugin face's own omission count, on the same terms: a root that is
    // not shared plans nothing, so it moves nothing and would read as "up to
    // date" — the summary line alone is not a place the user can see.
    final pluginRootsOmitted =
        (pluginFolders?.rootsOmitted ?? 0) +
        (workspacesDroppedByCap[SyncFileRootKind.pluginFolder] ?? 0);
    final pluginRootsOmittedReason = pluginFolders == null
        ? null
        : _rootsOmittedReason(
            switchedOff: pluginFolders.rootsSwitchedOff,
            overCap: pluginFolders.rootsOverCap,
            unreadable: pluginFolders.rootsUnreadable,
            droppedByCap:
                workspacesDroppedByCap[SyncFileRootKind.pluginFolder] ?? 0,
          );
    // The third kind, on the same terms. It has no per-root switch
    // (`SessionOutputFileRootSource.disabledIds` is empty), so only the caps and
    // an unreadable folder can leave its roots out — which is exactly why the
    // omission has to be counted here: a conversation whose outputs exceed the
    // file cap is a user-visible fact with no switch to explain it.
    final sessionRootsOmitted =
        (sessionOutputs?.rootsOmitted ?? 0) +
        (workspacesDroppedByCap[SyncFileRootKind.sessionOutputs] ?? 0);
    final sessionRootsOmittedReason = sessionOutputs == null
        ? null
        : _rootsOmittedReason(
            switchedOff: sessionOutputs.rootsSwitchedOff,
            overCap: sessionOutputs.rootsOverCap,
            unreadable: sessionOutputs.rootsUnreadable,
            droppedByCap:
                workspacesDroppedByCap[SyncFileRootKind.sessionOutputs] ?? 0,
          );
    // The same three numbers for the conversation-outputs face, counted the same
    // way: what this device moved, what it still owes, and what it pushed.
    final sessionFiles = (sessionOutputs?.filesLanded ?? 0) + sessionPush.files;
    final sessionFilesMissing = max(
      0,
      (sessionOutputs?.filesMissing ?? 0) - sessionPush.repaired,
    );
    final sessionFilesPushed = sessionPush.files;
    final skewMinutes = clockSkewMs == null
        ? null
        : (clockSkewMs.abs() / 60000).round();
    final parts = <String>[
      'sent $sent',
      'received $received',
      if (upserted > 0) '+$upserted msgs',
      if (deleted > 0) '-$deleted msgs',
      if (deletedLocally > 0) '-$deletedLocally convs',
      if (deletedBlocked > 0) '$deletedBlocked deletes blocked',
      if (entityRows > 0) 'entities $entityRows',
      if (preferenceRows > 0) 'prefs $preferenceRows',
      if (blobsMoved > 0) 'blobs $blobsMoved ($blobBytes B)',
      if (blobsPushed > 0) 'blobs pushed $blobsPushed ($blobBytesPushed B)',
      if (skillsUpdated > 0) 'skills $skillsUpdated',
      if (workspaceFetched > 0)
        'workspace files $workspaceFetched (${workspace!.bytesLanded} B)',
      if (workspacePush.files > 0)
        'workspace files pushed ${workspacePush.files} (${workspacePush.bytes} B)',
      if ((workspace?.filesRemoved ?? 0) > 0)
        'workspace files removed ${workspace!.filesRemoved}',
      if (workspaceReplaced > 0) 'workspace files replaced $workspaceReplaced',
      if (pluginFiles > 0) 'plugin files $pluginFiles ($pluginBytes B)',
      if (pluginFilesRemoved > 0) 'plugin files removed $pluginFilesRemoved',
      if (pluginFilesMerged > 0) 'plugin files merged $pluginFilesMerged',
      if (pluginFilesReplaced > 0) 'plugin files replaced $pluginFilesReplaced',
      if (pluginFilesMissing > 0) 'plugin files missing $pluginFilesMissing',
      if (pluginsRemoved > 0) 'plugins removed $pluginsRemoved',
      // Gated on what is left after the repair, not on the raw miss count: a miss
      // a push repaired is not a miss, and "workspace files missing 0" is what
      // the raw gate printed for the one case the fallback exists for.
      if (workspaceMissing > 0) 'workspace files missing $workspaceMissing',
      // One line per kind that left roots behind, with the reason — every kind,
      // not only workspaces: a plugin folder whose walk was truncated (a `.git`
      // directory alone can do it) used to sync nothing and say nothing.
      for (final entry in files.entries)
        if (omittedRootsSummary(
              kind: entry.key.wire,
              switchedOff: entry.value.rootsSwitchedOff,
              overCap: entry.value.rootsOverCap,
              unreadable: entry.value.rootsUnreadable,
              droppedByTableCap: workspacesDroppedByCap[entry.key] ?? 0,
            )
            case final line?)
          line,
      if (sessionFiles > 0)
        'session files $sessionFiles'
            ' (${(sessionOutputs?.bytesLanded ?? 0) + sessionPush.bytes} B)',
      if (sessionFilesMissing > 0) 'session files missing $sessionFilesMissing',
      if (sessionFilesPushed > 0) 'session files pushed $sessionFilesPushed',
      if (skillConflicts > 0) '$skillConflicts skill conflicts',
      if (blobsMissing > 0) '$blobsMissing blobs missing',
      if (deferredSkills > 0) 'deferred $deferredSkills skills',
      if ((workspacePush.failed) > 0)
        'workspace pushes failed ${workspacePush.failed}',
      if (blobsPushFailed > 0) 'blob pushes failed $blobsPushFailed',
      if (pluginPushFailed > 0) 'plugin pushes failed $pluginPushFailed',
      if (sessionPushFailed > 0) 'session pushes failed $sessionPushFailed',
      if (deferred > 0) 'deferred $deferred',
      if (appliedBusiness?.deferred == true) 'business deferred',
      if (entityRowsLost > 0) 'lost $entityRowsLost entity rows',
      if (preferencesLost > 0) 'lost $preferencesLost prefs',
      if (conversationsWithDocumentsReplaced > 0)
        'replaced documents in $conversationsWithDocumentsReplaced convs',
      if (skewMinutes != null) 'clock skew ~$skewMinutes min',
    ];
    return SyncSessionReport(
      success: !cancelled,
      cancelled: cancelled,
      summary: cancelled ? 'cancelled' : parts.join(' · '),
      conversationsSent: sent,
      conversationsReceived: received,
      messagesUpserted: upserted,
      messagesDeleted: deleted,
      deferred: deferred,
      conversationsDeletedLocally: deletedLocally,
      deletedBlocked: deletedBlocked,
      entityRows: entityRows,
      preferenceRows: preferenceRows,
      entityRowsReceived: entityRowsReceived,
      preferenceRowsReceived: preferenceRowsReceived,
      blobsMoved: blobsMoved,
      blobBytes: blobBytes,
      skillsUpdated: skillsUpdated,
      skillConflicts: skillConflicts,
      blobsMissing: blobsMissing,
      entityRowsLost: entityRowsLost,
      preferencesLost: preferencesLost,
      conversationsWithDocumentsReplaced: conversationsWithDocumentsReplaced,
      workspaceFiles: workspaceFiles,
      workspaceBytes: workspaceBytes,
      workspaceFilesRemoved: workspace?.filesRemoved ?? 0,
      workspaceConflicts: workspaceReplaced,
      workspaceFilesMissing: workspaceMissing,
      workspaceFoldersKept: workspaceFoldersKept,
      workspacesOmitted: workspacesOmitted,
      workspacesOmittedReason: workspacesOmittedReason,
      pluginsRemoved: pluginsRemoved,
      pluginPushFailed: pluginPushFailed,
      sessionPushFailed: sessionPushFailed,
      pluginRootsOmitted: pluginRootsOmitted,
      pluginRootsOmittedReason: pluginRootsOmittedReason,
      sessionRootsOmitted: sessionRootsOmitted,
      sessionRootsOmittedReason: sessionRootsOmittedReason,
      sessionFiles: sessionFiles,
      sessionFilesMissing: sessionFilesMissing,
      sessionFilesPushed: sessionFilesPushed,
      pluginFiles: pluginFiles,
      pluginBytes: pluginBytes,
      pluginFilesRemoved: pluginFilesRemoved,
      pluginFilesMerged: pluginFilesMerged,
      pluginFilesReplaced: pluginFilesReplaced,
      pluginFilesMissing: pluginFilesMissing,
      workspacePushFailed: workspacePush.failed,
      blobsPushFailed: blobsPushFailed,
      clockSkewMs: clockSkewMs,
    );
  }

  /// Why one kind's roots shared nothing, as the one reason a row can name —
  /// null when every root took part.
  ///
  /// The counters are per-reason, and more than one can be non-zero at once; the
  /// row then says "several reasons" rather than inventing a dominant one. A
  /// root over the file cap and a root over the table cap are the same sentence
  /// to a user only when the cap is named, so they stay distinct.
  static SyncRootsOmittedReason? _rootsOmittedReason({
    required int switchedOff,
    required int overCap,
    required int unreadable,
    required int droppedByCap,
  }) {
    final reasons = <SyncRootsOmittedReason>[
      if (overCap > 0) SyncRootsOmittedReason.overCap,
      if (droppedByCap > 0) SyncRootsOmittedReason.tableCap,
      if (unreadable > 0) SyncRootsOmittedReason.unreadable,
      if (switchedOff > 0) SyncRootsOmittedReason.switchedOff,
    ];
    return switch (reasons.length) {
      0 => null,
      1 => reasons.single,
      _ => SyncRootsOmittedReason.several,
    };
  }

  /// Signed clock divergence against a peer, in milliseconds, or null when
  /// either reading is absent or the gap sits inside the warn threshold. The
  /// comparison uses each side's own clock at hello-build time, so tunnel
  /// latency (tens of milliseconds, or more when relayed) is noise against a
  /// threshold measured in minutes.
  static int? _clockSkewMs(int? myClockUs, int? peerClockUs) {
    if (myClockUs == null || peerClockUs == null) return null;
    final skewMs = ((myClockUs - peerClockUs) / 1000).round();
    return skewMs.abs() > kClockSkewWarnMs ? skewMs : null;
  }

  static int _entityRowCount(SyncBusinessPayload payload) {
    var total = 0;
    for (final rows in payload.entities.values) {
      total += rows.length;
    }
    return total;
  }

  /// Completes a session: records the outcome on the peer record and returns
  /// the report. The save is awaited — the caller sees a report only once it is
  /// durable, and nothing is left writing when the session is already over.
  ///
  /// A failed session updates [SyncPeerRecord.lastReport] but not
  /// [SyncPeerRecord.lastSyncedAt]: "last synced" is a claim about the data the
  /// user sees, and an unreachable peer changed none of it. The stamp otherwise
  /// regressed to "just now" on every failure — exactly when nothing synced.
  ///
  /// There is no endpoint to promote any more: the pair has one address, and it
  /// only changes by re-pairing.
  Future<SyncSessionReport> _finish(
    SyncSessionReport report, {
    SyncPeerRecord? peer,
  }) async {
    // A superseded round records nothing: it is not the peer's verdict, it did
    // not run, and the session that did run reports for the pair. Writing it
    // would leave the card claiming a failed attempt over a live one.
    if (report.refusal == SyncRefusalReason.superseded) return report;
    lastReport = report;
    if (peer != null) {
      // Merged into the record as it stands now, not written onto the instance
      // this session has held since before it started: the session's own beats
      // make the provider re-read the list from disk, so a copy that old is a
      // copy without whatever the user changed meanwhile — and writing it whole
      // is how a rename made during a session used to be lost.
      await store.mutatePeer(peer.deviceId, (current) {
        if (report.success) current.lastSyncedAt = DateTime.now();
        current.lastReport = report.toPeerReport();
        return true;
      });
    }
    onStateChanged();
    return report;
  }

  /// Classifies a failed session. The transport failures get their own
  /// reasons so the panel can say what happened; everything else is internal,
  /// which is the only case where the logs hold the detail.
  static SyncFailureReason _failureReason(Object error) {
    if (error is TimeoutException) return SyncFailureReason.timeout;
    // `IOException` covers the tunnel's own failure type (`TailcatException`
    // implements it), a refused/closed socket and the app layer's HTTP
    // failures: all of them say the peer could not be reached, not that the
    // session logic broke.
    if (error is IOException) {
      return SyncFailureReason.unreachable;
    }
    if (error is SyncClientException) {
      final status = error.statusCode;
      if (status != null && status >= 500) return SyncFailureReason.peerError;
    }
    return SyncFailureReason.internal;
  }

  /// A fresh 32-byte secret for a newly paired peer, base64 in a form that is
  /// safe in an HTTP header.
  static String _newSecret() {
    final random = Random.secure();
    return base64Encode(
      List<int>.generate(32, (_) => random.nextInt(256), growable: false),
    );
  }

  /// Carries the facts a re-pair must not lose from [existing] onto [peer].
  ///
  /// Pairing rebuilds the record — a rotated secret, a new address — but a
  /// re-pair is the *drift-repair journey*, not a new relationship, so three
  /// fields of the old record are still true: the manual rename (a fact about
  /// this device's user, not about the peer), and the last-sync stamp and report
  /// (the sessions that produced them happened, and the checkpoint they advanced
  /// survives the re-pair untouched — it is keyed by deviceId, which pairing
  /// does not change).
  static void _carryPairingFacts(
    SyncPeerRecord peer,
    SyncPeerRecord? existing,
  ) {
    if (existing == null) return;
    peer.customName = existing.customName;
    peer.lastSyncedAt = existing.lastSyncedAt;
    peer.lastReport = existing.lastReport;
  }

  /// Mirrors the name a peer reports for itself onto its record.
  ///
  /// [SyncPeerRecord.name] is the name the peer reports for itself; the card
  /// prefers [SyncPeerRecord.customName], which is the user's own label for it,
  /// so a refresh changes the mirror without ever touching a manual rename. An
  /// empty report says nothing at all and returns without reading the file; an
  /// unchanged one mutates nothing, which [SyncStore.mutatePeer] turns into no
  /// write — two current devices do not rewrite the peer file every session.
  ///
  /// Returns the record as written. A caller that names the session in its log
  /// uses it, because the record it read before the hello is the stale copy
  /// [SyncStore.mutatePeer] deliberately does not mutate. Null when nothing was
  /// refreshed: an empty report, or no record left to refresh.
  Future<SyncPeerRecord?> _refreshPeerName(
    String deviceId,
    String reportedName,
  ) {
    final reported = reportedName.trim();
    if (reported.isEmpty) return Future.value(null);
    return store.mutatePeer(deviceId, (current) {
      if (reported == current.name) return false;
      current.name = reported;
      return true;
    });
  }

  /// Drops the responder sessions that cannot be running any more.
  ///
  /// Three rules, three states, and they must not be confused with each other:
  ///
  /// * [_dropIdleSessions] — nothing has happened on this session for
  ///   [kSessionIdleTtl]. The clock starts at the peer's last beat, so a session
  ///   that is *working* (a beat in flight, however long) is never a candidate.
  ///   A beat is the hello that opened the session, its push, its fetch — and
  ///   every file or blob body the initiator is still uploading: the put routes
  ///   run inside a beat for exactly this reason, because a first sync's upload
  ///   phase can outlast the window with nothing else to show for it.
  /// * [_dropStalledSessions] — the session has published nothing for
  ///   [sessionStallWindow], the progress backstop. Like the idle rule it spares
  ///   a beat in flight: the beat's own admission is what ends a hung request,
  ///   and the handler may be inside work no await can time out (a transaction,
  ///   a queue behind it) where a sweep would only take the session away from
  ///   the beat that is still going to finish. What the rule judges is the
  ///   silence *between* beats, and what keeps a long beat out of it is the
  ///   frames it publishes — the blob pull and the workspace walk both publish
  ///   one per file, so a transfer that is making progress is never silent.
  ///   (Before the workspace walk published frames, this rule had to ignore a
  ///   beat in flight or kill a landing it could not see; the frames are the
  ///   fix, and the exemption is the backstop for a beat whose own per-file
  ///   steps are bounded too loosely to publish between.)
  /// * [_dropAbandonedYieldedSessions] — a session this device accepted by
  ///   yielding its own dial which the peer never came back to drive, after the
  ///   short [yieldedSessionTtl].
  ///
  /// A stopped initiator round is reaped on a deadline of its own by
  /// [_dropExpiredRounds]: an entry in [_initiatorRounds] is the pair's
  /// single-flight lock, and its own `finally` is the only thing that used to
  /// release it. A round whose socket never returns held the pair for the rest
  /// of the launch.
  ///
  /// The idle rule used to be the only one and was keyed on `startedAt`, which
  /// is why a twenty-minute first sync was swept out from under its own beat.
  /// Called from the top of [handleHello] and, more importantly, from the top of
  /// [syncWithPeer]: a session nobody drives is exactly what makes that call
  /// refuse its own round as busy, so the sweep has to run *before* the refusal
  /// or nothing this device does on its own would ever clear it. [sweepSessions]
  /// exposes the same sweep for the presence tick, so a card stops saying
  /// "syncing" on the tick after the session actually ended.
  void _sweepSessions() {
    final before = Map<String, _ResponderSession>.of(_sessions);
    _dropIdleSessions();
    _dropStalledSessions();
    _dropAbandonedYieldedSessions();
    _dropExpiredRounds();
    _assertSessionInvariants();
    final dropped = <String, _ResponderSession>{
      for (final entry in before.entries)
        if (!identical(_sessions[entry.key], entry.value))
          entry.key: entry.value,
    };
    if (dropped.isNotEmpty) {
      // A swept session's progress must go with it, but only that session's:
      // release by identity, so a newer session for the same peer — or a round
      // still owning the key — keeps its entry. The beat still running for the
      // dropped session will publish more frames; they are dropped at
      // [_setProgress] because the owner is gone.
      for (final entry in dropped.entries) {
        _endSession(
          entry.key,
          entry.value,
          // A cancelled session never reaches this loop: [cancelSession] ends it
          // in the call that marks it, so what a sweep drops is always a session
          // nobody stopped by hand.
          cancelled: false,
          summary: 'stalled',
        );
      }
    }
    // A cancelled-session tombstone nobody came back for is just stale state:
    // the peer either started a new session (which clears it) or is gone.
    final cutoff = now().subtract(sessionIdleTtl);
    _cancelledPeers.removeWhere((_, at) => at.isBefore(cutoff));
  }

  /// Runs the session sweep. Called by the provider's presence tick.
  void sweepSessions() => _sweepSessions();

  void _dropIdleSessions() {
    final now = this.now();
    _sessions.removeWhere((_, session) {
      if (session.beatsInFlight > 0) return false;
      final since = session.lastBeatAt ?? session.startedAt;
      return now.difference(since) > sessionIdleTtl;
    });
  }

  void _dropStalledSessions() {
    final now = this.now();
    _sessions.removeWhere((_, session) {
      // A beat in flight is not this rule's to judge. Its request carries the
      // admission that ends it, and the handler may be inside a transaction or
      // a queue that no await can interrupt — sweeping it there takes the
      // session away from a beat that is still going to land its work. The
      // silence the rule is for is the one between beats; a transfer that runs
      // long keeps [lastProgressAt] fresh with a frame per file.
      if (session.beatsInFlight > 0) return false;
      return syncSessionStalled(
        lastActivityAt: session.lastProgressAt,
        now: now,
        window: sessionStallWindow,
      );
    });
  }

  void _dropAbandonedYieldedSessions() {
    final now = this.now();
    _sessions.removeWhere((_, session) {
      if (session.beatsInFlight > 0) return false;
      return session.yielded &&
          session.lastBeatAt == null &&
          now.difference(session.startedAt) > yieldedSessionTtl;
    });
  }

  /// Reaps a stopped initiator round that has outlived [kSyncCancelGrace].
  ///
  /// A round is the pair's single-flight lock until its own body returns, and
  /// the body is what removes it. A round stopped by the user — or by the peer's
  /// hello, or by the stall backstop — normally returns within milliseconds;
  /// one that is waiting on a socket nobody closes was never removed by
  /// anything else, and every later round for that peer was refused `busy`.
  ///
  /// The report is the one the round's own exit would have written, so the log
  /// and the card agree whichever of the two got there first (the round's own
  /// `finish` sees a cleared trace and writes nothing).
  void _dropExpiredRounds() {
    final now = this.now();
    final reaped = <String, _InitiatorRound>{};
    _initiatorRounds.removeWhere((deviceId, round) {
      final stoppedAt = round.stoppedAt;
      if (stoppedAt == null) return false;
      if (!syncCancelGraceExpired(stoppedAt: stoppedAt, now: now)) return false;
      reaped[deviceId] = round;
      return true;
    });
    for (final entry in reaped.entries) {
      final round = entry.value;
      round.session?.close();
      switch (round.stop) {
        case _RoundStop.cancelled:
          _closeSessionLog(round, _cancelledInitiatorReport(round));
        case _RoundStop.expired:
          _closeSessionLog(
            round,
            const SyncSessionReport(
              success: false,
              summary: 'timeout',
              failure: SyncFailureReason.timeout,
            ),
          );
        // A superseded round never became a session and records nothing, just
        // as its own exit would have.
        case _RoundStop.superseded || _RoundStop.running:
          break;
      }
      _releaseProgress(entry.key, round);
      onStateChanged();
    }
  }

  /// Debug-only: the facts every session in [_sessions] has to satisfy,
  /// whichever path put it there.
  ///
  /// This is the cheap half of the state table the round-2 review asked for: the
  /// sweep's rules are only correct if a session can never be in a state nobody
  /// enumerated (no beat, a beat in flight, yielded, answered), and an assertion
  /// at the transitions catches the caller that invents a fifth state — in
  /// debug, at the moment it happens, instead of as a wedged pair in the field.
  void _assertSessionInvariants() {
    assert(() {
      for (final entry in _sessions.entries) {
        final session = entry.value;
        assert(
          session.initiatorHello.deviceId == entry.key,
          'a session is keyed by the device its hello named',
        );
        assert(
          session.beatsInFlight >= 0,
          'a beat cannot end more times than it began',
        );
        assert(
          !(session.beatsInFlight > 0 && session.lastBeatAt == null),
          'a beat in flight is a session the peer has touched',
        );
        assert(
          session.pushSeen || session.fileRequests.isEmpty,
          'the upload requests are the push beat\'s product: a session that '
          'has not taken it has nothing to ask for',
        );
        assert(
          session.pushSeen || session.blobRequests.isEmpty,
          'the blob requests are the push beat\'s product too: a session that '
          'has not taken it has nothing to ask for',
        );
        assert(
          session.pushedFiles.values.every((roots) => roots.isEmpty) ||
              session.pushSeen,
          'a pushed file can only land on a session that has taken its push',
        );
        assert(
          session.pushedBlobs == 0 || session.pushSeen,
          'a pushed blob can only land on a session that has taken its push',
        );
        // One progress entry, one owner. A live session always owns the entry
        // for its peer — the round it superseded no longer does, even while that
        // round is still unwinding. This is the cross-dial case stated as an
        // invariant instead of left to microtask order.
        assert(
          identical(_progressOwners[entry.key], session),
          'a live session owns its peer\'s progress entry',
        );
      }
      for (final entry in _initiatorRounds.entries) {
        if (_sessions.containsKey(entry.key)) continue;
        // A round that has already stopped no longer publishes: its frames are
        // dropped at [_setProgress], and a cancel may legitimately have taken
        // the entry with the answered session that superseded it while this
        // round is still unwinding. The invariant is about which session owns
        // the key, and a stopped round claims nothing.
        if (entry.value.cancelled) continue;
        assert(
          identical(_progressOwners[entry.key], entry.value),
          'a round without an answered session owns its peer\'s progress entry',
        );
      }
      return true;
    }());
  }

  /// Drops one answered session together with the progress it published.
  ///
  /// The two are one fact: a session without its progress entry is a card with
  /// no spinner, and a progress entry without its session is a busy state with
  /// nobody behind it. Only the session that still owns the entry removes it —
  /// a newer session for the same peer may already have taken over.
  void _forgetSession(_ResponderSession session) {
    session.closeReverse();
    final deviceId = session.initiatorHello.deviceId;
    if (identical(_sessions[deviceId], session)) {
      _sessions.remove(deviceId);
    }
    _releaseProgress(deviceId, session);
  }

  /// Opens one beat on [peerDeviceId]'s session: the session is alive, and a
  /// sweep must not touch it while the beat runs.
  ///
  /// The stamp is written on both ends of the beat, so "idle" means "nothing has
  /// happened for the idle window", not "nothing has *started*" — a beat that
  /// began two minutes ago and finished now is recent activity.
  void _beginBeat(_ResponderSession session) {
    session.beatsInFlight++;
    session.lastBeatAt = now();
  }

  void _endBeat(_ResponderSession session) {
    session.beatsInFlight--;
    session.lastBeatAt = now();
    _assertSessionInvariants();
  }

  static String platformTag() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }
}

/// What one conversation's transfer has carried so far, on either side.
///
/// A transfer is a sequence of pages and a checkpoint entry is a single
/// statement; this is the accumulator that turns the first into the second. It
/// holds only what an entry needs — the root row, the families that do not page,
/// and each message's id with its clock — so a conversation of hundreds of
/// megabytes costs a few megabytes here rather than its own size.
class _TransferProgress {
  Map<String, dynamic>? conversation;
  final Map<String, List<Map<String, dynamic>>> families = {};

  /// Every message this transfer carried, by id, with its mutation clock.
  final Map<String, int> rows = {};

  /// The identity of every message part this transfer carried — the columns its
  /// family keys on, plus its clock, and nothing else.
  ///
  /// Parts are half of a message's identity and hold the message's text, so a
  /// transfer cannot afford to keep their rows: an entry records clocks, never
  /// bytes. Dropping them entirely would be worse than expensive — the digest
  /// composed from a payload without parts never matches the one the receiver
  /// computes from its own state, and a mismatched agreement is what makes the
  /// next session read the peer's copy as an edit and churn.
  final List<Map<String, dynamic>> partIdentities = [];

  /// Where the next page of this transfer starts, or null once it is complete.
  String? after;

  /// How many pages of this transfer the peer acknowledged.
  ///
  /// The cancelled report's "sent" reads this: a transfer whose first page never
  /// crossed proved nothing, while a half-sent one is kept in the checkpoint by
  /// its cursor and is therefore a conversation this session really moved.
  int ackedPages = 0;

  /// Whether the page that ended the transfer has been taken.
  bool complete = false;

  /// Whether this transfer continues one an earlier session started, whose
  /// pages carried rows and families this session never sees again.
  bool seeded = false;

  /// Every id the transfer named, from the page that ends it.
  Set<String> declaredIds = const {};

  /// Starts from the rows an earlier session's pages proved. Both sides do
  /// this, because the entry a completed transfer writes has to describe the
  /// whole transfer — a payload that names only the pages after the cursor is
  /// a digest neither side can match, and a row set the deletion oracle reads
  /// as rows the peer never had.
  void seed(Map<String, int> earlier) {
    rows.addAll(earlier);
    seeded = true;
  }

  void addPage(SyncSubtreePayload payload, {required String? after}) {
    conversation ??= payload.conversation;
    for (final entry in payload.families.entries) {
      if (entry.key == _messageFamilyName ||
          entry.key == _messagePartFamilyName) {
        continue;
      }
      families.putIfAbsent(entry.key, () => []).addAll(entry.value);
    }
    for (final row in payload.rowsOf(_messagePartFamily)) {
      partIdentities.add({
        for (final column in _messagePartFamily.identityColumns)
          column: row[column],
        _messagePartFamily.clockColumn!:
            row[_messagePartFamily.clockColumn!] ??
            row[_messagePartFamily.fallbackClockColumn!] ??
            0,
      });
    }
    for (final row in payload.rowsOf(_messageFamily)) {
      rows[row['id'] as String] = messageRowMutationUs(row);
    }
    if (payload.ids.isNotEmpty) {
      declaredIds = {...rows.keys, ...payload.ids};
    }
    if (payload.more) {
      this.after = after ?? this.after;
    } else {
      this.after = null;
      complete = true;
    }
    ackedPages++;
  }

  /// The payload this transfer amounts to, in the shape the checkpoint helpers
  /// read: messages are synthesised from [rows], because an entry records a
  /// row's clock and never its content.
  SyncSubtreePayload toPayload() => SyncSubtreePayload(
    conversation: conversation ?? const {},
    families: {
      ...families,
      if (rows.isNotEmpty)
        _messageFamilyName: [
          for (final entry in rows.entries)
            {'id': entry.key, 'updated_at': entry.value},
        ],
      if (partIdentities.isNotEmpty) _messagePartFamilyName: partIdentities,
    },
  );

  static final SyncFamily _messageFamily = syncFamilyOfTable('message_rows');
  static final SyncFamily _messagePartFamily = syncFamilyOfTable(
    'message_part_rows',
  );
  static final String _messageFamilyName = _messageFamily.name;
  static final String _messagePartFamilyName = _messagePartFamily.name;
}

class _ResponderSession extends _ProgressOwner {
  _ResponderSession({
    required this.initiatorHello,
    required this.plan,
    required this.businessPlan,
    required this.skillPlan,
    required this.myManifest,
    required this.checkpoint,
    required this.epochAtHello,
    this.businessSkipKeys = const {},
    required super.startedAt,
    this.clockSkewMs,
    this.peerReplaced = false,
    this.yielded = false,
  });

  bool reverseAttempted = false;
  Future<SyncClientSession?>? _reversePending;
  SyncClientSession? reverse;

  void closeReverse() {
    reverseAttempted = true;
    _reversePending = null;
    reverse?.close();
    reverse = null;
  }

  final SyncHello initiatorHello;
  final List<SyncConvPlan> plan;
  final List<SyncBusinessPlanItem> businessPlan;
  final List<SkillContentPlan> skillPlan;

  /// This device's manifest as built for the hello: the skill-content verdict
  /// and the response batch are both read from it.
  final SyncManifest myManifest;
  final SyncCheckpoint checkpoint;

  /// The rows **the user** holds without offering, as `syncBusinessKey`
  /// strings, fixed at the hello: this device's own set joined with the
  /// caller's announcement. The fetch beat and the skill pairing apply rows
  /// beats later, when only the session can answer this. Factory-held rows are
  /// deliberately not in it — they are send-side only, and the apply's LWW is
  /// what lets the peer's real row replace one (#1152).
  final Set<String> businessSkipKeys;

  /// This device's data epoch as the session read it, before any beat ran. The
  /// closing save compares it against the epoch on disk: a replacement that
  /// landed mid-session must not be overwritten by this session's `previous`
  /// (see [SyncStore.saveCheckpointUnlessReplaced]).
  final int epochAtHello;

  /// Clock divergence against the initiator, when it exceeded the warn
  /// threshold — lands in this side's report at the fetch beat.
  final int? clockSkewMs;

  /// The caller advertised a different data epoch than the last session: its
  /// database was bulk-replaced, so its absences may not justify a deletion
  /// here (see [SyncStore.readDataEpoch]).
  final bool peerReplaced;

  /// This session exists because the arriving hello superseded this device's own
  /// unanswered dial. Such a session is a bet on the peer's client still being
  /// alive to drive it — see [SyncEngine.kYieldedSessionTtl].
  final bool yielded;

  /// The user stopped this session. [SyncEngine.cancelSession] writes the
  /// session off in the same call ([SyncEngine._endSession] removes it from the
  /// map), so the only reader of a true value is the beat that was already
  /// running: it holds its own reference and cannot be interrupted inside a
  /// transaction. Its commit points test the flag — before the checkpoint write
  /// and before a report — so what it had applied stays but nothing it was told
  /// to abandon is promised, and its late frames are dropped by ownership at
  /// [SyncEngine._setProgress].
  bool cancelling = false;

  /// Whether this session has already been written off by
  /// [SyncEngine._endSession].
  ///
  /// A cancel, a sweep and a beat's own unwind can all reach the end of the same
  /// session. This is what makes the terminal report, the log line and the
  /// tombstone happen once; the map lookup is not enough, because the sweep
  /// drops its sessions before it ends them. [SyncEngine._endSession] reads it.
  bool ended = false;

  @override
  bool get progressCancelling => cancelling;

  /// How many conversations the caller's plan says it will push here.
  ///
  /// The denominator of this side's `receiving` count: the plan is composed at
  /// the hello, so the card can say "receiving 3/12" instead of leaving the
  /// answering side with no progress at all — the state #1142 reports as "the
  /// desktop sits silent while the phone pushes".
  int get incomingConversations => plan
      .where(
        (item) =>
            item.action == SyncConvAction.peerSends ||
            item.action == SyncConvAction.bothSend,
      )
      .length;

  /// Wire bytes of the pages whose push beat has arrived here. Measured before
  /// they are applied, so the count moves while the apply runs.
  int receivedBytes = 0;

  /// The conversations the initiator pushed this session, by id. The fetch
  /// beat's checkpoint advance records an arrival from these — the payload that
  /// crossed — rather than from the post-merge local state, which also carries
  /// rows written here while the session ran.
  /// What the initiator pushed, page by page — the arrival side of the same
  /// record the sender keeps, so an entry describes what crossed rather than
  /// what the merge left behind.
  final Map<String, _TransferProgress> receivedTransfers = {};

  /// When this session's first beat arrived *or ended*, or null while the peer's
  /// client has not touched it yet (the state [SyncEngine.kYieldedSessionTtl]
  /// bounds). The idle sweep measures from here, so it is written at both ends of
  /// a beat: a beat that was in flight for minutes is recent activity when it
  /// finishes.
  DateTime? lastBeatAt;

  /// How many beats are running on this session right now.
  ///
  /// The one thing the idle sweep must not confuse with idleness. A first sync of
  /// a large library is a single push beat that runs for minutes with no other
  /// traffic, and sweeping it out from under itself is what made the peer's next
  /// beat fail with `sync_session_missing` (the round-2 review's first finding).
  int beatsInFlight = 0;

  /// Whether this session has taken the push beat it is built around.
  ///
  /// Every session is one push followed by one fetch; the fetch is answered only
  /// after the push, because the workspace ledger (and the whole checkpoint this
  /// side writes at the fetch beat) is produced by the push.
  bool pushSeen = false;

  final Map<String, SyncSubtreeApplyOutcome> outcomes = {};

  /// Business rows the initiator pushed in this session's one PUT.
  SyncBusinessPayload receivedBusiness = const SyncBusinessPayload();

  /// The same push, exactly as it arrived — including the skill rows
  /// [receivedBusiness] had stripped because their body had not landed.
  ///
  /// A body pushed *after* the business apply is one of those, so this is where
  /// the late apply finds the record that belongs to it (slice 24).
  SyncBusinessPayload pushedBusiness = const SyncBusinessPayload();

  /// Result of applying them, for the checkpoint and the report.
  /// How many push beats this session has taken: one per page, plus the
  /// closing beat when the plan had nothing to send.
  int pushBeats = 0;

  SyncBusinessApplyOutcome? businessOutcome;

  /// Blobs this responder pulled from the initiator in this session — and, for
  /// the ones it could not pull, the same object the pushes land into, so the
  /// report counts a blob exactly once whichever direction delivered it.
  _BlobPullOutcome blobPull = _BlobPullOutcome();

  /// The blobs this session asked the initiator to push, keyed by
  /// `SyncBlobEntry.target`.
  ///
  /// Built by the push beat from the blobs it planned and could not land; it is
  /// the write authorization for [handlePutBlob] — a push for an entry this map
  /// does not hold is refused, so the route can never write content the peer
  /// never advertised (slice 24). An entry is removed once its blob lands.
  final Map<String, SyncBlobEntry> blobRequests = {};

  /// Blobs the initiator pushed and this device landed, for the report —
  /// counted separately from the fetch half so the log can tell the directions
  /// apart. [blobPull] carries the same landings for the card.
  int pushedBlobs = 0;
  int pushedBlobBytes = 0;

  /// File content this responder moved in this session, per root kind, and the
  /// ledger that came out of it. A kind's roots are re-walked at the fetch beat:
  /// the response table has to describe the files this side holds *now*,
  /// including the ones that landed a moment ago, or the initiator would never
  /// learn its transfer arrived.
  final Map<SyncFileRootKind, SyncFileOutcome> fileOutcomes = {};

  /// The files this session asked the initiator to push, keyed by the plane's
  /// `serveKey` (kind, root and path).
  ///
  /// Built by the push beat from the files it planned and could not land; it is
  /// the write authorization for [handlePutWorkspaceFile] — a push for a pair
  /// this map does not hold is refused, so the route can never write a file the
  /// peer never advertised (slice 23). An entry is removed once its file lands.
  final Map<String, SyncFileRequest> fileRequests = {};

  /// The serve keys among [fileRequests] whose plan action was `peerWins`: if
  /// one of those lands, a local edit was replaced by the peer's version.
  ///
  /// Kept beside the request set rather than inside it: the request's job is the
  /// write authorization, and the owner of the *action* is the plan
  /// ([SyncFileOutcome.replacedUnlanded]).
  final Set<String> fileReplacements = {};

  /// Files the initiator pushed and this device landed, by kind then root then
  /// path, with both sides' stamps. Merged into the ledger at the fetch beat,
  /// which is the one place this side writes it.
  ///
  /// A *merged* push advances nothing here: the bytes are the union, which the
  /// pusher does not hold, so the pair would describe a state it never reached
  /// (see `_receivePutFile`). [pushedWriteRoots] is what remembers that a write
  /// happened.
  final Map<SyncFileRootKind, Map<String, Map<String, SyncAgreedFile>>>
  pushedFiles = {};

  /// Roots a pushed file was actually written into, merged landings included.
  ///
  /// Separate from [pushedFiles] because the ledger half is skipped for a merge
  /// while the *reload* is still owed: an open plugin page must see the bytes
  /// that arrived whether or not the landing was allowed to claim them.
  final Map<SyncFileRootKind, Set<String>> pushedWriteRoots = {};

  /// What those pushes moved, for the report — counted separately from the fetch
  /// half so the log can tell the two directions apart.
  final Map<SyncFileRootKind, _FilePush> filePushes = {};

  /// Skill records the push carried whose body could not be verified here.
  Set<String> deferredSkills = {};

  /// Local skill edits the deterministic content rule discarded.
  Set<String> skillConflicts = {};
}

/// Outcome of pulling one session's blobs: what landed, what must be retried,
/// and how many bytes crossed.
class _BlobPullOutcome {
  final Map<String, SyncBlobEntry> landedByUri = {};
  final Set<String> landedSkillIds = {};
  final Map<String, SyncBlobEntry> failed = {};
  int bytes = 0;

  int get landedCount => landedByUri.length + landedSkillIds.length;

  /// Folds one push beat's pull into the session's.
  ///
  /// A session is several beats now — a page pulls the references it
  /// advertises — so what the session reports and what it owes is the union,
  /// never the last beat alone: a blob that failed on page two has to become
  /// a pending blob even when page three pulled everything it asked for.
  void absorb(_BlobPullOutcome other) {
    landedByUri.addAll(other.landedByUri);
    landedSkillIds.addAll(other.landedSkillIds);
    // What landed on any page stops being owed, however it failed earlier:
    // the union alone would leave it pending for ever.
    final landed = <String>{
      ...other.landedByUri.keys,
      for (final entry in other.landedByUri.values) ...[
        entry.target,
        entry.key,
      ],
      ...other.landedSkillIds,
    };
    failed.removeWhere(
      (target, entry) =>
          landed.contains(target) ||
          landed.contains(entry.target) ||
          landed.contains(entry.key),
    );
    failed.addAll(other.failed);
    bytes += other.bytes;
  }
}

/// What the skill-content plan asks of this device.
class _SkillAdoptionPlan {
  final List<SyncBlobEntry> wanted = [];
  final Set<String> wantedSkillIds = {};
  final Set<String> deferred = {};
  final Set<String> conflicts = {};
}

/// Why an initiator round stopped early, or [running] while it is still going.
///
/// The three stops are not the same event and must not be painted as one:
/// [superseded] is the peer's own session taking over and is reported nowhere;
/// [cancelled] is the user stopping this one (kept: what the peer acknowledged);
/// [expired] is the stall window elapsing with no progress, which is a normal
/// failure the card must show like any other.
enum _RoundStop { running, superseded, cancelled, expired }

/// One initiator round, and the two facts that decide whether an arriving hello
/// may supersede it.
///
/// [answered] turns true the moment the peer's hello response lands: from then
/// on this round is a live session and the pair must not get a second one, so a
/// hello from the peer is refused as busy. Before that the round has proved
/// nothing — it may be stuck on a tunnel that never establishes — so the peer's
/// hello, which *has* proved the peer reaches this device, takes over.
/// The facts a session needs to own its sidebar progress entry.
///
/// Both roles implement it, which is what lets [_setProgress] and
/// [_releaseProgress] compare one identity instead of two code paths. The
/// [progressCancelling] getter is the *state* of the session, read at publish
/// time: passing "cancelling" as an argument is how a later beat used to
/// overwrite a cancellation the user had already asked for.
abstract class _ProgressOwner {
  _ProgressOwner({required this.startedAt}) : lastProgressAt = startedAt;

  /// When the session began; the surfaces' "elapsed" reads it.
  final DateTime startedAt;

  /// When this session last published a frame, or began when it has published
  /// none. The stall rule compares this against [SyncEngine.sessionStallWindow].
  DateTime lastProgressAt;

  /// The log record's identity, once a logger is attached. Null when logging is
  /// off, which is also what stops a second ended line from being written.
  SyncSessionTrace? trace;

  /// How long this session spent in each phase, for its log record. A phase is
  /// closed when a later frame moves to another one, and by the engine at the end.
  final Map<SyncSessionPhase, Duration> phaseDurations = {};
  SyncSessionPhase? _phase;
  DateTime? _phaseSince;

  /// The phase the session is in (or was in, once it ended).
  SyncSessionPhase? get currentPhase => _phase;

  void notePhase(SyncSessionPhase phase, DateTime at) {
    if (_phase == phase) return;
    final previous = _phase;
    final since = _phaseSince;
    if (previous != null && since != null) {
      phaseDurations.update(
        previous,
        (value) => value + at.difference(since),
        ifAbsent: () => at.difference(since),
      );
    }
    _phase = phase;
    _phaseSince = at;
  }

  /// Closes the running phase at [at] and returns it — the phase the session
  /// stopped in, for the log's "stopped at" fact. Idempotent, so a session that
  /// ends twice (a finalize racing a sweep) does not double-count and returns
  /// null the second time.
  SyncSessionPhase? closePhases(DateTime at) {
    final phase = _phase;
    final since = _phaseSince;
    if (phase == null || since == null) return null;
    phaseDurations.update(
      phase,
      (value) => value + at.difference(since),
      ifAbsent: () => at.difference(since),
    );
    _phase = null;
    _phaseSince = null;
    return phase;
  }

  /// Whether the user's cancellation is still unwinding this session.
  bool get progressCancelling;
}

/// What an initiator round had proved when it stopped early.
///
/// The cancelled report is built after the body that knew these facts has
/// unwound — its locals are gone by then — so the round carries the facts
/// instead. Each field is written where the fact becomes true: the transfers map
/// is the live one the push loop updates, and the rest are set as each beat
/// finishes. Nothing here is a new measurement; it is the same report the normal
/// end of the body would have built, with the beats that never ran left at zero.
class _InitiatorProgress {
  /// The transfers this round started, by conversation id. Live: the push loop
  /// adds to this map, and [conversationsSent] reads the pages it acknowledged.
  Map<String, _TransferProgress> sent = const {};

  List<SyncSubtreeApplyOutcome> outcomes = const [];
  SyncBusinessPayload business = const SyncBusinessPayload();
  SyncBusinessPayload receivedBusiness = const SyncBusinessPayload();
  SyncBusinessApplyOutcome? appliedBusiness;
  _BlobPullOutcome? blobPull;
  Map<SyncFileRootKind, SyncFileOutcome> files = const {};

  /// Filled in place while the round runs: the push loop is where a pushed file
  /// becomes a fact, and the cancelled report may be built before the beat that
  /// would have replaced this map whole.
  final Map<SyncFileRootKind, _FilePush> filePushes = {};
  int blobsPushed = 0;
  int blobBytesPushed = 0;
  int blobsPushFailed = 0;
  int deletedLocally = 0;
  int deferred = 0;
  int? clockSkewMs;

  /// Conversations with at least one page the peer acknowledged.
  ///
  /// Not "transfers started": a transfer cancelled before its first
  /// acknowledgement proved nothing, and one resumed from a cursor is only
  /// this session's after a page crosses here. A half-sent conversation counts,
  /// because the checkpoint keeps exactly those acknowledged pages and the next
  /// round resumes from the cursor they produced.
  int get conversationsSent =>
      sent.values.where((progress) => progress.ackedPages > 0).length;
}

class _InitiatorRound extends _ProgressOwner {
  _InitiatorRound({required super.startedAt, required this.now});

  /// The engine's clock. The stop deadline is measured by the same clock the
  /// sweep that compares against it reads, so a test can move time instead of
  /// waiting it out.
  final DateTime Function() now;

  /// What the round has proved so far, for the report a stop needs while the
  /// body is still unwinding (see [_InitiatorProgress]).
  final _InitiatorProgress progress = _InitiatorProgress();

  bool answered = false;

  _RoundStop stop = _RoundStop.running;

  /// When this round was stopped — by the user, by the peer's hello, or by the
  /// stall backstop — or null while it is still running.
  ///
  /// The deadline [SyncEngine._dropExpiredRounds] reads: a stopped round is
  /// supposed to unwind at its next await, and one that never does is holding
  /// the pair's single-flight lock for nothing.
  DateTime? stoppedAt;

  /// Whether the round must stop at its next await, whatever the reason. The
  /// body's checks read this; which reason it was is [stop]'s answer, and only
  /// the caller that records the outcome needs to tell them apart.
  bool get cancelled => stop != _RoundStop.running;

  bool get superseded => stop == _RoundStop.superseded;

  @override
  bool get progressCancelling => stop == _RoundStop.cancelled;

  /// The session's client, published so a stop can break an await that is
  /// waiting on a peer that may never answer.
  SyncClientSession? session;

  /// The path measured for this peer when the round started, kept for the log.
  SyncLoggedPath? path;

  /// The user pressed cancel.
  void cancel() => _stopAt(_RoundStop.cancelled);

  /// The peer's own hello arrived first: this round yields (see [kYieldedSessionTtl]).
  void supersede() => _stopAt(_RoundStop.superseded);

  /// No frame for [SyncEngine.sessionStallWindow]: the session is wedged.
  void expire() => _stopAt(_RoundStop.expired);

  void _stopAt(_RoundStop reason) {
    // First reason wins: a budget that fires into a session the user just
    // cancelled must not turn a cancel into a failure.
    if (stop != _RoundStop.running) return;
    stop = reason;
    stoppedAt = now();
    final open = session;
    session = null;
    open?.close();
  }
}

/// What this session pushed for one root kind, and what those pushes repaired
/// or replaced.
///
/// Per kind because the report counts each kind's face separately, and because
/// a push that repaired a miss must not also be reported as a miss.
class _FilePush {
  const _FilePush({
    this.files = 0,
    this.bytes = 0,
    this.failed = 0,
    this.repaired = 0,
    this.replacements = 0,
  });

  final int files;
  final int bytes;

  /// Pushes the peer asked for and this session could not deliver. Owed, not
  /// lost: the peer keeps its ledger entry and asks again next session.
  final int failed;

  /// Pushed files that the fetch half had counted missing. Subtracted from the
  /// card's "missing" so one file is not reported as both absent and arrived.
  final int repaired;

  /// Pushed files that landed in place of a local edit (`peerWins`), counted on
  /// the side that watched the edit disappear.
  final int replacements;

  _FilePush plus({
    int files = 0,
    int bytes = 0,
    int failed = 0,
    int repaired = 0,
    int replacements = 0,
  }) => _FilePush(
    files: this.files + files,
    bytes: this.bytes + bytes,
    failed: this.failed + failed,
    repaired: this.repaired + repaired,
    replacements: this.replacements + replacements,
  );
}

/// Thrown inside a sending loop when the round stopped, so the catch that
/// persists the acknowledged pages runs before the round unwinds. Throwing is
/// the point: a `return null` there would skip [_persistPartialSend] and drop
/// the proof a page already crossed.
class _SessionStopped implements Exception {
  const _SessionStopped();
}

/// A pushed body larger than the length its own request declared.
///
/// Its own type so the refusal is one `catch` away from every other failure of
/// the route, and so the two push handlers can stop reading the body rather
/// than buffering what a buggy or hostile peer decided to send.
class _PushTooLarge implements Exception {
  const _PushTooLarge();
}
