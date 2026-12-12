import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/plugin_provider.dart';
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
  const PluginFooterSlot({super.key, this.slot = 'chat.footer'});

  final String slot;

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
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: PluginSlotStrip(
        renderer: host,
        pluginIds: ids,
        slot: widget.slot,
        revision: provider.generatedRevision,
        refreshSeconds: {
          for (final summary in provider.installed)
            if (summary.slotRefreshSeconds[widget.slot] != null)
              summary.id: summary.slotRefreshSeconds[widget.slot]!,
        },
      ),
    );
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
