part of '../desktop_settings_page.dart';

// ===== Assistants (Desktop right content) =====

class _DesktopAssistantsBody extends StatelessWidget {
  const _DesktopAssistantsBody({super.key});
  @override
  Widget build(BuildContext context) {
    final assistants = {
      for (final assistant in context.watch<AssistantProvider>().assistants)
        assistant.id: assistant,
    };
    // Harness rows show the live connection answer. A pane without a harness
    // assistant never reads the provider (and can be pumped without it).
    final hasHarness = assistants.values.any((a) => a.isDeepSeekHarness);
    final harnessConnections = hasHarness
        ? context.watch<HarnessConnectionProvider>()
        : null;
    if (hasHarness) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        final harnesses = context.read<AssistantProvider>().assistants.where(
          (assistant) => assistant.isDeepSeekHarness,
        );
        context.read<HarnessConnectionProvider>().ensureChecked(harnesses);
      });
    }
    // Coding-agent host rows share the same dot language, answered by their
    // own provider; read only when a host row exists.
    final hasCodingAgentHost = assistants.values.any(
      (a) => a.isCodingAgentHost,
    );
    final codingAgentConnections = hasCodingAgentHost
        ? context.watch<CodingAgentHostProvider>()
        : null;
    if (hasCodingAgentHost) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        final hosts = context.read<AssistantProvider>().assistants.where(
          (assistant) => assistant.isCodingAgentHost,
        );
        context.read<CodingAgentHostProvider>().ensureChecked(hosts);
      });
    }
    final groups = {
      for (final group in context.watch<GroupChatProvider>().groups)
        group.id: group,
    };
    final owners = context.watch<ChatOwnersProvider>();
    // One row per owner, in the same order the sidebar drags.
    final rows = [
      for (final owner in owners.owners)
        if (owner.isGroup
            ? groups.containsKey(owner.id)
            : assistants.containsKey(owner.id))
          owner,
    ];
    // The switch the mobile page carries, drawn here too: the two surfaces edit
    // one value, so they cannot disagree about the layout. The row waits for the
    // first group, because before that there is nothing to separate.
    final canSeparate = groups.isNotEmpty;
    final separated =
        canSeparate && context.watch<SettingsProvider>().separateChatOwners;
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
      if (group != null) {
        return _DesktopGroupCard(group: group, assistants: assistants);
      }
      final item = assistants[owner.id]!;
      return _DesktopAssistantCard(
        item: item,
        connections: harnessConnections,
        codingAgentConnections: codingAgentConnections,
        onTap: item.isDeepSeekHarness
            ? () => openHarnessSettings(context, owner.id)
            : item.isCodingAgentHost
            ? () => openCodingAgentSettings(context, owner.id)
            : () => showAssistantDesktopDialog(context, assistantId: owner.id),
      );
    }

    final cs = Theme.of(context).colorScheme;
    return Container(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            children: [
              SizedBox(
                height: 36,
                child: Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          AppLocalizations.of(context)!.settingsPageChatOwners,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: AppFontWeights.regular,
                            color: cs.onSurface.withValues(alpha: 0.9),
                          ),
                        ),
                      ),
                    ),
                    _AddOwnerButton(),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Theme.of(context).cardColor.withValues(alpha: 0.0),
                  ),
                  // One scrollable for the pane, one reorderable sliver per
                  // section — see the mobile page: nested reorderables each own
                  // the scrollable the drag looks for, and auto-scroll refuses
                  // one whose physics reject user offsets.
                  child: CustomScrollView(
                    slivers: [
                      SliverMainAxisGroup(
                        slivers: [
                          if (canSeparate) ...[
                            const SliverToBoxAdapter(
                              child: _DesktopSeparateOwnersRow(),
                            ),
                            const SliverToBoxAdapter(
                              child: SizedBox(height: 12),
                            ),
                          ],
                          if (separated) ...[
                            SliverToBoxAdapter(
                              child: ChatOwnerSectionHeader(
                                title: AppLocalizations.of(
                                  context,
                                )!.chatOwnersSectionAssistants,
                              ),
                            ),
                            _ownerSliver<Assistant>(
                              assistantRows,
                              keyPrefix: 'desktop-assistant',
                              itemKeyOf: (assistant) =>
                                  ChatOwner.assistant(assistant.id).key,
                              itemBuilder: (assistant) => _DesktopAssistantCard(
                                item: assistant,
                                connections: harnessConnections,
                                codingAgentConnections: codingAgentConnections,
                                onTap: assistant.isDeepSeekHarness
                                    ? () => openHarnessSettings(
                                        context,
                                        assistant.id,
                                      )
                                    : assistant.isCodingAgentHost
                                    ? () => openCodingAgentSettings(
                                        context,
                                        assistant.id,
                                      )
                                    : () => showAssistantDesktopDialog(
                                        context,
                                        assistantId: assistant.id,
                                      ),
                              ),
                              onReorder: (oldIndex, newIndex) =>
                                  owners.reorderWithin(
                                    keys: assistantKeys,
                                    oldIndex: oldIndex,
                                    newIndex: newIndex,
                                  ),
                            ),
                            if (groupRows.isNotEmpty) ...[
                              const SliverToBoxAdapter(
                                child: SizedBox(height: 12),
                              ),
                              SliverToBoxAdapter(
                                child: ChatOwnerSectionHeader(
                                  title: AppLocalizations.of(
                                    context,
                                  )!.chatOwnersSectionGroups,
                                ),
                              ),
                              _ownerSliver<GroupChat>(
                                groupRows,
                                keyPrefix: 'desktop-group',
                                itemKeyOf: (group) =>
                                    ChatOwner.group(group.id).key,
                                itemBuilder: (group) => _DesktopGroupCard(
                                  group: group,
                                  assistants: assistants,
                                ),
                                onReorder: (oldIndex, newIndex) =>
                                    owners.reorderWithin(
                                      keys: groupKeys,
                                      oldIndex: oldIndex,
                                      newIndex: newIndex,
                                    ),
                              ),
                            ],
                          ] else
                            _ownerSliver<ChatOwner>(
                              rows,
                              keyPrefix: 'desktop-owner',
                              itemKeyOf: (owner) => owner.key,
                              itemBuilder: cardFor,
                              onReorder: (oldIndex, newIndex) =>
                                  owners.reorder(oldIndex, newIndex),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// One run of rows that drags as a unit. A mixed list passes the whole-order
  /// drag; a section passes [ChatOwnersProvider.reorderWithin] on the keys it
  /// shows, so a drag inside it never moves a row the section cannot see.
  ///
  /// A sliver rather than a `ReorderableListView`, so the pane keeps the one
  /// scrollable a drag can auto-scroll, and the indices handed to [onReorder]
  /// stay local to this section.
  Widget _ownerSliver<T>(
    List<T> items, {
    required String keyPrefix,
    required String Function(T item) itemKeyOf,
    required Widget Function(T item) itemBuilder,
    required void Function(int oldIndex, int newIndex) onReorder,
  }) {
    return SliverReorderableList(
      proxyDecorator: _desktopOwnerDragProxy,
      itemCount: items.length,
      onReorderItem: onReorder,
      itemBuilder: (context, index) {
        final item = items[index];
        return KeyedSubtree(
          key: ValueKey('$keyPrefix-${itemKeyOf(item)}'),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: ReorderableDragStartListener(
              index: index,
              child: itemBuilder(item),
            ),
          ),
        );
      },
    );
  }
}

Widget _desktopOwnerDragProxy(
  Widget child,
  int index,
  Animation<double> animation,
) {
  return AnimatedBuilder(
    animation: animation,
    builder: (context, _) {
      final t = Curves.easeOutCubic.transform(animation.value);
      return Transform.scale(
        scale: 0.98 + 0.02 * t,
        child: Material(
          elevation: 0,
          shadowColor: Colors.transparent,
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(18),
          child: child,
        ),
      );
    },
  );
}

/// The desktop half of the one switch: same setting, same words.
class _DesktopSeparateOwnersRow extends StatelessWidget {
  const _DesktopSeparateOwnersRow();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final separated = context.watch<SettingsProvider>().separateChatOwners;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      decoration: BoxDecoration(
        color: context.appColors.surfaceCard,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: isDark ? 0.12 : 0.08),
          width: 1.0,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.chatOwnersSeparate,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurface,
              ),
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

class _AddOwnerButton extends StatefulWidget {
  @override
  State<_AddOwnerButton> createState() => _AddOwnerButtonState();
}

class _AddOwnerButtonState extends State<_AddOwnerButton> {
  final _key = GlobalKey();
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = _hover
        ? (cs.onSurface.withValues(alpha: isDark ? 0.06 : 0.05))
        : Colors.transparent;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        key: _key,
        onTap: () async {
          final l10n = AppLocalizations.of(context)!;
          await showAdaptiveActionMenu(
            context,
            anchorKey: _key,
            items: [
              ActionSheetItem(
                icon: lucide.Lucide.UserPlus,
                label: l10n.chatOwnerCreateAssistant,
                onTap: () => _createAssistant(context),
              ),
              ActionSheetItem(
                icon: lucide.Lucide.Users,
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
                icon: lucide.Lucide.Monitor,
                label: l10n.codingAgentHostCreateMenuLabel,
                onTap: () => _createCodingAgentHostAssistant(context),
              ),
            ],
          );
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(lucide.Lucide.Plus, size: 16, color: cs.primary),
        ),
      ),
    );
  }

  Future<void> _createAssistant(BuildContext context) async {
    final assistantProvider = context.read<AssistantProvider>();
    final name = await _showAddAssistantDesktopDialog(context);
    if (name == null || name.trim().isEmpty) return;
    if (!context.mounted) return;
    await assistantProvider.addAssistant(name: name.trim(), context: context);
  }

  Future<void> _createGroup(BuildContext context) async {
    final group = await showGroupCreate(context);
    if (group == null || !context.mounted) return;
    await showGroupSettings(context, group.id);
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
}

Future<String?> _showAddAssistantDesktopDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  final cs = Theme.of(context).colorScheme;
  final controller = TextEditingController();
  String? result;
  await showDialog<String>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      return Dialog(
        backgroundColor: context.overlaySurface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 44,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.assistantSettingsAddSheetTitle,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: AppFontWeights.emphasis,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: MaterialLocalizations.of(
                          ctx,
                        ).closeButtonTooltip,
                        icon: const Icon(lucide.Lucide.X, size: 18),
                        color: cs.onSurface,
                        onPressed: () => Navigator.of(ctx).maybePop(),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: controller,
                      autofocus: true,
                      decoration: InputDecoration(
                        hintText: l10n.assistantSettingsAddSheetHint,
                        filled: true,
                        fillColor: ctx.appColors.surfaceFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: cs.outlineVariant.withValues(alpha: 0.2),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: cs.primary.withValues(alpha: 0.4),
                          ),
                        ),
                      ),
                      onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        _DeskIosButton(
                          label: l10n.assistantSettingsAddSheetCancel,
                          filled: false,
                          dense: true,
                          onTap: () => Navigator.of(ctx).pop(),
                        ),
                        const SizedBox(width: 8),
                        _DeskIosButton(
                          label: l10n.assistantSettingsAddSheetSave,
                          filled: true,
                          dense: true,
                          onTap: () =>
                              Navigator.of(ctx).pop(controller.text.trim()),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  ).then((v) => result = v);
  final s = (result ?? '').trim();
  if (s.isEmpty) return null;
  return s;
}

