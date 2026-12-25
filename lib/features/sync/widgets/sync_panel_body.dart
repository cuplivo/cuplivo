import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/sync_provider.dart';
import '../../../core/services/sync/sync_device_name.dart';
import '../../../core/services/sync/workspace_content_index.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/format_bytes.dart';
import '../../../shared/widgets/ios_switch.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../shared/widgets/tip_icon.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../../../utils/url_launcher_ext.dart';
import '../sync_messages.dart';
import 'sync_peer_card.dart';
import 'tailcat_pairing_dialogs.dart';

/// Where "learn more" about the transport goes.
const String _tailcatLearnMoreUrl = 'https://tailscale.com/tailcat';

/// Where a DERP-server offer or any other feedback lands: the project's issues.
const String _projectFeedbackUrl = 'https://github.com/cuplivo/cuplivo';

/// The sync panel, shared by the mobile settings page and the desktop pane:
/// this device, the workspace content switches, the pairing entry, one card per
/// paired device, the key reset and what the transport is.
///
/// tailcat is the only sync transport, so there is no mode switch and no second
/// panel: this body is the whole sync surface. Each host owns its own chrome
/// (Scaffold and AppBar on mobile, pane container on desktop) and scroll view.
///
/// Stateful for one reason: the user is looking at the cards, so
/// [SyncProvider.panelOpened]/[panelClosed] gate the app-level arrival
/// announcements — a toast over a panel that shows the same news would be
/// noise.
class SyncPanelBody extends StatefulWidget {
  const SyncPanelBody({super.key});

  @override
  State<SyncPanelBody> createState() => _SyncPanelBodyState();
}

class _SyncPanelBodyState extends State<SyncPanelBody> {
  /// The provider as resolved while this element was still active. `dispose`
  /// runs after the element has left the tree, where even a `read` is an
  /// ancestor lookup on an inactive element — one the framework forbids — so
  /// the reference `panelClosed` needs is kept here instead (the framework's
  /// own advice: save it in `didChangeDependencies`).
  SyncProvider? _provider;

  /// Whether this panel currently counts as a viewer of the cards.
  bool _isViewer = false;

