import 'package:flutter/material.dart';

import '../../../core/services/plugins/plugin_renderer.dart';
import '../../intelligent_ui/widgets/genui_interactions.dart';
import 'plugin_slot_view.dart';

/// The strip a slot renders into: one line per contributing plugin.
///
/// Several plugins may share a slot; they stack with a hairline between them so
/// each stays attributable. An empty list renders nothing at all — a slot with
/// no contributors must not leave a gap (the composer's top edge depends on it).
class PluginSlotStrip extends StatelessWidget {
  const PluginSlotStrip({
    super.key,
    required this.renderer,
    required this.pluginIds,
    this.slot = 'chat.footer',
    this.onAsk,
    this.refreshSeconds = const <String, int>{},
    this.revision = 0,
  });

  final PluginRenderer renderer;
  final List<String> pluginIds;
  final String slot;
  final GenUiAskHandler? onAsk;

  /// Bumped when a host event arrived; each slot asks its plugin again.
  final int revision;

  /// Per-plugin cadence, from the manifest. A plugin that is absent renders
  /// once, which is the right default for a static strip.
  final Map<String, int> refreshSeconds;

  @override
  Widget build(BuildContext context) {
    if (pluginIds.isEmpty) return const SizedBox.shrink();
    final children = <Widget>[];
    for (var index = 0; index < pluginIds.length; index++) {
      if (index > 0) {
        children.add(
          Divider(
            height: 1,
            thickness: 0.5,
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
        );
      }
      children.add(
        PluginSlotView(
          key: ValueKey('${pluginIds[index]}:$slot'),
          host: renderer,
          pluginId: pluginIds[index],
          slot: slot,
          onAsk: onAsk,
          revision: revision,
          refreshSeconds: refreshSeconds[pluginIds[index]],
        ),
      );
    }
    return Column(mainAxisSize: MainAxisSize.min, children: children);
  }
}
