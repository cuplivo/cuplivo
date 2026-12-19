import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../theme/chat_bubble_style.dart';

/// What a plugin may set on a bubble, and the only floor under it.
///
/// Round U-Bubble chose the wide door: every field of
/// [ChatBubbleStyleOverrides], per role. The one thing the host still refuses
/// is text that cannot be read — [minContrast] is WCAG AA for body text, and
/// there is no large-type exemption because the bubble's font size is the
/// user's choice, not something this layer can judge.
///
/// Nothing here is persisted. Styles are recomputed from the plugins that are
/// enabled at the moment of the frame, so disabling one is the whole undo.
class PluginThemeStore {
  /// Where the chat surface reads the merged result. Set by `PluginProvider`,
  /// null in a test or before the plugin layer exists.
  static PluginThemeStore? instance;

  static const double minContrast = 4.5;

  /// The roles a submission may name. A role it does not name keeps the app's
  /// own values — never another role's.
  static const List<String> roles = <String>['user', 'assistant', 'tool'];

  static const Set<String> fields = <String>{
    'backgroundArgbLight',
    'backgroundArgbDark',
    'borderArgbLight',
    'borderArgbDark',
    'textArgbLight',
    'textArgbDark',
    'borderWidth',
    'borderOpacity',
    'cornerRadius',
    'blurSigma',
    'frostedOpacity',
    'solidOpacity',
  };

  static const Map<String, (double, double)> ranges =
      <String, (double, double)>{
        'borderWidth': (0, 8),
        'borderOpacity': (0, 1),
        'cornerRadius': (0, 48),
        'blurSigma': (0, 40),
        'frostedOpacity': (0, 1),
        'solidOpacity': (0, 1),
      };

  /// Accepted tokens per plugin, role → field → value.
  final Map<String, Map<String, Map<String, Object>>> _byPlugin = {};

  /// Enable order: a later plugin overrides an earlier one field by field.
  final List<String> _order = [];

  /// The chat surface a bubble sits on, per brightness, as this app draws it.
  /// Contrast is measured against these when a plugin sets a text colour but
  /// no background, and they are the surface a translucent background is
  /// composed onto. Fixed values on purpose: the check must not depend on
  /// whichever theme happened to be loaded when a plugin was installed.
  static const Color _baseDark = Color(0xFF0F1115);
  static const Color _baseLight = Color(0xFFF6F6F8);
  static const Color _inkDark = Color(0xFFDBE2EE);
  static const Color _inkLight = Color(0xFF1B1D22);

  /// Applies one submission. Returns null on success, or a reason the plugin
  /// can show — including the contrast it measured, so "too low" is actionable.
  String? apply(String pluginId, Map<String, Object?> tokens) {
    final parsed = <String, Map<String, Object>>{};
    for (final entry in tokens.entries) {
      final role = entry.key;
      if (!roles.contains(role)) {
        return 'unknown role "$role" (use ${roles.join(' / ')})';
      }
      final value = entry.value;
      if (value is! Map) return 'role "$role" must be an object';
      final fields = <String, Object>{};
      for (final field in value.entries) {
        final name = field.key.toString();
        if (!PluginThemeStore.fields.contains(name)) {
          return 'unknown field "$name"';
        }
        final result = _parse(name, field.value);
        if (result is String) return '$role.$name: $result';
        fields[name] = result;
      }
      if (fields.isEmpty) return 'role "$role" sets nothing';
      parsed[role] = fields;
    }
    if (parsed.isEmpty) return 'no roles were given';

    final contrast = _contrastProblem(parsed);
    if (contrast != null) return contrast;

    _byPlugin[pluginId] = parsed;
    if (!_order.contains(pluginId)) _order.add(pluginId);
    return null;
  }

  /// Forgets one plugin's tokens. Called when it is disabled, updated or
  /// removed; the next frame draws the app's own values again.
  void remove(String pluginId) {
    _byPlugin.remove(pluginId);
    _order.remove(pluginId);
  }

  void clear() {
    _byPlugin.clear();
    _order.clear();
  }

