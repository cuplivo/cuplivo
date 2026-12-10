import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_summary.dart';
import '../pages/plugin_detail_page.dart';
import '../pages/plugin_panel_page.dart';
import '../providers/plugin_provider.dart';
import 'plugin_consent_card.dart';
import 'plugin_list.dart';
import '../../../l10n/app_localizations.dart';
import '../../../features/settings/widgets/custom_theme_widgets.dart';

/// The list body, shared by the mobile page and the desktop settings pane.
///
/// Owns the refresh, the locale hand-off, the failure surface and install/
/// toggle; enable, uninstall and the data question live on the detail page.
class PluginListView extends StatefulWidget {
  const PluginListView({super.key, this.onOpen});

  /// How a row opens the plugin's own page. Null means the host overlay, which
  /// fills the window; the desktop settings pane passes a page so the panel
  /// stays inside its column.
  final void Function(PluginSummary summary)? onOpen;

  @override
  State<PluginListView> createState() => _PluginListViewState();
}

class _PluginListViewState extends State<PluginListView> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  /// Asks for consent first (U2): the card lists the same capability names
  /// the detail page will call granted.
  Future<void> _install(PluginProvider provider, PluginSummary summary) async {
    // A plugin that uses a model spends the user's tokens, so the roles it
    // declares belong on the consent card, not only on its page afterwards.
    final manifest = (await context.read<PluginProvider>().catalog.read(
      summary.id,
    ))?.manifest;
    if (!mounted) return;
    final agreed = await showPluginConsent(
      context,
      summary: summary,
      capabilities: summary.capabilities,
      modelRoles: manifest?.modelRoles ?? const [],
    );
    if (!agreed || !mounted) return;
    await _report(provider.install(summary));
  }

  /// Applies a newer bundled version. A plugin the user edited is asked
  /// about first — the update replaces the folder, and their copy moves to
  /// `.trash` rather than disappearing (U-Versioning B).
  Future<void> _update(PluginProvider provider, PluginSummary summary) async {
    if (summary.modified) {
      final l10n = AppLocalizations.of(context)!;
      final go = await showAppDialog<bool>(
        context,
        child: AlertDialog(
          title: Text(l10n.pluginUpdateModifiedTitle),
          content: Text(l10n.pluginUpdateModifiedBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.pluginUpdateKeepMine),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.pluginUpdateOverwrite),
            ),
          ],
        ),
      );
      if (go != true || !mounted) return;
    }
    // A version bump is when a plugin could widen what it reaches: any
    // capability the installed copy did not have is asked for again.
    final bundled = await provider.bundledManifest(summary.id);
    if (!mounted) return;
    if (bundled != null) {
      final agreed = await confirmPluginUpdate(
        context,
        summary: summary,
        bundled: bundled,
        granted: summary.capabilities,
      );
      if (!agreed || !mounted) return;
    }
    await _report(provider.update(summary));
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final provider = context.read<PluginProvider>();
    provider.locale = Localizations.localeOf(context).toLanguageTag();
    await provider.refresh();
  }

  PluginTileState _stateOf(PluginSummary summary) {
    if (summary.broken) return PluginTileState.broken;
    if (!summary.installed) return PluginTileState.available;
    return summary.enabled ? PluginTileState.enabled : PluginTileState.disabled;
  }

  Future<void> _report(Future<void> action) async {
    try {
      await action;
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PluginProvider>(
      builder: (context, provider, _) {
        final error = provider.error;
        if (error != null && provider.installed.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                error,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          );
        }
        if (provider.loading && provider.installed.isEmpty) {
          return const Center(child: CircularProgressIndicator());
        }
        // A plugin is a page, and a page needs an engine: Linux and web have
        // none (round U-Runtime-WebView). Saying so beats a feature that
        // fails on first render.
        if (!provider.supported) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                AppLocalizations.of(context)!.pluginUnsupportedPlatform,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          );
        }
        return PluginsList(
          installed: [
            for (final summary in provider.installed)
              PluginTileData(summary: summary, state: _stateOf(summary)),
          ],
          available: [
            for (final summary in provider.available)
              PluginTileData(summary: summary, state: _stateOf(summary)),
          ],
          onOpen: (tile) {
            final open = widget.onOpen;
            if (open != null) {
              open(tile.summary);
            } else if (tile.summary.hasWorkspace) {
              // A workspace is its own place: the row opens a full-window
              // route (round U-Workspace-Entry), not the settings pane.
              openPluginWorkspace(context, tile.summary);
            } else {
              // The provider prepares the page first: a plugin the user opens
              // before any slot drew has no document yet.
              context.read<PluginProvider>().openPage(tile.summary.id);
            }
          },
          onManage: (tile) => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => PluginDetailPage(pluginId: tile.summary.id),
            ),
          ),
          onInstall: (tile) => _install(provider, tile.summary),
          onToggle: (tile, enabled) =>
              _report(provider.setEnabled(tile.summary, enabled)),
          onUpdate: (tile) => _update(provider, tile.summary),
        );
      },
    );
  }
}
