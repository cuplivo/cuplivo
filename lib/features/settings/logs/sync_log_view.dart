import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../../core/services/sync/sync_engine.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import 'sync_log_parser.dart';

/// The result vocabulary the log writes, rendered for the list.
String syncLogResultLabel(AppLocalizations l10n, String? result) =>
    switch (result) {
      null => l10n.syncLogResultUnfinished,
      'ok' => l10n.syncLogResultOk,
      'cancelled' => l10n.syncLogResultCancelled,
      'unreachable' => l10n.syncLogResultUnreachable,
      'timeout' => l10n.syncLogResultTimeout,
      'identity' => l10n.syncLogResultIdentity,
      'failed' => l10n.syncLogResultFailed,
      _ => l10n.syncLogResultRefused,
    };

/// A session's compact phase word, the same vocabulary the strip and card use.
String syncLogPhaseLabel(AppLocalizations l10n, String phase) {
  final parsed = SyncSessionPhase.values
      .where((value) => value.name == phase)
      .firstOrNull;
  return switch (parsed) {
    SyncSessionPhase.connecting => l10n.lanSyncEntryConnecting,
    SyncSessionPhase.exchanging => l10n.lanSyncEntryExchanging,
    SyncSessionPhase.preparing => l10n.lanSyncEntryPreparing,
    SyncSessionPhase.sending => l10n.lanSyncEntrySending,
    SyncSessionPhase.receiving => l10n.lanSyncEntryReceiving,
    SyncSessionPhase.files => l10n.lanSyncEntryFiles,
    SyncSessionPhase.applying => l10n.lanSyncEntryApplying,
    null => phase,
  };
}

String syncLogDuration(AppLocalizations l10n, int ms) {
  if (ms < 1000) return l10n.syncLogDurationSeconds(0);
  final seconds = (ms / 1000).round();
  if (seconds < 60) return l10n.syncLogDurationSeconds(seconds);
  return l10n.syncLogDurationMinutes(seconds ~/ 60, seconds % 60);
}

String syncLogTime(DateTime at) {
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final time = '${two(at.hour)}:${two(at.minute)}';
  if (at.year == now.year && at.month == now.month && at.day == now.day) {
    return time;
  }
  return '${two(at.month)}-${two(at.day)} $time';
}

Color syncLogPhaseColor(BuildContext context, String phase, int index) {
  final cs = Theme.of(context).colorScheme;
  final opacity = 0.55 + (index % 3) * 0.15;
  return switch (phase) {
    'connecting' => cs.onSurface.withValues(alpha: 0.30),
    'exchanging' => cs.primary.withValues(alpha: 0.45),
    'preparing' => cs.primary.withValues(alpha: 0.60),
    'sending' => cs.primary.withValues(alpha: 0.85),
    'receiving' => cs.tertiary.withValues(alpha: 0.75),
    'files' => cs.secondary.withValues(alpha: 0.75),
    'applying' => cs.primary.withValues(alpha: opacity),
    _ => cs.onSurface.withValues(alpha: 0.4),
  };
}

/// One log file's sessions and folded failures, newest first.
class SyncLogFilePage extends StatefulWidget {
  const SyncLogFilePage({super.key, required this.file, required this.title});

  final File file;
  final String title;

  @override
  State<SyncLogFilePage> createState() => _SyncLogFilePageState();
}

