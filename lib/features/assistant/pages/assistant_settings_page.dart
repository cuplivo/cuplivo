import 'package:flutter/material.dart';
import '../../../l10n/app_localizations.dart';
import '../../../icons/lucide_adapter.dart';
import 'package:provider/provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../home/controllers/chat_actions.dart';
import '../../../core/models/assistant.dart';
import '../../../core/models/chat_owner.dart';
import '../../../core/models/group_chat.dart';
import '../../../core/providers/chat_owners_provider.dart';
import '../../../core/providers/group_chat_provider.dart';
import '../../../core/providers/harness_connection_provider.dart';
import '../../../core/providers/coding_agent_host_provider.dart';
import '../../coding_agent/coding_agent_navigation.dart';
import '../../harness/harness_navigation.dart';
import '../../harness/widgets/deepseek_harness_icon.dart';
import '../../home/widgets/assistant_avatar.dart';
import '../../../shared/widgets/action_sheet.dart';
import '../../../shared/widgets/ios_switch.dart';
import '../../group_chat/group_navigation.dart';
import '../../group_chat/widgets/group_member_list.dart';
import '../../harness/widgets/harness_connection_copy.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'assistant_settings_edit_page.dart';
import '../widgets/assistant_copy_dialog.dart';
import '../../../shared/widgets/avatar_image.dart';
import '../widgets/chat_owner_section_header.dart';
import '../../../core/services/haptics.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import 'package:Cuplivo/theme/app_semantic_colors.dart';

/// Settings › 助手与群聊: assistants and groups in one list, in one order.
///
/// The sidebar and this page share [ChatOwnersProvider], so a drag here moves
/// the same row there. They also share one "+": assistants used to be created
/// here and groups in the sidebar, which is why reordering felt arbitrary.
class ChatOwnerSettingsPage extends StatefulWidget {
  const ChatOwnerSettingsPage({super.key});

  @override
  State<ChatOwnerSettingsPage> createState() => _ChatOwnerSettingsPageState();
}

class _ChatOwnerSettingsPageState extends State<ChatOwnerSettingsPage> {
  /// Anchors the "+" menu on desktop. A menu asked for with neither a pointer
  /// position nor a key is not shown at all there, which is what this page's
  /// only create affordance would otherwise be.
  final GlobalKey _createMenuAnchor = GlobalKey();

  /// One lazy re-proof of the harness rows' links per frame at most: the status
  /// dots must appear without opening each harness page.
  bool _harnessProbeScheduled = false;

  /// Same one-per-frame lazy proof for coding-agent host rows.
  bool _codingAgentHostProbeScheduled = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    final assistants = {
      for (final assistant in context.watch<AssistantProvider>().assistants)
        assistant.id: assistant,
    };
    // Harness rows show the live connection answer, the same one their settings
    // page shows. A list without a harness assistant never reads the provider.
    final hasHarness = assistants.values.any((a) => a.isDeepSeekHarness);
    final harnessConnections = hasHarness
        ? context.watch<HarnessConnectionProvider>()
        : null;
    if (hasHarness) _scheduleHarnessProbes();
    // Coding-agent host rows share the same dot language, answered by their
    // own provider; like the harness one it is only read when a host row
    // exists.
    final hasCodingAgentHost = assistants.values.any(
      (a) => a.isCodingAgentHost,
    );
    final codingAgentConnections = hasCodingAgentHost
        ? context.watch<CodingAgentHostProvider>()
        : null;
    if (hasCodingAgentHost) _scheduleCodingAgentHostProbes();
    final groups = {
      for (final group in context.watch<GroupChatProvider>().groups)
        group.id: group,
    };
    final owners = context.watch<ChatOwnersProvider>();
    // One switch, two layouts. The row only changes anything once there is a
    // group to separate from the assistants, so it waits for the first one; the
    // setting itself is kept either way.
    final canSeparate = groups.isNotEmpty;
    final separated =
        canSeparate && context.watch<SettingsProvider>().separateChatOwners;
    // The order provider reconciles with the live sources, so a row whose
    // owner is gone is skipped rather than rendered as a hole.
    final rows = [
      for (final owner in owners.owners)
        if (owner.isGroup
            ? groups.containsKey(owner.id)
            : assistants.containsKey(owner.id))
          owner,
    ];
    // Each section is one kind read through the shared projection, so the two
    // halves cannot disagree with the mixed list about where a row goes.
    final assistantRows = separated
        ? owners.inOwnerOrder(
            assistants.values,
            (assistant) => ChatOwner.assistant(assistant.id).key,
          )
        : const <Assistant>[];
    final groupRows = separated
        ? owners.inOwnerOrder(
            groups.values,
            (group) => ChatOwner.group(group.id).key,
          )
        : const <GroupChat>[];
    final assistantKeys = {
      for (final assistant in assistantRows)
        ChatOwner.assistant(assistant.id).key,
    };
    final groupKeys = {
      for (final group in groupRows) ChatOwner.group(group.id).key,
    };