  /// Whether a key reset is in flight; the button is disabled until it lands.
  bool _resetting = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _provider ??= context.read<SyncProvider>();
    // Visibility, not mount state: the desktop home page keeps its tabs alive
    // in an `IndexedStack`, so once the user has opened Settings → Sync the
    // panel stays mounted — and would keep counting — after they switch back to
    // the chat tab, muting every arrival for the rest of the launch. Every
    // `IndexedStack` child carries a visibility scope, so this is the signal
    // that follows the user rather than the element tree.
    // `didChangeDependencies` re-runs when it changes, which is where the
    // transition belongs.
    _setViewer(Visibility.of(context));
  }

  void _setViewer(bool visible) {
    if (visible == _isViewer) return;
    _isViewer = visible;
    if (visible) {
      _provider!.panelOpened();
    } else {
      _provider!.panelClosed();
    }
  }

  @override
  void dispose() {
    if (_isViewer) _provider?.panelClosed();
    super.dispose();
  }

  void _showSnack(String message, NotificationType type) {
    try {
      showAppSnackBar(context, message: message, type: type);
    } catch (_) {
      // No overlay above this point; the panel state itself already changed.
    }
  }

  Future<void> _confirmResetKey() async {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.remoteSyncResetTitle),
        content: Text(l10n.remoteSyncResetBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(backgroundColor: cs.error),
            child: Text(l10n.remoteSyncResetKey),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final provider = context.read<SyncProvider>();
    setState(() => _resetting = true);
    try {
      await provider.resetKeys();
      if (!mounted) return;
      _showSnack(l10n.remoteSyncResetDone, NotificationType.success);
    } catch (_) {
      // The provider reports the scrubbed reason; the raw exception never
      // reaches this snackbar because it can name the peer's address.
      if (!mounted) return;
      _showSnack(
        l10n.remoteSyncResetFailed(
          provider.startError ?? 'sync could not reset',
        ),
        NotificationType.error,
      );
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final provider = context.watch<SyncProvider>();
    // Nullable so the panel's own harnesses mount without a settings provider;
    // the switch is a form row, never a reason to take the panel down.
    final settings = context.watch<SettingsProvider?>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeader(text: l10n.remoteSyncThisDevice),
        SectionCard(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _ThisDeviceCard(provider: provider),
            if (settings != null) ...[
              _divider(),
              // The strip is the list's shape, not data, so its switch lives
              // beside this device — the one place a user looks when the strip
              // bothers them. Title only: the row's behaviour is one sentence
              // long and the hint explaining it was longer than the setting.
              _SidebarSyncEntryRow(
                value: settings.showSidebarSyncEntry,
                onChanged: settings.setShowSidebarSyncEntry,
              ),
            ],
          ],
        ),

        // Workspaces: which folders sync their files, how big they are, and the
        // switch that decides whether their *files* ride. The section is absent
        // until this device has counted them — a row it cannot fill would be a
        // promise the panel cannot keep — and a device with no managed
        // workspace has nothing to say here either.
        if (provider.workspaceSummaries
            case final List<SyncWorkspaceSummary> rows
            when rows.isNotEmpty) ...[
          const SizedBox(height: 12),
          _SectionHeader(
            text: l10n.lanSyncWorkspaces,
            tip: l10n.lanSyncWorkspaceTip,
            trailing: l10n.lanSyncWorkspaceSyncing(
              rows.where((row) => row.syncing).length,
            ),
          ),
          SectionCard(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, row) in rows.indexed) ...[
                if (index > 0) _divider(),
                _WorkspaceRow(
                  summary: row,
                  onChanged: (value) =>
                      provider.setWorkspaceContentEnabled(row.id, value),
                ),
              ],
            ],
          ),
        ],

        const SizedBox(height: 12),
        _SectionHeader(
          text: l10n.lanSyncPairSectionTitle,
          tip: l10n.remoteSyncPairIntro,
        ),
        SectionCard(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  // The dialogs start the listener themselves, so the buttons
                  // stay live through a failed start — that is the retry. Only
                  // a start already in flight makes a tap meaningless.
                  onPressed: provider.starting
                      ? null
                      : () => showTailcatPairingCodeDialog(context),
                  icon: Icon(Lucide.KeyRound, size: 16),
                  label: Text(l10n.lanSyncShowCode),
                ),
                OutlinedButton.icon(
                  onPressed: provider.starting
                      ? null
                      : () => showTailcatEnterCodeDialog(context),
                  icon: Icon(Lucide.Link2, size: 16),
                  label: Text(l10n.lanSyncEnterCode),
                ),
              ],
            ),
          ],
        ),

        const SizedBox(height: 12),
        _SectionHeader(text: l10n.lanSyncPairedDevices),
        SectionCard(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: provider.peers.isEmpty
              ? [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 14,
                    ),
                    child: Text(
                      l10n.lanSyncNoDevices,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
                ]
              : [
                  for (final (index, peer) in provider.peers.indexed) ...[
                    if (index > 0) _divider(),
                    SyncPeerCard(peer: peer),
                  ],
                ],
        ),

        const SizedBox(height: 12),
        _SectionHeader(text: l10n.remoteSyncKeySection),
        SectionCard(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
          children: [
            Text(
              l10n.remoteSyncKeyIntro,
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _resetting ? null : _confirmResetKey,
                style: TextButton.styleFrom(foregroundColor: cs.error),
                icon: Icon(Lucide.RotateCcw, size: 16),
                label: Text(l10n.remoteSyncResetKey),
              ),
            ),
          ],
        ),

        const SizedBox(height: 12),
        _SectionHeader(text: l10n.remoteSyncAboutSection),
        SectionCard(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          children: [
            _AboutParagraph(
              text: l10n.remoteSyncAboutTailcat,
              linkText: l10n.remoteSyncLearnMore,
              url: _tailcatLearnMoreUrl,
            ),
            const SizedBox(height: 10),
            _AboutParagraph(
              text: l10n.remoteSyncAboutTransport,
              linkText: l10n.remoteSyncContactUs,
              url: _projectFeedbackUrl,
            ),
            const SizedBox(height: 10),
            Text(
              l10n.remoteSyncMetadataNote,
              style: TextStyle(
                fontSize: 11,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.55),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
      ],
    );
  }
}

/// The one switch in the This-device block: whether the sidebar draws the
/// resident sync entry at the list's lower seam.
///
/// Title only. It governs that entry and nothing else — the panel, the device
/// cards and their cancel stay exactly as they are with it off. The choice is
/// per device (`sidebar_sync_entry_v1`, backupOnly / deviceViewState): the
/// shape of this screen, not data about the pair.
class _SidebarSyncEntryRow extends StatelessWidget {
  const _SidebarSyncEntryRow({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
      child: Row(
        children: [
          Icon(
            Lucide.PanelLeftClose,
            size: 18,
            color: cs.onSurface.withValues(alpha: 0.45),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              l10n.lanSyncSidebarEntryToggle,
              maxLines: 2,
              style: TextStyle(
                fontSize: 14,
                color: cs.onSurface.withValues(alpha: 0.9),
              ),
            ),
          ),
          const SizedBox(width: 8),
          IosSwitch(
            value: value,
            onChanged: onChanged,
            semanticLabel: l10n.lanSyncSidebarEntryToggle,
          ),
        ],
      ),
    );
  }
}

