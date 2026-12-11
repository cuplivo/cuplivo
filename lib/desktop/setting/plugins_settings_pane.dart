import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/services/plugins/plugin_summary.dart';
import '../../features/plugins/pages/plugin_panel_page.dart';
import '../../features/plugins/providers/plugin_provider.dart';
import '../../features/plugins/widgets/plugin_import_flow.dart';
import '../../features/plugins/widgets/plugin_list_view.dart';
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/widgets/ios_tactile.dart';

/// Desktop settings → Plugins. Same list as the mobile page, in a pane.
///
/// The pane owns a nested [Navigator] so the management page replaces the right
/// column instead of covering the whole window with a phone-shaped route. A
/// plugin's own page is a body of this pane for the same reason — and because
/// its engine lives in the host above the app, that body is a frame this pane
/// measures, not a page it mounts.
class DesktopPluginsPane extends StatelessWidget {
  const DesktopPluginsPane({super.key, this.navigatorKey});

  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  Widget build(BuildContext context) {
    return Navigator(
      key: navigatorKey,
      onGenerateRoute: (settings) => MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => const _PluginsListPane(),
      ),
    );
  }
}

class _PluginsListPane extends StatefulWidget {
  const _PluginsListPane();

  @override
  State<_PluginsListPane> createState() => _PluginsListPaneState();
}

class _PluginsListPaneState extends State<_PluginsListPane> {
  /// The plugin whose page this pane is showing, if any.
  PluginSummary? _open;

  @override
  Widget build(BuildContext context) {
    final open = _open;
    if (open != null) {
      return PluginPanelPage(
        pluginId: open.id,
        title: open.name,
        onClose: () => setState(() => _open = null),
        prepare: () => context.read<PluginProvider>().preparePage(open.id),
      );
    }
    final l10n = AppLocalizations.of(context)!;
    final supported = context.watch<PluginProvider>().supported;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 36,
                child: Row(
                  children: [
                    Text(
                      l10n.settingsPlugins,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const Spacer(),
                    // A plugin is a folder, and a folder is something only a
                    // desktop can hand over; the .zip and GitHub entries join
                    // this button when those imports exist.
                    if (supported)
                      IosIconButton(
                        icon: Lucide.Plus,
                        size: 20,
                        minSize: 32,
                        semanticLabel: l10n.pluginImport,
                        tooltip: l10n.pluginImport,
                        onTap: () => unawaited(importPluginFromFolder(context)),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: PluginListView(
                  onOpen: (summary) {
                    if (summary.hasWorkspace) {
                      // A workspace opens on its own route, even from inside
                      // the settings pane: it is not a pane body.
                      openPluginWorkspace(context, summary);
                      return;
                    }
                    setState(() => _open = summary);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
