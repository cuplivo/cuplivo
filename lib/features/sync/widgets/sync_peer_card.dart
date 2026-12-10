import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/sync_provider.dart';
import '../../../core/services/sync/sync_engine.dart';
import '../../../core/services/sync/sync_store.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/action_sheet.dart';
import '../../../shared/widgets/ios_form_text_field.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../sync_messages.dart';
import 'sync_path_reading.dart';
import 'sync_report_breakdown.dart';
import 'tailcat_pairing_dialogs.dart' show showTailcatEnterCodeDialog;

/// One paired device: who it is, whether it is reachable, the tailcat path the
/// presence probe measured, and what the last session did.
///
/// The header carries no address. The tailcat address is the capability to
/// reach the peer, so it never appears on a card — it lives in the pairing
/// dialog alone. What a card owes instead is the shape of the current path:
/// direct or relayed, and how many milliseconds it took.
class SyncPeerCard extends StatelessWidget {
  const SyncPeerCard({super.key, required this.peer});

  final SyncPeerRecord peer;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final provider = context.watch<SyncProvider>();
    final busy = provider.busyDeviceIds.contains(peer.deviceId);
    final online = provider.isPeerOnline(peer.deviceId);
    final progress = provider.progressFor(peer.deviceId);
    final report = peer.lastReport;
    // The live path the presence probe measured, or null while no probe has
    // answered yet — a stale stored figure would age into a lie, so nothing is
    // drawn until the probe has a current answer.
    final path = provider.peerPath(peer.deviceId);

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _PlatformBadge(
                icon: syncPlatformIcon(peer.platform),
                online: online,
                presence: provider.peerPresenceSource(peer.deviceId),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      peer.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: AppFontWeights.medium,
                        color: cs.onSurface.withValues(alpha: 0.92),
                      ),
                    ),
                    const SizedBox(height: 2),
                    _PeerSubtitle(peer: peer, online: online),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (busy)
                const _SessionProgress()
              else
                TextButton.icon(
                  onPressed: () => _syncNow(context, provider),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  icon: Icon(Lucide.RefreshCw, size: 15),
                  label: Text(l10n.lanSyncSyncNow),
                ),
              _PeerMenu(peer: peer, provider: provider),
            ],
          ),
          // The beat's label deliberately stays out of the row above: the line
          // is wider than what is left beside the name, and a Row measures a
          // non-flexible child at its intrinsic width before the flex children —
          // so a long beat would take the line and collapse the name to zero.
          // Only the bounded spinner sits up there.
          if (busy)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _SessionProgress(
                label: progress?.cancelling == true
                    ? l10n.lanSyncCancelling
                    : syncPhaseLabel(
                        l10n,
                        progress ??
                            const SyncSessionProgress(
                              SyncSessionPhase.connecting,
                            ),
                      ),
                fraction: _progressFraction(progress),
                startedAt: progress?.cancelling == true
                    ? null
                    : progress?.startedAt,
                // Stops this session, in whichever role it runs: an initiating
                // round keeps what the peer confirmed; an answered one finishes
                // its in-flight beat and the peer is told it was cancelled.
                // While cancelling there is nothing left to press.
                onCancel: progress?.cancelling == true
                    ? null
                    : () => provider.cancelSync(peer.deviceId),
              ),
            ),
          if (path != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: _PeerPathChip(path: path),
            ),
          ],
          // The first session after pairing moves the whole history at once and
          // needs both apps alive — the one moment the card owes a warning.
          if (busy && peer.lastSyncedAt == null) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Lucide.TriangleAlert,
                  size: 13,
                  color: context.appColors.warning,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    l10n.lanSyncFirstSyncHint,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.65),
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (report != null && syncReportHasRow(report)) ...[
            const SizedBox(height: 8),
            SyncReportBreakdown(
              report: report,
              // The refusal that says "pair again" gets the gesture. Re-pairing
              // is the only repair a tailcat pairing has, and the card must not
              // draw the address to prefill it: the address is a secret, so the
              // dialog starts from the scan/paste flow.
              onPairAgain: () => showTailcatEnterCodeDialog(context),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _syncNow(BuildContext context, SyncProvider provider) async {
    final l10n = AppLocalizations.of(context)!;
    final report = await provider.syncNow(peer.deviceId);
    if (report == null || !context.mounted) return;
    // Inline report text is rendered by the card; the snackbar covers the
    // desktop pane, where the card may have scrolled out of view.
    try {
      showAppSnackBar(
        context,
        message: syncReportMessage(l10n, report),
        type: report.success
            ? NotificationType.success
            : NotificationType.warning,
      );
    } catch (_) {
      // No overlay above this point (dialog-hosted card); the card itself
      // already shows the same line.
    }
  }
}

/// The measured tailcat path: a chip that says "Direct · 12 ms" or
/// "Relay nyc · 48 ms".
///
/// A chip rather than a row of labelled values: the two facts are one answer —
/// which path, and how fast — and splitting them would give the card a table it
/// does not need. Nothing is drawn while the probe has no current answer.
class _PeerPathChip extends StatelessWidget {
  const _PeerPathChip({required this.path});

  final SyncPeerPath path;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final reading = SyncPathReading.of(context, l10n, path)!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: reading.tint.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            path.isDirect ? Lucide.Zap : Lucide.Globe,
            size: 13,
            color: reading.tint,
          ),
          const SizedBox(width: 5),
          Text(
            reading.label,
            style: TextStyle(
              fontSize: 12,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: cs.onSurface.withValues(alpha: 0.8),
            ),
          ),
        ],
      ),
    );
  }
}

