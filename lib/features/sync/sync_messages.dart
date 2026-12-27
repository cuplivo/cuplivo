import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';

import '../../core/providers/sync_provider.dart';
import '../../core/services/sync/sync_engine.dart';
import '../../core/services/sync/sync_models.dart';
import '../../core/services/sync/sync_store.dart';
import '../../core/services/sync/tailcat_pair_qr.dart';
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/utils/format_bytes.dart';

/// Localized text for the sync surface. Pure mapping — no widget state, so the
/// mobile page and the desktop pane render identical wording.

String syncPlatformLabel(AppLocalizations l10n, String platform) {
  switch (platform) {
    case 'android':
      return l10n.lanSyncPlatformAndroid;
    case 'ios':
      return l10n.lanSyncPlatformIos;
    case 'windows':
      return l10n.lanSyncPlatformWindows;
    case 'macos':
      return l10n.lanSyncPlatformMacos;
    case 'linux':
      return l10n.lanSyncPlatformLinux;
    default:
      return l10n.lanSyncPlatformUnknown;
  }
}

/// The icon a device of [platform] is drawn with — the same shape on both sides
/// of the panel, so this device's row and a peer's card agree about what an
/// Android phone looks like.
IconData syncPlatformIcon(String platform) {
  switch (platform) {
    case 'android':
    case 'ios':
      return Lucide.Smartphone;
    default:
      return Lucide.Monitor;
  }
}

/// The digits of a typed pairing code. The app shows the code as `123 456`, so
/// the space a user copies from the screen is not a wrong code.
String normalizePairingCode(String raw) => raw.replaceAll(RegExp(r'\s+'), '');

/// Message for a failed pairing attempt.
///
/// The codes are the provider's stable `mapPairError` vocabulary: `invalid_pin`,
/// `busy` and `unreachable` are shared with every pairing attempt, while
/// `remote_unavailable` and `invalid_remote_address` only a tailcat attempt can
/// produce. Everything else — including a code a newer build adds — falls back
/// to the generic line with the detail left in the logs.
String tailcatSyncPairErrorMessage(
  AppLocalizations l10n,
  SyncPairOutcome outcome,
) {
  switch (outcome.errorCode) {
    case 'invalid_pin':
      return l10n.lanSyncPairErrorInvalidPin;
    case 'busy':
      return l10n.lanSyncPairErrorBusy;
    case 'unreachable':
      return l10n.lanSyncPairErrorUnreachable;
    case 'remote_unavailable':
      return l10n.remoteSyncPairErrorUnavailable;
    case 'invalid_remote_address':
      return l10n.remoteSyncPairErrorInvalidAddress;
    default:
      return l10n.remoteSyncPairErrorUnknown(
        outcome.errorDetail ?? outcome.errorCode ?? 'unknown',
      );
  }
}

/// Message for a scanned string that is not a pairing QR.
String tailcatQrErrorMessage(
  AppLocalizations l10n,
  TailcatPairQrException error,
) {
  switch (error.code) {
    case 'bad_version':
      return l10n.remoteSyncQrErrorBadVersion;
    case 'malformed':
      return l10n.remoteSyncQrErrorMalformed;
    case 'not_tailcat_qr':
    default:
      return l10n.remoteSyncQrErrorNotTailcat;
  }
}

String syncRefusalMessage(AppLocalizations l10n, SyncRefusalReason reason) {
  switch (reason) {
    case SyncRefusalReason.peerSchemaNewer:
      return l10n.lanSyncRefusedPeerSchemaNewer;
    case SyncRefusalReason.protocolUnknown:
      return l10n.lanSyncRefusedProtocolUnknown;
    case SyncRefusalReason.notPaired:
      return l10n.lanSyncRefusedNotPaired;
    case SyncRefusalReason.identityMismatch:
      return l10n.lanSyncRefusedIdentityMismatch;
    case SyncRefusalReason.busy:
      return l10n.lanSyncRefusedBusy;
    case SyncRefusalReason.superseded:
      // Nothing to repair and nothing to retry: the peer's own session with
      // this device took the round, and that session reports for the pair. The
      // line exists because the refusal is a value the card can be handed.
      return l10n.lanSyncSupersededByPeer;
  }
}

