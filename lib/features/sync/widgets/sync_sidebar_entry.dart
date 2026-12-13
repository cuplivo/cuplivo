import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/sync_provider.dart';
import '../../../core/services/sync/sync_engine.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/animated_progress_bar.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../sync_messages.dart';
import 'sync_path_reading.dart';

/// Which shape the resident entry is in.
///
/// There are exactly three. Failure and cancellation are **not** states of this
/// entry: an ended session returns it to [idle], and the result belongs to the
/// peer card (ADR-0023). That is also why there is no local timer here — the
/// entry never invents a state the engine does not hold.
enum SyncEntryState { idle, running, cancelling }

/// Everything one frame of the entry needs. The slot builds it from the
/// provider; the widget only renders it.
class SyncSidebarEntryStatus {
  const SyncSidebarEntryStatus({
    required this.state,
    required this.actionLabel,
    this.deviceName,
    this.latencyLabel,
    this.latencyTint,
    this.latencySemantics,
    this.phaseLabel,
    this.startedAt,
    this.fraction,
    this.actionEnabled = true,
  });

  final SyncEntryState state;

  /// Idle: the device the entry names.
  final String? deviceName;

  /// Idle: `12 ms`, or `—` when there is no current measurement.
  final String? latencyLabel;

  /// Idle: `appColors.success` / `warning`; grey for no reading.
  final Color? latencyTint;

  /// Idle: what a screen reader says in place of the colour.
  final String? latencySemantics;

  /// Running: `Sending · 4/12`.
  final String? phaseLabel;

  /// Running: the session's start, for the elapsed clock.
  final DateTime? startedAt;

  /// Running: how far the phase has got, when it has a denominator.
  final double? fraction;

  final String actionLabel;

  /// False while cancelling: the control stays where it was and stops
  /// responding, so a second press cannot be mistaken for a new action.
  final bool actionEnabled;
}

/// The sidebar slot: resolves the one session (or the one device) the entry
/// names, and renders nothing at all when it should not exist.
///
/// Two absences are deliberate and tested: no paired devices, and the user
/// switched the entry off. In both cases the drawer keeps exactly the height it
/// had before this feature.
class SyncSidebarEntrySlot extends StatelessWidget {
  const SyncSidebarEntrySlot({
    super.key,
    required this.enabled,
    required this.desktop,
    required this.onOpen,
  });

  /// `SettingsProvider.showSidebarSyncEntry`.
  final bool enabled;

  final bool desktop;

  /// Opening the sync panel. Supplied by the drawer because the destination
  /// differs by layout (desktop settings pane vs. mobile settings page).
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return const SizedBox.shrink();
    // Nullable on purpose: the drawer is also built in harnesses and previews
    // without a sync provider, and an absent provider is an absent entry.
    final provider = context.watch<SyncProvider?>();
    if (provider == null || provider.peers.isEmpty) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;

    for (final peer in provider.peers) {
      final progress = provider.progressFor(peer.deviceId);
      if (progress == null) continue;
      if (progress.cancelling) {
        return SyncSidebarEntry(
          desktop: desktop,
          onOpen: onOpen,
          status: SyncSidebarEntryStatus(
            state: SyncEntryState.cancelling,
            actionLabel: l10n.lanSyncCancel,
            actionEnabled: false,
            deviceName: peer.displayName,
            phaseLabel: l10n.lanSyncCancelling,
          ),
          onAction: null,
        );
      }
      return SyncSidebarEntry(
        desktop: desktop,
        onOpen: onOpen,
        status: SyncSidebarEntryStatus(
          state: SyncEntryState.running,
          actionLabel: l10n.lanSyncCancel,
          deviceName: peer.displayName,
          phaseLabel: syncEntryPhaseLabel(l10n, progress),
          startedAt: progress.startedAt,
          fraction: _fractionOf(progress),
        ),
        onAction: () => provider.cancelSync(peer.deviceId),
      );
    }

    final peer = syncEntryPeer(
      provider.peers,
      syncing: (id) => provider.progressFor(id) != null,
    );
    if (peer == null) return const SizedBox.shrink();
    final reading = SyncPathReading.of(
      context,
      l10n,
      provider.peerPath(peer.deviceId),
    );
    return SyncSidebarEntry(
      desktop: desktop,
      onOpen: onOpen,
      status: SyncSidebarEntryStatus(
        state: SyncEntryState.idle,
        actionLabel: l10n.lanSyncEntrySync,
        deviceName: peer.displayName,
        latencyLabel: reading?.latencyLabel ?? '—',
        latencyTint:
            reading?.tint ??
            Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.45),
        latencySemantics:
            reading?.semanticsLabel ?? l10n.lanSyncEntryPathUnknownSemantics,
      ),
      onAction: () => provider.syncAllNow(),
    );
  }

  static double? _fractionOf(SyncSessionProgress progress) {
    if (progress.total <= 0) return null;
    return (progress.done / progress.total).clamp(0.0, 1.0);
  }
}

