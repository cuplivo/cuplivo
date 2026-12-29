part of 'assistant_settings_edit_page.dart';

class _LocalToolsTab extends StatelessWidget {
  const _LocalToolsTab({required this.assistantId});
  final String assistantId;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final ap = context.watch<AssistantProvider>();
    final assistant = ap.getById(assistantId)!;
    final imageEnabled = assistant.localToolIds.contains(
      LocalToolNames.generateImage,
    );
    final imageModel = resolveDefaultImageModel(
      context.watch<SettingsProvider>(),
    );
    final timeEnabled = assistant.localToolIds.contains(
      LocalToolNames.timeInfo,
    );
    final clipboardEnabled = assistant.localToolIds.contains(
      LocalToolNames.clipboard,
    );
    final textToSpeechEnabled = assistant.localToolIds.contains(
      LocalToolNames.textToSpeech,
    );
    final askUserEnabled = assistant.localToolIds.contains(
      LocalToolNames.askUser,
    );
    final calculateEnabled = assistant.localToolIds.contains(
      LocalToolNames.calculate,
    );
    final screenTimeEnabled = assistant.localToolIds.contains(
      LocalToolNames.screenTime,
    );
    final locationEnabled = assistant.localToolIds.contains(
      LocalToolNames.currentLocation,
    );
    final weatherEnabled = assistant.localToolIds.contains(
      LocalToolNames.weather,
    );
    final healthEnabled = assistant.localToolIds.contains(
      LocalToolNames.healthSummary,
    );
    final remindersQueryEnabled = assistant.localToolIds.contains(
      LocalToolNames.remindersQuery,
    );
    final remindersCreateEnabled = assistant.localToolIds.contains(
      LocalToolNames.remindersCreate,
    );
    final remindersCompleteEnabled = assistant.localToolIds.contains(
      LocalToolNames.remindersComplete,
    );
    final pluginCreatorEnabled = assistant.localToolIds.contains(
      LocalToolNames.pluginCreator,
    );
    final pluginProvider = context.watch<PluginProvider?>();
    final pluginTools = pluginsWithTools(pluginProvider);