/// One line for a failed session that was not a refusal. The reason is
/// structured, so no raw exception text — which carries the peer's address —
/// can reach a card or a snackbar; an unrecognized (or absent) reason falls
/// back to the generic line, with the detail left in the logs.
String syncFailureMessage(AppLocalizations l10n, SyncFailureReason? reason) {
  switch (reason) {
    case SyncFailureReason.unreachable:
      return l10n.lanSyncReportUnreachable;
    case SyncFailureReason.timeout:
      return l10n.lanSyncReportTimeout;
    case SyncFailureReason.peerError:
      return l10n.lanSyncReportPeerError;
    case SyncFailureReason.internal:
    case null:
      return l10n.lanSyncReportInternal;
  }
}

/// The icon a running session's phase is drawn with — the same position the
/// backup dialog gives `backupPhaseIcon`, so the two progress surfaces read as
/// one design language. Icons describe the *direction of the work*, not the
/// device: a push is an up arrow whichever side started the session.
IconData syncPhaseIcon(SyncSessionPhase phase) {
  switch (phase) {
    case SyncSessionPhase.connecting:
      return Lucide.Cable;
    case SyncSessionPhase.exchanging:
      return Lucide.RefreshCw;
    case SyncSessionPhase.preparing:
      return Lucide.Loader;
    case SyncSessionPhase.sending:
      return Lucide.ArrowUp;
    case SyncSessionPhase.receiving:
      return Lucide.ArrowDown;
    case SyncSessionPhase.files:
      return Lucide.FileUp;
    case SyncSessionPhase.applying:
      return Lucide.Database;
  }
}

/// The one device the sidebar entry names.
///
/// The rule is fixed and deliberately dull, because a row that changed its mind
/// by animation would be a row nobody can trust:
///
/// 1. the device with a session right now (either role);
/// 2. otherwise the device whose last session succeeded most recently;
/// 3. otherwise the first paired device, in the panel's order.
///
/// There is no fourth rule: no paired devices means no entry at all, and another
/// device is reached by opening the panel from the same row.
SyncPeerRecord? syncEntryPeer(
  List<SyncPeerRecord> peers, {
  required bool Function(String deviceId) syncing,
}) {
  if (peers.isEmpty) return null;
  for (final peer in peers) {
    if (syncing(peer.deviceId)) return peer;
  }
  SyncPeerRecord? latest;
  for (final peer in peers) {
    final at = peer.lastSyncedAt;
    if (at == null) continue;
    if (latest == null || at.isAfter(latest.lastSyncedAt!)) latest = peer;
  }
  return latest ?? peers.first;
}

/// The compact phase line the sidebar entry shows while a session runs:
/// `Sending · 4/12`, `Files · 3/10`, or just the phase when it has no count.
///
/// The card keeps the long form with bytes; this slot is one line beside a
/// device name and an action, so the words are short by construction rather
/// than truncated at paint time.
String syncEntryPhaseLabel(
  AppLocalizations l10n,
  SyncSessionProgress progress,
) {
  final phase = switch (progress.phase) {
    SyncSessionPhase.connecting => l10n.lanSyncEntryConnecting,
    SyncSessionPhase.exchanging => l10n.lanSyncEntryExchanging,
    SyncSessionPhase.preparing => l10n.lanSyncEntryPreparing,
    SyncSessionPhase.sending => l10n.lanSyncEntrySending,
    SyncSessionPhase.receiving => l10n.lanSyncEntryReceiving,
    SyncSessionPhase.files => l10n.lanSyncEntryFiles,
    SyncSessionPhase.applying => l10n.lanSyncEntryApplying,
  };
  return switch (progress.phase) {
    SyncSessionPhase.sending ||
    SyncSessionPhase.receiving ||
    SyncSessionPhase.files =>
      progress.total > 0
          ? '$phase · ${progress.done}/${progress.total}'
          : phase,
    _ => phase,
  };
}

/// The label for one beat of a running session: what the card says instead of
/// a bare spinner while a first sync moves a whole history.
///
/// The dial beat names the tunnel rather than an address: the peer's tailcat
/// address is the capability to reach it, so it never reaches a label. A
/// "connecting…" that names nothing would turn a diagnosable wait into a
/// mystery, which is why this beat still has its own line.
String syncPhaseLabel(AppLocalizations l10n, SyncSessionProgress progress) {
  switch (progress.phase) {
    case SyncSessionPhase.connecting:
      return l10n.remoteSyncPhaseConnecting;
    case SyncSessionPhase.exchanging:
      return l10n.lanSyncPhaseExchanging;
    case SyncSessionPhase.preparing:
      return l10n.lanSyncPhasePreparing;
    case SyncSessionPhase.sending:
      return progress.total > 0
          // gen-l10n orders a message's placeholders alphabetically, so this
          // call is (bytes, done, total) — not the reading order of the
          // sentence. All three are `Object`, so the analyzer cannot catch a
          // call that passes them in the order the words appear.
          ? l10n.lanSyncPhaseSendingOf(
              formatBytes(progress.bytes),
              progress.done,
              progress.total,
            )
          : l10n.lanSyncPhaseSending;
    case SyncSessionPhase.receiving:
      return progress.total > 0
          // Same alphabetical order as the sending label.
          ? l10n.lanSyncPhaseReceivingOf(
              formatBytes(progress.bytes),
              progress.done,
              progress.total,
            )
          : l10n.lanSyncPhaseReceiving;
    case SyncSessionPhase.files:
      return progress.total > 0
          ? l10n.lanSyncPhaseFiles(progress.done, progress.total)
          : l10n.lanSyncPhaseFilesNoTotal;
    case SyncSessionPhase.applying:
      return l10n.lanSyncPhaseApplying;
  }
}

