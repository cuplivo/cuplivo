import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/tailcat_pair_qr.dart';
import 'package:Cuplivo/features/sync/sync_messages.dart';
import 'package:Cuplivo/l10n/app_localizations_en.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';

/// The sync surface's wording is a pure mapping, so it is tested as text.
///
/// What these cases pin is that the panel renders a localized reason and never
/// engine or exception text — which can carry the peer's tailcat address — and
/// that every failure has a line of its own rather than falling into one
/// generic sentence.
void main() {
  final l10n = AppLocalizationsEn();

  group('the sidebar entry names one device', () {
    SyncPeerRecord peer(String id, {DateTime? lastSyncedAt}) => SyncPeerRecord(
      deviceId: id,
      secret: 'secret',
      address: 'tcat-test-$id',
      name: id,
      platform: 'test',
      lastSyncedAt: lastSyncedAt,
    );

    test('a session running right now wins over recency', () {
      final older = peer('older', lastSyncedAt: DateTime(2026, 1));
      final running = peer('running', lastSyncedAt: DateTime(2025, 1));
      final entry = syncEntryPeer([
        older,
        running,
      ], syncing: (id) => id == 'running');
      expect(entry?.deviceId, 'running');
    });

    test('otherwise the device whose last sync succeeded most recently', () {
      final older = peer('older', lastSyncedAt: DateTime(2025, 1));
      final newer = peer('newer', lastSyncedAt: DateTime(2026, 1));
      final never = peer('never');
      expect(
        syncEntryPeer([older, never, newer], syncing: (_) => false)?.deviceId,
        'newer',
      );
    });

    test('with no successful sync yet, the first paired device', () {
      final first = peer('first');
      final second = peer('second');
      expect(
        syncEntryPeer([first, second], syncing: (_) => false)?.deviceId,
        'first',
      );
      expect(syncEntryPeer(const [], syncing: (_) => false), isNull);
    });
  });

  group('the sidebar entry phase line', () {
    test('a counted phase carries its count, a clock-less one does not', () {
      expect(
        syncEntryPhaseLabel(
          l10n,
          const SyncSessionProgress(
            SyncSessionPhase.sending,
            done: 4,
            total: 12,
          ),
        ),
        '${l10n.lanSyncEntrySending} · 4/12',
      );
      expect(
        syncEntryPhaseLabel(
          l10n,
          const SyncSessionProgress(SyncSessionPhase.connecting),
        ),
        l10n.lanSyncEntryConnecting,
      );
    });
  });

  group('session failure', () {
    test('every failure reason has its own localized line', () {
      final texts = {
        for (final reason in SyncFailureReason.values)
          reason: syncFailureMessage(l10n, reason),
      };
      expect(texts.values.toSet().length, SyncFailureReason.values.length);
      for (final text in texts.values) {
        expect(text, isNot(contains('Exception')));
        expect(text, isNot(contains('192.168')));
        expect(text, isNot(contains('error:')));
      }
    });

    test('an absent reason falls back to the generic line', () {
      expect(syncFailureMessage(l10n, null), l10n.lanSyncReportInternal);
      expect(
        syncReportMessage(
          l10n,
          const SyncSessionReport(success: false, summary: 'error:boom'),
        ),
        l10n.lanSyncReportInternal,
      );
    });

    test('a failed session renders its reason, never the machine summary', () {
      const report = SyncSessionReport(
        success: false,
        summary:
            'error:SocketException: Connection refused (OS Error: Connection '
            'refused, errno = 111), address = 3a7f9c2e5b1d8046a4c6e8f0b2d4a6c8',
        failure: SyncFailureReason.unreachable,
      );
      expect(syncReportMessage(l10n, report), l10n.lanSyncReportUnreachable);

      // The persisted record is what the card shows after a restart.
      final persisted = SyncPeerReport.fromJson(report.toPeerReport().toJson());
      expect(persisted.failure, SyncFailureReason.unreachable);
      expect(
        syncFailureMessage(l10n, persisted.failure),
        isNot(contains('3a7f9c2e')),
      );
    });

    test('a report row is drawn only for something worth reporting', () {
      // A peer that did not answer is routine; the card's subtitle already says
      // so and a second line would make it look like an incident.
      expect(syncReportHasRow(const SyncPeerReport(success: true)), isTrue);
      expect(
        syncReportHasRow(
          const SyncPeerReport(
            success: false,
            failure: SyncFailureReason.unreachable,
          ),
        ),
        isFalse,
      );
      expect(
        syncReportHasRow(
          const SyncPeerReport(
            success: false,
            failure: SyncFailureReason.timeout,
          ),
        ),
        isTrue,
      );
      expect(
        syncReportHasRow(
          const SyncPeerReport(
            success: false,
            refusal: SyncRefusalReason.notPaired,
          ),
        ),
        isTrue,
      );
    });
  });

  group('refusals', () {
    test('every refusal has its own line, including the yielded round', () {
      final texts = {
        for (final reason in SyncRefusalReason.values)
          reason: syncRefusalMessage(l10n, reason),
      };
      expect(texts.values.toSet().length, SyncRefusalReason.values.length);
      expect(texts[SyncRefusalReason.superseded], l10n.lanSyncSupersededByPeer);
    });

    test('a refusal is the message even beside a failure reason', () {
      const report = SyncSessionReport(
        success: false,
        summary: 'refused:not_paired',
        refusal: SyncRefusalReason.notPaired,
        failure: SyncFailureReason.internal,
      );
      expect(
        syncReportMessage(l10n, report),
        syncRefusalMessage(l10n, SyncRefusalReason.notPaired),
      );
      expect(report.toPeerReport().failure, isNull);
    });
  });

  group('pairing', () {
    test('a refused pairing keeps its own meaning', () {
      final cases = <String, String>{
        'invalid_pin': l10n.lanSyncPairErrorInvalidPin,
        'busy': l10n.lanSyncPairErrorBusy,
        'unreachable': l10n.lanSyncPairErrorUnreachable,
        'remote_unavailable': l10n.remoteSyncPairErrorUnavailable,
        'invalid_remote_address': l10n.remoteSyncPairErrorInvalidAddress,
      };
      for (final entry in cases.entries) {
        final outcome = SyncPairOutcome.failure(entry.key);
        expect(
          tailcatSyncPairErrorMessage(l10n, outcome),
          entry.value,
          reason: entry.key,
        );
        expect(outcome.success, isFalse);
        expect(outcome.errorCode, entry.key);
      }
    });

    test('an unknown refusal falls back to the generic line with its detail', () {
      final unknown = SyncPairOutcome.failure('something_new', 'detail');
      expect(
        tailcatSyncPairErrorMessage(l10n, unknown),
        l10n.remoteSyncPairErrorUnknown('detail'),
      );
      final bare = SyncPairOutcome.failure('something_new');
      expect(
        tailcatSyncPairErrorMessage(l10n, bare),
        l10n.remoteSyncPairErrorUnknown('something_new'),
      );
      // A busy listener is named as busy, not as an unreachable device: it just
      // proved it is on the network.
      expect(
        tailcatSyncPairErrorMessage(l10n, SyncPairOutcome.failure('busy')),
        isNot(l10n.lanSyncPairErrorUnreachable),
      );
    });

    test('a successful outcome names the device it wrote', () {
      final outcome = SyncPairOutcome.success(
        peerName: 'laptop',
        peerDeviceId: 'a' * 64,
      );
      expect(outcome.success, isTrue);
      expect(outcome.peerName, 'laptop');
      expect(outcome.errorCode, isNull);
    });

    test(
      'a scanned string that is not a code says which kind of not-a-code',
      () {
        expect(
          tailcatQrErrorMessage(
            l10n,
            const TailcatPairQrException('bad_version'),
          ),
          l10n.remoteSyncQrErrorBadVersion,
        );
        expect(
          tailcatQrErrorMessage(
            l10n,
            const TailcatPairQrException('malformed'),
          ),
          l10n.remoteSyncQrErrorMalformed,
        );
        expect(
          tailcatQrErrorMessage(
            l10n,
            const TailcatPairQrException('not_tailcat_qr'),
          ),
          l10n.remoteSyncQrErrorNotTailcat,
        );
        expect(
          tailcatQrErrorMessage(l10n, const TailcatPairQrException('future')),
          l10n.remoteSyncQrErrorNotTailcat,
          reason: 'an unknown code is still "not a pairing code"',
        );
      },
    );

    test('a code typed as it is shown is still the code', () {
      // The dialog renders the code as "123 456".
      expect(normalizePairingCode('123 456'), '123456');
      expect(normalizePairingCode(' 123456 '), '123456');
      expect(normalizePairingCode('123\n456'), '123456');
    });
  });

  group('progress', () {
    test('the connecting beat never names an address', () {
      final label = syncPhaseLabel(
        l10n,
        const SyncSessionProgress(SyncSessionPhase.connecting),
      );
      expect(label, l10n.remoteSyncPhaseConnecting);
      // The tailcat address is the capability to reach the peer: a loading
      // label is visible on screen, so it must not carry one.
      expect(label, isNot(contains(':')));
      expect(label, isNot(contains('9527')));
    });

    test('the sending label puts the count before the bytes', () {
      // gen-l10n orders a message's placeholders alphabetically, so
      // `lanSyncPhaseSendingOf` is `(bytes, done, total)` — the reverse of how
      // the sentence reads. All three parameters are `Object`, so a call site
      // that passes them in reading order compiles and renders
      // "Sending 12/1.20 MB · 3".
      final progress = SyncSessionProgress(
        SyncSessionPhase.sending,
        done: 3,
        total: 12,
        bytes: 1258291,
      );
      final label = syncPhaseLabel(l10n, progress);
      expect(label, contains('3'));
      expect(label, contains('12'));
      expect(label, contains('1.20 MB'));
    });

    test('a phase without a total is a bare label', () {
      expect(
        syncPhaseLabel(
          l10n,
          const SyncSessionProgress(SyncSessionPhase.sending),
        ),
        l10n.lanSyncPhaseSending,
      );
      expect(
        syncPhaseLabel(l10n, const SyncSessionProgress(SyncSessionPhase.files)),
        l10n.lanSyncPhaseFilesNoTotal,
      );
      expect(
        syncPhaseLabel(
          l10n,
          const SyncSessionProgress(SyncSessionPhase.exchanging),
        ),
        l10n.lanSyncPhaseExchanging,
      );
      expect(
        syncPhaseLabel(
          l10n,
          const SyncSessionProgress(SyncSessionPhase.applying),
        ),
        l10n.lanSyncPhaseApplying,
      );
      expect(
        syncPhaseLabel(
          l10n,
          const SyncSessionProgress(
            SyncSessionPhase.receiving,
            done: 2,
            total: 5,
            bytes: 1024,
          ),
        ),
        contains('2'),
      );
    });
  });

  group('report counts', () {
    test('workspace files are counted, sized, and never silent', () {
      final moved = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          workspaceFiles: 3,
          workspaceBytes: 2048,
        ),
      );
      expect(
        moved,
        contains(l10n.lanSyncReportWorkspaceFilesWithSize(3, '2.0 KB')),
        reason: 'the chip says how many and how much',
      );

      // Everything the user has to be able to notice is named: an edit the peer
      // replaced, a file that could not be applied, and a workspace that is not
      // syncing at all.
      final warned = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          workspaceFilesRemoved: 2,
          workspaceConflicts: 1,
          workspaceFilesMissing: 4,
          workspacesOmitted: 1,
        ),
      );
      for (final part in [
        l10n.lanSyncReportWorkspaceRemoved(2),
        l10n.lanSyncReportWorkspaceConflicts(1),
        l10n.lanSyncReportWorkspaceMissing(4),
        l10n.lanSyncReportWorkspacesOmitted(
          1,
          SyncRootsOmittedReason.several.wire,
        ),
      ]) {
        expect(warned, contains(part));
      }
    });
  });

  group('plugin counts', () {
    test('a plugin-only session is not "0 sent · 0 received"', () {
      // Protocol 15 counted plugin folders as blobs; protocol 16 moved them onto
      // the file plane and this line had no part for them, so a session that
      // installed or updated a plugin toasted the empty-session text.
      final moved = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          pluginFiles: 3,
          pluginBytes: 2048,
        ),
      );
      expect(
        moved,
        contains(l10n.lanSyncReportPluginFilesWithSize(3, '2.0 KB')),
        reason: 'the same shape as the workspace control: how many, how much',
      );
      expect(
        moved,
        isNot(
          '${l10n.lanSyncReportSent(0)} · ${l10n.lanSyncReportReceived(0)}',
        ),
        reason: 'the toast has to say something happened',
      );

      final warned = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          pluginFilesRemoved: 2,
          pluginFilesMerged: 1,
          pluginFilesReplaced: 1,
          pluginFilesMissing: 4,
        ),
      );
      for (final part in [
        l10n.lanSyncReportPluginRemoved(2),
        l10n.lanSyncReportPluginMerged(1),
        l10n.lanSyncReportPluginReplaced(1),
        l10n.lanSyncReportPluginMissing(4),
      ]) {
        expect(warned, contains(part));
      }
    });

    test(
      'a plugin folder that syncs nothing names the kind and the reason',
      () {
        final text = syncReportMessage(
          l10n,
          const SyncSessionReport(
            success: true,
            summary: 'ignored',
            pluginRootsOmitted: 1,
            pluginRootsOmittedReason: SyncRootsOmittedReason.overCap,
          ),
        );
        expect(
          text,
          contains(
            l10n.lanSyncReportPluginRootsOmitted(
              1,
              SyncRootsOmittedReason.overCap.wire,
            ),
          ),
        );
        expect(
          text,
          contains(l10n.lanSyncReportPluginRootsOmitted(1, 'overCap')),
        );
        // And the workspace row now says why, too.
        final workspace = syncReportMessage(
          l10n,
          const SyncSessionReport(
            success: true,
            summary: 'ignored',
            workspacesOmitted: 1,
            workspacesOmittedReason: SyncRootsOmittedReason.tableCap,
          ),
        );
        expect(
          workspace,
          contains(
            l10n.lanSyncReportWorkspacesOmitted(
              1,
              SyncRootsOmittedReason.tableCap.wire,
            ),
          ),
        );
      },
    );

    test('a removed plugin and an undelivered push reach the toast', () {
      final removed = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          pluginsRemoved: 1,
        ),
      );
      expect(removed, contains(l10n.lanSyncReportPluginsRemoved(1)));

      final failed = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          pluginPushFailed: 2,
          sessionPushFailed: 1,
        ),
      );
      expect(
        failed,
        contains(l10n.lanSyncReportPushesFailed(3)),
        reason: 'one sentence for every kind\'s undelivered push',
      );
    });

    test('an omitted session-outputs root is named in the toast', () {
      // The third kind: no switch, so only a cap or an unreadable folder leaves
      // it out — and no miss counter can say so.
      final text = syncReportMessage(
        l10n,
        const SyncSessionReport(
          success: true,
          summary: 'ignored',
          sessionRootsOmitted: 1,
          sessionRootsOmittedReason: SyncRootsOmittedReason.unreadable,
        ),
      );
      expect(
        text,
        contains(
          l10n.lanSyncReportSessionRootsOmitted(
            1,
            SyncRootsOmittedReason.unreadable.wire,
          ),
        ),
      );
      expect(
        text,
        isNot(
          '${l10n.lanSyncReportSent(0)} · ${l10n.lanSyncReportReceived(0)}',
        ),
      );

      const record = SyncPeerReport(
        success: true,
        sessionRootsOmitted: 3,
        sessionRootsOmittedReason: SyncRootsOmittedReason.overCap,
      );
      final persisted = SyncPeerReport.fromJson(record.toJson());
      expect(persisted.sessionRootsOmitted, 3);
      expect(
        persisted.sessionRootsOmittedReason,
        SyncRootsOmittedReason.overCap,
      );
    });

    test('every omission reason renders its own clause', () {
      final texts = {
        for (final reason in SyncRootsOmittedReason.values)
          reason: l10n.lanSyncReportPluginRootsOmitted(1, reason.wire),
      };
      expect(texts.values.toSet().length, SyncRootsOmittedReason.values.length);
      for (final text in texts.values) {
        expect(text, isNot(contains('{')));
      }
      expect(
        SyncPeerReport.fromJson(
          const SyncPeerReport(success: true).toJson(),
        ).pluginRootsOmitted,
        0,
      );
    });

    test('the plugin omission and its reason survive the record', () {
      const report = SyncPeerReport(
        success: true,
        pluginRootsOmitted: 2,
        pluginRootsOmittedReason: SyncRootsOmittedReason.unreadable,
        workspacesOmitted: 1,
        workspacesOmittedReason: SyncRootsOmittedReason.switchedOff,
      );
      final persisted = SyncPeerReport.fromJson(report.toJson());
      expect(persisted.pluginRootsOmitted, 2);
      expect(
        persisted.pluginRootsOmittedReason,
        SyncRootsOmittedReason.unreadable,
      );
      expect(
        persisted.workspacesOmittedReason,
        SyncRootsOmittedReason.switchedOff,
      );
    });
  });

  group('last synced', () {
    test('relative until a week, absolute after, never in the future', () {
      final now = DateTime(2026, 3, 4, 12);
      String ago(Duration elapsed) =>
          syncLastSyncedLabel(l10n, now.subtract(elapsed), now: now);

      expect(ago(const Duration(seconds: 20)), l10n.lanSyncJustSynced);
      // A bare phrase: this label shares the card's subtitle with the platform
      // ("Android · 3 min ago"), so "Last synced" would be said twice.
      expect(ago(const Duration(minutes: 3)), l10n.lanSyncMinutesAgo(3));
      expect(ago(const Duration(hours: 5)), l10n.lanSyncHoursAgo(5));
      expect(ago(const Duration(days: 3)), l10n.lanSyncDaysAgo(3));

      // Past a week the date is the more useful fact.
      expect(
        ago(const Duration(days: 9)),
        DateFormat('yyyy-MM-dd').format(now.subtract(const Duration(days: 9))),
      );

      // A stamp in the future is a clock that disagreed, not a countdown.
      expect(ago(const Duration(minutes: -4)), l10n.lanSyncJustSynced);
      expect(syncLastSyncedLabel(l10n, null), l10n.lanSyncNeverSynced);
      expect(
        syncAbsoluteLastSyncedLabel(l10n, now),
        l10n.lanSyncLastSyncedAt(DateFormat('yyyy-MM-dd HH:mm').format(now)),
      );
    });
  });

  group('platform', () {
    test('a platform is named for every value the protocol can send', () {
      for (final platform in [
        'android',
        'ios',
        'windows',
        'macos',
        'linux',
        'fuchsia',
        '',
      ]) {
        expect(syncPlatformLabel(l10n, platform), isNotEmpty, reason: platform);
        expect(syncPlatformIcon(platform), isNotNull, reason: platform);
      }
      expect(syncPlatformLabel(l10n, 'wat'), l10n.lanSyncPlatformUnknown);
    });
  });
}