    Widget cardFor(ChatOwner owner) {
      final group = owner.isGroup ? groups[owner.id] : null;
      return group != null
          ? _GroupCard(group: group, assistants: assistants)
          : _AssistantCard(
              item: assistants[owner.id]!,
              connections: harnessConnections,
              codingAgentConnections: codingAgentConnections,
            );
    }

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: _TactileIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(l10n.settingsPageChatOwners),
        actions: [
          KeyedSubtree(
            key: _createMenuAnchor,
            child: Tooltip(
              message: l10n.settingsPageChatOwnersCreate,
              child: _TactileIconButton(
                icon: Lucide.Plus,
                color: cs.onSurface,
                size: 22,
                onTap: () => _showCreateMenu(context),
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      // One scrollable for the whole page, one reorderable sliver per section.
      // Nested `ReorderableListView`s with `shrinkWrap` would each own the
      // scrollable the drag looks for, and auto-scroll refuses a scrollable
      // whose physics reject user offsets — so a row could never be dragged
      // past the fold.
      body: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 100),
            sliver: SliverMainAxisGroup(
              slivers: [
                if (canSeparate) ...[
                  const SliverToBoxAdapter(child: _SeparateOwnersRow()),
                  const SliverToBoxAdapter(child: SizedBox(height: 6)),
                ],
                if (separated) ...[
                  SliverToBoxAdapter(
                    child: ChatOwnerSectionHeader(
                      title: l10n.chatOwnersSectionAssistants,
                    ),
                  ),
                  _OwnerSliver<Assistant>(
                    items: assistantRows,
                    itemKeyOf: (assistant) =>
                        ChatOwner.assistant(assistant.id).key,
                    itemBuilder: (assistant) => _AssistantCard(
                      item: assistant,
                      connections: harnessConnections,
                      codingAgentConnections: codingAgentConnections,
                    ),
                    onReorder: (oldIndex, newIndex) => owners.reorderWithin(
                      keys: assistantKeys,
                      oldIndex: oldIndex,
                      newIndex: newIndex,
                    ),
                  ),
                  if (groupRows.isNotEmpty) ...[
                    const SliverToBoxAdapter(child: SizedBox(height: 10)),
                    SliverToBoxAdapter(
                      child: ChatOwnerSectionHeader(
                        title: l10n.chatOwnersSectionGroups,
                      ),
                    ),
                    _OwnerSliver<GroupChat>(
                      items: groupRows,
                      itemKeyOf: (group) => ChatOwner.group(group.id).key,
                      itemBuilder: (group) =>
                          _GroupCard(group: group, assistants: assistants),
                      onReorder: (oldIndex, newIndex) => owners.reorderWithin(
                        keys: groupKeys,
                        oldIndex: oldIndex,
                        newIndex: newIndex,
                      ),
                    ),
                  ],
                ] else
                  _OwnerSliver<ChatOwner>(
                    items: rows,
                    itemKeyOf: (owner) => owner.key,
                    itemBuilder: cardFor,
                    onReorder: (oldIndex, newIndex) =>
                        owners.reorder(oldIndex, newIndex),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showCreateMenu(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    await showAdaptiveActionMenu(
      context,
      anchorKey: _createMenuAnchor,
      items: [
        ActionSheetItem(
          icon: Lucide.UserPlus,
          label: l10n.chatOwnerCreateAssistant,
          onTap: () => _createAssistant(context),
        ),
        ActionSheetItem(
          icon: Lucide.Users,
          label: l10n.groupChatCreate,
          onTap: () => _createGroup(context),
        ),
        ActionSheetItem(
          key: const Key('harness-create-item'),
          svgAsset: DeepSeekHarnessIcon.asset,
          label: l10n.assistantHarnessDefaultName,
          onTap: () => _createHarnessAssistant(context),
        ),
        ActionSheetItem(
          key: const Key('coding-agent-create-item'),
          icon: Lucide.Monitor,
          label: l10n.codingAgentHostCreateMenuLabel,
          onTap: () => _createCodingAgentHostAssistant(context),
        ),
      ],
    );
  }

  /// Creates the pointer first and lets its settings page prove a link: there
  /// is nothing to configure before the connection exists.
  Future<void> _createHarnessAssistant(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final assistantProvider = context.read<AssistantProvider>();
    final id = await assistantProvider.addHarnessAssistant(
      name: l10n.assistantHarnessDefaultName,
    );
    if (!context.mounted) return;
    await openHarnessSettings(context, id);
  }

  /// Creates the host pointer first and lets its pairing page prove a
  /// connection: there is nothing to configure before the daemon answers.
  Future<void> _createCodingAgentHostAssistant(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final assistantProvider = context.read<AssistantProvider>();
    final id = await assistantProvider.addCodingAgentHostAssistant(
      name: l10n.codingAgentHostDefaultName,
    );
    if (!context.mounted) return;
    await openCodingAgentPairing(context, id);
  }

  /// One lazy re-proof of the harness rows' links per frame at most: the status
  /// dots must appear without opening each harness page.
  void _scheduleHarnessProbes() {
    if (_harnessProbeScheduled) return;
    _harnessProbeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _harnessProbeScheduled = false;
      if (!mounted) return;
      final harnesses = context.read<AssistantProvider>().assistants.where(
        (assistant) => assistant.isDeepSeekHarness,
      );
      context.read<HarnessConnectionProvider>().ensureChecked(harnesses);
    });
  }

  /// One lazy re-proof of the coding-agent host rows' links per frame at
  /// most, mirroring [_scheduleHarnessProbes].
  void _scheduleCodingAgentHostProbes() {
    if (_codingAgentHostProbeScheduled) return;
    _codingAgentHostProbeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _codingAgentHostProbeScheduled = false;
      if (!mounted) return;
      final hosts = context.read<AssistantProvider>().assistants.where(
        (assistant) => assistant.isCodingAgentHost,
      );
      context.read<CodingAgentHostProvider>().ensureChecked(hosts);
    });
  }

  Future<void> _createAssistant(BuildContext context) async {
    final assistantProvider = context.read<AssistantProvider>();
    final navigator = Navigator.of(context);
    final name = await _showAddAssistantSheet(context);
    if (name == null || !context.mounted) return;
    final id = await assistantProvider.addAssistant(
      name: name.trim(),
      context: context,
    );
    await navigator.push(
      MaterialPageRoute(
        builder: (_) => AssistantSettingsEditPage(assistantId: id),
      ),
    );
  }

  Future<void> _createGroup(BuildContext context) async {
    final group = await showGroupCreate(context);
    if (group == null || !context.mounted) return;
    await showGroupSettings(context, group.id);
  }
}

/// One run of rows that drags as a unit. A mixed list passes the whole-order
/// drag; a section passes [ChatOwnersProvider.reorderWithin] on the keys it
/// shows, so a drag inside it never moves a row the section cannot see.
///
/// A sliver rather than a `ReorderableListView`: the page owns the one
/// scrollable, so a drag near the edge scrolls the page, and the indices
/// handed to [onReorder] stay local to this section.
class _OwnerSliver<T> extends StatelessWidget {
  const _OwnerSliver({
    required this.items,
    required this.itemKeyOf,
    required this.itemBuilder,
    required this.onReorder,
  });

  final List<T> items;
  final String Function(T item) itemKeyOf;
  final Widget Function(T item) itemBuilder;
  final void Function(int oldIndex, int newIndex) onReorder;

  @override
  Widget build(BuildContext context) {
    return SliverReorderableList(
      proxyDecorator: _ownerDragProxy,
      itemCount: items.length,
      onReorderItem: onReorder,
      itemBuilder: (context, index) {
        final item = items[index];
        return KeyedSubtree(
          key: ValueKey(itemKeyOf(item)),
          child: ReorderableDelayedDragStartListener(
            index: index,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: itemBuilder(item),
            ),
          ),
        );
      },
    );
  }
}

/// The switch that decides whether both this page and the sidebar show
/// assistants and group chats as two sections. One value in settings, so the
/// two surfaces can never disagree about the layout.
class _SeparateOwnersRow extends StatelessWidget {
  const _SeparateOwnersRow();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final separated = context.watch<SettingsProvider>().separateChatOwners;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 2, 6, 2),
      decoration: BoxDecoration(
        color: context.appColors.surfaceCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: isDark ? 0.12 : 0.08),
          width: 0.8,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.chatOwnersSeparate,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 15, fontWeight: AppFontWeights.medium),
            ),
          ),
          IosSwitch(
            value: separated,
            semanticLabel: l10n.chatOwnersSeparate,
            onChanged: (value) =>
                context.read<SettingsProvider>().setSeparateChatOwners(value),
          ),
        ],
      ),
    );
  }
}

