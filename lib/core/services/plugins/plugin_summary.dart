import 'dart:io';

import 'package:path/path.dart' as p;

import 'plugin_catalog.dart';
import 'plugin_manifest.dart';

/// One row of the plugin list, resolved down to what the UI needs to draw.
///
/// The UI maps this to strings; keeping the mapping here means the list page has
/// no idea about folders, manifests or markers.
class PluginSummary {
  const PluginSummary({
    required this.id,
    required this.name,
    required this.description,
    required this.installed,
    required this.enabled,
    required this.availableBuiltin,
    this.iconPath,
    this.error,
    this.slotCount = 0,
    this.hasPanel = false,
    this.slotRefreshSeconds = const <String, int>{},
    this.slotScopes = const <String, PluginSlotScope>{},
    this.capabilities = const <String>[],
    this.slots = const <String>[],
    this.actions = const <PluginActionSpec>[],
    this.tools = const <PluginToolSpec>[],
    this.version,
    this.updateVersion,
    this.modified = false,
  });

  final String id;
  final String name;
  final String description;
  final bool installed;
  final bool enabled;

  /// Ships with the app, so it can be installed from the list.
  final bool availableBuiltin;

  /// Absolute path of the plugin's `icon.svg`, when it has one.
  final String? iconPath;

  /// Set when the manifest on disk is unusable. The row stays visible.
  final String? error;
  final int slotCount;

  /// The plugin ships its own page (`ui/index.html`), so tapping the row can
  /// open it directly and the row grows a ⚙ for management.
  final bool hasPanel;

  /// Where a page opens: full-window on its own route (`workspace`) rather than
  /// inside the settings pane (`panel`). The manifest allows exactly one, so a
  /// page with neither flag cannot reach the row.
  bool get hasWorkspace => capabilities.contains(PluginCapabilities.workspace);

  /// The capability set from the manifest; the consent card lists exactly
  /// these, and the detail page later reports the same set as granted.
  final List<String> capabilities;

  /// Per-slot refresh cadence declared by the plugin, in seconds. A slot that
  /// is absent renders once.
  final Map<String, int> slotRefreshSeconds;

  /// Per-slot scope from the manifest. A slot that is absent defaults to
  /// [PluginSlotScope.conversation]; global slots stay alive and receive no
  /// conversation inputs when the conversation changes.
  final Map<String, PluginSlotScope> slotScopes;

  PluginSlotScope slotScope(String slot) =>
      slotScopes[slot] ?? PluginSlotScope.conversation;

  /// The bundled version when it is newer than [version], else null. A row
  /// shows an update affordance exactly when this is set.
  final String? updateVersion;

  /// The folder no longer matches what was installed — the user edited it.
  /// Refreshed from disk, and marked immediately after a successful file-tool
  /// write; a row can therefore say "already changed" before the next update.
  final bool modified;

  /// The slots this plugin declares, by name — what a host surface asks before
  /// offering the plugin anywhere.
  final List<String> slots;

  /// The actions declared under `selection.actions`, in manifest order.
  ///
  /// The id is what reaches the page as `inputs.action`; title and icon are
  /// what the toolbar draws. Kept here so a selection toolbar can build without
  /// reading the manifest again.
  final List<PluginActionSpec> actions;

  /// Tools the manifest declares, including the optional result-card shape.
  final List<PluginToolSpec> tools;

  /// The version this device has, as the install record knows it.
  final String? version;

  bool get broken => error != null;
  bool get canUpdate => updateVersion != null;

  static List<PluginActionSpec> _selectionActionsOf(PluginManifest? manifest) {
    if (manifest == null) return const <PluginActionSpec>[];
    for (final slot in manifest.slots) {
      if (slot.slot == PluginSlotNames.selectionActions) return slot.actions;
    }
    return const <PluginActionSpec>[];
  }