    Future<void> toggleTool(String toolId, bool value) {
      return setLocalToolEnabled(
        context,
        assistant: assistant,
        toolId: toolId,
        value: value,
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      children: [
        SectionCard(
          children: [
            _LocalToolRow(
              icon: Lucide.Palette,
              title: l10n.creationLocalToolTitle,
              subtitle: l10n.creationLocalToolHelp,
              warning: imageModel == null
                  ? l10n.creationLocalToolNeedsModel
                  : null,
              enabled: imageEnabled && imageModel != null,
              onOpenSettings: () => showImageToolSettings(context, assistantId),
              settingsLabel: imageModel == null
                  ? l10n.creationSelectDefaultImage
                  : l10n.creationParameters,
              onChanged: (value) =>
                  toggleTool(LocalToolNames.generateImage, value),
            ),
            _iosDivider(context),
            if (LocalToolsService.isAvailableOnThisPlatform(
              LocalToolNames.browser,
            )) ...[
              _LocalToolRow(
                icon: Lucide.Globe,
                title: l10n.browserToolTitle,
                subtitle: l10n.browserToolSubtitle,
                enabled: assistant.localToolIds.contains(
                  LocalToolNames.browser,
                ),
                onChanged: (value) => toggleTool(LocalToolNames.browser, value),
              ),
              _iosDivider(context),
            ],
            _LocalToolRow(
              icon: Lucide.clock,
              title: l10n.assistantEditLocalToolTimeInfoTitle,
              subtitle: l10n.assistantEditLocalToolTimeInfoSubtitle,
              enabled: timeEnabled,
              onChanged: (value) => toggleTool(LocalToolNames.timeInfo, value),
            ),
            _iosDivider(context),
            _LocalToolRow(
              icon: Lucide.Clipboard,
              title: l10n.assistantEditLocalToolClipboardTitle,
              subtitle: l10n.assistantEditLocalToolClipboardSubtitle,
              enabled: clipboardEnabled,
              onChanged: (value) => toggleTool(LocalToolNames.clipboard, value),
            ),
            _iosDivider(context),
            _LocalToolRow(
              icon: Lucide.Volume2,
              title: l10n.assistantEditLocalToolTextToSpeechTitle,
              subtitle: l10n.assistantEditLocalToolTextToSpeechSubtitle,
              enabled: textToSpeechEnabled,
              onChanged: (value) =>
                  toggleTool(LocalToolNames.textToSpeech, value),
            ),
            _iosDivider(context),
            _LocalToolRow(
              icon: Lucide.MessageCircleQuestionMark,
              title: l10n.assistantEditLocalToolAskUserTitle,
              subtitle: l10n.assistantEditLocalToolAskUserSubtitle,
              enabled: askUserEnabled,
              onChanged: (value) => toggleTool(LocalToolNames.askUser, value),
            ),
            _iosDivider(context),
            _LocalToolRow(
              icon: Lucide.Calculator,
              title: l10n.assistantEditLocalToolCalculateTitle,
              subtitle: l10n.assistantEditLocalToolCalculateSubtitle,
              enabled: calculateEnabled,
              onChanged: (value) => toggleTool(LocalToolNames.calculate, value),
            ),
            if (DeviceLocalTools.screenTimeSupported) ...[
              _iosDivider(context),
              _LocalToolRow(
                icon: Lucide.Smartphone,
                title: l10n.assistantEditLocalToolScreenTimeTitle,
                subtitle: l10n.assistantEditLocalToolScreenTimeSubtitle,
                enabled: screenTimeEnabled,
                onChanged: (value) =>
                    toggleTool(LocalToolNames.screenTime, value),
              ),
            ],
            if (LocalToolsService.isAvailableOnThisPlatform(
              LocalToolNames.pluginCreator,
            )) ...[
              _iosDivider(context),
              // One switch for three tools and one prompt: "off" is the whole
              // feature gone from the request, not a narrower mode.
              _LocalToolRow(
                icon: Lucide.Puzzle,
                title: l10n.pluginCreatorRowTitle,
                subtitle: l10n.pluginCreatorRowSubtitle,
                enabled: pluginCreatorEnabled,
                onChanged: (value) =>
                    toggleTool(LocalToolNames.pluginCreator, value),
                onOpenSettings: () => showPluginCreatorPromptEditor(context),
                settingsLabel: l10n.pluginCreatorPromptNavTitle,
              ),
            ],
            if (DeviceLocalTools.calendarSupported)
              for (final (id, subtitle) in [
                (
                  LocalToolNames.calendarQuery,
                  l10n.assistantEditLocalToolCalendarQuerySubtitle,
                ),
                (
                  LocalToolNames.calendarCreate,
                  l10n.assistantEditLocalToolCalendarCreateSubtitle,
                ),
                (
                  LocalToolNames.calendarUpdate,
                  l10n.assistantEditLocalToolCalendarUpdateSubtitle,
                ),
                (
                  LocalToolNames.calendarDelete,
                  l10n.assistantEditLocalToolCalendarDeleteSubtitle,
                ),
              ]) ...[
                _iosDivider(context),
                _LocalToolRow(
                  icon: localToolIcon(id),
                  title: localToolTitle(l10n, id),
                  subtitle: subtitle,
                  enabled: assistant.localToolIds.contains(id),
                  onChanged: (value) => toggleTool(id, value),
                ),
              ],
            if (DeviceLocalTools.locationSupported) ...[
              _iosDivider(context),
              _LocalToolRow(
                icon: Lucide.MapPin,
                title: l10n.assistantEditLocalToolLocationTitle,
                subtitle: l10n.assistantEditLocalToolLocationSubtitle,
                enabled: locationEnabled,
                onChanged: (value) =>
                    toggleTool(LocalToolNames.currentLocation, value),
              ),
            ],
            _iosDivider(context),
            _LocalToolRow(
              icon: Lucide.Settings2,
              title: l10n.appControlTitle,
              subtitle: l10n.appControlSubtitle,
              enabled: assistant.localToolIds.contains(
                LocalToolNames.appControl,
              ),
              onChanged: (value) =>
                  toggleTool(LocalToolNames.appControl, value),
            ),
            if (DeviceLocalTools.phoneControlSupported) ...[
              _iosDivider(context),
              _LocalToolRow(
                icon: Lucide.Smartphone,
                title: l10n.phoneControlTitle,
                subtitle: l10n.phoneControlSubtitle,
                enabled: assistant.localToolIds.contains(
                  LocalToolNames.phoneControl,
                ),
                onChanged: (value) =>
                    toggleTool(LocalToolNames.phoneControl, value),
                onOpenSettings: () => PhoneControlSettingsPage.open(context),
              ),
            ],
            if (DeviceLocalTools.iosDeviceToolsSupported)
              FutureBuilder<bool>(
                future: DeviceLocalTools.prefetchIosCapabilities(),
                builder: (context, snapshot) {
                  if (!DeviceLocalTools.weatherSupported) {
                    return const SizedBox.shrink();
                  }
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _iosDivider(context),
                      _LocalToolRow(
                        icon: Lucide.CloudSun,
                        title: l10n.assistantEditLocalToolWeatherTitle,
                        subtitle: l10n.assistantEditLocalToolWeatherSubtitle,
                        enabled: weatherEnabled,
                        onChanged: (value) =>
                            toggleTool(LocalToolNames.weather, value),
                      ),
                    ],
                  );
                },
              ),
            if (DeviceLocalTools.remindersSupported) ...[
              _iosDivider(context),
              _LocalToolRow(
                icon: Lucide.ListTodo,
                title: l10n.assistantEditLocalToolRemindersQueryTitle,
                subtitle: l10n.assistantEditLocalToolRemindersQuerySubtitle,
                enabled: remindersQueryEnabled,
                onChanged: (value) =>
                    toggleTool(LocalToolNames.remindersQuery, value),
              ),
              _iosDivider(context),
              _LocalToolRow(
                icon: Lucide.ListPlus,
                title: l10n.assistantEditLocalToolRemindersCreateTitle,
                subtitle: l10n.assistantEditLocalToolRemindersCreateSubtitle,
                enabled: remindersCreateEnabled,
                onChanged: (value) =>
                    toggleTool(LocalToolNames.remindersCreate, value),
              ),
              _iosDivider(context),
              _LocalToolRow(
                icon: Lucide.CheckCircle,
                title: l10n.assistantEditLocalToolRemindersCompleteTitle,
                subtitle: l10n.assistantEditLocalToolRemindersCompleteSubtitle,
                enabled: remindersCompleteEnabled,
                onChanged: (value) =>
                    toggleTool(LocalToolNames.remindersComplete, value),
              ),
            ],
            if (DeviceLocalTools.iosDeviceToolsSupported)
              FutureBuilder<bool>(
                future: DeviceLocalTools.prefetchIosCapabilities(),
                builder: (context, snapshot) {
                  if (!DeviceLocalTools.healthSupported) {
                    return const SizedBox.shrink();
                  }
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _iosDivider(context),
                      _HealthToolRow(
                        title: l10n.assistantEditLocalToolHealthTitle,
                        subtitle: l10n.assistantEditLocalToolHealthSubtitle,
                        selectedSummary: l10n
                            .assistantEditLocalToolHealthSelectedCount(
                              HealthDataTypeIds.intersectAvailable(
                                assistant.healthDataTypeIds,
                                DeviceLocalTools.availableHealthTypeIds,
                              ).length,
                              DeviceLocalTools.availableHealthTypeIds.length,
                            ),
                        enabled: healthEnabled,
                        onChanged: (value) =>
                            toggleTool(LocalToolNames.healthSummary, value),
                        onOpenSettings: () =>
                            HealthDataSettingsPage.open(context, assistantId),
                      ),
                    ],
                  );
                },
              ),
          ],
        ),
        if (pluginTools.isNotEmpty) ...[
          const SizedBox(height: 18),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Text(
              l10n.assistantLocalPluginToolsSectionTitle,
              style: TextStyle(
                fontSize: 12,
                fontWeight: AppFontWeights.semibold,
                color: Theme.of(
                  context,
                ).colorScheme.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ),
          SectionCard(
            children: [
              for (var i = 0; i < pluginTools.length; i++) ...[
                if (i > 0) _iosDivider(context),
                _PluginToolRow(
                  summary: pluginTools[i],
                  enabled: pluginToolIds(
                    pluginTools[i],
                  ).any(assistant.localToolIds.contains),
                  onOpenTools: () => _openPluginTools(
                    context,
                    assistantId: assistantId,
                    summary: pluginTools[i],
                  ),
                  onChanged: (value) {
                    unawaited(
                      setPluginToolsEnabled(
                        context,
                        assistantId: assistantId,
                        summary: pluginTools[i],
                        value: value,
                      ),
                    );
                  },
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

Future<void> _openPluginTools(
  BuildContext context, {
  required String assistantId,
  required PluginSummary summary,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) =>
        _PluginToolsDialog(assistantId: assistantId, summary: summary),
  );
}

class _PluginToolsDialog extends StatefulWidget {
  const _PluginToolsDialog({required this.assistantId, required this.summary});

  final String assistantId;
  final PluginSummary summary;

  @override
  State<_PluginToolsDialog> createState() => _PluginToolsDialogState();
}

class _PluginToolsDialogState extends State<_PluginToolsDialog> {
  PluginToolApproval? _approval;
  final _approvals = <String, bool>{};

  @override
  void initState() {
    super.initState();
    unawaited(_loadApprovals());
  }

  Future<void> _loadApprovals() async {
    final preferences = context.read<BusinessPreferences>();
    await preferences.load();
    if (!mounted) return;
    final approval = PluginToolApproval(preferences);
    setState(() {
      _approval = approval;
      for (final tool in widget.summary.tools) {
        _approvals[tool.name] = approval.needsApproval(
          widget.summary.id,
          tool.name,
        );
      }
    });
  }

  void _setApproval(String toolName, bool value) {
    setState(() => _approvals[toolName] = value);
    final approval = _approval;
    if (approval == null) return;
    unawaited(approval.setNeedsApproval(widget.summary.id, toolName, value));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final assistant = context.watch<AssistantProvider>().getById(
      widget.assistantId,
    );
    if (assistant == null) return const SizedBox.shrink();
    final ids = assistant.localToolIds;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 390),
        child: Material(
          color: cs.surface,
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.assistantLocalPluginToolsSheetTitle(
                              widget.summary.name,
                            ),
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: AppFontWeights.semibold,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            l10n.assistantLocalPluginToolsHelp,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.35,
                              color: cs.onSurface.withValues(alpha: 0.62),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Lucide.X, size: 18),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final tool in widget.summary.tools)
                        _PluginToolDialogRow(
                          title: (tool.card?.title.isNotEmpty ?? false)
                              ? tool.card!.title
                              : tool.name,
                          description: tool.description,
                          enabled: ids.contains(
                            pluginFunctionName(widget.summary.id, tool.name),
                          ),
                          onChanged: (value) {
                            final id = pluginFunctionName(
                              widget.summary.id,
                              tool.name,
                            );
                            unawaited(
                              setPluginToolEnabled(
                                context,
                                assistantId: widget.assistantId,
                                toolId: id,
                                value: value,
                              ),
                            );
                          },
                          needsApproval: _approvals[tool.name] ?? false,
                          onApprovalChanged: (value) =>
                              _setApproval(tool.name, value),
                        ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.assistantLocalPluginToolsCaution,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.45,
                        color: cs.onSurface.withValues(alpha: 0.62),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      l10n.assistantLocalPluginToolsNewOff,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.4,
                        color: cs.onSurface.withValues(alpha: 0.45),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PluginToolDialogRow extends StatelessWidget {
  const _PluginToolDialogRow({
    required this.title,
    required this.description,
    required this.enabled,
    required this.onChanged,
    required this.needsApproval,
    required this.onApprovalChanged,
  });

  final String title;
  final String description;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final bool needsApproval;
  final ValueChanged<bool> onApprovalChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        InkWell(
          onTap: () => onChanged(!enabled),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: AppFontWeights.medium,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.35,
                          color: cs.onSurface.withValues(alpha: 0.55),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                IosSwitch(value: enabled, onChanged: onChanged),
              ],
            ),
          ),
        ),
        // Approval belongs to the tool and follows MCP's card: one compact row,
        // only while the tool is on, because asking to approve a tool that is
        // off asks about something that cannot run.
        if (enabled)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 9),
            child: Row(
              children: [
                Icon(
                  Lucide.Shield,
                  size: 13,
                  color: needsApproval
                      ? cs.primary
                      : cs.onSurface.withValues(alpha: 0.4),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    l10n.mcpToolNeedsApproval,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ),
                IosSwitch(value: needsApproval, onChanged: onApprovalChanged),
              ],
            ),
          ),
      ],
    );
  }
}

