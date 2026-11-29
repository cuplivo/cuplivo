import 'dart:typed_data';

import 'plugin_manifest.dart';
import 'plugin_runtime.dart';

/// What `plugin_check` answers: the problems it found, and what it saw.
/// Results carry **data, not prose**: the tool that surfaces them formats the
/// sentence in the user's language, and these strings go to a model, not to a
/// screen. Anything user-visible is an ARB key.
class PluginCheckResult {
  const PluginCheckResult({
    required this.manifest,
    required this.problems,
    this.preview,
  });

  final PluginManifest? manifest;

  /// Field-level messages. Empty means the plugin is installable.
  final List<String> problems;

  /// The GenUI source the script produced, when it got that far.
  final String? preview;

  bool get ok => problems.isEmpty;
}

/// The two read-only creator tools (`plugin_check`, `plugin_try`).
///
/// Both run the script in a throwaway runtime with **no capabilities**: a check
/// must not be able to touch the user's data, so every host call is refused with
/// the same readable error the real gate would give.
class PluginCreator {
  PluginCreator({
    required this.kernel,
    this.timeout = const Duration(seconds: 20),
  });

  final Uint8List kernel;
  final Duration timeout;

  static Future<Map<String, Object?>> _deny(
    String kind,
    Map<String, dynamic> _,
  ) {
    return Future<Map<String, Object?>>.value(<String, Object?>{
      'ok': false,
      'error': 'denied during check: "$kind" needs an installed plugin',
    });
  }

  /// Validates the manifest, then loads the script and renders once.
  Future<PluginCheckResult> check({
    required Map<String, dynamic> manifest,
    required String script,
  }) async {
    final problems = <String>[];
    PluginManifest? parsed;
    try {
      parsed = PluginManifest.fromJson(manifest);
    } on FormatException catch (error) {
      problems.addAll(
        error.message.split('\n').where((line) => line.trim().isNotEmpty),
      );
    }
    if (parsed == null) {
      return PluginCheckResult(manifest: null, problems: problems);
    }

    final runtime = await PluginRuntime.start(
      kernel: kernel,
      pluginId: 'check:${parsed.id}',
      hostCall: _deny,
      timeout: timeout,
    );
    try {
      await runtime.load(script);
      final result = await runtime.call('panel_state');
      if (result['ok'] != true) {
        problems.add('${result['error'] ?? 'panel_state failed'}');
      } else if (parsed.slots.isNotEmpty) {
        final preview = result['result'];
        if (preview is! String) {
          problems.add('panel_state returned no GenUI source');
        } else {
          return PluginCheckResult(
            manifest: parsed,
            problems: problems,
            preview: preview,
          );
        }
      }
    } on PluginRuntimeException catch (error) {
      problems.add(error.message);
    } finally {
      await runtime.dispose();
    }
    return PluginCheckResult(manifest: parsed, problems: problems);
  }

  /// `plugin_try`: same sandbox, but the caller wants the rendered source (and
  /// may pass a different op). Never installs anything.
  Future<PluginCheckResult> tryRender({
    required Map<String, dynamic> manifest,
    required String script,
    String op = 'panel_state',
  }) async {
    final problems = <String>[];
    PluginManifest? parsed;
    try {
      parsed = PluginManifest.fromJson(manifest);
    } on FormatException catch (error) {
      problems.addAll(
        error.message.split('\n').where((line) => line.trim().isNotEmpty),
      );
      return PluginCheckResult(manifest: null, problems: problems);
    }

    final runtime = await PluginRuntime.start(
      kernel: kernel,
      pluginId: 'try:${parsed.id}',
      hostCall: _deny,
      timeout: timeout,
    );
    try {
      await runtime.load(script);
      final result = await runtime.call(op);
      final preview = result['result'];
      if (result['ok'] != true || preview is! String) {
        problems.add('${result['error'] ?? 'no GenUI source'}');
        return PluginCheckResult(manifest: parsed, problems: problems);
      }
      return PluginCheckResult(
        manifest: parsed,
        problems: problems,
        preview: preview,
      );
    } on PluginRuntimeException catch (error) {
      problems.add(error.message);
      return PluginCheckResult(manifest: parsed, problems: problems);
    } finally {
      await runtime.dispose();
    }
  }
}
