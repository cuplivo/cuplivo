/// Read-only workbench for one coding-agent host (plan §11 P3, §6.3):
/// agents directory on the left, the selected agent's timeline on the right.
///
/// Desktop shows both panes side by side; mobile shows the directory first
/// and pushes the timeline over it (back returns to the list) — one page,
/// one controller, layouts differ only in arrangement. The third pane
/// (file preview) lands with P5.
///
/// The page owns a [CodingAgentWorkbenchController] (created here, disposed
/// with the page); the connection itself stays owned by
/// [CodingAgentHostProvider]. Scrolling to the top of the timeline loads
/// older pages; sends/permissions arrive in P4.
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/coding_agent_host_provider.dart';
import '../../../core/services/paseo_client/models/agent_snapshot.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/responsive/screen_type_helper.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../coding_agent_navigation.dart';
import '../controllers/coding_agent_workbench_controller.dart';
import '../widgets/agent_timeline_row_view.dart';

class CodingAgentWorkbenchPage extends StatefulWidget {
  const CodingAgentWorkbenchPage({super.key, required this.assistantId});

  final String assistantId;

  @override
  State<CodingAgentWorkbenchPage> createState() =>
      _CodingAgentWorkbenchPageState();
}

class _CodingAgentWorkbenchPageState extends State<CodingAgentWorkbenchPage> {
  CodingAgentWorkbenchController? _controller;
  final ScrollController _timelineScroll = ScrollController();
  final ScrollController _directoryScroll = ScrollController();
  bool _showTimelineOnMobile = false;
  HostPhase _lastPhase = HostPhase.unknown;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller == null) {
      final hosts = context.read<CodingAgentHostProvider>();
      _controller = CodingAgentWorkbenchController(
        hosts: hosts,
        assistantId: widget.assistantId,
      )..addListener(_onControllerChanged);
      _lastPhase = hosts.phaseOf(widget.assistantId);
      _timelineScroll.addListener(_onTimelineScroll);
      _directoryScroll.addListener(_onDirectoryScroll);
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final controller = _controller!;
    // Reconnect with a selection: re-offer the freshness cursor so the
    // gap is caught up by the same path as a cold open.
    if (controller.phase == HostPhase.connected &&
        _lastPhase != HostPhase.connected &&
        controller.selectedAgentId != null &&
        controller.replica != null) {
      controller.resyncSelection();
    }
    _lastPhase = controller.phase;
    setState(() {});
  }

  void _onTimelineScroll() {
    if (!_timelineScroll.hasClients) return;
    final pos = _timelineScroll.position;
    if (pos.pixels <= pos.minScrollExtent + 48) {
      _controller?.loadOlder();
    }
  }

  void _onDirectoryScroll() {
    if (!_directoryScroll.hasClients) return;
    final pos = _directoryScroll.position;
    final controller = _controller;
    if (controller == null || !controller.hasMoreAgents) return;
    if (pos.pixels >= pos.maxScrollExtent - 200) {
      controller.loadMoreAgents();
    }
  }

  @override
  void dispose() {
    _timelineScroll.removeListener(_onTimelineScroll);
    _directoryScroll.removeListener(_onDirectoryScroll);
    _controller?.removeListener(_onControllerChanged);
    _controller?.dispose();
    _timelineScroll.dispose();
    _directoryScroll.dispose();
    super.dispose();
  }

  void _selectAgent(String agentId) {
    setState(() => _showTimelineOnMobile = true);
    _controller?.selectAgent(agentId);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = _controller;
    final assistant = context.watch<AssistantProvider>().getById(
      widget.assistantId,
    );
    final title = (assistant?.name.trim().isNotEmpty ?? false)
        ? assistant!.name
        : l10n.codingAgentHostDefaultName;

    if (controller == null) {
      return const Scaffold(body: SizedBox.shrink());
    }

    final desktop = ResponsiveHelper.isDesktop(context);
    final directory = _buildDirectory(context, controller);
    final timeline = _buildTimeline(context, controller);

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: IconButton(
            icon: const Icon(Lucide.ArrowLeft, size: 22),
            tooltip: l10n.settingsPageBackButton,
            onPressed: () {
              if (!desktop && _showTimelineOnMobile) {
                setState(() => _showTimelineOnMobile = false);
              } else {
                Navigator.of(context).maybePop();
              }
            },
          ),
        ),
        title: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 18, fontWeight: AppFontWeights.semibold),
        ),
        actions: [
          Tooltip(
            message: l10n.codingAgentWorkbenchConnectionSettings,
            child: IconButton(
              icon: const Icon(Lucide.Settings, size: 20),
              tooltip: l10n.codingAgentWorkbenchConnectionSettings,
              onPressed: () =>
                  openCodingAgentSettings(context, widget.assistantId),
            ),
          ),
          const SizedBox(width: 8),
        ],
        bottom: _banner(controller, cs, l10n) == null
            ? null
            : PreferredSize(
                preferredSize: const Size.fromHeight(32),
                child: _banner(controller, cs, l10n)!,
              ),
      ),
      body: SafeArea(
        top: false,
        child: desktop
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(width: 300, child: directory),
                  VerticalDivider(
                    width: 1,
                    color: cs.onSurface.withValues(alpha: 0.12),
                  ),
                  Expanded(child: timeline),
                ],
              )
            : _showTimelineOnMobile
            ? timeline
            : directory,
      ),
    );
  }

  Widget? _banner(
    CodingAgentWorkbenchController controller,
    ColorScheme cs,
    AppLocalizations l10n,
  ) {
    final String? text = switch (controller.phase) {
      HostPhase.unknown ||
      HostPhase.connecting => l10n.codingAgentWorkbenchConnecting,
      HostPhase.connected => null,
      HostPhase.needsAuth => l10n.codingAgentHostNeedsAuthStatus,
      HostPhase.needsUpgrade => l10n.codingAgentHostNeedsUpgradeStatus,
      HostPhase.failed =>
        controller.isConnected ? null : l10n.codingAgentWorkbenchDisconnected,
    };
    if (text == null) return null;
    // While rows are already on screen the disconnected banner is the
    // only chrome; before first connect we show the connecting line.
    if (controller.phase == HostPhase.failed &&
        controller.rows.isEmpty &&
        controller.agents.isEmpty) {
      return null;
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      color: cs.errorContainer.withValues(alpha: 0.5),
      child: Text(
        text,
        style: TextStyle(fontSize: 12.5, color: cs.onErrorContainer),
      ),
    );
  }

  Widget _buildDirectory(
    BuildContext context,
    CodingAgentWorkbenchController controller,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                l10n.codingAgentWorkbenchAgentsTitle,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: AppFontWeights.semibold,
                  color: cs.onSurface,
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Lucide.RefreshCw, size: 18),
              tooltip: l10n.codingAgentWorkbenchRetry,
              onPressed: controller.directoryLoading
                  ? null
                  : () => controller.refreshDirectory(),
            ),
          ],
        ),
      ),
    ];

    if (controller.directoryError != null) {
      children.add(_errorRow(context, onRetry: controller.refreshDirectory));
    } else if (controller.directoryLoading && controller.agents.isEmpty) {
      children.add(
        const Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
        ),
      );
    } else if (controller.agents.isEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            l10n.codingAgentWorkbenchNoAgents,
            style: TextStyle(
              fontSize: 13.5,
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ),
      );
    } else {
      for (final agent in controller.agents) {
        children.add(
          _AgentRow(
            agent: agent,
            selected: agent.id == controller.selectedAgentId,
            onTap: () => _selectAgent(agent.id),
          ),
        );
      }
      if (controller.hasMoreAgents) {
        children.add(
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          ),
        );
      }
    }

    return ListView(
      controller: _directoryScroll,
      padding: EdgeInsets.zero,
      children: children,
    );
  }

  Widget _errorRow(BuildContext context, {required VoidCallback onRetry}) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          Icon(Lucide.CircleAlert, size: 16, color: cs.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l10n.codingAgentWorkbenchLoadFailed,
              style: TextStyle(fontSize: 13.5, color: cs.error),
            ),
          ),
          IosTextButton(
            label: l10n.codingAgentWorkbenchRetry,
            onPressed: onRetry,
          ),
        ],
      ),
    );
  }

  Widget _buildTimeline(
    BuildContext context,
    CodingAgentWorkbenchController controller,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    if (controller.selectedAgentId == null) {
      return Center(
        child: Text(
          l10n.codingAgentWorkbenchSelectAgent,
          style: TextStyle(
            fontSize: 14,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
      );
    }

    if (controller.timelineError != null && controller.rows.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Lucide.CircleAlert, size: 28, color: cs.error),
            const SizedBox(height: 10),
            Text(
              l10n.codingAgentWorkbenchLoadFailed,
              style: TextStyle(fontSize: 14, color: cs.error),
            ),
            const SizedBox(height: 8),
            IosTextButton(
              label: l10n.codingAgentWorkbenchRetry,
              onPressed: () {
                final id = controller.selectedAgentId;
                if (id != null) controller.selectAgent(id);
              },
            ),
          ],
        ),
      );
    }

    if (controller.timelineLoading && controller.rows.isEmpty) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (controller.rows.isEmpty) {
      return Center(
        child: Text(
          l10n.codingAgentWorkbenchTimelineEmpty,
          style: TextStyle(
            fontSize: 14,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
      );
    }

    final rows = controller.rows;
    final streaming = controller.replica?.hasNewerPending ?? false;
    return ListView.builder(
      controller: _timelineScroll,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      itemCount: rows.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          final replica = controller.replica;
          final canLoadOlder =
              replica != null && replica.nextBeforePlan() != null;
          if (!canLoadOlder) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Center(
              child: IosTextButton(
                label: l10n.codingAgentWorkbenchLoadOlder,
                onPressed: controller.timelineLoading
                    ? null
                    : () => controller.loadOlder(),
              ),
            ),
          );
        }
        final entry = rows[index - 1];
        final isTail = index - 1 == rows.length - 1;
        return AgentTimelineRowView(
          key: ValueKey<String>(
            'row-${entry.seqStart}-${entry.seqEnd}-${entry.item.wireType}',
          ),
          entry: entry,
          streaming: isTail && streaming,
        );
      },
    );
  }
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({
    required this.agent,
    required this.selected,
    required this.onTap,
  });

  final AgentSnapshot agent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final title = _title(agent);
    final subtitle = _subtitle(agent);
    return Material(
      color: selected ? cs.primary.withValues(alpha: 0.10) : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Row(
            children: [
              _StatusDot(status: agent.status, known: agent.isKnownStatus),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: selected
                            ? AppFontWeights.semibold
                            : AppFontWeights.regular,
                        color: cs.onSurface,
                      ),
                    ),
                    if (subtitle.isNotEmpty)
                      Text(
                        subtitle,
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
              if (agent.isArchived)
                _chip(context, l10n.codingAgentWorkbenchArchived),
              if (agent.pendingPermissionCount > 0) ...[
                const SizedBox(width: 6),
                _chip(
                  context,
                  l10n.codingAgentWorkbenchPendingPermissions(
                    agent.pendingPermissionCount,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(BuildContext context, String label) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: context.appColors.surfaceFill,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: cs.onSurface.withValues(alpha: 0.7),
        ),
      ),
    );
  }

  String _title(AgentSnapshot agent) {
    final title = agent.title?.trim() ?? '';
    if (title.isNotEmpty) return title;
    final model = agent.model?.trim() ?? '';
    if (model.isNotEmpty) return model;
    return agent.cwd;
  }

  String _subtitle(AgentSnapshot agent) {
    final l10nParts = <String>[agent.provider];
    if (agent.cwd.isNotEmpty && agent.cwd != _title(agent)) {
      l10nParts.add(agent.cwd);
    }
    return l10nParts.join(' · ');
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.status, required this.known});

  final String status;
  final bool known;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final (color, label) = switch (status) {
      'running' => (cs.primary, l10n.codingAgentWorkbenchStatusRunning),
      'idle' => (const Color(0xFF3FA45B), l10n.codingAgentWorkbenchStatusIdle),
      'error' => (cs.error, l10n.codingAgentWorkbenchStatusError),
      'closed' => (
        cs.onSurface.withValues(alpha: 0.4),
        l10n.codingAgentWorkbenchStatusClosed,
      ),
      'initializing' => (
        const Color(0xFFB7791F),
        l10n.codingAgentWorkbenchStatusInitializing,
      ),
      _ => (cs.onSurface.withValues(alpha: 0.4), status),
    };
    return Tooltip(
      message: label,
      child: Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}