class _SyncLogFilePageState extends State<SyncLogFilePage> {
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = false;
  int _loadGen = 0;
  SyncLogTailCursor _cursor = const SyncLogTailCursor();
  final List<SyncLogEntry> _entries = [];
  final Map<String, int> _indexById = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final gen = ++_loadGen;
    setState(() {
      _loading = true;
      _loadingMore = false;
      _hasMore = false;
      _cursor = const SyncLogTailCursor();
      _entries.clear();
      _indexById.clear();
    });
    await _fetchPage(gen);
  }

  Future<void> _loadMore() async {
    if (_loading || _loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    await _fetchPage(_loadGen);
  }

  Future<void> _fetchPage(int gen) async {
    try {
      final page = await SyncLogTailReader.readPage(
        file: widget.file,
        cursor: _cursor,
        limit: SyncLogTailReader.defaultPageSize,
      );
      if (!mounted || gen != _loadGen) return;
      setState(() {
        for (final entry in page.entries) {
          // A superseded round never heard the peer's hello: it is not a
          // session, and the log keeps it only so its start is not mistaken for
          // a crash.
          if (entry.result == 'superseded') continue;
          final id = entry.sessionId;
          if (id != null && _indexById.containsKey(id)) {
            final index = _indexById[id]!;
            final existing = _entries[index];
            if (existing.result == null || entry.result != null) {
              _entries[index] = entry;
            }
          } else {
            if (id != null) _indexById[id] = _entries.length;
            _entries.add(entry);
          }
        }
        _cursor = page.cursor;
        _hasMore = page.hasMore;
        _loading = false;
        _loadingMore = false;
      });
    } catch (_) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  Future<void> _exportFile() async {
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(widget.file.path)],
          subject: p.basename(widget.file.path),
        ),
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: Icon(Lucide.ArrowLeft, color: cs.onSurface, size: 22),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(widget.title),
        actions: [
          IconButton(
            icon: Icon(Lucide.RefreshCw, color: cs.onSurface, size: 20),
            onPressed: _load,
          ),
          IconButton(
            icon: Icon(Lucide.Share2, color: cs.onSurface, size: 20),
            tooltip: l10n.logViewerExport,
            onPressed: _exportFile,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _entries.isEmpty && !_hasMore
          ? Center(
              child: Text(
                l10n.logViewerEmpty,
                style: TextStyle(
                  color: cs.onSurface.withValues(alpha: 0.62),
                  fontWeight: AppFontWeights.medium,
                ),
              ),
            )
          : NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (notification is ScrollUpdateNotification &&
                    notification.metrics.extentAfter < 240) {
                  _loadMore();
                }
                return false;
              },
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                itemCount: _entries.length + 1,
                itemBuilder: (context, index) {
                  if (index == _entries.length) {
                    return _SyncLogLoadOlder(
                      loading: _loadingMore,
                      hasMore: _hasMore,
                      onTap: _loadMore,
                    );
                  }
                  final entry = _entries[index];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _SyncLogRow(
                      entry: entry,
                      onTap: entry.isFolded
                          ? null
                          : () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => SyncLogDetailPage(
                                    entry: entry,
                                    title: widget.title,
                                  ),
                                ),
                              );
                            },
                    ),
                  );
                },
              ),
            ),
    );
  }
}

class _SyncLogRow extends StatelessWidget {
  const _SyncLogRow({required this.entry, this.onTap});

  final SyncLogEntry entry;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final isDark = theme.brightness == Brightness.dark;
    final resultText = entry.isFolded
        ? '${syncLogResultLabel(l10n, entry.failureReason)} '
              '${l10n.syncLogFoldCount(entry.foldCount ?? 0)}'
        : entry.result == null
        ? l10n.syncLogResultUnfinished
        : '${syncLogResultLabel(l10n, entry.result)} · '
              '${syncLogDuration(l10n, entry.durationMs ?? 0)}';
    final color = entry.isFolded
        ? (entry.failureReason == 'identity'
              ? cs.error
              : cs.onSurface.withValues(alpha: 0.55))
        : entry.result == 'ok'
        ? cs.onSurface.withValues(alpha: 0.55)
        : entry.result == 'cancelled'
        ? cs.onSurface.withValues(alpha: 0.55)
        : cs.onSurface.withValues(alpha: 0.65);

    return IosCardPress(
      baseColor: context.appColors.surfaceCard,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(
        color: cs.outlineVariant.withValues(alpha: isDark ? 0.08 : 0.06),
        width: 0.6,
      ),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Text(
                entry.peerName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: AppFontWeights.emphasis,
                  color: cs.onSurface.withValues(alpha: 0.92),
                  letterSpacing: -0.2,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              resultText,
              maxLines: 1,
              style: TextStyle(
                fontSize: 12,
                fontWeight: entry.isFolded
                    ? AppFontWeights.medium
                    : AppFontWeights.regular,
                color: color,
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 52,
              child: Text(
                syncLogTime(entry.at),
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurface.withValues(alpha: 0.45),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SyncLogLoadOlder extends StatelessWidget {
  const _SyncLogLoadOlder({
    required this.loading,
    required this.hasMore,
    required this.onTap,
  });

  final bool loading;
  final bool hasMore;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final style = TextStyle(
      fontSize: 12,
      color: cs.onSurface.withValues(alpha: 0.5),
    );
    if (loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text(l10n.contextLogLoading, style: style),
          ],
        ),
      );
    }
    if (!hasMore) {
      return Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 12),
        child: Center(child: Text(l10n.contextLogAllLoaded, style: style)),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: IosCardPress(
        baseColor: context.appColors.surfaceCard,
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Center(child: Text(l10n.contextLogLoadOlder, style: style)),
      ),
    );
  }
}