/// The resident entry itself: one row, one action, and the row opens the panel.
///
/// The action is a real button in its own hit area; the row is an
/// [IosCardPress] beside it, not around it. That is structural, not a
/// gesture-arena accident: a tap on "Sync"/"Cancel" can never also open the
/// panel. Both use the app's own feedback — no Material ripple — because a row
/// at the list's lower seam should answer like the rest of the app, not like a
/// Material surface.
class SyncSidebarEntry extends StatefulWidget {
  const SyncSidebarEntry({
    super.key,
    required this.status,
    required this.desktop,
    this.onOpen,
    this.onAction,
  });

  final SyncSidebarEntryStatus status;
  final bool desktop;
  final VoidCallback? onOpen;
  final VoidCallback? onAction;

  @override
  State<SyncSidebarEntry> createState() => _SyncSidebarEntryState();
}

class _SyncSidebarEntryState extends State<SyncSidebarEntry> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant SyncSidebarEntry oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status.state != widget.status.state ||
        oldWidget.status.startedAt != widget.status.startedAt) {
      _syncTicker();
    }
  }

  /// The elapsed clock ticks once a second, because a number that only moves
  /// when a page lands is the "stuck" reading this feature exists to remove.
  void _syncTicker() {
    _ticker?.cancel();
    _ticker = null;
    if (widget.status.state != SyncEntryState.running) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  String _elapsed(DateTime startedAt) {
    final elapsed = DateTime.now().difference(startedAt);
    final total = elapsed.isNegative ? Duration.zero : elapsed;
    final seconds = (total.inSeconds % 60).toString().padLeft(2, '0');
    return '${total.inMinutes}:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final status = widget.status;
    final dense = widget.desktop;
    final content = _content(context, status);
    final row = Row(
      children: [
        Expanded(
          child: widget.onOpen == null
              ? Padding(padding: _contentPadding(dense), child: content)
              : IosCardPress(
                  // A full-width strip at the list's lower seam: no corner to
                  // round. The row's tint is the strip's own surface — the
                  // `DecoratedBox` below paints it across the whole row — so the
                  // press adds nothing at rest. Painting the tint here as well
                  // doubled it on the row half while the action slot stayed on
                  // the single wash, which is the colour break the row showed;
                  // pressed, this is a plain darkening of that one surface.
                  borderRadius: BorderRadius.zero,
                  baseColor: Colors.transparent,
                  onTap: widget.onOpen,
                  child: Padding(
                    padding: _contentPadding(dense),
                    child: content,
                  ),
                ),
        ),
        SizedBox(
          width: 56,
          height: 44,
          child: IosTextButton(
            key: const Key('sync_entry_action'),
            label: status.actionLabel,
            onPressed: status.actionEnabled ? widget.onAction : null,
            color: cs.primary,
            fontSize: 13,
            // The slot is the hit area (56×44); the button's own horizontal
            // padding would eat into it and wrap "Cancel" inside a phone-width
            // sidebar.
            padding: EdgeInsets.zero,
          ),
        ),
        SizedBox(width: dense ? 8 : 6),
      ],
    );
    return Semantics(
      container: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.04),
          border: Border(
            top: BorderSide(
              color: cs.onSurface.withValues(alpha: 0.06),
              width: 0.5,
            ),
            bottom: BorderSide(
              color: cs.onSurface.withValues(alpha: 0.06),
              width: 0.5,
            ),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            row,
            if (status.state == SyncEntryState.running &&
                status.fraction != null)
              AnimatedProgressBar(fraction: status.fraction, height: 2),
          ],
        ),
      ),
    );
  }

  EdgeInsets _contentPadding(bool dense) =>
      EdgeInsets.fromLTRB(12, dense ? 10 : 10, 4, dense ? 10 : 10);

  Widget _content(BuildContext context, SyncSidebarEntryStatus status) {
    if (status.state != SyncEntryState.idle) {
      final label = status.phaseLabel ?? '';
      final elapsed = status.startedAt == null
          ? null
          : _elapsed(status.startedAt!);
      return Text(
        elapsed == null ? label : '$label · $elapsed',
        key: const Key('sync_entry_phase'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13,
          color: Theme.of(
            context,
          ).colorScheme.onSurface.withValues(alpha: 0.82),
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
    }
    final cs = Theme.of(context).colorScheme;
    final tint = status.latencyTint ?? cs.onSurface.withValues(alpha: 0.45);
    return Row(
      children: [
        Expanded(
          child: Text(
            status.deviceName ?? '',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              color: cs.onSurface.withValues(alpha: 0.9),
            ),
          ),
        ),
        const SizedBox(width: 8),
        // Colour is not a channel everyone can read: the tint carries direct
        // vs. relayed visually, and this label says the same in words.
        Semantics(
          container: true,
          label: status.latencySemantics,
          excludeSemantics: true,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: tint, shape: BoxShape.circle),
              ),
              const SizedBox(width: 5),
              Text(
                status.latencyLabel ?? '—',
                style: TextStyle(
                  fontSize: 11,
                  color: tint,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
