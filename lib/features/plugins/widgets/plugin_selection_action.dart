import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../shared/widgets/app_selection_area.dart';
import '../../../shared/widgets/custom_bottom_sheet.dart';
import '../../../utils/platform_utils.dart';
import '../pages/plugin_panel_page.dart';
import '../providers/plugin_provider.dart';
import 'plugin_slot_view.dart';

/// Runs one `selection.actions` contribution and shows what it produced.
///
/// The result is a GenUI surface, so the same widget every other slot uses
/// renders it — the plugin decides what the answer looks like, which is the
/// whole point of the slot. Desktop shows it in a dialog because a desktop never
/// opens a sheet; mobile shows a sheet.
/// The selection actions every selection surface can offer, in manifest order.
///
/// Read surfaces attach this (chat message, tool detail, Markdown preview,
/// skill detail, GenUI source, translation output, Markdown export preview and
/// the playground). Copy-only surfaces deliberately do not: `select_copy_dialog`,
/// `select_copy_page`, `select_copy_sheet` and `message_export_sheet` exist to
/// choose a range and copy it; plugin actions would compete with that one job.
/// Empty when there is no plugin provider (a widget test, the playground), so
/// a caller can pass this unconditionally. A plugin with no declared actions
/// contributes nothing; one plugin with three contributes three entries.
List<AppSelectionPluginAction> pluginSelectionActions(BuildContext context) {
  final provider = context.read<PluginProvider?>();
  if (provider == null) return const <AppSelectionPluginAction>[];
  final locale = Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? 'en';
  return <AppSelectionPluginAction>[
    for (final plugin in provider.selectionActions)
      for (final action in plugin.actions)
        AppSelectionPluginAction(
          id: action.id,
          label: action.title(locale),
          iconPath: provider.actionIconPath(plugin.id, action.icon),
          onTap: (text) => showPluginSelectionAction(
            context,
            pluginId: plugin.id,
            actionId: action.id,
            text: text,
          ),
        ),
  ];
}

/// What a selection action page receives as `config.inputs`.
///
/// `action` is the manifest action id. Two actions of one plugin are otherwise
/// indistinguishable: `text` and `slot` are identical for both.
Map<String, Object?> pluginSelectionActionInputs({
  required String text,
  required String actionId,
}) => <String, Object?>{
  'text': text,
  'action': actionId,
  'slot': PluginSlotNames.selectionActions,
};

Future<void> showPluginSelectionAction(
  BuildContext context, {
  required String pluginId,
  required String actionId,
  required String text,
}) async {
  final provider = context.read<PluginProvider>();
  // "Open the word book" from inside the result: the page push needs this
  // context, and the provider only knows the plugin id. The opener lives only
  // for this selection-action surface; leaving it behind would let a footer use
  // a stale route opener after the sheet/dialog is gone.
  bool openPanel(String id) {
    // Only this action's own plugin may consume the opener; a footer or another
    // plugin calling open_panel while the sheet is up must not navigate here.
    if (id != pluginId) return false;
    // The plugin's page is a normal route now (round U-WebView-Host A); its
    // body hosts the document the runtime already holds, so this is not a
    // second document either.
    if (!context.mounted) return false;
    unawaited(
      openPluginPageRoute(
        context,
        pluginId: id,
        title: provider.nameOf(id) ?? '',
      ),
    );
    return true;
  }

  try {
    final host = await provider.renderer();
    if (!context.mounted) return;

    final surface = SizedBox(
      width: double.infinity,
      child: PluginSlotView(
        host: host,
        pluginId: pluginId,
        slot: PluginSlotNames.selectionActions,
        inputs: pluginSelectionActionInputs(text: text, actionId: actionId),
      ),
    );

    provider.openPanel = openPanel;
    if (PlatformUtils.isDesktopTarget) {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Padding(padding: const EdgeInsets.all(16), child: surface),
          ),
        ),
      );
      return;
    }
    final provider0 = context.read<PluginProvider>();
    await showCustomBottomSheet<void>(
      context: context,
      title: provider0.nameOf(pluginId) ?? '',
      builder: (sheetContext, scrollController) =>
          SingleChildScrollView(controller: scrollController, child: surface),
    );
  } finally {
    // Only clear the opener this call installed; a concurrently opened surface
    // owns its own.
    if (identical(provider.openPanel, openPanel)) {
      provider.openPanel = null;
    }
  }
}