/// Whether the card's report area has anything to draw for [report]: a success
/// (its counter chips), a refusal (with the repair gesture that comes with it),
/// or a failure that is not the routine absence.
///
/// A peer that did not answer is the common case — asleep, off the network —
/// and the card's subtitle already says so. A report row repeating it would
/// make a routine state look like an incident, and would be the third place the
/// same fact is written.
bool syncReportHasRow(SyncPeerReport report) =>
    report.success ||
    report.cancelled ||
    report.refusal != null ||
    report.failure != SyncFailureReason.unreachable;

/// One-line summary of a session, for the snackbar that covers the desktop pane
/// when a card has scrolled out of view. The card itself renders the structured
/// breakdown instead; this is the line for a toast that has room for one.
String syncReportMessage(AppLocalizations l10n, SyncSessionReport report) {
  if (report.cancelled) return l10n.lanSyncReportCancelled;
  if (report.refusal != null) return syncRefusalMessage(l10n, report.refusal!);
  if (!report.success) {
    return syncFailureMessage(l10n, report.failure);
  }
  return _syncCountsMessage(
    l10n,
    sent: report.conversationsSent,
    received: report.conversationsReceived,
    upserted: report.messagesUpserted,
    deleted: report.messagesDeleted,
    deletedConversations: report.conversationsDeletedLocally,
    deletedBlocked: report.deletedBlocked,
    deferred: report.deferred,
    entityRows: report.entityRows,
    preferenceRows: report.preferenceRows,
    blobsMoved: report.blobsMoved,
    skillsUpdated: report.skillsUpdated,
    skillConflicts: report.skillConflicts,
    blobsMissing: report.blobsMissing,
    entityRowsLost: report.entityRowsLost,
    preferencesLost: report.preferencesLost,
    conversationsWithDocumentsReplaced:
        report.conversationsWithDocumentsReplaced,
    workspaceFiles: report.workspaceFiles,
    workspaceBytes: report.workspaceBytes,
    workspaceFilesRemoved: report.workspaceFilesRemoved,
    workspaceConflicts: report.workspaceConflicts,
    workspaceFilesMissing: report.workspaceFilesMissing,
    workspaceFoldersKept: report.workspaceFoldersKept,
    workspacePushFailed: report.workspacePushFailed,
    blobsPushFailed: report.blobsPushFailed,
    workspacesOmitted: report.workspacesOmitted,
    workspacesOmittedReason: report.workspacesOmittedReason,
    pluginFiles: report.pluginFiles,
    pluginBytes: report.pluginBytes,
    pluginFilesRemoved: report.pluginFilesRemoved,
    pluginFilesMerged: report.pluginFilesMerged,
    pluginFilesReplaced: report.pluginFilesReplaced,
    pluginFilesMissing: report.pluginFilesMissing,
    pluginsRemoved: report.pluginsRemoved,
    pluginPushFailed: report.pluginPushFailed,
    sessionPushFailed: report.sessionPushFailed,
    pluginRootsOmitted: report.pluginRootsOmitted,
    pluginRootsOmittedReason: report.pluginRootsOmittedReason,
    sessionRootsOmitted: report.sessionRootsOmitted,
    sessionRootsOmittedReason: report.sessionRootsOmittedReason,
    sessionFiles: report.sessionFiles,
    sessionFilesMissing: report.sessionFilesMissing,
    clockSkewMs: report.clockSkewMs,
  );
}

