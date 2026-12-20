import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/services/plugins/plugin_summary.dart';
import '../../core/services/plugins/plugin_runtime_pool.dart';
import '../../features/plugins/pages/plugin_panel_page.dart';
import '../../features/plugins/providers/plugin_provider.dart';
import '../../features/plugins/services/plugin_pages.dart';
import '../../features/plugins/widgets/plugin_import_flow.dart';
import '../../features/plugins/widgets/plugin_list_view.dart';
import '../../l10n/app_localizations.dart';

/// Desktop settings → Plugins. Same list as the mobile page, in a pane.
///
/// The pane owns a nested [Navigator] so the management page replaces the right
/// column instead of covering the whole window with a phone-shaped route. A
/// plugin's own page is a body of this pane for the same reason: the page hosts
/// the runtime's engine inside the pane's own subtree (round U-WebView-Host A),
/// so it stays in the column instead of covering the window.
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
      // A page of its own, not the footer/slot engine: leaving this pane stops
      // it (round A11k), so the next visit rebuilds from the plugin's store.
      final key = PluginRuntimeKey(
        pluginId: open.id,
        instanceId: PluginRuntimeKey.surfaceInstanceId('settings'),
      );
      return PluginPanelPage(
        pluginId: open.id,
        instanceKey: key,
        title: open.name,
        owner: PluginPageOwner.settingsPanel,
        onClose: () => setState(() => _open = null),
        prepare: () => context.read<PluginProvider>().preparePageInstance(key),
      );
    }
    final l10n = AppLocalizations.of(context)!;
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
                    const PluginImportButton(),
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