/// This device's row: what it is called and whether its listener is up.
///
/// The tailcat address is deliberately absent: it is a secret, it lives only in
/// the pairing dialog, and "am I reachable" is what this row answers.
class _ThisDeviceCard extends StatelessWidget {
  const _ThisDeviceCard({required this.provider});

  final SyncProvider provider;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;

    final String status;
    final Color statusColor;
    if (provider.started) {
      status = l10n.remoteSyncStatusRunning;
      statusColor = colors.success;
    } else if (provider.starting) {
      status = l10n.remoteSyncStatusStarting;
      statusColor = cs.onSurface.withValues(alpha: 0.6);
    } else if (provider.startError != null) {
      status = l10n.remoteSyncStatusFailed(provider.startError!);
      statusColor = cs.error;
    } else {
      status = l10n.remoteSyncStatusStopped;
      statusColor = cs.onSurface.withValues(alpha: 0.6);
    }
    final failed = provider.startError != null;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: cs.onSurface.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              syncPlatformIcon(Platform.operatingSystem),
              size: 18,
              color: cs.onSurface.withValues(alpha: 0.75),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  // The identity is the answer once it is loaded; before setup
                  // finishes there is none, and the hostname is not a stand-in
                  // for it (`localhost` on Android). Same rule as the identity
                  // stores, so the row never invents a second answer.
                  syncDeviceNameOrFallback(provider.deviceName),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: AppFontWeights.medium,
                    color: cs.onSurface.withValues(alpha: 0.92),
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: statusColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        status,
                        maxLines: failed ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.3,
                          color: statusColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Widget _divider() => const Divider(height: 1, thickness: 0.5, indent: 12);

/// One workspace: its name, what it holds, its state, and the switch that
/// decides whether its files sync at all.
///
/// The switch governs the *folder* only, in both directions. The workspace's
/// record always travels — a row this device stopped publishing would be read by
/// the peer as a deletion of its own workspace — so "off" here means "my files
/// stay mine": they are never sent, and a peer-driven deletion of the workspace
/// takes the row here without taking the folder (the session report says how
/// many folders that protected).
class _WorkspaceRow extends StatelessWidget {
  const _WorkspaceRow({required this.summary, required this.onChanged});

  final SyncWorkspaceSummary summary;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    // A workspace over the caps was not walked to the end, so both figures are
    // lower bounds and both are written as such: "2,000+ files · 212 MB+" is
    // true, "12,345 files" would be a number this device never counted.
    final contents =
        '${summary.truncated ? l10n.lanSyncWorkspaceFilesAtLeast(summary.fileCount) : l10n.lanSyncWorkspaceFiles(summary.fileCount)}'
        ' · '
        '${summary.truncated ? l10n.lanSyncWorkspaceSizeAtLeast(formatBytes(summary.totalBytes)) : formatBytes(summary.totalBytes)}';

    final String status;
    final Color tint;
    if (!summary.enabled) {
      status = l10n.lanSyncWorkspaceStatusOff;
      tint = cs.onSurface.withValues(alpha: 0.5);
    } else if (summary.truncated) {
      status = l10n.lanSyncWorkspaceStatusTooLarge;
      tint = context.appColors.warning;
    } else if (summary.unreadable) {
      // Part of the folder could not be read, so this device is not offering
      // it at all this session — and the row has to say so rather than look
      // synced.
      status = l10n.lanSyncWorkspaceStatusUnreadable;
      tint = context.appColors.warning;
    } else if (summary.hasCaseConflict) {
      // Every file is readable, yet two paths fold to the same case-insensitive
      // key. Saying "unreadable" sends the user looking for permission errors
      // instead of duplicate spellings.
      status = l10n.lanSyncWorkspaceStatusCaseConflict;
      tint = context.appColors.warning;
    } else {
      status = l10n.lanSyncWorkspaceStatusSyncing;
      tint = cs.primary;
    }

    final canInspect = summary.hasIssues;
    final infoRow = Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  summary.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: AppFontWeights.medium,
                    color: cs.onSurface.withValues(alpha: 0.9),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  contents,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
              ],
            ),
          ),
          _WorkspaceStatusChip(text: status, color: tint, showInfo: canInspect),
        ],
      ),
    );

    return Row(
      children: [
        Expanded(
          child: canInspect
              ? InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _showWorkspaceIssueDialog(context, summary),
                  child: infoRow,
                )
              : infoRow,
        ),
        Padding(
          padding: const EdgeInsets.only(right: 10),
          child: IosSwitch(
            value: summary.enabled,
            onChanged: onChanged,
            semanticLabel: summary.name,
          ),
        ),
      ],
    );
  }
}