String _syncCountsMessage(
  AppLocalizations l10n, {
  required int sent,
  required int received,
  required int upserted,
  required int deleted,
  required int deletedConversations,
  int deletedBlocked = 0,
  required int deferred,
  required int entityRows,
  required int preferenceRows,
  int blobsMoved = 0,
  int skillsUpdated = 0,
  int skillConflicts = 0,
  int blobsMissing = 0,
  int entityRowsLost = 0,
  int preferencesLost = 0,
  int conversationsWithDocumentsReplaced = 0,
  int workspaceFiles = 0,
  int workspaceBytes = 0,
  int workspaceFilesRemoved = 0,
  int workspaceConflicts = 0,
  int workspaceFilesMissing = 0,
  int workspaceFoldersKept = 0,
  int workspacePushFailed = 0,
  int blobsPushFailed = 0,
  int workspacesOmitted = 0,
  SyncRootsOmittedReason? workspacesOmittedReason,
  int pluginFiles = 0,
  int pluginBytes = 0,
  int pluginFilesRemoved = 0,
  int pluginFilesMerged = 0,
  int pluginFilesReplaced = 0,
  int pluginFilesMissing = 0,
  int pluginsRemoved = 0,
  int pluginPushFailed = 0,
  int sessionPushFailed = 0,
  int pluginRootsOmitted = 0,
  SyncRootsOmittedReason? pluginRootsOmittedReason,
  int sessionRootsOmitted = 0,
  SyncRootsOmittedReason? sessionRootsOmittedReason,
  int sessionFiles = 0,
  int sessionFilesMissing = 0,
  int? clockSkewMs,
}) {
  final parts = <String>[
    l10n.lanSyncReportSent(sent),
    l10n.lanSyncReportReceived(received),
    if (upserted > 0) l10n.lanSyncReportMessagesUpserted(upserted),
    if (deleted > 0) l10n.lanSyncReportMessagesDeleted(deleted),
    if (deletedConversations > 0)
      l10n.lanSyncReportConversationsDeleted(deletedConversations),
    // A deletion that did not run because the local copy changed: the row is
    // still here, and this is the only place that can say why.
    if (deletedBlocked > 0) l10n.lanSyncReportDeletesBlocked(deletedBlocked),
    if (entityRows > 0) l10n.lanSyncReportEntities(entityRows),
    if (preferenceRows > 0) l10n.lanSyncReportPreferences(preferenceRows),
    if (blobsMoved > 0) l10n.lanSyncReportBlobs(blobsMoved),
    if (skillsUpdated > 0) l10n.lanSyncReportSkills(skillsUpdated),
    if (workspaceFiles > 0)
      workspaceBytes > 0
          ? l10n.lanSyncReportWorkspaceFilesWithSize(
              workspaceFiles,
              formatBytes(workspaceBytes),
            )
          : l10n.lanSyncReportWorkspaceFiles(workspaceFiles),
    // "Nothing silent": both the discarded local edit and the blob that never
    // arrived are named in the summary rather than left to a log.
    if (skillConflicts > 0) l10n.lanSyncReportSkillConflicts(skillConflicts),
    if (entityRowsLost + preferencesLost > 0)
      l10n.lanSyncReportRowsLost(entityRowsLost + preferencesLost),
    // D-7's cost, named: a conversation's compression history is one document,
    // so the peer's newer copy replaces it whole rather than merging. One
    // conversation, one line — however many of its documents changed.
    if (conversationsWithDocumentsReplaced > 0)
      l10n.lanSyncReportDocumentsReplaced(conversationsWithDocumentsReplaced),
    if (blobsMissing > 0) l10n.lanSyncReportBlobsMissing(blobsMissing),
    if (workspaceFilesRemoved > 0)
      l10n.lanSyncReportWorkspaceRemoved(workspaceFilesRemoved),
    if (workspaceConflicts > 0)
      l10n.lanSyncReportWorkspaceConflicts(workspaceConflicts),
    if (workspaceFilesMissing > 0)
      l10n.lanSyncReportWorkspaceMissing(workspaceFilesMissing),
    if (workspacesOmitted > 0)
      l10n.lanSyncReportWorkspacesOmitted(
        workspacesOmitted,
        (workspacesOmittedReason ?? SyncRootsOmittedReason.several).wire,
      ),
    // The plugin face, on the same terms as the workspace one — and this line is
    // the whole reason the six counters exist: protocol 15 counted plugin
    // folders as blobs, protocol 16 moved them onto the file plane, and the
    // toast then said "0 sent · 0 received" for a session that installed one.
    if (pluginFiles > 0)
      pluginBytes > 0
          ? l10n.lanSyncReportPluginFilesWithSize(
              pluginFiles,
              formatBytes(pluginBytes),
            )
          : l10n.lanSyncReportPluginFiles(pluginFiles),
    if (pluginFilesRemoved > 0)
      l10n.lanSyncReportPluginRemoved(pluginFilesRemoved),
    if (pluginFilesMerged > 0)
      l10n.lanSyncReportPluginMerged(pluginFilesMerged),
    if (pluginFilesReplaced > 0)
      l10n.lanSyncReportPluginReplaced(pluginFilesReplaced),
    if (pluginFilesMissing > 0)
      l10n.lanSyncReportPluginMissing(pluginFilesMissing),
    if (pluginsRemoved > 0) l10n.lanSyncReportPluginsRemoved(pluginsRemoved),
    // Every kind's undelivered push in one sentence: a file the peer asked for
    // and this session could not send is owed to the other device, whichever
    // root it lives in.
    if (workspacePushFailed +
            blobsPushFailed +
            pluginPushFailed +
            sessionPushFailed >
        0)
      l10n.lanSyncReportPushesFailed(
        workspacePushFailed +
            blobsPushFailed +
            pluginPushFailed +
            sessionPushFailed,
      ),
    if (pluginRootsOmitted > 0)
      l10n.lanSyncReportPluginRootsOmitted(
        pluginRootsOmitted,
        (pluginRootsOmittedReason ?? SyncRootsOmittedReason.several).wire,
      ),
    if (sessionFiles > 0) l10n.lanSyncReportSessionFiles(sessionFiles),
    if (sessionRootsOmitted > 0)
      l10n.lanSyncReportSessionRootsOmitted(
        sessionRootsOmitted,
        (sessionRootsOmittedReason ?? SyncRootsOmittedReason.several).wire,
      ),
    if (sessionFilesMissing > 0)
      l10n.lanSyncReportSessionMissing(sessionFilesMissing),
    // The switch's one visible consequence after a peer-driven deletion: the row
    // is gone here too, and the folder stayed.
    if (workspaceFoldersKept > 0)
      l10n.lanSyncReportWorkspacesKept(workspaceFoldersKept),
    if (deferred > 0) l10n.lanSyncReportDeferred(deferred),
    if (clockSkewMs != null)
      l10n.lanSyncReportClockSkew((clockSkewMs.abs() / 60000).round()),
  ];
  return parts.join(' · ');
}