/// The device's platform and how fresh the last session is — "Android · 2 min
/// ago" — with the "not reachable" note weakened behind it.
///
/// The note is a suffix rather than a second line because it is the weakest
/// statement on the card: a peer being away is routine, and a sentence of its
/// own would make the card look broken for a laptop that is simply asleep. It
/// shows whenever the peer is not known to be online, which includes the first
/// seconds after a launch, before any probe has answered.
class _PeerSubtitle extends StatelessWidget {
  const _PeerSubtitle({required this.peer, required this.online});

  final SyncPeerRecord peer;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text:
                '${syncPlatformLabel(l10n, peer.platform)} · '
                '${syncLastSyncedLabel(l10n, peer.lastSyncedAt)}',
          ),
          if (!online)
            TextSpan(
              text: ' · ${l10n.lanSyncTemporarilyUnreachable}',
              style: TextStyle(color: cs.onSurface.withValues(alpha: 0.38)),
            ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12,
        color: cs.onSurface.withValues(alpha: 0.6),
      ),
    );
  }
}

/// The peer's platform icon with its reachability as a corner dot.
///
/// A dot and not a sentence: a peer being away is routine (asleep, off the
/// network), so it must be readable at a glance without a card that looks
/// broken. The ring is the card's own fill, which is what makes the dot sit
/// *on* the badge instead of over it.
///
/// [presence] rides along into the tooltip, because "offline" has two meanings
/// the dot cannot show: nothing has answered, and a session that needed a real
/// handshake could not get one. The second is the stronger statement and the one
/// a user staring at a failed sync is asking about.
class _PlatformBadge extends StatelessWidget {
  const _PlatformBadge({
    required this.icon,
    required this.online,
    required this.presence,
  });

