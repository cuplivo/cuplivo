import 'package:flutter/material.dart';

import '../../../core/services/sync/sync_models.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/format_bytes.dart';
import '../../../theme/app_semantic_colors.dart';
import '../sync_messages.dart';

/// The last session's outcome as a card of its own: counters become chips,
/// sentence-shaped warnings get their own rows, and a session that failed gets
/// a tinted banner whose color says whether anything is wrong (offline and
/// refusals are routine; only real failures are red).
///
/// Replaces the single " · "-joined line: that line could not say *which*
/// number mattered, and at more than three parts it stopped being readable at
/// all.
class SyncReportBreakdown extends StatelessWidget {
  const SyncReportBreakdown({
    super.key,
    required this.report,
    this.onPairAgain,
  });

  final SyncPeerReport report;

  /// Reopens the pairing dialog for the peer this report belongs to. The card
  /// supplies it: a refusal that says "pair again" should come with the gesture,
  /// and re-pairing is the only repair a tailcat pairing has.
  final VoidCallback? onPairAgain;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    if (report.refusal != null) {
      return SyncRefusalBanner(
        reason: report.refusal!,
        onPairAgain: onPairAgain,
      );
    }
    if (report.cancelled) {
      // The user stopped it: not a failure, and not the success breakdown
      // either — the counters would claim a session that ran to its end.
      return _OutcomeBanner(
        icon: Lucide.X,
        text: l10n.lanSyncReportCancelled,
        color: context.appColors.warning,
      );
    }
    if (!report.success) {
      // A peer that did not answer is the common case — asleep, off the network
      // — and this card draws nothing for it: the subtitle already carries the
      // state, and a row repeating it would dress a routine absence up as an
      // incident. The manual press still gets the actionable line in its
      // snackbar. The card asks `syncReportHasRow` before this area is rendered
      // at all, so an empty result here also means no stray gap above it.
      if (report.failure == SyncFailureReason.unreachable) {
        return const SizedBox.shrink();
      }
      return _OutcomeBanner(
        icon: Lucide.TriangleAlert,
        text: syncFailureMessage(l10n, report.failure),
        color: cs.error,
      );
    }
    return _SuccessBreakdown(report: report);
  }
}

/// Live pairing refusals and completed sessions offer the same repair.
class SyncRefusalBanner extends StatelessWidget {
  const SyncRefusalBanner({super.key, required this.reason, this.onPairAgain});

  final SyncRefusalReason reason;
  final VoidCallback? onPairAgain;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    // The pairing is gone on the other side — unpaired there, reset there, or
    // a re-pairing only one device finished. Nothing this device can do on its
    // own repairs it, so the banner carries the one action that does.
    final needsPairing = reason == SyncRefusalReason.notPaired;
    return _OutcomeBanner(
      icon: Lucide.TriangleAlert,
      text: syncRefusalMessage(l10n, reason),
      color: context.appColors.warning,
      action: needsPairing && onPairAgain != null
          ? TextButton(
              onPressed: onPairAgain,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: cs.primary,
              ),
              child: Text(l10n.lanSyncPairAgain),
            )
          : null,
    );
  }
}

/// The success face: a wrap of counter chips, then one row per warning.
class _SuccessBreakdown extends StatelessWidget {
  const _SuccessBreakdown({required this.report});

  final SyncPeerReport report;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    final movedAnything =
        report.sent > 0 ||
        report.received > 0 ||
        report.upsertedMessages > 0 ||
        report.deletedMessages > 0 ||
        report.deletedConversations > 0 ||
        report.entityRows > 0 ||
        report.preferenceRows > 0 ||
        report.blobsMoved > 0 ||
        report.skillsUpdated > 0 ||
        report.workspaceFiles > 0 ||
        // A deletion that arrived here is movement too: the file is gone from
        // this device, and the chip has to say so rather than claim currency.
        report.workspaceFilesRemoved > 0 ||
        report.sessionFiles > 0 ||
        // Plugin folders: a plugin that arrived (or was updated from the peer)
        // and one whose folder the peer deleted. Protocol 15 counted these as
        // blobs and protocol 16 moved them onto the file plane, which is where
        // this list lost them — a plugin-only session drew "Up to date".
        report.pluginFiles > 0 ||
        report.pluginFilesRemoved > 0 ||
        report.pluginFilesMerged > 0 ||
        // A whole plugin removed here because the peer uninstalled it is the
        // same news as its files disappearing — the row and the code are gone.
        report.pluginsRemoved > 0;

