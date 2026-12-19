import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../core/services/plugins/plugin_summary.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_switch.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';

enum PluginTileState { enabled, disabled, available, broken }

/// One row's worth of data, independent of where it came from.
@immutable
class PluginTileData {
  const PluginTileData({required this.summary, required this.state});

  final PluginSummary summary;
  final PluginTileState state;
}

/// The plugin list, built from the same card anatomy as `McpServerCard`:
/// avatar, name, one status line, then actions and a `⋯` menu.
///
/// Plugins and MCP servers are the same kind of thing — an external capability
/// the user installed — so they read the same way instead of teaching a second
/// list vocabulary.
class PluginsList extends StatelessWidget {
  const PluginsList({
    super.key,
    required this.installed,
    required this.available,
    this.onOpen,
    this.onManage,
    this.onInstall,
    this.onToggle,
    this.onUpdate,
    this.onReload,
  });

  final List<PluginTileData> installed;
  final List<PluginTileData> available;
  final void Function(PluginTileData tile)? onOpen;

  /// Opens the management page. The row itself opens the plugin's own page
  /// when it has one, so this is the only way to reach settings from the list.
  final void Function(PluginTileData tile)? onManage;
  final void Function(PluginTileData tile)? onInstall;
  final void Function(PluginTileData tile, bool enabled)? onToggle;

  /// Applies a newer bundled version. Present only while one is available,
  /// so the row shows the button exactly when it can do something.
  final void Function(PluginTileData tile)? onUpdate;

  /// Stops the old page and reloads code the user edited in place.
  final void Function(PluginTileData tile)? onReload;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final empty = installed.isEmpty && available.isEmpty;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        // One notice for the whole list, and the only place it appears: the
        // rows say what a plugin is doing, not that the feature is young.
        _ExperimentalNotice(l10n.pluginsExperimentalNotice),
        if (installed.isNotEmpty) ...[
          _Label(l10n.pluginsGroupInstalled),
          for (final tile in installed)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: PluginCard(
                tile: tile,
                onTap: () {
                  if (tile.summary.hasPanel) {
                    onOpen?.call(tile);
                  } else {
                    onManage?.call(tile);
                  }
                },
                onManage: tile.summary.installed && onManage != null
                    ? () => onManage!(tile)
                    : null,
                onToggle: onToggle == null
                    ? null
                    : (value) => onToggle!(tile, value),
                onUpdate: onUpdate == null || !tile.summary.canUpdate
                    ? null
                    : () => onUpdate!(tile),
                onReload: onReload == null || !tile.summary.modified
                    ? null
                    : () => onReload!(tile),
              ),
            ),
        ],
        if (available.isNotEmpty) ...[
          _Label(l10n.pluginsGroupAvailable),
          for (final tile in available)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: PluginCard(
                tile: tile,
                onTap: onManage == null ? null : () => onManage!(tile),
                onInstall: onInstall == null ? null : () => onInstall!(tile),
              ),
            ),
        ],
        if (empty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Text(
              l10n.pluginsEmpty,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).hintColor,
              ),
            ),
          ),
      ],
    );
  }
}

/// The one line saying plugins are experimental, at the top of the list body.
///
/// It stays when the list is empty: the fact is about the feature, not about
/// what happens to be installed.
class _ExperimentalNotice extends StatelessWidget {
  const _ExperimentalNotice(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: .06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: .18)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Lucide.info, size: 15, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                height: 1.55,
                color: cs.onSurface.withValues(alpha: .78),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
      child: Text(
        text,
        style: Theme.of(
          context,
        ).textTheme.bodySmall?.copyWith(color: Theme.of(context).hintColor),
      ),
    );
  }
}

/// One plugin, shaped like `McpServerCard`.
class PluginCard extends StatelessWidget {
  const PluginCard({
    super.key,
    required this.tile,
    this.onTap,
    this.onManage,
    this.onInstall,
    this.onToggle,
    this.onUpdate,
    this.onReload,
  });

