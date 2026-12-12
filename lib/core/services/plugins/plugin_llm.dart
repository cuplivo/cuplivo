import 'dart:async';

import 'package:Cuplivo/core/services/api/stream/stream_chunk.dart';

import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import 'plugin_model_bindings.dart';

/// The one-shot model call behind the `llm` capability.
///
/// A plugin asks by **role** — "define this word" — never by model. The role's
/// binding decides which model pays, and it is resolved here, at call time, so
/// "follow the chat model" keeps following when the user changes it.
///
/// Nothing is written to a conversation: no message, no assistant, no token
/// count in the chat ledger. A plugin's call is its own request.
class PluginLlm {
  PluginLlm(this._settings, this._bindings);

  final SettingsProvider _settings;
  final PluginModelBindings _bindings;

  /// How long one answer may take. The dispatch budget is the outer bound; this
  /// one exists so a hung request fails as a plugin error rather than as a
  /// timeout that also drops the runtime.
  static const Duration budget = Duration(seconds: 30);

  /// The provider and model [role] currently resolves to, or null when the role
  /// is off, unbound with nothing to fall back to, or the task model is unset.
  Future<({String provider, String modelId})?> resolve(
    String pluginId,
    String roleId,
  ) async {
    final binding =
        await _bindings.get(pluginId, roleId) ??
        const PluginModelBinding.chat();
    switch (binding.source) {
      case PluginModelSource.off:
        return null;
      case PluginModelSource.chat:
        return _chat();
      case PluginModelSource.specific:
        final provider = binding.provider;
        final modelId = binding.modelId;
        if (provider == null || modelId == null) return null;
        return (provider: provider, modelId: modelId);
      case PluginModelSource.task:
        final resolved = _task(binding.task ?? 'translate');
        return resolved ?? _chat();
    }
  }

  ({String provider, String modelId})? _chat() {
    final provider = _settings.currentModelProvider;
    final modelId = _settings.currentModelId;
    if (provider == null || modelId == null) return null;
    return (provider: provider, modelId: modelId);
  }

  /// One of the app's task models. A task that is unset resolves to the chat
  /// model, exactly as the task itself would — a binding to an unset task is not
  /// an error, it is the app's own fallback.
  ({String provider, String modelId})? _task(String task) {
    final (provider, modelId) = switch (task) {
      'translate' => (
        _settings.translateModelProvider,
        _settings.translateModelId,
      ),
      'title' => (_settings.titleModelProvider, _settings.titleModelId),
      'summary' => (_settings.summaryModelProvider, _settings.summaryModelId),
      'compress' => (
        _settings.compressModelProvider,
        _settings.compressModelId,
      ),
      'ocr' => (_settings.ocrModelProvider, _settings.ocrModelId),
      'suggestion' => (
        _settings.suggestionModelProvider,
        _settings.suggestionModelId,
      ),
      _ => (null, null),
    };
    if (provider == null || modelId == null) return null;
    return (provider: provider, modelId: modelId);
  }

  /// Asks the model behind [role] for an answer, or returns null when the role
  /// resolves to nothing. Throws [PluginLlmException] when the request fails, so
  /// the plugin sees a refusal instead of an empty string.
  Future<String?> complete({
    required String pluginId,
    required String roleId,
    required String prompt,
  }) async {
    final target = await resolve(pluginId, roleId);
    if (target == null) return null;

    final config = _settings.getProviderConfig(target.provider);
    final buffer = StringBuffer();
    final done = Completer<String>();

    final stream = ChatApiService.sendMessageStream(
      config: config,
      modelId: target.modelId,
      messages: [
        {'role': 'user', 'content': prompt},
      ],
      requestId: 'plugin-$pluginId-${DateTime.now().microsecondsSinceEpoch}',
      parseMarkdownImageLinks: false,
    );

    late final StreamSubscription<Object?> subscription;
    subscription = stream.listen(
      (chunk) {
        if (chunk is TextDelta) buffer.write(chunk.text);
      },
      onError: (Object error) {
        if (!done.isCompleted) done.completeError(error);
      },
      onDone: () {
        if (!done.isCompleted) done.complete(buffer.toString());
      },
      cancelOnError: true,
    );

    try {
      return await done.future.timeout(budget);
    } on TimeoutException {
      throw const PluginLlmException('the model did not answer in time');
    } finally {
      await subscription.cancel();
    }
  }
}

class PluginLlmException implements Exception {
  const PluginLlmException(this.message);
  final String message;
  @override
  String toString() => message;
}
