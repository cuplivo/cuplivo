import 'package:flutter/material.dart';

import '../../../l10n/app_localizations.dart';
import '../widgets/plugin_import_flow.dart';
import '../widgets/plugin_list_view.dart';

/// Settings → Plugins: the list from U1 rev3.
class PluginsPage extends StatelessWidget {
  const PluginsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.settingsPlugins),
        actions: const [PluginImportButton(minSize: 44), SizedBox(width: 12)],
      ),
      body: const PluginListView(),
    );
  }
}
