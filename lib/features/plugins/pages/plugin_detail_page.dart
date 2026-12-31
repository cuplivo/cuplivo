import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_catalog.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../providers/plugin_provider.dart';
import '../widgets/plugin_capability_labels.dart';
import '../widgets/plugin_consent_card.dart';
import 'plugin_panel_page.dart';
import '../widgets/plugin_list.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart'
    show syncBusinessKey;
import 'package:Cuplivo/shared/widgets/ios_settings_rows.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import '../widgets/plugin_model_role_card.dart';
import '../../../core/services/plugins/plugin_model_bindings.dart';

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

  /// The provider's view of this plugin when a newer bundled version exists;
  /// null otherwise, which is what keeps the update row off the page.
  PluginSummary? _update;

  /// What each declared model role is bound to on this device.
  final Map<String, PluginModelBinding> _bindings = {};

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

  /// Applies the bundled version, asking first when the folder was edited.
  ///
  /// The list row asks the same question; this is the same decision reached
  /// from the page, so it goes through the same words.
  Future<void> _applyUpdate(PluginSummary summary) async {
    final provider = context.read<PluginProvider>();
    final modified = await provider.catalog.isModified(summary.id);
    if (!mounted) return;
    if (modified) {
      final go = await confirmPluginOverwrite(context);
      if (!go || !mounted) return;
    }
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
    await provider.update(summary);
    if (mounted) await _load();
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
    // `provider.installed` carries the version comparison; the summary built
    // above only describes the folder on disk.
    final live = provider.installed
        .where((entry) => entry.id == widget.pluginId)
        .firstOrNull;
    final bindings = <String, PluginModelBinding>{};
    for (final role in manifest?.modelRoles ?? const []) {
      final binding = await provider.bindingFor(widget.pluginId, role.id);
      if (binding != null) bindings[role.id] = binding;
    }
    final usage = await _dataUsage();
    if (!mounted) return;
    setState(() {
      _bindings
        ..clear()
        ..addAll(bindings);
      _manifest = manifest;
      _summary = summary;
      _update = live?.canUpdate == true ? live : null;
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
          // The list shows one clipped line; the detail page shows the whole
          // description, and says nothing at all when the manifest has none for
          // the language on screen.
          if (summary != null && summary.description.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _SectionLabel(l10n.pluginDetailDescription),
                  const SizedBox(height: 4),
                  Text(summary.description, style: theme.textTheme.bodyMedium),
                ],
              ),
            ),
          if (manifest != null && manifest.ui.isNotEmpty) ...[
            const SizedBox(height: 6),
            FilledButton(
              // The page is a normal route now (round U-WebView-Host A): its
              // body hosts the view that the runtime already holds, so opening
              // it never mounts a second document.
              onPressed: () => openPluginPageRoute(
                context,
                pluginId: widget.pluginId,
                title: summary?.name ?? widget.pluginId,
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
          if (_update != null)
            IosNavRow(
              label: l10n.pluginUpdateAvailable(_update!.updateVersion!),
              onTap: () => _applyUpdate(_update!),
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
          if (manifest != null && manifest.modelRoles.isNotEmpty) ...[
            const SizedBox(height: 20),
            _SectionLabel(l10n.pluginModelTitle),
            for (final role in manifest.modelRoles)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: PluginModelRoleCard(
                  role: role,
                  binding: _bindings[role.id],
                  locale: Localizations.localeOf(context).toLanguageTag(),
                  onPick: () async {
                    final provider = context.read<PluginProvider>();
                    final picked = await pickPluginModelBinding(
                      context,
                      current: _bindings[role.id],
                    );
                    if (picked == null) return;
                    await provider.setBinding(widget.pluginId, role.id, picked);
                    if (mounted) await _load();
                  },
                ),
              ),
          ],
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
            if (manifest.has(PluginCapabilities.footer))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  l10n.pluginConsentFooter,
                  style: theme.textTheme.bodySmall,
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