    // A withheld item is not "up to date": the blob that never arrived and the
    // conversation this device deferred are data this card does not hold, and
    // the sentence rows below name them. The chip must not claim currency over
    // those rows, so it appears only when nothing moved *and* nothing is owed —
    // a workspace file that could not be fetched is owed by the same rule.
    final withheld =
        report.deferred > 0 ||
        report.blobsMissing > 0 ||
        report.workspaceFilesMissing > 0 ||
        // Conversation outputs are owed by the same rule: a file this device
        // could not apply is data the card does not hold, whatever its root.
        report.sessionFilesMissing > 0 ||
        // A plugin file this device could not apply is owed by the same rule.
        report.pluginFilesMissing > 0 ||
        // A workspace whose files did not ride — the switch is off, or its walk
        // hit the file cap — is owed to a later round too: its record crossed
        // and its content did not. A plugin root is the same debt in another
        // place, and a plugin that syncs nothing while the card says "Up to
        // date" is the silence this file exists against.
        report.workspacesOmitted > 0 ||
        report.pluginRootsOmitted > 0 ||
        report.sessionRootsOmitted > 0 ||
        // A deletion this device planned and the local edit beat: the row the
        // peer deleted is still here, which is exactly what `withheld` means.
        // The file face's counterpart (`workspaceFilesMissing`) has suppressed
        // the chip for the same reason since slice 18.
        report.deletedBlocked > 0 ||
        // A file the peer asked for and this session could not deliver is owed
        // to the *other* device: the session "succeeded" while the peer still
        // does not have it, which is exactly what the chip must not paper over.
        report.workspacePushFailed +
                report.blobsPushFailed +
                report.pluginPushFailed +
                report.sessionPushFailed >
            0;

    final chips = <Widget>[
      if (!movedAnything && !withheld)
        _ReportChip(
          icon: Lucide.CheckCircle,
          text: l10n.lanSyncUpToDate,
          iconColor: context.appColors.success,
          background: context.appColors.success.withValues(alpha: 0.1),
        )
      else ...[
        if (report.sent > 0)
          _ReportChip(
            icon: Lucide.ArrowUp,
            text: l10n.lanSyncReportSent(report.sent),
            iconColor: cs.primary,
          ),
        if (report.received > 0)
          _ReportChip(
            icon: Lucide.ArrowDown,
            text: l10n.lanSyncReportReceived(report.received),
            iconColor: cs.primary,
          ),
        if (report.upsertedMessages > 0)
          _ReportChip(
            icon: Lucide.MessageSquare,
            text: l10n.lanSyncReportMessagesUpserted(report.upsertedMessages),
          ),
        if (report.deletedMessages > 0)
          _ReportChip(
            icon: Lucide.Minus,
            text: l10n.lanSyncReportMessagesDeleted(report.deletedMessages),
          ),
        if (report.deletedConversations > 0)
          _ReportChip(
            icon: Lucide.Trash,
            text: l10n.lanSyncReportConversationsDeleted(
              report.deletedConversations,
            ),
          ),
        if (report.entityRows > 0)
          _ReportChip(
            icon: Lucide.Database,
            text: l10n.lanSyncReportEntities(report.entityRows),
          ),
        if (report.preferenceRows > 0)
          _ReportChip(
            icon: Lucide.SlidersHorizontal,
            text: l10n.lanSyncReportPreferences(report.preferenceRows),
          ),
        if (report.blobsMoved > 0)
          _ReportChip(
            icon: Lucide.Download,
            text: report.blobBytes > 0
                ? l10n.lanSyncReportBlobsWithSize(
                    report.blobsMoved,
                    formatBytes(report.blobBytes),
                  )
                : l10n.lanSyncReportBlobs(report.blobsMoved),
          ),
        if (report.skillsUpdated > 0)
          _ReportChip(
            icon: Lucide.Wrench,
            text: l10n.lanSyncReportSkills(report.skillsUpdated),
          ),
        if (report.workspaceFiles > 0)
          _ReportChip(
            icon: Lucide.Folder,
            text: report.workspaceBytes > 0
                ? l10n.lanSyncReportWorkspaceFilesWithSize(
                    report.workspaceFiles,
                    formatBytes(report.workspaceBytes),
                  )
                : l10n.lanSyncReportWorkspaceFiles(report.workspaceFiles),
          ),
        if (report.workspaceFilesRemoved > 0)
          _ReportChip(
            icon: Lucide.Minus,
            text: l10n.lanSyncReportWorkspaceRemoved(
              report.workspaceFilesRemoved,
            ),
          ),
        if (report.sessionFiles > 0)
          _ReportChip(
            icon: Lucide.FileOutput,
            text: l10n.lanSyncReportSessionFiles(report.sessionFiles),
          ),
        if (report.pluginFiles > 0)
          _ReportChip(
            icon: Lucide.Puzzle,
            text: report.pluginBytes > 0
                ? l10n.lanSyncReportPluginFilesWithSize(
                    report.pluginFiles,
                    formatBytes(report.pluginBytes),
                  )
                : l10n.lanSyncReportPluginFiles(report.pluginFiles),
          ),
        if (report.pluginFilesRemoved > 0)
          _ReportChip(
            icon: Lucide.Minus,
            text: l10n.lanSyncReportPluginRemoved(report.pluginFilesRemoved),
          ),
        if (report.pluginFilesMerged > 0)
          _ReportChip(
            icon: Lucide.Layers,
            text: l10n.lanSyncReportPluginMerged(report.pluginFilesMerged),
          ),
        if (report.pluginsRemoved > 0)
          _ReportChip(
            icon: Lucide.Minus,
            text: l10n.lanSyncReportPluginsRemoved(report.pluginsRemoved),
          ),
      ],
    ];

