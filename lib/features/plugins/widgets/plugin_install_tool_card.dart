import 'package:flutter/material.dart';

import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../core/services/plugins/plugin_manifest.dart';
import 'plugin_capability_labels.dart';

/// The expanded body of a pending `plugin_install` call.
///
/// The generic tool card shows the first two arguments; for an install those are
/// a draft id and nothing the user can judge. So this body names the plugin and
/// lists exactly what is being granted: capabilities in the same sentences the
/// detail page uses, the model roles it will call, and the hosts its manifest
/// declares. The ✓ / × buttons are the generic ones, unchanged.
///
/// Everything here comes from parsed manifest fields; no text the model wrote is
/// presented as a description of what the plugin does.
class PluginInstallToolBody extends StatelessWidget {
  const PluginInstallToolBody({super.key, required this.arguments});

  final Map<String, dynamic> arguments;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final name = (arguments['name'] ?? '').toString();
    final id = (arguments['id'] ?? '').toString();
    final version = (arguments['version'] ?? '').toString();
    final replaces = arguments['replaces']?.toString();
    final capabilities =
        (arguments['capabilities'] as List?)
            ?.map((value) => '$value')
            .toList(growable: false) ??
        const <String>[];
    final roles =
        (arguments['modelRoles'] as List?)
            ?.map((value) => '$value')
            .where((value) => value.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final hosts =
        (arguments['httpAllow'] as List?)
            ?.map((value) => '$value')
            .where((value) => value.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];

    final small = theme.textTheme.bodySmall ?? const TextStyle(fontSize: 12);
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$name ($id) $version',
            style: small.copyWith(
              fontWeight: FontWeight.w600,
              color: theme.colorScheme.onSurface,
            ),
          ),
          if (replaces != null && replaces.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                l10n.pluginCreatorReplaces(replaces),
                style: small.copyWith(color: theme.hintColor),
              ),
            ),
          for (final capability in capabilities.toList()..sort())
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 5, right: 8),
                    child: SizedBox(
                      width: 4,
                      height: 4,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      pluginCapabilityLabel(l10n, capability),
                      style: small,
                    ),
                  ),
                ],
              ),
            ),
          if (capabilities.contains(PluginCapabilities.footer))
            _Line(
              icon: Lucide.info,
              text: l10n.pluginConsentFooter,
              color: theme.hintColor,
              style: small.copyWith(color: theme.hintColor),
            ),
          if (roles.isNotEmpty)
            _Line(
              icon: Lucide.Sparkles,
              text: l10n.pluginConsentModels(roles.join(', ')),
              color: theme.colorScheme.primary,
              style: small,
            ),
          if (hosts.isNotEmpty)
            _Line(
              icon: Lucide.Globe,
              text: l10n.pluginCreatorHttpHosts(hosts.join(', ')),
              color: theme.hintColor,
              style: small.copyWith(color: theme.hintColor),
            ),
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line({
    required this.icon,
    required this.text,
    required this.color,
    required this.style,
  });

  final IconData icon;
  final String text;
  final Color color;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 13, color: color),
          ),
          const SizedBox(width: 7),
          Expanded(child: Text(text, style: style)),
        ],
      ),
    );
  }
}
