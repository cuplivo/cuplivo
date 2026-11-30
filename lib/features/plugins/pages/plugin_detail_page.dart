import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_catalog.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../core/services/plugins/plugin_summary.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';
import '../widgets/plugin_capability_labels.dart';
import '../widgets/plugin_list.dart';
import 'plugin_panel_page.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart'
    show syncBusinessKey;
import 'package:Cuplivo/shared/widgets/ios_settings_rows.dart';

/// Settings → Plugins → one plugin: what it may do, what it stores, and the
/// destructive action. The plugin's own surface is a separate page (U-Panel B),
/// reached from the card; this page never renders plugin output.
class PluginDetailPage extends StatefulWidget {
  const PluginDetailPage({super.key, required this.pluginId});

  final String pluginId;

  @override
  State<PluginDetailPage> createState() => _PluginDetailPageState();
}

class _PluginDetailPageState extends State<PluginDetailPage> {
  PluginManifest? _manifest;
  PluginSummary? _summary;
  int _dataFiles = 0;
  int _dataBytes = 0;

  /// Whether sync holds this plugin on this device (R3b). Read lazily: a build
  /// with no sync provider keeps the switch hidden rather than lying about it.
  bool? _held;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _load();
      _loadHeld();
    });
  }

  /// The sync provider, when this build has one. A widget test or a build with
  /// sync switched off has none, and the switch then does not exist.
  SyncProvider? get _sync {
    try {
      return context.read<SyncProvider>();
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadHeld() async {
    final sync = _sync;
    if (sync == null) return;
    final keys = await sync.readLocalOnlyKeys();
    final held = keys.contains(syncBusinessKey('plugin', widget.pluginId));
    if (mounted && _held != held) setState(() => _held = held);
  }

  Future<void> _load() async {
    final provider = context.read<PluginProvider>();
    provider.locale = Localizations.localeOf(context).toLanguageTag();
    await provider.refresh();
    if (!mounted) return;
    final entry = await provider.catalog.read(widget.pluginId);
    final manifest = entry?.manifest;
    final summary = entry == null
        ? null
        : PluginSummary.fromEntry(
            entry,
            root: provider.catalog.directory,
            enabled: await provider.catalog.isEnabled(widget.pluginId),
            availableBuiltin: false,
            locale: provider.locale,
          );
    final usage = await _dataUsage();
    if (!mounted) return;
    setState(() {
      _manifest = manifest;
      _summary = summary;
      _dataFiles = usage.$1;
      _dataBytes = usage.$2;
    });
  }

  Future<(int, int)> _dataUsage() async {
    final provider = context.read<PluginProvider>();
    final dir = Directory(
      p.join(
        provider.catalog.directory.path,
        widget.pluginId,
        PluginCatalog.dataDirName,
      ),
    );
    if (!await dir.exists()) return (0, 0);
    var files = 0;
    var bytes = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      files++;
      bytes += await entity.length();
    }
    return (files, bytes);
  }

  String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final summary = _summary;
    final manifest = _manifest;
    return Scaffold(
      appBar: AppBar(title: Text(summary?.name ?? widget.pluginId)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          if (summary != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  PluginIcon(summary: summary, size: 56),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(summary.name, style: theme.textTheme.titleLarge),
                        const SizedBox(height: 3),
                        Text(
                          '${widget.pluginId} · ${manifest?.version ?? ''}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.hintColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          if (manifest != null && manifest.ui.isNotEmpty) ...[
            const SizedBox(height: 6),
            FilledButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => PluginPanelPage(pluginId: widget.pluginId),
                ),
              ),
              child: Text(l10n.pluginDetailOpenPanel),
            ),
          ],
          if (summary != null)
            IosSwitchRow(
              label: l10n.pluginActionEnable,
              value: summary.enabled,
              onChanged: (value) async {
                final provider = context.read<PluginProvider>();
                await provider.setEnabled(summary, value);
                if (mounted) await _load();
              },
            ),
          if (summary != null && _held != null)
            IosSwitchRow(
              label: l10n.pluginDetailThisDeviceOnly,
              value: _held!,
              onChanged: (value) async {
                final sync = _sync;
                if (sync == null) return;
                setState(() => _held = value);
                await sync.setLocalOnly(
                  syncBusinessKey('plugin', widget.pluginId),
                  value,
                );
              },
            ),
          if (manifest != null) ...[
            const SizedBox(height: 20),
            _SectionLabel(l10n.pluginDetailCapabilities),
            for (final capability in manifest.capabilities.toList()..sort())
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(pluginCapabilityLabel(l10n, capability)),
                trailing: Text(
                  l10n.pluginGranted,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            const SizedBox(height: 12),
            _SectionLabel(l10n.pluginDetailData),
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(
                l10n.pluginDetailDataSize(_dataFiles, _formatBytes(_dataBytes)),
              ),
              subtitle: Text(l10n.pluginDetailDataNote),
            ),
          ],
          const SizedBox(height: 16),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Lucide.Trash2, color: theme.colorScheme.error),
            title: Text(
              l10n.pluginActionUninstall,
              style: TextStyle(color: theme.colorScheme.error),
            ),
            onTap: summary == null ? null : () => _uninstall(summary),
          ),
        ],
      ),
    );
  }

  Future<void> _uninstall(PluginSummary summary) async {
    final l10n = AppLocalizations.of(context)!;
    final provider = context.read<PluginProvider>();
    final keepData = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.pluginUninstallTitle(summary.name)),
        content: Text(l10n.pluginUninstallBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.pluginCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.pluginUninstallKeepData),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.pluginUninstallDeleteData),
          ),
        ],
      ),
    );
    if (keepData == null || !mounted) return;
    await provider.remove(summary, keepData: !keepData);
    if (!mounted) return;
    Navigator.of(context).maybePop();
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: Theme.of(
        context,
      ).textTheme.labelMedium?.copyWith(color: Theme.of(context).hintColor),
    );
  }
}