    // "Nothing silent": the discarded local edit, the blob that never arrived
    // and the divergent clock are sentences, so they get rows of their own
    // rather than drowning in a chip.
    final warnings = <(IconData, String)>[
      if (report.skillConflicts > 0)
        (
          Lucide.TriangleAlert,
          l10n.lanSyncReportSkillConflicts(report.skillConflicts),
        ),
      if (report.entityRowsLost + report.preferencesLost > 0)
        (
          Lucide.TriangleAlert,
          l10n.lanSyncReportRowsLost(
            report.entityRowsLost + report.preferencesLost,
          ),
        ),
      if (report.conversationsWithDocumentsReplaced > 0)
        (
          Lucide.TriangleAlert,
          l10n.lanSyncReportDocumentsReplaced(
            report.conversationsWithDocumentsReplaced,
          ),
        ),
      if (report.blobsMissing > 0)
        (
          Lucide.FileQuestion,
          l10n.lanSyncReportBlobsMissing(report.blobsMissing),
        ),
      if (report.workspaceConflicts > 0)
        (
          Lucide.TriangleAlert,
          l10n.lanSyncReportWorkspaceConflicts(report.workspaceConflicts),
        ),
      if (report.workspaceFilesMissing > 0)
        (
          Lucide.FileQuestion,
          l10n.lanSyncReportWorkspaceMissing(report.workspaceFilesMissing),
        ),
      if (report.workspacesOmitted > 0)
        (
          Lucide.Folder,
          l10n.lanSyncReportWorkspacesOmitted(
            report.workspacesOmitted,
            // A record written before the reason was carried cannot name one;
            // "several reasons" is the only claim that record supports.
            (report.workspacesOmittedReason ?? SyncRootsOmittedReason.several)
                .wire,
          ),
        ),
      if (report.pluginRootsOmitted > 0)
        (
          Lucide.Puzzle,
          l10n.lanSyncReportPluginRootsOmitted(
            report.pluginRootsOmitted,
            (report.pluginRootsOmittedReason ?? SyncRootsOmittedReason.several)
                .wire,
          ),
        ),
      if (report.sessionRootsOmitted > 0)
        (
          Lucide.FileOutput,
          l10n.lanSyncReportSessionRootsOmitted(
            report.sessionRootsOmitted,
            (report.sessionRootsOmittedReason ?? SyncRootsOmittedReason.several)
                .wire,
          ),
        ),
      if (report.sessionFilesMissing > 0)
        (
          Lucide.FileQuestion,
          l10n.lanSyncReportSessionMissing(report.sessionFilesMissing),
        ),
      // A plugin file that could not be applied is owed, not lost — and a
      // plugin replacement is a loss (a `union` rule whose documents cannot be
      // merged), so the two get different rows for the same reason the
      // workspace's do.
      if (report.pluginFilesReplaced > 0)
        (
          Lucide.TriangleAlert,
          l10n.lanSyncReportPluginReplaced(report.pluginFilesReplaced),
        ),
      if (report.pluginFilesMissing > 0)
        (
          Lucide.FileQuestion,
          l10n.lanSyncReportPluginMissing(report.pluginFilesMissing),
        ),
      // A file the peer asked for and this session could not deliver is owed,
      // not lost — but it is the one thing a "sync succeeded" line must not
      // swallow: the peer still does not have it.
      if (report.workspacePushFailed +
              report.blobsPushFailed +
              report.pluginPushFailed +
              report.sessionPushFailed >
          0)
        (
          Lucide.FileQuestion,
          l10n.lanSyncReportPushesFailed(
            report.workspacePushFailed +
                report.blobsPushFailed +
                report.pluginPushFailed +
                report.sessionPushFailed,
          ),
        ),
      // A folder something protected from a peer-driven deletion is a fact the
      // user has to be told: the workspace is gone from the app, and its files
      // are not — which looks like a bug from the file manager and is a promise
      // from here. The switch is one such protection; a file the two sides never
      // agreed on is the other.
      if (report.workspaceFoldersKept > 0)
        (
          Lucide.Folder,
          l10n.lanSyncReportWorkspacesKept(report.workspaceFoldersKept),
        ),
      // A deletion the local edit beat: the row the peer deleted is still here,
      // because the user wrote into it after the plan was computed. This row is
      // the whole reason the count exists — nothing else on the card can tell
      // "held back" apart from "there was nothing to delete".
      if (report.deletedBlocked > 0)
        (Lucide.Trash, l10n.lanSyncReportDeletesBlocked(report.deletedBlocked)),
      if (report.deferred > 0)
        (Lucide.Hourglass, l10n.lanSyncReportDeferred(report.deferred)),
      if (report.clockSkewMs != null)
        (
          Lucide.Timer,
          l10n.lanSyncReportClockSkew(
            (report.clockSkewMs!.abs() / 60000).round(),
          ),
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(spacing: 6, runSpacing: 6, children: chips),
        for (final (icon, text) in warnings)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 13, color: context.appColors.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    text,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _ReportChip extends StatelessWidget {
  const _ReportChip({
    required this.icon,
    required this.text,
    this.iconColor,
    this.background,
  });

  final IconData icon;
  final String text;
  final Color? iconColor;
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: background ?? cs.onSurface.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 13,
            color: iconColor ?? cs.onSurface.withValues(alpha: 0.6),
          ),
          const SizedBox(width: 5),
          Text(
            text,
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.8),
            ),
          ),
        ],
      ),
    );
  }
}

/// One tinted row for an outcome that is not a success: the icon and the tint
/// carry the severity, the text stays a full localized sentence, and [action]
/// is the repair when one exists.
class _OutcomeBanner extends StatelessWidget {
  const _OutcomeBanner({
    required this.icon,
    required this.text,
    required this.color,
    this.action,
  });

  final IconData icon;
  final String text;
  final Color color;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // A trailing button gives the row a taller visual line than its text, so
    // the icon and the sentence drop by the same amount to stay optically
    // centred against it.
    final inset = action == null ? 0.0 : 3.0;
    return Container(
      padding: EdgeInsets.fromLTRB(10, 8, action == null ? 10 : 4, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.only(top: inset),
            child: Icon(icon, size: 15, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(top: inset),
              child: Text(
                text,
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurface.withValues(alpha: 0.8),
                ),
              ),
            ),
          ),
          if (action != null) ...[const SizedBox(width: 4), action!],
        ],
      ),
    );
  }
}
