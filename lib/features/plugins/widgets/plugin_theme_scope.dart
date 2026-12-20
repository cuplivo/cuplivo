import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/services/plugins/plugin_display_metrics.dart';
import '../../../core/services/plugins/plugin_page_engines.dart';
import '../../../theme/app_semantic_colors.dart';

/// The nine colours and the text scale a plugin's own page reads.
///
/// The table in `PluginSandbox.themeVariables` says where each name comes from;
/// this is the only place that can see the theme. Semantic colours win over the
/// generated scheme so a panel and the GenUI beside it are the same green.
Map<String, String> pluginThemeTokens(
  ThemeData theme, {
  double textScale = 1.0,
}) {
  final scheme = theme.colorScheme;
  final semantic = theme.extension<AppSemanticColors>();
  String css(Color color) {
    final rgb = (color.toARGB32() & 0x00FFFFFF).toRadixString(16);
    return '#${rgb.padLeft(6, '0')}';
  }

  return <String, String>{
    '--cpl-bg': css(scheme.surface),
    '--cpl-card': css(semantic?.surfaceCard ?? scheme.surfaceContainerLow),
    '--cpl-fg': css(scheme.onSurface),
    '--cpl-sec': css(scheme.onSurfaceVariant),
    '--cpl-line': css(semantic?.hairline ?? scheme.outlineVariant),
    '--cpl-ok': css(semantic?.success ?? scheme.tertiary),
    '--cpl-warn': css(semantic?.warning ?? scheme.error),
    '--cpl-error': css(scheme.error),
    '--cpl-primary': css(scheme.primary),
    '--cpl-text-scale': textScale.toStringAsFixed(3),
  };
}

/// Pushes the app's theme and text scale into every plugin page.
///
/// The app-level WebView host used to do this from `didChangeDependencies`
/// because it sat under the app's `MaterialApp`; now the pages live in ordinary
/// surfaces, so this scope does the one job the host could not give away. It has
/// no visual layer: the theme change travels to live documents as one `evaluate`
/// per page, and to documents composed later through the provider's token map.
class PluginThemeScope extends StatefulWidget {
  const PluginThemeScope({super.key, required this.child});

  final Widget child;

  @override
  State<PluginThemeScope> createState() => _PluginThemeScopeState();
}

class _PluginThemeScopeState extends State<PluginThemeScope> {
  Map<String, String>? _tokens;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    PluginDisplayMetrics.textScale = textScale;
    final tokens = pluginThemeTokens(Theme.of(context), textScale: textScale);
    if (mapEquals(tokens, _tokens)) return;
    _tokens = tokens;
    unawaited(PluginPageEngines.instance.updateTheme(tokens));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