/// The freshness phrase a peer card's subtitle carries: how long ago this device
/// last had a session with the peer — "2 min ago", "Just synced", "Never
/// synced".
///
/// A bare phrase and not a sentence, because it shares the line with the
/// device's platform ("Android · 2 min ago") and "Last synced" is the same word
/// on every card. How long ago, not a timestamp: the question the line answers
/// is "is this current?", and a date makes the reader do the subtraction. Past a
/// week the absolute day is what it shows — "12 d ago" is not more useful than
/// the day it happened — and the exact time stays one hover away either way.
String syncLastSyncedLabel(
  AppLocalizations l10n,
  DateTime? at, {
  DateTime? now,
}) {
  if (at == null) return l10n.lanSyncNeverSynced;
  final elapsed = (now ?? DateTime.now()).difference(at.toLocal());
  // A stamp in the future — a peer whose clock ran ahead, or a clock that moved
  // backwards — reads as "just now" rather than as a countdown on a line about
  // the past.
  if (elapsed.isNegative || elapsed.inMinutes < 1) {
    return l10n.lanSyncJustSynced;
  }
  if (elapsed.inDays >= 7) return _syncAbsoluteStamp(at);
  return _relativeSyncTime(l10n, elapsed);
}

/// The same freshness as a plain stamp, for the card's tooltip.
String syncAbsoluteLastSyncedLabel(AppLocalizations l10n, DateTime at) =>
    l10n.lanSyncLastSyncedAt(_syncAbsoluteStamp(at, withTime: true));

String _syncAbsoluteStamp(DateTime at, {bool withTime = false}) => DateFormat(
  withTime ? 'yyyy-MM-dd HH:mm' : 'yyyy-MM-dd',
).format(at.toLocal());

/// The elapsed time in the largest unit that still says something: minutes,
/// then hours, then days.
///
/// The units are ARB strings rather than a formatter: `intl` dropped
/// `RelativeDateTimeFormatter` in 0.20, and four locales need two words each
/// rather than a dependency.
String _relativeSyncTime(AppLocalizations l10n, Duration elapsed) {
  if (elapsed.inHours < 1) return l10n.lanSyncMinutesAgo(elapsed.inMinutes);
  if (elapsed.inDays < 1) return l10n.lanSyncHoursAgo(elapsed.inHours);
  return l10n.lanSyncDaysAgo(elapsed.inDays);
}
