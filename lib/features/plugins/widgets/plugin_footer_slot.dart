import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/chat/chat_service.dart';
import '../providers/plugin_provider.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import 'plugin_slot_strip.dart';

/// The plugin strip for one slot, at the bottom of the assistant column
/// (U-Footer).
///
/// Watches the provider, so installing, disabling or removing a plugin is
/// reflected without leaving the chat. Nothing here blocks the composer: while
/// the question is in flight the strip occupies zero height.
///
/// A tree without a [PluginProvider] (every test that mounts the composer, and
/// any future surface that does not own plugin services) simply gets nothing:
/// the composer must never depend on the plugin layer existing.
class PluginFooterSlot extends StatefulWidget {
  const PluginFooterSlot({
    super.key,
    this.slot = PluginSlotNames.sidebarFooter,
    this.padding = const EdgeInsets.fromLTRB(12, 0, 12, 4),
    this.inputs = const <String, Object?>{},
  });

  final String slot;
  final EdgeInsetsGeometry padding;
  final Map<String, Object?> inputs;

  @override
  State<PluginFooterSlot> createState() => _PluginFooterSlotState();
}

class _PluginFooterSlotState extends State<PluginFooterSlot> {
  List<String>? _ids;
  String? _signature;
  bool _inFlight = false;
  bool _reloadPending = false;

  @override
  Widget build(BuildContext context) {
    final provider = _providerOf(context);
    if (provider == null) return const SizedBox.shrink();
    // Only this footer listens to the conversation pointer; the drawer above it
    // has its own subscription and is not rebuilt when the chat changes.
    final conversation = _conversationOf(context);
    // Any change to the installed set (id, enabled) invalidates the answer.
    final signature = [
      for (final summary in provider.installed)
        '${summary.id}:${summary.enabled}',
    ].join(',');
    if (signature != _signature) {
      _signature = signature;
      _ids = null;
      _scheduleLoad(provider);
    }

    final ids = _ids;
    if (ids == null || ids.isEmpty) return const SizedBox.shrink();
    final host = provider.client;
    if (host == null) return const SizedBox.shrink();
    final baseInputs = widget.inputs;
    final conversationInputs =
        conversation != null &&
            PluginSlotNames.sessionSlots.contains(widget.slot)
        ? <String, Object?>{
            'conversationId': conversation.id,
            'conversationTitle': conversation.title,
          }
        : const <String, Object?>{};
    return Padding(
      padding: widget.padding,
      child: PluginSlotStrip(
        renderer: host,
        pluginIds: ids,
        slot: widget.slot,
        revision: provider.generatedRevision,
        revisions: {
          for (final id in ids) id: provider.slotRevision(id, widget.slot),
        },
        inputs: baseInputs,
        inputsByPlugin: <String, Map<String, Object?>>{
          for (final id in ids)
            id: provider.slotScopeFor(id, widget.slot) == PluginSlotScope.global
                ? baseInputs
                : <String, Object?>{...baseInputs, ...conversationInputs},
        },
        refreshSeconds: {
          for (final summary in provider.installed)
            if (summary.slotRefreshSeconds[widget.slot] != null)
              summary.id: summary.slotRefreshSeconds[widget.slot]!,
        },
      ),
    );
  }

  /// The conversation currently on screen, or null when there is none (and
  /// when this tree has no [ChatService] at all, as a widget test of the
  /// composer may not).
  ({String id, String title})? _conversationOf(BuildContext context) {
    return context.select<ChatService?, ({String id, String title})?>((chat) {
      final id = chat?.currentConversationId;
      if (chat == null || id == null || id.isEmpty) return null;
      return (id: id, title: chat.getConversation(id)?.title ?? '');
    });
  }

  /// Null when no provider is above this widget.
  PluginProvider? _providerOf(BuildContext context) {
    try {
      return context.watch<PluginProvider>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  void _scheduleLoad(PluginProvider provider) {
    if (_inFlight) {
      // A change landed while the answer was in flight: ask again once it
      // returns, otherwise the stale answer would stand for the whole session.
      _reloadPending = true;
      return;
    }
    _inFlight = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final ids = await provider.pluginsForSlot(widget.slot);
        if (!mounted) return;
        setState(() => _ids = ids);
      } catch (_) {
        if (!mounted) return;
        setState(() => _ids = const <String>[]);
      } finally {
        _inFlight = false;
        if (_reloadPending && mounted) {
          _reloadPending = false;
          setState(() {
            _signature = null;
          });
        }
      }
    });
  }
}