Widget _ownerDragProxy(Widget child, int index, Animation<double> animation) {
  return AnimatedBuilder(
    animation: animation,
    builder: (context, _) {
      final t = Curves.easeOutBack.transform(animation.value);
      return Transform.scale(
        scale: 0.98 + 0.02 * t,
        child: Material(
          elevation: 0, // remove drag shadow
          shadowColor: Colors.transparent,
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(14),
          child: child,
        ),
      );
    },
  );
}

class _AssistantCard extends StatelessWidget {
  const _AssistantCard({
    required this.item,
    this.connections,
    this.codingAgentConnections,
  });
  final Assistant item;

  /// Live link state, only passed when the list contains harness assistants.
  final HarnessConnectionProvider? connections;

  /// Live host link state, only passed when the list contains a
  /// coding-agent host assistant.
  final CodingAgentHostProvider? codingAgentConnections;

  @override
  Widget build(BuildContext context) {
    final promptPreview = item.systemPromptPreview;
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // Only a configured row can have a page to open; an answer left by a
    // failed edit to an unsaved harness must not read as its status.
    // A coding-agent host row reads its own provider the same way (the
    // latency/unreachable affordances stay harness-only: they carry
    // probe facts a host row does not have).
    final phase = item.isDeepSeekHarness && item.hasHarnessConnection
        ? (connections?.phaseOf(item.id) ?? HarnessConnectionPhase.unknown)
        : HarnessConnectionPhase.unknown;
    final connected =
        phase == HarnessConnectionPhase.connected ||
        (item.isCodingAgentHost &&
            (codingAgentConnections?.isConnected(item.id) ?? false));
    final unreachable = phase == HarnessConnectionPhase.failed;
    final latency = item.isDeepSeekHarness
        ? connections?.latencyOf(item.id)
        : null;

    final baseBg = context.appColors.surfaceCard;
    final content = _TactileCard(
      onTap: () {
        // A remote host pointer has no chat configuration to open; its page
        // is the connection that decides what it renders.
        if (item.isDeepSeekHarness) {
          openHarnessSettings(context, item.id);
          return;
        }
        if (item.isCodingAgentHost) {
          openCodingAgentSettings(context, item.id);
          return;
        }
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => AssistantSettingsEditPage(assistantId: item.id),
          ),
        );
      },
      builder: (pressed, overlay) {
        return Container(
          decoration: BoxDecoration(
            color: Color.alphaBlend(overlay, baseBg),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: Theme.of(context).colorScheme.outlineVariant.withValues(
                alpha: isDark ? 0.12 : 0.08,
              ),
              width: 0.8,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: item.isRemoteAgentHost
                      ? CrossAxisAlignment.center
                      : CrossAxisAlignment.start,
                  children: [
                    _AssistantAvatar(item: item, size: 44),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  item.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: AppFontWeights.emphasis,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            item.isDeepSeekHarness
                                ? (unreachable
                                      ? l10n.assistantHarnessOffline
                                      : l10n.assistantHarnessRemoteSubtitle)
                                : item.isCodingAgentHost
                                ? l10n.codingAgentHostRemoteSubtitle
                                : (promptPreview.isEmpty
                                      ? l10n.assistantSettingsNoPromptPlaceholder
                                      : promptPreview),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color: unreachable
                                  ? cs.error.withValues(alpha: 0.8)
                                  : cs.onSurface.withValues(alpha: 0.7),
                              height: 1.25,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (connected) ...[
                      if (latency != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          l10n.assistantHarnessLatencyMs(
                            latency.inMilliseconds,
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurface.withValues(alpha: 0.45),
                          ),
                        ),
                      ],
                      const SizedBox(width: 8),
                      Container(
                        key: const Key('harness-connected-dot'),
                        width: 9,
                        height: 9,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: context.appColors.success,
                        ),
                      ),
                    ] else if (unreachable) ...[
                      const SizedBox(width: 8),
                      Tooltip(
                        message: harnessConnectionFailureMessage(
                          l10n,
                          connections?.failureOf(item.id),
                        ),
                        child: Container(
                          key: const Key('harness-unreachable-dot'),
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: cs.error,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    return Slidable(
      key: ValueKey('slidable-assistant-${item.id}'),
      endActionPane: ActionPane(
        motion: const StretchMotion(),
        extentRatio: item.isRemoteAgentHost ? 0.3 : 0.6,
        children: [
          // A remote host pointer cannot be duplicated into a second chat
          // assistant, so pointer rows only offer delete.
          if (!item.isRemoteAgentHost)
            CustomSlidableAction(
              autoClose: true,
              backgroundColor: Colors.transparent,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              onPressed: (_) async {
                await copyAssistantWithScope(context, item.id);
              },
              child: Container(
                width: double.infinity,
                height: double.infinity,
                decoration: BoxDecoration(
                  color: isDark
                      ? cs.primary.withValues(alpha: 0.16)
                      : cs.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: SizedBox.expand(
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Lucide.Copy, color: cs.primary, size: 18),
                          const SizedBox(width: 6),
                          Text(
                            l10n.assistantSettingsCopyButton,
                            style: TextStyle(
                              color: cs.primary,
                              fontWeight: AppFontWeights.emphasis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          CustomSlidableAction(
            autoClose: true,
            backgroundColor: Colors.transparent,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            onPressed: (_) async {
              final assistantProvider = context.read<AssistantProvider>();
              // Same rule as the provider: only a local assistant is protected
              // as the last chat owner; a pointer delete is always allowed.
              if (!item.isRemoteAgentHost &&
                  assistantProvider.chatAssistants.length <= 1) {
                showAppSnackBar(
                  context,
                  message: l10n.assistantSettingsAtLeastOneAssistantRequired,
                  type: NotificationType.warning,
                );
                return;
              }
              final ok = await _confirmDelete(context, l10n);
              if (!context.mounted || ok != true) return;
              await ChatActions.cancelActiveGenerationsForAssistant(item.id);
              if (!context.mounted) return;
              final success = await assistantProvider.deleteAssistant(item.id);
              if (!context.mounted) return;
              if (success != true) {
                showAppSnackBar(
                  context,
                  message: l10n.assistantSettingsAtLeastOneAssistantRequired,
                  type: NotificationType.warning,
                );
              }
            },
            child: Container(
              width: double.infinity,
              height: double.infinity,
              decoration: BoxDecoration(
                color: isDark
                    ? cs.error.withValues(alpha: 0.22)
                    : cs.error.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: cs.error.withValues(alpha: 0.35)),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: SizedBox.expand(
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Lucide.Trash2, color: cs.error, size: 18),
                        const SizedBox(width: 6),
                        Text(
                          l10n.assistantSettingsDeleteButton,
                          style: TextStyle(
                            color: cs.error,
                            fontWeight: AppFontWeights.emphasis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      child: content,
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.group, required this.assistants});

  final GroupChat group;
  final Map<String, Assistant> assistants;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseBg = context.appColors.surfaceCard;
    final separator = Localizations.localeOf(context).languageCode == 'zh'
        ? '、'
        : ', ';
    final names = [
      for (final id in group.memberIds)
        (assistants[id]?.name ?? '').trim().isEmpty
            ? id
            : assistants[id]!.name.trim(),
    ];

    return _TactileCard(
      onTap: () => showGroupSettings(context, group.id),
      builder: (pressed, overlay) {
        return Container(
          decoration: BoxDecoration(
            color: Color.alphaBlend(overlay, baseBg),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: cs.outlineVariant.withValues(alpha: isDark ? 0.12 : 0.08),
              width: 0.8,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                GroupAvatar(group: group, size: 44),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        group.name.isEmpty ? l10n.groupChatTitle : group.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: AppFontWeights.emphasis,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        names.join(separator),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: cs.onSurface.withValues(alpha: 0.7),
                          height: 1.25,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

// --- iOS-style tactile helpers ---
class _TactileIconButton extends StatefulWidget {
  const _TactileIconButton({
    required this.icon,
    required this.color,
    required this.onTap,
    this.size = 22,
  });
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final double size;
  @override
  State<_TactileIconButton> createState() => _TactileIconButtonState();
}

class _TactileIconButtonState extends State<_TactileIconButton> {
  bool _pressed = false;
  @override
  Widget build(BuildContext context) {
    final base = widget.color;
    final pressColor = base.withValues(alpha: 0.7);
    final icon = Icon(
      widget.icon,
      size: widget.size,
      color: _pressed ? pressColor : base,
    );
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: () {
          Haptics.light();
          widget.onTap();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: icon,
        ),
      ),
    );
  }
}

class _TactileCard extends StatefulWidget {
  const _TactileCard({required this.builder, this.onTap});
  final Widget Function(bool pressed, Color overlay) builder;
  final VoidCallback? onTap;
  @override
  State<_TactileCard> createState() => _TactileCardState();
}

class _TactileCardState extends State<_TactileCard> {
  bool _pressed = false;
  void _set(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final overlay = _pressed
        ? (Theme.of(
            context,
          ).colorScheme.onSurface.withValues(alpha: isDark ? 0.06 : 0.04))
        : Colors.transparent;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: widget.onTap == null ? null : (_) => _set(true),
      onTapUp: widget.onTap == null ? null : (_) => _set(false),
      onTapCancel: widget.onTap == null ? null : () => _set(false),
      onTap: widget.onTap == null
          ? null
          : () {
              if (context.read<SettingsProvider>().hapticsOnCardTap) {
                Haptics.soft();
              }
              widget.onTap!.call();
            },
      child: AnimatedScale(
        scale: _pressed ? 0.98 : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          child: widget.builder(_pressed, overlay),
        ),
      ),
    );
  }
}

Future<String?> _showAddAssistantSheet(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  final controller = TextEditingController();
  String? result;
  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: context.overlaySurface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
      return SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 12,
            bottom: bottomInset + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: cs.onSurface.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Center(
                child: Text(
                  l10n.assistantSettingsAddSheetTitle,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: AppFontWeights.semibold,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: l10n.assistantSettingsAddSheetHint,
                  filled: true,
                  fillColor: context.appColors.surfaceFill,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(
                      color: cs.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(
                      color: cs.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(
                      color: cs.primary.withValues(alpha: 0.5),
                    ),
                  ),
                ),
                onSubmitted: (_) =>
                    Navigator.of(ctx).pop(controller.text.trim()),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: _IosOutlineButton(
                      label: l10n.assistantSettingsAddSheetCancel,
                      onTap: () => Navigator.of(ctx).pop(),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _IosFilledButton(
                      label: l10n.assistantSettingsAddSheetSave,
                      onTap: () =>
                          Navigator.of(ctx).pop(controller.text.trim()),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  ).then((val) => result = val as String?);
  final trimmed = (result ?? '').trim();
  if (trimmed.isEmpty) return null;
  return trimmed;
}

Future<bool?> _confirmDelete(
  BuildContext context,
  AppLocalizations l10n,
) async {
  return showDialog<bool>(
    context: context,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return AlertDialog(
        title: Text(l10n.assistantSettingsDeleteDialogTitle),
        content: Text(l10n.assistantSettingsDeleteDialogContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.assistantSettingsDeleteDialogCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              l10n.assistantSettingsDeleteDialogConfirm,
              style: TextStyle(color: cs.error),
            ),
          ),
        ],
      );
    },
  );
}

class _AssistantAvatar extends StatelessWidget {
  const _AssistantAvatar({required this.item, this.size = 40});
  final Assistant item;
  final double size;

  @override
  Widget build(BuildContext context) {
    // The whale mark is a product identity, not an avatar choice: share the
    // one implementation with the sidebar and the app bar.
    if (item.isDeepSeekHarness) {
      return AssistantAvatar(assistant: item, size: size);
    }
    final cs = Theme.of(context).colorScheme;
    final av = (item.avatar ?? '').trim();
    if (av.isNotEmpty) {
      if (av.startsWith('http') ||
          (!kIsWeb && (av.startsWith('/') || av.contains(':')))) {
        return AvatarImage(
          source: av,
          isNetwork: av.startsWith('http'),
          size: size,
          fallback: _initial(cs),
        );
      } else {
        return _emoji(cs, av);
      }
    }
    return _initial(cs);
  }

  Widget _initial(ColorScheme cs) {
    final letter = item.name.isNotEmpty ? item.name.characters.first : '?';
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.15),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text(
        letter,
        style: TextStyle(
          color: cs.primary,
          fontWeight: AppFontWeights.emphasis,
          fontSize: size * 0.42,
        ),
      ),
    );
  }

  Widget _emoji(ColorScheme cs, String emoji) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.15),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text(
        emoji.characters.take(1).toString(),
        style: TextStyle(fontSize: size * 0.5),
      ),
    );
  }
}

class _IosOutlineButton extends StatefulWidget {
  const _IosOutlineButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;
  @override
  State<_IosOutlineButton> createState() => _IosOutlineButtonState();
}

class _IosOutlineButtonState extends State<_IosOutlineButton> {
  bool _pressed = false;
  void _set(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _set(true),
      onTapUp: (_) =>
          Future.delayed(const Duration(milliseconds: 80), () => _set(false)),
      onTapCancel: () => _set(false),
      onTap: () {
        Haptics.soft();
        widget.onTap();
      },
      child: AnimatedScale(
        scale: _pressed ? 0.97 : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: cs.primary.withValues(alpha: 0.5)),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              color: cs.primary,
              fontWeight: AppFontWeights.semibold,
            ),
          ),
        ),
      ),
    );
  }
}

class _IosFilledButton extends StatefulWidget {
  const _IosFilledButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;
  @override
  State<_IosFilledButton> createState() => _IosFilledButtonState();
}

class _IosFilledButtonState extends State<_IosFilledButton> {
  bool _pressed = false;
  void _set(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _set(true),
      onTapUp: (_) =>
          Future.delayed(const Duration(milliseconds: 80), () => _set(false)),
      onTapCancel: () => _set(false),
      onTap: () {
        Haptics.soft();
        widget.onTap();
      },
      child: AnimatedScale(
        scale: _pressed ? 0.97 : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: cs.primary,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              color: cs.onPrimary,
              fontWeight: AppFontWeights.semibold,
            ),
          ),
        ),
      ),
    );
  }
}