class _DeleteAssistantIcon extends StatefulWidget {
  const _DeleteAssistantIcon({required this.onConfirm});
  final Future<void> Function() onConfirm;
  @override
  State<_DeleteAssistantIcon> createState() => _DeleteAssistantIconState();
}

class _DeleteAssistantIconState extends State<_DeleteAssistantIcon> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = _hover
        ? (isDark
              ? cs.error.withValues(alpha: 0.18)
              : cs.error.withValues(alpha: 0.14))
        : Colors.transparent;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => widget.onConfirm(),
        child: Container(
          margin: const EdgeInsets.only(left: 8),
          width: 28,
          height: 28,
          decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
          alignment: Alignment.center,
          child: Icon(lucide.Lucide.Trash2, size: 15, color: cs.error),
        ),
      ),
    );
  }
}

class _CopyAssistantIcon extends StatefulWidget {
  const _CopyAssistantIcon({required this.onCopy});
  final Future<void> Function() onCopy;
  @override
  State<_CopyAssistantIcon> createState() => _CopyAssistantIconState();
}

class _CopyAssistantIconState extends State<_CopyAssistantIcon> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = _hover
        ? (isDark
              ? cs.primary.withValues(alpha: 0.16)
              : cs.primary.withValues(alpha: 0.12))
        : Colors.transparent;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => widget.onCopy(),
        child: Container(
          margin: const EdgeInsets.only(left: 8),
          width: 28,
          height: 28,
          decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
          alignment: Alignment.center,
          child: Icon(lucide.Lucide.Copy, size: 15, color: cs.primary),
        ),
      ),
    );
  }
}