  final PluginTileData tile;
  final VoidCallback? onTap;
  final VoidCallback? onManage;
  final VoidCallback? onInstall;
  final VoidCallback? onUpdate;
  final VoidCallback? onReload;
  final ValueChanged<bool>? onToggle;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final l10n = AppLocalizations.of(context)!;
    final summary = tile.summary;
    final enabled = tile.state == PluginTileState.enabled;
    final broken = tile.state == PluginTileState.broken;
    final secondary = cs.onSurface.withValues(alpha: enabled ? .6 : .55);
    final stateColor = broken
        ? cs.error
        : enabled
        ? cs.primary
        : secondary;
    final statusText = switch (tile.state) {
      PluginTileState.enabled => l10n.pluginStateRunning,
      PluginTileState.disabled => l10n.pluginStateDisabled,
      PluginTileState.available => l10n.pluginStateNotInstalled,
      PluginTileState.broken => l10n.pluginStateBroken,
    };

    Widget card = Container(
      decoration: BoxDecoration(
        color: colors.surfaceCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.transparent, width: .6),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 11),
                child: PluginIcon(summary: summary, size: 36),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ExcludeSemantics(
                        child: Text(
                          summary.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            height: 1.2,
                            fontWeight: AppFontWeights.medium,
                          ),
                        ),
                      ),
                      const SizedBox(height: 2),
                      ExcludeSemantics(
                        child: Text.rich(
                          TextSpan(
                            children: [
                              TextSpan(
                                text: statusText,
                                style: TextStyle(color: stateColor),
                              ),
                              if (summary.modified)
                                TextSpan(
                                  text: ' · ${l10n.pluginStateModified}',
                                  style: TextStyle(
                                    color: cs.tertiary,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              if (summary.description.isNotEmpty)
                                TextSpan(text: ' · ${summary.description}'),
                            ],
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.2,
                            color: secondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (onInstall != null) ...[
                const SizedBox(width: 8),
                _InstallButton(onPressed: onInstall!),
              ],
              if (onReload != null) ...[
                const SizedBox(width: 8),
                _UpdateButton(
                  label: AppLocalizations.of(context)!.pluginReloadAction,
                  onPressed: onReload!,
                ),
              ],
              if (onUpdate != null && summary.canUpdate) ...[
                const SizedBox(width: 8),
                _UpdateButton(
                  label: AppLocalizations.of(context)!.pluginUpdateAction,
                  onPressed: onUpdate!,
                ),
              ],
              if (onManage != null)
                IconButton(
                  tooltip: AppLocalizations.of(context)!.pluginManageLabel,
                  icon: Icon(Lucide.Settings2, size: 17, color: secondary),
                  onPressed: onManage,
                ),
              if (onToggle != null)
                IosSwitch(
                  value: enabled,
                  onChanged: onToggle,
                  semanticLabel: summary.name,
                  width: 36,
                  height: 22,
                ),
            ],
          ),
          if (broken && (summary.error?.trim().isNotEmpty ?? false))
            _ErrorLine(message: summary.error!.trim()),
        ],
      ),
    );

    if (onTap != null) {
      card = IosCardPress(
        onTap: onTap!,
        borderRadius: BorderRadius.circular(14),
        child: card,
      );
    }
    return card;
  }
}

class _InstallButton extends StatelessWidget {
  const _InstallButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(AppLocalizations.of(context)!.pluginsInstall),
    );
  }
}

/// The update affordance: a small text button, the same weight as Install —
/// an update is an action the row offers, not a state it announces.
class _UpdateButton extends StatelessWidget {
  const _UpdateButton({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(label),
    );
  }
}

/// The plugin's own icon in a rounded tile; a generic tile when it has none.
class PluginIcon extends StatelessWidget {
  const PluginIcon({super.key, required this.summary, this.size = 29});

  final PluginSummary summary;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final path = summary.iconPath;
    final radius = BorderRadius.circular(size * 0.28);
    if (path == null || !File(path).existsSync()) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest,
          borderRadius: radius,
        ),
        child: Icon(Lucide.Puzzle, size: size * 0.5, color: colors.primary),
      );
    }
    return Container(
      width: size,
      height: size,
      padding: EdgeInsets.all(size * 0.16),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: radius,
      ),
      child: SvgPicture.file(File(path), fit: BoxFit.contain),
    );
  }
}

/// The MCP-style single line: warning icon, one sentence, then the details tap.
class _ErrorLine extends StatelessWidget {
  const _ErrorLine({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10, top: 0),
      child: Row(
        children: [
          Icon(Lucide.TriangleAlert, size: 13, color: theme.colorScheme.error),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.hintColor,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
