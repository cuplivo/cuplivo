import 'package:flutter/material.dart';

import '../../features/plugins/widgets/plugin_list_view.dart';
import '../../l10n/app_localizations.dart';

/// Desktop settings → Plugins. Same list as the mobile page, in a pane.
///
/// The pane owns a nested [Navigator] so a plugin's page (its own UI or the
/// management page) replaces the right column instead of covering the whole
/// window with a phone-shaped route.
class DesktopPluginsPane extends StatelessWidget {
  const DesktopPluginsPane({super.key, this.navigatorKey});

  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  Widget build(BuildContext context) {
    return Navigator(
      key: navigatorKey,
      onGenerateRoute: (settings) => MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => _PluginsListPane(),
      ),
    );
  }
}

class _PluginsListPane extends StatelessWidget {
  const _PluginsListPane();

  @override
  Widget build(BuildContext context) {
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
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    l10n.settingsPlugins,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
              ),
              const Expanded(child: PluginListView()),
            ],
          ),
        ),
      ),
    );
  }
}