class _PluginToolRow extends StatelessWidget {
  const _PluginToolRow({
    required this.summary,
    required this.enabled,
    required this.onOpenTools,
    required this.onChanged,
  });

  final PluginSummary summary;
  final bool enabled;
  final VoidCallback onOpenTools;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: () => onChanged(!enabled),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            PluginIcon(summary: summary, size: 36),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    summary.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: AppFontWeights.semibold,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    l10n.assistantLocalPluginToolsCount(summary.tools.length),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.62),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            IconButton(
              icon: const Icon(Lucide.Settings, size: 18),
              tooltip: l10n.assistantLocalPluginToolsGear,
              onPressed: onOpenTools,
            ),
            IosSwitch(value: enabled, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

class _LocalToolRow extends StatelessWidget {
  const _LocalToolRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onChanged,
    this.onOpenSettings,
    this.warning,
    this.settingsLabel,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final VoidCallback? onOpenSettings;
  final String? warning;
  final String? settingsLabel;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _TactileRow(
      onTap: () => onChanged(!enabled),
      builder: (pressed) {
        final baseColor = cs.onSurface.withValues(alpha: 0.9);
        return _AnimatedPressColor(
          pressed: pressed,
          base: baseColor,
          builder: (color) {
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 36,
                    child: Icon(
                      icon,
                      size: 20,
                      color: enabled ? cs.primary : color,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            color: color,
                            fontWeight: AppFontWeights.semibold,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          subtitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.25,
                            color: cs.onSurface.withValues(alpha: 0.62),
                          ),
                        ),
                        if (warning case final text?) ...[
                          const SizedBox(height: 3),
                          Text(
                            text,
                            style: TextStyle(
                              fontSize: 12,
                              color: context.appColors.warning,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (onOpenSettings != null)
                    IconButton(
                      icon: const Icon(Lucide.Settings, size: 18),
                      tooltip:
                          settingsLabel ??
                          AppLocalizations.of(context)!.phoneControlTitle,
                      onPressed: onOpenSettings,
                    ),
                  IosSwitch(value: enabled, onChanged: onChanged),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _HealthToolRow extends StatelessWidget {
  const _HealthToolRow({
    required this.title,
    required this.subtitle,
    required this.selectedSummary,
    required this.enabled,
    required this.onChanged,
    required this.onOpenSettings,
  });

  final String title;
  final String subtitle;
  final String selectedSummary;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: _TactileRow(
              onTap: onOpenSettings,
              builder: (pressed) {
                final baseColor = cs.onSurface.withValues(alpha: 0.9);
                return _AnimatedPressColor(
                  pressed: pressed,
                  base: baseColor,
                  builder: (color) {
                    return Row(
                      children: [
                        SizedBox(
                          width: 36,
                          child: Icon(
                            Lucide.HeartPulse,
                            size: 20,
                            color: enabled ? cs.primary : color,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 15,
                                  color: color,
                                  fontWeight: AppFontWeights.semibold,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                subtitle,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.25,
                                  color: cs.onSurface.withValues(alpha: 0.62),
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                selectedSummary,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.25,
                                  color: cs.primary.withValues(alpha: 0.85),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(
                          Lucide.ChevronRight,
                          size: 16,
                          color: cs.onSurface.withValues(alpha: 0.35),
                        ),
                      ],
                    );
                  },
                );
              },
            ),
          ),
          const SizedBox(width: 8),
          IosSwitch(value: enabled, onChanged: onChanged),
        ],
      ),
    );
  }
}
