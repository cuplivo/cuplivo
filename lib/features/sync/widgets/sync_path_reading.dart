import 'package:flutter/widgets.dart';

import '../../../core/providers/sync_provider.dart';
import '../../../l10n/app_localizations.dart';
import '../../../theme/app_semantic_colors.dart';

/// One reading of a peer's measured tunnel path, shared by the surfaces that
/// show it.
///
/// There is exactly **one** colour rule in the sync UI: a direct path is
/// `appColors.success`, a relayed one is `appColors.warning`. It is not a
/// latency threshold — the peer card has always coloured by path
/// (`sync_peer_card.dart`), and a second rule in the sidebar entry would let the
/// two disagree about the same measurement. The card shows the full
/// `Direct · 12 ms` / `Relay nyc · 48 ms` label; the entry's narrow slot shows
/// the number alone with the same tint and a screen-reader sentence, because
/// colour is not a channel everyone can read.
class SyncPathReading {
  const SyncPathReading({
    required this.label,
    required this.latencyLabel,
    required this.semanticsLabel,
    required this.tint,
  });

  /// The card's chip: `Direct · 12 ms` / `Relay nyc · 48 ms`.
  final String label;

  /// The entry's slot: `12 ms`.
  final String latencyLabel;

  /// What a screen reader says instead of relying on the tint.
  final String semanticsLabel;

  final Color tint;

  /// Null when the presence tick has no current measurement — the surfaces draw
  /// their neutral "no reading" state rather than a stale number.
  static SyncPathReading? of(
    BuildContext context,
    AppLocalizations l10n,
    SyncPeerPath? path,
  ) {
    if (path == null) return null;
    final tint = path.isDirect
        ? context.appColors.success
        : context.appColors.warning;
    return SyncPathReading(
      label: path.isDirect
          ? l10n.remoteSyncPathDirect(path.latencyMs)
          : l10n.remoteSyncPathRelay(path.relayRegion ?? '', path.latencyMs),
      latencyLabel: l10n.lanSyncEntryLatency(path.latencyMs),
      semanticsLabel: path.isDirect
          ? l10n.lanSyncEntryPathDirectSemantics(path.latencyMs)
          : l10n.lanSyncEntryPathRelaySemantics(
              path.relayRegion ?? '',
              path.latencyMs,
            ),
      tint: tint,
    );
  }
}