  /// The merged overrides for [target], or null when no enabled plugin said
  /// anything about it. Field-merged across plugins in enable order.
  ChatBubbleStyleOverrides? overridesFor(ChatBubbleStyleTarget target) {
    final role = switch (target) {
      ChatBubbleStyleTarget.user => 'user',
      ChatBubbleStyleTarget.assistant => 'assistant',
      ChatBubbleStyleTarget.thinkingToolCard => 'tool',
    };
    Map<String, Object> merged = const {};
    for (final pluginId in _order) {
      final fields = _byPlugin[pluginId]?[role];
      if (fields == null) continue;
      merged = <String, Object>{...merged, ...fields};
    }
    if (merged.isEmpty) return null;
    int? color(String name) => merged[name] as int?;
    double? number(String name) => merged[name] as double?;
    return ChatBubbleStyleOverrides(
      backgroundArgbLight: color('backgroundArgbLight'),
      backgroundArgbDark: color('backgroundArgbDark'),
      borderArgbLight: color('borderArgbLight'),
      borderArgbDark: color('borderArgbDark'),
      textArgbLight: color('textArgbLight'),
      textArgbDark: color('textArgbDark'),
      borderWidth: number('borderWidth'),
      borderOpacity: number('borderOpacity'),
      cornerRadius: number('cornerRadius'),
      blurSigma: number('blurSigma'),
      frostedOpacity: number('frostedOpacity'),
      solidOpacity: number('solidOpacity'),
    );
  }

  /// One field: numbers carry their bounds, colours accept `#rrggbb` or an
  /// 0xAARRGGBB integer. Returns the value or a reason.
  Object _parse(String name, Object? raw) {
    final range = ranges[name];
    if (range != null) {
      final value = raw is num ? raw.toDouble() : double.tryParse('$raw');
      if (value == null || value.isNaN || value.isInfinite) {
        return 'expected a number';
      }
      if (value < range.$1 || value > range.$2) {
        return '$value is outside ${range.$1}–${range.$2}';
      }
      return value;
    }
    if (raw is int) return raw | 0xFF000000;
    if (raw is String) {
      final hex = raw.trim().replaceFirst('#', '');
      if (RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(hex)) {
        return int.parse('ff$hex', radix: 16);
      }
      if (RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(hex)) {
        return int.parse(hex, radix: 16);
      }
      return 'expected #rrggbb, got "$raw"';
    }
    return 'expected a colour';
  }

  String? _contrastProblem(Map<String, Map<String, Object>> parsed) {
    for (final role in parsed.keys) {
      final fields = parsed[role]!;
      for (final dark in <bool>[false, true]) {
        final suffix = dark ? 'Dark' : 'Light';
        final background = fields['backgroundArgb$suffix'] as int?;
        final text =
            (fields['textArgb$suffix'] as int?) ??
            (dark ? _inkDark : _inkLight).toARGB32();
        final base = dark ? _baseDark : _baseLight;
        // A bubble can be translucent: the colour the user sees is the declared
        // one laid over the chat surface at the declared opacity. Measuring the
        // raw ARGB would call a half-transparent black "black" when it is grey.
        final declared =
            (fields['solidOpacity'] as double?) ??
            (fields['frostedOpacity'] as double?);
        final opacity = (declared ?? 1.0).clamp(0.0, 1.0);
        final filled = background == null
            ? base
            : Color.alphaBlend(
                Color(background).withValues(alpha: opacity),
                base,
              );
        final ratio = _contrast(Color(text), filled);
        if (ratio + 0.001 < minContrast) {
          return 'contrast ${ratio.toStringAsFixed(1)}, minimum '
              '${minContrast.toStringAsFixed(1)} '
              '($role, ${dark ? 'dark' : 'light'})';
        }
      }
    }
    return null;
  }

  static double _contrast(Color a, Color b) {
    final la = _luminance(a);
    final lb = _luminance(b);
    final hi = math.max(la, lb);
    final lo = math.min(la, lb);
    return (hi + 0.05) / (lo + 0.05);
  }

  static double _luminance(Color color) {
    double channel(double value) {
      return value <= 0.03928
          ? value / 12.92
          : math.pow((value + 0.055) / 1.055, 2.4).toDouble();
    }

    return 0.2126 * channel(color.r) +
        0.7152 * channel(color.g) +
        0.0722 * channel(color.b);
  }
}