  final IconData icon;
  final bool online;
  final PresenceSource presence;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final label = switch (presence) {
      // The *state* comes from the same flag that paints the dot, always: a
      // session can answer ("the last sync connected") or find silence ("the
      // last sync could not connect"), and a label chosen from the source alone
      // is what once put "Online — the last sync connected" in the tooltip of a
      // grey dot.
      PresenceSource.session =>
        online ? l10n.lanSyncOnlineFromSession : l10n.lanSyncOfflineFromSession,
      PresenceSource.probe || PresenceSource.unknown =>
        online ? l10n.lanSyncOnline : l10n.lanSyncOffline,
    };
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        child: SizedBox(
          width: 38,
          height: 38,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  icon,
                  size: 18,
                  color: cs.onSurface.withValues(alpha: 0.75),
                ),
              ),
              Positioned(
                right: 0,
                bottom: 0,
                child: Container(
                  width: 11,
                  height: 11,
                  decoration: BoxDecoration(
                    color: online
                        ? colors.success
                        : cs.onSurface.withValues(alpha: 0.3),
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.surfaceCard, width: 2),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What the card shows while a session runs: the spinner that says "busy", and
/// the beat it is on, because a first sync can be minutes long.
///
/// The two are separable because they have different widths to live in. The
/// header row carries only the spinner — 14dp, bounded whatever the beat says —
/// and the row below carries the label at the card's full width. A label in the
/// header row would fight the peer's name for the line, and win.
class _SessionProgress extends StatefulWidget {
  const _SessionProgress({
    this.label,
    this.fraction,
    this.startedAt,
    this.onCancel,
  });

  /// The beat to name, or null for the bare spinner.
  final String? label;

  /// How far the beat has got, or null when the phase counts nothing it can
  /// divide — the bar is then indeterminate, which says "working" without
  /// inventing a denominator.
  final double? fraction;

  /// When the session began, appended as elapsed time. It is the one signal
  /// that keeps moving through a phase with no denominator — the backup
  /// dialog's answer to the same problem.
  final DateTime? startedAt;

  /// Stops the session. Present whenever a session runs, because the card is
  /// the one surface that keeps naming it.
  final VoidCallback? onCancel;

  @override
  State<_SessionProgress> createState() => _SessionProgressState();
}

class _SessionProgressState extends State<_SessionProgress> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _SessionProgress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.startedAt != widget.startedAt) _syncTicker();
  }

  void _syncTicker() {
    _ticker?.cancel();
    _ticker = null;
    if (widget.label == null || widget.startedAt == null) return;
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  String _line() {
    final label = widget.label!;
    final startedAt = widget.startedAt;
    if (startedAt == null) return label;
    final elapsed = DateTime.now().difference(startedAt);
    final total = elapsed.isNegative ? Duration.zero : elapsed;
    final seconds = (total.inSeconds % 60).toString().padLeft(2, '0');
    return '$label · ${total.inMinutes}:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (widget.label == null) {
      return SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Three device pixels of bar, because it is a readout and not a control:
        // it answers "is this moving, and how far" at a glance, and the line
        // below it carries the number a user can actually read.
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: widget.fraction,
            minHeight: 3,
            backgroundColor: cs.onSurface.withValues(alpha: 0.08),
          ),
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            Expanded(
              child: Text(
                _line(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: cs.onSurface.withValues(alpha: 0.7),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (widget.onCancel != null)
              TextButton(
                key: const Key('sync_peer_card_cancel'),
                onPressed: widget.onCancel,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(44, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  AppLocalizations.of(context)!.lanSyncCancel,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// How far a beat has got, for the bar. Null while the phase has nothing to
/// count: a determinate bar with no denominator would be a lie the user can see
/// move backwards when the next page lands.
double? _progressFraction(SyncSessionProgress? progress) {
  if (progress == null || progress.total <= 0) return null;
  return (progress.done / progress.total).clamp(0.0, 1.0);
}

/// Rename the device, or unpair it. Both are the rare, deliberate actions, so
/// they live behind the ellipsis and leave the card's visible width to the
/// name and the path chip.
///
/// The menu is the app's own: a desktop context menu anchored to the button, a
/// mobile action sheet — no Material popup and no ripple on either platform.
class _PeerMenu extends StatefulWidget {
  const _PeerMenu({required this.peer, required this.provider});

  final SyncPeerRecord peer;
  final SyncProvider provider;

  @override
  State<_PeerMenu> createState() => _PeerMenuState();
}

class _PeerMenuState extends State<_PeerMenu> {
  /// The desktop menu anchors to the 32×32 button, not to a pointer position,
  /// so both platforms open from the same slot.
  final GlobalKey _anchorKey = GlobalKey();

  void _showMenu() {
    final l10n = AppLocalizations.of(context)!;
    unawaited(
      showAdaptiveActionMenu(
        context,
        anchorKey: _anchorKey,
        items: [
          ActionSheetItem(
            icon: Lucide.Pencil,
            label: l10n.lanSyncRename,
            onTap: () => unawaited(_rename()),
          ),
          ActionSheetItem(
            icon: Lucide.Unlink,
            label: l10n.lanSyncUnpair,
            destructive: true,
            onTap: () => unawaited(_unpair()),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      width: 32,
      height: 32,
      child: IosIconButton(
        key: _anchorKey,
        icon: Lucide.Ellipsis,
        size: 18,
        // Fill the 32×32 slot: the menu's anchor and the tap target are the
        // same box the Material button used to occupy.
        minSize: 32,
        padding: EdgeInsets.zero,
        color: cs.onSurface.withValues(alpha: 0.6),
        semanticLabel: l10n.lanSyncMoreActions,
        tooltip: l10n.lanSyncMoreActions,
        onTap: _showMenu,
      ),
    );
  }

  Future<void> _rename() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(peer: widget.peer),
    );
    if (name == null) return;
    await widget.provider.renamePeer(widget.peer.deviceId, name);
  }

  Future<void> _unpair() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.lanSyncUnpairConfirmTitle(widget.peer.displayName)),
        content: Text(l10n.lanSyncUnpairConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: Text(l10n.lanSyncUnpair),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.provider.unpair(widget.peer.deviceId);
  }
}

/// The device rename form. It owns its controller, like every other dialog
/// here, because `showDialog` completes when the route *pops* and not when it is
/// gone: a controller disposed at that moment is still driving a mounted field,
/// which throws "A TextEditingController was used after being disposed" while
/// the dialog plays its exit animation.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.peer});

  final SyncPeerRecord peer;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.peer.displayName,
  );

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      title: Text(l10n.lanSyncRenameTitle),
      content: IosFormTextField(
        label: l10n.lanSyncRenameTitle,
        controller: _name,
        hintText: widget.peer.displayName,
        outerPadding: EdgeInsets.zero,
        autofocus: true,
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_name.text),
          child: Text(MaterialLocalizations.of(context).okButtonLabel),
        ),
      ],
    );
  }
}
