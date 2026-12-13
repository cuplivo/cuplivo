import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/plugins/plugin_manifest.dart';
import '../../../shared/widgets/custom_bottom_sheet.dart';
import '../../../utils/platform_utils.dart';
import '../providers/plugin_provider.dart';
import 'plugin_web_host.dart';
import 'plugin_slot_view.dart';

/// Runs one `selection.actions` contribution and shows what it produced.
///
/// The result is a GenUI surface, so the same widget every other slot uses
/// renders it — the plugin decides what the answer looks like, which is the
/// whole point of the slot. Desktop shows it in a dialog because a desktop never
/// opens a sheet; mobile shows a sheet.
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
  // context, and the provider only knows the plugin id.
  provider.openPanel = (id) {
    // The panel is the plugin's own page made visible, not a route: pushing one
    // would mount a second document (round U-Panel-Surface).
    PluginWebHostState.instance?.openPanel(id, title: provider.nameOf(id));
  };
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
}