Future<bool?> _confirmDeleteDesktop(BuildContext context) async {
  final l10n = AppLocalizations.of(context)!;
  final cs = Theme.of(context).colorScheme;
  return showGeneralDialog<bool>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'assistant-delete',
    barrierColor: cs.scrim.withValues(alpha: 0.15),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (ctx, _, __) {
      final dialog = Material(
        color: Colors.transparent,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: ctx.overlaySurface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(
                    color: Theme.of(ctx).brightness == Brightness.dark
                        ? cs.onSurface.withValues(alpha: 0.08)
                        : cs.outlineVariant.withValues(alpha: 0.25),
                  ),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: 44,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              l10n.assistantSettingsDeleteDialogTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: AppFontWeights.emphasis,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: MaterialLocalizations.of(
                              ctx,
                            ).closeButtonTooltip,
                            icon: const Icon(lucide.Lucide.X, size: 18),
                            color: cs.onSurface,
                            onPressed: () => Navigator.of(ctx).maybePop(false),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Divider(
                    height: 1,
                    thickness: 0.5,
                    color: cs.outlineVariant.withValues(alpha: 0.12),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          l10n.assistantSettingsDeleteDialogContent,
                          style: TextStyle(
                            color: cs.onSurface.withValues(alpha: 0.9),
                            fontSize: 13.5,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            _DeskIosButton(
                              label: l10n.assistantSettingsDeleteDialogCancel,
                              filled: false,
                              dense: true,
                              onTap: () => Navigator.of(ctx).pop(false),
                            ),
                            const SizedBox(width: 8),
                            _DeskIosButton(
                              label: l10n.assistantSettingsDeleteDialogConfirm,
                              filled: true,
                              danger: true,
                              dense: true,
                              onTap: () => Navigator.of(ctx).pop(true),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      return dialog;
    },
    transitionBuilder: (ctx, anim, _, child) {
      final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.98, end: 1.0).animate(curved),
          child: child,
        ),
      );
    },
  );
}