/// The detail card: the header, the phase bar and the three short facts.
class SyncLogDetailPage extends StatelessWidget {
  const SyncLogDetailPage({
    super.key,
    required this.entry,
    required this.title,
  });

  final SyncLogEntry entry;
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final isDark = theme.brightness == Brightness.dark;
    final phases = _phaseOrder(entry.phases.keys);
    final totalMs = phases.fold<int>(
      0,
      (sum, phase) => sum + entry.phases[phase]!,
    );
    final header = [
      syncLogResultLabel(l10n, entry.result),
      if (entry.durationMs != null) syncLogDuration(l10n, entry.durationMs!),
      syncLogTime(entry.at),
      if (entry.path != null)
        entry.path!.direct
            ? l10n.remoteSyncPathDirect(entry.path!.latencyMs)
            : l10n.remoteSyncPathRelay(
                entry.path!.relayRegion ?? '',
                entry.path!.latencyMs,
              ),
    ].join(' · ');

    final kept = (entry.counts['received'] ?? 0) + (entry.counts['sent'] ?? 0);
    final next = switch (entry.result) {
      'identity' => l10n.syncLogNextRepair,
      'ok' => l10n.syncLogNextNothing,
      _ => l10n.syncLogNextRetry,
    };

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: Icon(Lucide.ArrowLeft, color: cs.onSurface, size: 22),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(title),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          IosCardPress(
            baseColor: context.appColors.surfaceCard,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: cs.outlineVariant.withValues(alpha: isDark ? 0.08 : 0.06),
              width: 0.6,
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.peerName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: AppFontWeights.emphasis,
                      color: cs.onSurface.withValues(alpha: 0.92),
                      letterSpacing: -0.2,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    header,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (phases.isEmpty)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: Container(
                        height: 5,
                        color: cs.onSurface.withValues(alpha: 0.08),
                      ),
                    )
                  else
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: SizedBox(
                        height: 5,
                        child: Row(
                          children: [
                            for (var i = 0; i < phases.length; i++) ...[
                              if (i > 0) const SizedBox(width: 2),
                              Expanded(
                                key: Key('sync_log_phase_${phases[i]}'),
                                flex: math.max(entry.phases[phases[i]]!, 1),
                                child: ColoredBox(
                                  color: syncLogPhaseColor(
                                    context,
                                    phases[i],
                                    i,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  if (phases.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 12,
                      runSpacing: 6,
                      children: [
                        for (var i = 0; i < phases.length; i++)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: syncLogPhaseColor(
                                    context,
                                    phases[i],
                                    i,
                                  ),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                syncLogPhaseLabel(l10n, phases[i]),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: cs.onSurface.withValues(alpha: 0.60),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                syncLogDuration(l10n, entry.phases[phases[i]]!),
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: cs.onSurface.withValues(alpha: 0.40),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 14),
                  _fact(
                    context,
                    l10n.syncLogFactStopped,
                    entry.stoppedAt == null
                        ? l10n.syncLogNextNothing
                        : syncLogPhaseLabel(l10n, entry.stoppedAt!),
                  ),
                  _fact(
                    context,
                    l10n.syncLogFactKept,
                    kept > 0
                        ? l10n.syncLogKeptConversations(kept)
                        : l10n.syncLogKeptNothing,
                  ),
                  _fact(context, l10n.syncLogFactNext, next),
                ],
              ),
            ),
          ),
          if (totalMs > 0)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                '${entry.role} · ${entry.sessionId ?? ''}',
                style: TextStyle(
                  fontSize: 10.5,
                  color: cs.onSurface.withValues(alpha: 0.32),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _fact(BuildContext context, String label, String value) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.45),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.75),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

List<String> _phaseOrder(Iterable<String> phases) {
  const order = [
    'connecting',
    'exchanging',
    'preparing',
    'sending',
    'receiving',
    'files',
    'applying',
  ];
  final present = phases.toSet();
  return [
    for (final phase in order)
      if (present.contains(phase)) phase,
    for (final phase in present)
      if (!order.contains(phase)) phase,
  ];
}