  /// A copy with one row-level fact changed; the rest stays resolved.
  ///
  /// [name] and [description] are here for a language switch: they are strings
  /// baked at construction, and the row has to be able to say the same plugin in
  /// another language without re-reading the folder.
  PluginSummary copyWith({bool? modified, String? name, String? description}) =>
      PluginSummary(
        id: id,
        name: name ?? this.name,
        description: description ?? this.description,
        installed: installed,
        enabled: enabled,
        availableBuiltin: availableBuiltin,
        iconPath: iconPath,
        error: error,
        slotCount: slotCount,
        hasPanel: hasPanel,
        slotRefreshSeconds: slotRefreshSeconds,
        slotScopes: slotScopes,
        capabilities: capabilities,
        slots: slots,
        actions: actions,
        tools: tools,
        version: version,
        updateVersion: updateVersion,
        modified: modified ?? this.modified,
      );

  static PluginSummary fromEntry(
    PluginEntry entry, {
    required Directory root,
    required bool enabled,
    required bool availableBuiltin,
    String locale = 'en',
    String? version,
    String? updateVersion,
    bool modified = false,
  }) {
    final manifest = entry.manifest;
    final iconPath = manifest == null || manifest.icon.isEmpty
        ? null
        : p.join(root.path, entry.id, manifest.icon);
    return PluginSummary(
      slots: manifest?.slots.map((spec) => spec.slot).toList() ?? const [],
      actions: _selectionActionsOf(manifest),
      tools: manifest?.tools ?? const <PluginToolSpec>[],
      version: version ?? manifest?.version,
      updateVersion: updateVersion,
      modified: modified,
      id: entry.id,
      name: manifest?.displayName(locale) ?? entry.id,
      description: manifest?.displayDescription(locale) ?? '',
      installed: manifest != null,
      enabled: enabled,
      availableBuiltin: availableBuiltin,
      iconPath: iconPath,
      error: entry.error,
      slotCount: manifest?.slots.length ?? 0,
      hasPanel: manifest?.ui.isNotEmpty ?? false,
      capabilities: manifest?.capabilities.toList() ?? const <String>[],
      slotRefreshSeconds: {
        if (manifest != null)
          for (final slot in manifest.slots)
            if (slot.refreshSeconds > 0) slot.slot: slot.refreshSeconds,
      },
      slotScopes: {
        if (manifest != null)
          for (final slot in manifest.slots) slot.slot: slot.scope,
      },
    );
  }

  /// A plugin that is not installed yet: a bundled sample, or the folder the
  /// user just picked. The row and the consent card only need what the manifest
  /// says, and the icon still lives in [folder] (the source directory before an
  /// import, the install location for a sample).
  static PluginSummary fromManifest(
    PluginManifest manifest, {
    required Directory folder,
    String locale = 'en',
    bool availableBuiltin = false,
  }) {
    return PluginSummary(
      id: manifest.id,
      name: manifest.displayName(locale),
      description: manifest.displayDescription(locale),
      installed: false,
      enabled: false,
      availableBuiltin: availableBuiltin,
      iconPath: manifest.icon.isEmpty
          ? null
          : p.join(folder.path, manifest.icon),
      slotCount: manifest.slots.length,
      hasPanel: manifest.ui.isNotEmpty,
      capabilities: manifest.capabilities.toList(),
      actions: _selectionActionsOf(manifest),
      tools: manifest.tools,
      slotRefreshSeconds: {
        for (final slot in manifest.slots)
          if (slot.refreshSeconds > 0) slot.slot: slot.refreshSeconds,
      },
      slotScopes: {for (final slot in manifest.slots) slot.slot: slot.scope},
    );
  }

  /// A sample that is not installed yet: the row still needs a name and a line
  /// of description, which come from the bundled manifest.
  static PluginSummary fromBuiltin(
    PluginManifest manifest, {
    required Directory root,
    String locale = 'en',
  }) {
    return fromManifest(
      manifest,
      folder: Directory(p.join(root.path, manifest.id)),
      locale: locale,
      availableBuiltin: true,
    );
  }
}
