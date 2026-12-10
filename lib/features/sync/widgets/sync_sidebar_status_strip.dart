import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/sync_provider.dart';
import '../../../core/services/sync/sync_engine.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/animated_progress_bar.dart';
import '../sync_messages.dart';

/// What the sidebar strip is showing.
///
/// Only [running] is produced today: the strip renders while a session is in
/// flight and disappears when it ends, so a finished session's face is not
/// decided yet. The dimension exists anyway, and the widget switches on it, so
/// the answer can be a producer's change rather than a rewrite of the layout.
enum SyncStripOutcome { running, cancelled, failed }

/// One strip's presentation: everything the widget draws, decided by its
/// producer.
///
/// The widget is deliberately a renderer. Which session is shown, which phase
/// word it carries and whether a cancel is offered are questions for the screen
/// that places the strip; a widget that answered them itself would have to be
/// rewritten for the tap/failure decisions still open.
class SyncStripStatus {
  const SyncStripStatus({
    required this.outcome,
    required this.icon,
    required this.label,
    this.fraction,
    this.startedAt,
    this.cancellable = false,
  });

  final SyncStripOutcome outcome;
  final IconData icon;

  /// The phase line, without elapsed: the widget appends the session's running
  /// time so a caller never has to format a clock.
  final String label;

  /// A determinate bar, or null while the phase has no denominator. The widget
  /// draws no bar at all for null: an indeterminate sweep in a 2 dp strip reads
  /// as a glitch, and the elapsed time is the honest "still alive" signal.
  final double? fraction;

  /// When the session began, or null when the producer has no stamp.
  final DateTime? startedAt;

  final bool cancellable;
}

/// The fixed strip at the sidebar list's lower seam — under the conversation
/// list, above the update card and the user bar.
///
/// It belongs to the list area and not to the blocks: block order is the user's
/// (`SidebarLayout.fromPreferences` resets an unknown order wholesale), while
/// this seam is the same place whatever they chose. It renders nothing at all
/// when no session is running, so an idle drawer keeps exactly the height it had.
class SyncSidebarStatusStripSlot extends StatelessWidget {
  const SyncSidebarStatusStripSlot({
    super.key,
    required this.enabled,
    required this.desktop,
  });

  /// The user's choice (`SettingsProvider.showSidebarSyncStatus`). Read by the
  /// caller because the drawer already watches SettingsProvider; this widget
  /// watches the sync provider only, so a progress beat does not rebuild the
  /// whole drawer.
  final bool enabled;

  final bool desktop;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return const SizedBox.shrink();
    // Nullable on purpose: the drawer is also built in harnesses and previews
    // that have no sync provider at all, and a strip is the one thing an idle
    // tree must never need.
    final provider = context.watch<SyncProvider?>();
    if (provider == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    // The first session in the panel's own peer order: with more than one peer
    // syncing, a strip that picked by map iteration order would move its line
    // around as sessions start and end.
    for (final peer in provider.peers) {
      final progress = provider.progressFor(peer.deviceId);
      if (progress == null) continue;
      return SyncSidebarStatusStrip(
        desktop: desktop,
        status: SyncStripStatus(
          outcome: SyncStripOutcome.running,
          icon: syncPhaseIcon(progress.phase),
          label: syncPhaseLabel(l10n, progress),
          fraction: _fractionOf(progress),
          startedAt: progress.startedAt,
          cancellable: true,
        ),
        onCancel: () => provider.cancelSync(peer.deviceId),
        // Tapping the strip is a decision still open; until it is made, the
        // strip is not a control. See [SyncStripStatus].
        onTap: null,
      );
    }
    return const SizedBox.shrink();
  }

  static double? _fractionOf(SyncSessionProgress progress) {
    if (progress.total <= 0) return null;
    return (progress.done / progress.total).clamp(0.0, 1.0);
  }
}

/// The strip itself: one phase line, an optional 2 dp bar along its bottom edge,
/// and an optional cancel.
class SyncSidebarStatusStrip extends StatefulWidget {
  const SyncSidebarStatusStrip({
    super.key,
    required this.status,
    required this.desktop,
    this.onCancel,
    this.onTap,
  });

  final SyncStripStatus status;
  final bool desktop;
  final VoidCallback? onCancel;

  /// Null leaves the strip inert. Non-null makes the whole row a tap target.
  final VoidCallback? onTap;

  @override
  State<SyncSidebarStatusStrip> createState() => _SyncSidebarStatusStripState();
}

class _SyncSidebarStatusStripState extends State<SyncSidebarStatusStrip> {
  /// Ticks once a second so "0:41" moves: the number is the whole point of the
  /// line while a phase has no denominator.
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant SyncSidebarStatusStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status.outcome != widget.status.outcome ||
        oldWidget.status.startedAt != widget.status.startedAt) {
      _syncTicker();
    }
  }

  void _syncTicker() {
    _ticker?.cancel();
    _ticker = null;
    if (widget.status.outcome != SyncStripOutcome.running ||
        widget.status.startedAt == null) {
      return;
    }
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final status = widget.status;
    final elapsed = _elapsed();
    final line = elapsed == null ? status.label : '${status.label} · $elapsed';
    final dense = widget.desktop;
    final row = Padding(
      padding: EdgeInsets.fromLTRB(
        dense ? 12 : 12,
        dense ? 6 : 7,
        6,
        dense ? 6 : 7,
      ),
      child: Row(
        children: [
          Icon(status.icon, size: dense ? 13 : 14, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              line,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: dense ? 12 : 12.5,
                color: cs.onSurface.withValues(alpha: 0.72),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          if (status.cancellable && widget.onCancel != null)
            TextButton(
              key: const Key('sync_strip_cancel'),
              onPressed: widget.onCancel,
              style: TextButton.styleFrom(
                foregroundColor: cs.primary,
                minimumSize: const Size(44, 44),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
              ),
              child: Text(
                AppLocalizations.of(context)!.lanSyncCancel,
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
        ],
      ),
    );
    return Semantics(
      container: true,
      liveRegion: true,
      label: line,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.05),
          border: Border(
            top: BorderSide(
              color: cs.onSurface.withValues(alpha: 0.06),
              width: 0.5,
            ),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.onTap != null)
              InkWell(onTap: widget.onTap, child: row)
            else
              row,
            // The bar sits on the seam's lower edge, 2 dp: it is the strip's
            // heart-rate line, not a control.
            if (status.fraction != null)
              AnimatedProgressBar(fraction: status.fraction, height: 2),
          ],
        ),
      ),
    );
  }

  String? _elapsed() {
    final startedAt = widget.status.startedAt;
    if (startedAt == null) return null;
    final elapsed = DateTime.now().difference(startedAt);
    if (elapsed.isNegative) return '0:00';
    final seconds = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
    return '${elapsed.inMinutes}:$seconds';
  }
}