Future<void> _showWorkspaceIssueDialog(
  BuildContext context,
  SyncWorkspaceSummary summary,
) async {
  final l10n = AppLocalizations.of(context)!;
  final cs = Theme.of(context).colorScheme;
  final String explanation;
  if (summary.unreadable && summary.hasCaseConflict) {
    explanation = l10n.lanSyncWorkspaceIssueMixedBody;
  } else if (summary.hasCaseConflict) {
    explanation = l10n.lanSyncWorkspaceIssueCaseConflictBody;
  } else {
    explanation = l10n.lanSyncWorkspaceIssueUnreadableBody;
  }
  final lines = [
    for (final issue in summary.issues) _formatIssueForDisplay(l10n, issue),
  ];
  final omitted = summary.omittedIssueCount;
  if (omitted > 0) {
    lines.add(l10n.lanSyncWorkspaceIssueMore(omitted));
  }
  final detailsText = lines.join('\n');
  final copyPayload = detailsText.isEmpty
      ? '${summary.name}\n$explanation'
      : '${summary.name}\n$explanation\n\n$detailsText';

  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(summary.name),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              explanation,
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                color: cs.onSurface.withValues(alpha: 0.8),
              ),
            ),
            const SizedBox(height: 12),
            if (lines.isEmpty)
              Text(
                l10n.lanSyncWorkspaceIssueNoDetails,
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurface.withValues(alpha: 0.6),
                ),
              )
            else
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  detailsText,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    fontFamily: 'monospace',
                    color: cs.onSurface.withValues(alpha: 0.88),
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: copyPayload));
            if (!dialogContext.mounted) return;
            try {
              showAppSnackBar(
                dialogContext,
                message: l10n.lanSyncWorkspaceIssueCopied,
                type: NotificationType.success,
              );
            } catch (_) {
              // No overlay above this dialog; clipboard copy already succeeded.
            }
          },
          icon: Icon(Lucide.Copy, size: 15),
          label: Text(l10n.lanSyncWorkspaceIssueCopyDetails),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(MaterialLocalizations.of(dialogContext).okButtonLabel),
        ),
      ],
    ),
  );
}

String _formatIssueForDisplay(
  AppLocalizations l10n,
  WorkspaceContentIssue issue,
) {
  if (issue.kind == WorkspaceContentIssueKind.rootUnavailable) {
    final detail = issue.detail;
    if (detail == null || detail.isEmpty) {
      return l10n.lanSyncWorkspaceIssueRootUnavailable;
    }
    return '${l10n.lanSyncWorkspaceIssueRootUnavailable}: $detail';
  }
  return issue.describe();
}

/// The one-word state of a workspace: syncing its files, too large to sync,
/// unreadable, case conflict, or switched off. A pill rather than a bare word
/// because the states sit in a column, and colour is what makes them scannable.
class _WorkspaceStatusChip extends StatelessWidget {
  const _WorkspaceStatusChip({
    required this.text,
    required this.color,
    this.showInfo = false,
  });

  final String text;
  final Color color;
  final bool showInfo;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, style: TextStyle(fontSize: 11, color: color)),
          if (showInfo) ...[
            const SizedBox(width: 3),
            Icon(Lucide.BadgeInfo, size: 11, color: color),
          ],
        ],
      ),
    );
  }
}

/// One section title, with the section's rules behind a ⓘ instead of a
/// footnote: the explanations are long, they are needed once, and a screen whose
/// every section carries a paragraph of grey text is a screen nobody reads.
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.text, this.tip, this.trailing});

  final String text;

  /// The explanation the ⓘ opens, or null for a header that needs none.
  final String? tip;

  /// A short fact that belongs to the whole section, right-aligned: "2 syncing
  /// files". Never a sentence — the ⓘ is where those live.
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 2),
      child: Row(
        children: [
          Text(
            text,
            style: TextStyle(
              fontSize: 13,
              fontWeight: AppFontWeights.semibold,
              color: cs.onSurface.withValues(alpha: 0.8),
            ),
          ),
          if (tip != null) TipIcon(message: tip!),
          if (trailing != null) ...[
            const Spacer(),
            Text(
              trailing!,
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// A sentence followed by an inline link, opening [url] in the browser.
class _AboutParagraph extends StatelessWidget {
  const _AboutParagraph({
    required this.text,
    required this.linkText,
    required this.url,
  });

  final String text;
  final String linkText;
  final String url;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: '$text '),
          TextSpan(
            text: linkText,
            style: TextStyle(
              color: cs.primary,
              fontWeight: AppFontWeights.semibold,
            ),
            recognizer: TapGestureRecognizer()
              ..onTap = () => unawaited(context.openUrl(url)),
          ),
        ],
      ),
      style: TextStyle(
        fontSize: 13,
        height: 1.4,
        color: cs.onSurface.withValues(alpha: 0.7),
      ),
    );
  }
}
