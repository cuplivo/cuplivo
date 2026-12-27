import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/features/sync/widgets/sync_report_breakdown.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the up-to-date chip never covers a withheld item', (
    tester,
  ) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    Future<void> pump(SyncPeerReport report) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncReportBreakdown(report: report)),
        ),
      );
      await tester.pump();
    }

    // Nothing moved and nothing is owed: the chip is the whole story.
    await pump(const SyncPeerReport(success: true));
    expect(find.text(l10n.lanSyncUpToDate), findsOneWidget);

    // A blob that never arrived is data this card does not hold. The sentence
    // row names it, and the chip must not claim currency over that row.
    await pump(const SyncPeerReport(success: true, blobsMissing: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportBlobsMissing(1)), findsOneWidget);

    // Same for a conversation this device deferred rather than applied.
    await pump(const SyncPeerReport(success: true, deferred: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportDeferred(1)), findsOneWidget);

    // A workspace whose files this device did not share is withheld too: the
    // record travels and its content does not, which is not "up to date".
    await pump(const SyncPeerReport(success: true, workspacesOmitted: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(
      find.text(
        l10n.lanSyncReportWorkspacesOmitted(
          1,
          SyncRootsOmittedReason.several.wire,
        ),
      ),
      findsOneWidget,
      reason: 'a record with no reason says so rather than inventing one',
    );
    expect(find.text(l10n.lanSyncReportDeferred(1)), findsNothing);

    // And for a deletion the local edit beat: the row the peer deleted is still
    // here, so "up to date" would be the same lie in the other direction. The
    // file face's counter (workspaceFilesMissing) is withheld for this reason.
    await pump(const SyncPeerReport(success: true, deletedBlocked: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportDeletesBlocked(1)), findsOneWidget);

    // Withheld or not, a session that moved something reports its counters.
    await pump(const SyncPeerReport(success: true, sent: 2, received: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportSent(2)), findsOneWidget);
  });

  testWidgets('workspace files are a chip, and their failures are rows', (
    tester,
  ) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    Future<void> pump(SyncPeerReport report) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncReportBreakdown(report: report)),
        ),
      );
      await tester.pump();
    }

    await pump(
      const SyncPeerReport(
        success: true,
        workspaceFiles: 3,
        workspaceBytes: 2048,
      ),
    );
    expect(
      find.text(l10n.lanSyncReportWorkspaceFilesWithSize(3, '2.0 KB')),
      findsOneWidget,
      reason: 'how many and how much, like the blob face',
    );
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);

    await pump(const SyncPeerReport(success: true, workspaceFilesRemoved: 2));
    expect(find.text(l10n.lanSyncReportWorkspaceRemoved(2)), findsOneWidget);

    // A file that could not be applied is data this device does not hold: it is
    // a sentence row and it suppresses the up-to-date chip.
    await pump(const SyncPeerReport(success: true, workspaceFilesMissing: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportWorkspaceMissing(1)), findsOneWidget);

    // A local edit the peer's version replaced, and a workspace that is not
    // syncing at all, are each their own sentence.
    await pump(const SyncPeerReport(success: true, workspaceConflicts: 1));
    expect(find.text(l10n.lanSyncReportWorkspaceConflicts(1)), findsOneWidget);
    await pump(const SyncPeerReport(success: true, workspacesOmitted: 1));
    expect(
      find.text(
        l10n.lanSyncReportWorkspacesOmitted(
          1,
          SyncRootsOmittedReason.several.wire,
        ),
      ),
      findsOneWidget,
    );

    // Conversation outputs are a face of their own (#1160): a file that moved
    // gets its own chip, and one that could not be applied is owed by the same
    // rule the workspace face follows — a sentence row, and no "up to date".
    await pump(const SyncPeerReport(success: true, sessionFiles: 4));
    expect(find.text(l10n.lanSyncReportSessionFiles(4)), findsOneWidget);
    expect(
      find.text(l10n.lanSyncReportWorkspaceFiles(4)),
      findsNothing,
      reason: 'a conversation output is not a workspace file',
    );
    await pump(const SyncPeerReport(success: true, sessionFilesMissing: 2));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportSessionMissing(2)), findsOneWidget);
  });

  testWidgets('plugin files are a chip, and their failures are rows', (
    tester,
  ) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    Future<void> pump(SyncPeerReport report) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncReportBreakdown(report: report)),
        ),
      );
      await tester.pump();
    }

    // Protocol 15 reported plugin folders as blobs and protocol 16 moved them
    // onto the file plane — where this card had no counter for them, so a
    // session that installed a plugin drew "Up to date".
    await pump(
      const SyncPeerReport(success: true, pluginFiles: 3, pluginBytes: 2048),
    );
    expect(
      find.text(l10n.lanSyncReportPluginFilesWithSize(3, '2.0 KB')),
      findsOneWidget,
      reason: 'how many and how much, like the workspace face',
    );
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);

    // A plugin whose folder the peer deleted is movement in reverse, and a merge
    // is the one outcome a user can watch happen on both devices.
    await pump(const SyncPeerReport(success: true, pluginFilesRemoved: 2));
    expect(find.text(l10n.lanSyncReportPluginRemoved(2)), findsOneWidget);
    await pump(const SyncPeerReport(success: true, pluginFilesMerged: 1));
    expect(find.text(l10n.lanSyncReportPluginMerged(1)), findsOneWidget);

    // A plugin file that could not be applied is owed, so "up to date" must not
    // stand over it.
    await pump(const SyncPeerReport(success: true, pluginFilesMissing: 1));
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(find.text(l10n.lanSyncReportPluginMissing(1)), findsOneWidget);
    // A replaced edit is the other kind of row: the files *are* current (the
    // newer version is here), and what was lost is a sentence — the same split
    // the workspace face draws between `workspaceFilesMissing` and
    // `workspaceConflicts`.
    await pump(const SyncPeerReport(success: true, pluginFilesReplaced: 1));
    expect(find.text(l10n.lanSyncReportPluginReplaced(1)), findsOneWidget);

    // And a plugin file is not a workspace file: the counter says which face
    // moved, so the two chips never stand for each other.
    await pump(const SyncPeerReport(success: true, pluginFiles: 3));
    expect(find.text(l10n.lanSyncReportWorkspaceFiles(3)), findsNothing);
  });

  testWidgets('a plugin root that syncs nothing names the kind and reason', (
    tester,
  ) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    Future<void> pump(SyncPeerReport report) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncReportBreakdown(report: report)),
        ),
      );
      await tester.pump();
    }

    // A plugin root over the file cap advertises nothing, so it plans nothing
    // and moves nothing. Before this row existed the card drew "Up to date"
    // while the plugin synced nothing, forever — the omission lived only in the
    // engine's machine summary, which no surface reads.
    await pump(
      const SyncPeerReport(
        success: true,
        pluginRootsOmitted: 1,
        pluginRootsOmittedReason: SyncRootsOmittedReason.overCap,
      ),
    );
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(
      find.text(
        l10n.lanSyncReportPluginRootsOmitted(
          1,
          SyncRootsOmittedReason.overCap.wire,
        ),
      ),
      findsOneWidget,
    );

    // The reason is a select, not decoration: the same count with another reason
    // reads differently, and a record written before reasons existed still says
    // something true.
    await pump(
      const SyncPeerReport(
        success: true,
        pluginRootsOmitted: 1,
        pluginRootsOmittedReason: SyncRootsOmittedReason.switchedOff,
      ),
    );
    expect(
      find.text(
        l10n.lanSyncReportPluginRootsOmitted(
          1,
          SyncRootsOmittedReason.switchedOff.wire,
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        l10n.lanSyncReportPluginRootsOmitted(
          1,
          SyncRootsOmittedReason.overCap.wire,
        ),
      ),
      findsNothing,
    );
    await pump(const SyncPeerReport(success: true, pluginRootsOmitted: 1));
    expect(
      find.text(
        l10n.lanSyncReportPluginRootsOmitted(
          1,
          SyncRootsOmittedReason.several.wire,
        ),
      ),
      findsOneWidget,
    );
    // The conversation-outputs kind is the third face of the same fact, and it
    // had no field at all: a root over the cap syncs nothing while the card said
    // "Up to date". It has no switch, so only a cap or an unreadable folder can
    // leave it out.
    await pump(
      const SyncPeerReport(
        success: true,
        sessionRootsOmitted: 1,
        sessionRootsOmittedReason: SyncRootsOmittedReason.overCap,
      ),
    );
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);
    expect(
      find.text(
        l10n.lanSyncReportSessionRootsOmitted(
          1,
          SyncRootsOmittedReason.overCap.wire,
        ),
      ),
      findsOneWidget,
    );
    await pump(
      const SyncPeerReport(
        success: true,
        sessionRootsOmitted: 2,
        sessionRootsOmittedReason: SyncRootsOmittedReason.tableCap,
      ),
    );
    expect(
      find.text(
        l10n.lanSyncReportSessionRootsOmitted(
          2,
          SyncRootsOmittedReason.tableCap.wire,
        ),
      ),
      findsOneWidget,
      reason: 'the count and the reason are both the row',
    );

    // And the workspace row says why as well: its reason used to live only in
    // the engine summary.
    await pump(
      const SyncPeerReport(
        success: true,
        workspacesOmitted: 1,
        workspacesOmittedReason: SyncRootsOmittedReason.tableCap,
      ),
    );
    expect(
      find.text(
        l10n.lanSyncReportWorkspacesOmitted(
          1,
          SyncRootsOmittedReason.tableCap.wire,
        ),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a removed plugin and an undelivered push are movement and loss', (
    tester,
  ) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    Future<void> pump(SyncPeerReport report) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncReportBreakdown(report: report)),
        ),
      );
      await tester.pump();
    }

    // A whole-plugin uninstall is a row deletion: the uninstalling side stops
    // advertising the folder, so no file counter can see it.
    await pump(const SyncPeerReport(success: true, pluginsRemoved: 1));
    expect(find.text(l10n.lanSyncReportPluginsRemoved(1)), findsOneWidget);
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);

    // A file the peer asked for and this session could not deliver is owed to
    // the *other* device: success with "up to date" over that row is the lie this
    // suppresses.
    await pump(const SyncPeerReport(success: true, pluginPushFailed: 1));
    expect(find.text(l10n.lanSyncReportPushesFailed(1)), findsOneWidget);
    expect(find.text(l10n.lanSyncUpToDate), findsNothing);

    // The session-outputs kind is folded into the same sentence, one number.
    await pump(
      const SyncPeerReport(
        success: true,
        sessionPushFailed: 1,
        pluginPushFailed: 1,
      ),
    );
    expect(find.text(l10n.lanSyncReportPushesFailed(2)), findsOneWidget);
  });

  testWidgets('an unreachable session leaves the report area empty', (
    tester,
  ) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    Future<void> pump(SyncPeerReport report) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SyncReportBreakdown(report: report)),
        ),
      );
      await tester.pump();
    }

    // A peer that did not answer is routine on a LAN — asleep, off the Wi-Fi —
    // and the card's subtitle already says so. This area draws *nothing* for it:
    // not even the soft note it used to carry, which repeated the subtitle one
    // line lower.
    await pump(
      const SyncPeerReport(
        success: false,
        failure: SyncFailureReason.unreachable,
      ),
    );
    expect(
      find.byType(Text),
      findsNothing,
      reason: 'a routine absence is a state, not a row',
    );

    // Deleting that row must not delete the failures that do need saying, so the
    // neighbour is asserted from the same pump helper.
    await pump(
      const SyncPeerReport(success: false, failure: SyncFailureReason.timeout),
    );
    expect(
      find.text(l10n.lanSyncReportTimeout),
      findsOneWidget,
      reason: 'a failure the user can act on keeps its row',
    );
  });
}