class _DeskIosButton extends StatefulWidget {
  const _DeskIosButton({
    required this.label,
    required this.onTap,
    this.filled = false,
    this.danger = false,
    this.dense = false,
  });
  final String label;
  final VoidCallback onTap;
  final bool filled;
  final bool danger;
  final bool dense;
  @override
  State<_DeskIosButton> createState() => _DeskIosButtonState();
}

class _DeskIosButtonState extends State<_DeskIosButton> {
  bool _pressed = false;
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseColor = widget.danger ? cs.error : cs.primary;
    final textColor = widget.filled
        ? (widget.danger ? cs.onError : cs.onPrimary)
        : baseColor;
    final baseBg = widget.filled
        ? baseColor
        : (isDark ? cs.onSurface.withValues(alpha: 0.10) : Colors.transparent);
    final hoverBg = widget.filled
        ? baseColor.withValues(alpha: 0.92)
        : (cs.onSurface.withValues(alpha: isDark ? 0.08 : 0.04));
    final bg = _hover ? hoverBg : baseBg;
    final borderColor = widget.filled
        ? Colors.transparent
        : baseColor.withValues(alpha: isDark ? 0.6 : 0.5);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed ? 0.97 : 1.0,
          duration: const Duration(milliseconds: 110),
          curve: Curves.easeOutCubic,
          child: Container(
            padding: EdgeInsets.symmetric(
              vertical: widget.dense ? 8 : 12,
              horizontal: 12,
            ),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: borderColor),
            ),
            child: Text(
              widget.label,
              style: TextStyle(
                color: textColor,
                fontWeight: AppFontWeights.semibold,
                fontSize: widget.dense ? 13 : 14,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopGroupCard extends StatefulWidget {
  const _DesktopGroupCard({required this.group, required this.assistants});
  final GroupChat group;
  final Map<String, Assistant> assistants;
  @override
  State<_DesktopGroupCard> createState() => _DesktopGroupCardState();
}

class _DesktopGroupCardState extends State<_DesktopGroupCard> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseBg = context.appColors.surfaceCard;
    final borderColor = _hover
        ? cs.primary.withValues(alpha: isDark ? 0.35 : 0.45)
        : cs.outlineVariant.withValues(alpha: isDark ? 0.12 : 0.08);
    final separator = Localizations.localeOf(context).languageCode == 'zh'
        ? '、'
        : ', ';
    final names = [
      for (final id in widget.group.memberIds)
        (widget.assistants[id]?.name ?? '').trim().isEmpty
            ? id
            : widget.assistants[id]!.name.trim(),
    ];
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: _CardPress(
        onTap: () => showGroupSettings(context, widget.group.id),
        pressedScale: 1.0,
        builder: (pressed, overlay) => Container(
          decoration: BoxDecoration(
            color: Color.alphaBlend(overlay, baseBg),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: borderColor, width: 1.0),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                GroupAvatar(group: widget.group, size: 48),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.group.name.isEmpty
                            ? l10n.groupChatTitle
                            : widget.group.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: AppFontWeights.emphasis,
                        ),
                      ),
                      const SizedBox(height: 6),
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
        ),
      ),
    );
  }
}

class _DesktopAssistantCard extends StatefulWidget {
  const _DesktopAssistantCard({
    required this.item,
    required this.onTap,
    this.connections,
    this.codingAgentConnections,
  });
  final Assistant item;
  final VoidCallback onTap;

  /// Live link state, only passed when the pane contains harness assistants.
  final HarnessConnectionProvider? connections;

  /// Live host link state, only passed when the pane contains a
  /// coding-agent host assistant.
  final CodingAgentHostProvider? codingAgentConnections;
  @override
  State<_DesktopAssistantCard> createState() => _DesktopAssistantCardState();
}

class _DesktopAssistantCardState extends State<_DesktopAssistantCard> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) {
    final promptPreview = widget.item.systemPromptPreview;
    final l10n = AppLocalizations.of(context)!;
    final item = widget.item;
    // Only a configured row can have a page to open; an answer left by a
    // failed edit to an unsaved harness must not read as its status.
    // A coding-agent host row reads its own provider the same way (the
    // latency/unreachable affordances stay harness-only: they carry
    // probe facts a host row does not have).
    final phase = item.isDeepSeekHarness && item.hasHarnessConnection
        ? (widget.connections?.phaseOf(item.id) ??
              HarnessConnectionPhase.unknown)
        : HarnessConnectionPhase.unknown;
    final connected =
        phase == HarnessConnectionPhase.connected ||
        (item.isCodingAgentHost &&
            (widget.codingAgentConnections?.isConnected(item.id) ?? false));
    final unreachable = phase == HarnessConnectionPhase.failed;
    final latency = item.isDeepSeekHarness
        ? widget.connections?.latencyOf(item.id)
        : null;

    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseBg = context.appColors.surfaceCard;
    final borderColor = _hover
        ? cs.primary.withValues(alpha: isDark ? 0.35 : 0.45)
        : cs.outlineVariant.withValues(alpha: isDark ? 0.12 : 0.08);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: _CardPress(
        onTap: widget.onTap,
        pressedScale: 1.0,
        builder: (pressed, overlay) => Container(
          decoration: BoxDecoration(
            color: Color.alphaBlend(overlay, baseBg),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: borderColor, width: 1.0),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _AssistantAvatarDesktop(item: item, size: 48),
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
                          // A remote host pointer is not duplicated into a
                          // second chat assistant, so pointer rows offer no copy.
                          if (!item.isRemoteAgentHost)
                            _CopyAssistantIcon(
                              onCopy: () async {
                                await copyAssistantWithScope(context, item.id);
                              },
                            ),
                          _DeleteAssistantIcon(
                            onConfirm: () async {
                              final assistantProvider = context
                                  .read<AssistantProvider>();
                              // Only a local assistant is protected as the last
                              // chat owner; a pointer delete is always allowed.
                              if (!item.isRemoteAgentHost &&
                                  assistantProvider.chatAssistants.length <=
                                      1) {
                                showAppSnackBar(
                                  context,
                                  message: l10n
                                      .assistantSettingsAtLeastOneAssistantRequired,
                                  type: NotificationType.warning,
                                );
                                return;
                              }
                              final ok = await _confirmDeleteDesktop(context);
                              if (ok == true) {
                                if (!context.mounted) return;
                                await ChatActions.cancelActiveGenerationsForAssistant(
                                  item.id,
                                );
                                if (!context.mounted) return;
                                final success = await assistantProvider
                                    .deleteAssistant(item.id);
                                if (!context.mounted) return;
                                if (success != true) {
                                  showAppSnackBar(
                                    context,
                                    message: l10n
                                        .assistantSettingsAtLeastOneAssistantRequired,
                                    type: NotificationType.warning,
                                  );
                                }
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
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
                    const SizedBox(width: 8),
                    Text(
                      l10n.assistantHarnessLatencyMs(latency.inMilliseconds),
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurface.withValues(alpha: 0.45),
                      ),
                    ),
                  ],
                  const SizedBox(width: 10),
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
                  const SizedBox(width: 10),
                  Tooltip(
                    message: harnessConnectionFailureMessage(
                      l10n,
                      widget.connections?.failureOf(item.id),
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
          ),
        ),
      ),
    );
  }
}

class _AssistantAvatarDesktop extends StatelessWidget {
  const _AssistantAvatarDesktop({required this.item, this.size = 40});
  final Assistant item;
  final double size;
  @override
  Widget build(BuildContext context) {
    // The whale mark is product identity: one implementation for every surface.
    if (item.isDeepSeekHarness) {
      return AssistantAvatar(assistant: item, size: size);
    }
    final cs = Theme.of(context).colorScheme;
    final av = (item.avatar ?? '').trim();
    if (av.isNotEmpty) {
      if (av.startsWith('http') || (av.startsWith('/') || av.contains(':'))) {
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
