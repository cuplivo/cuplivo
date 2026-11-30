import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/models/api_keys.dart';
import 'package:Cuplivo/core/models/model_spec.dart';
import 'package:Cuplivo/core/models/reasoning_request.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/api/chat_api_helpers.dart';
import 'package:Cuplivo/core/services/api/chat_api_service.dart';
import 'package:Cuplivo/core/services/model_spec/model_spec_resolver.dart';

void main() {
  test('only exact Grok or xAI keys default to the xAI endpoint', () {
    for (final key in ['Grok', 'xAI', 'x.ai']) {
      expect(ProviderConfig.defaultsFor(key).baseUrl, 'https://api.x.ai/v1');
    }
    for (final key in [
      'OpenAI - MaxAI',
      'OpenAI - ngrok',
      'OpenAI - abcx.ai',
    ]) {
      expect(
        ProviderConfig.defaultsFor(key).baseUrl,
        'https://api.openai.com/v1',
        reason: key,
      );
    }
  });

  test('Sean AI enables its four trial models with 入梦 Flash capabilities', () {
    final config = ProviderConfig.defaultsFor('Sean AI');
    expect(config.enabled, isTrue);
    expect(config.providerType, ProviderKind.openai);
    expect(config.baseUrl, 'https://speed.toter.me/v1');
    expect(config.chatPath, '/chat/completions');
    expect(config.useResponseApi, isFalse);
    expect(config.enabledModels, [
      'deepseek-v4.1-flash',
      'deepseek-v4-pro',
      'gemini-3.1-pro',
      '入梦 Flash',
    ]);
    final spec = ModelSpecResolver.instance.spec(config, '入梦 Flash');
    expect(spec.type, ModelType.chat);
    expect(spec.supportsImageInput, isTrue);
    expect(spec.supportsTool, isTrue);
    expect(spec.supportsReasoning, isTrue);
  });

  test('Sean AI uses its trial key only for the built-in HTTPS provider', () {
    final defaults = ProviderConfig.defaultsFor('Sean AI');
    final config = ProviderConfig.fromJson(defaults.toJson());
    expect(config.apiKey, isEmpty);
    final digest = sha256.convert(
      utf8.encode(apiKeyForRequest(config, config.models.first)),
    );
    expect(
      digest.toString(),
      '95b3e4c1bdf66be9be9bedf30f4767286f2ceea4271d3924f2b0e78baec0bd17',
    );
    expect(effectiveApiKey(config.copyWith(apiKey: 'user-key')), 'user-key');
    expect(effectiveApiKey(config.copyWith(id: 'Other')), isEmpty);
    expect(
      effectiveApiKey(config.copyWith(providerType: ProviderKind.google)),
      isEmpty,
    );
    for (final baseUrl in [
      'https://example.test/v1',
      'https://speed.toter.me.example.test/v1',
      'http://speed.toter.me/v1',
      'https://speed.toter.me:8443/v1',
      'https://speed.toter.me',
      'https://speed.toter.me/v2',
    ]) {
      expect(effectiveApiKey(config.copyWith(baseUrl: baseUrl)), isEmpty);
    }
  });

  test('explicit keys and multi-key selection take precedence', () {
    final config = ProviderConfig.defaultsFor(
      'KelivoIN',
    ).copyWith(apiKey: 'user-key');
    expect(effectiveApiKey(config), 'user-key');
    final multiKey = config.copyWith(
      multiKeyEnabled: true,
      apiKeys: [
        ApiKeyConfig(id: 'first', key: 'first-key', createdAt: 1, updatedAt: 1),
        ApiKeyConfig(id: 'next', key: 'next-key', createdAt: 1, updatedAt: 1),
      ],
    );
    expect(effectiveApiKey(multiKey), 'first-key');
    expect(effectiveApiKey(multiKey), 'next-key');
  });

  test('SiliconFlow has no built-in models or fallback credentials', () {
    final config = ProviderConfig.defaultsFor('SiliconFlow');
    expect(config.baseUrl, 'https://api.siliconflow.cn/v1');
    expect(config.models, isEmpty);
    expect(config.modelOverrides, isEmpty);
    for (final id in ['THUDM/GLM-4-9B-0414', 'Qwen/Qwen3-8B']) {
      expect(apiKeyForRequest(config, id), isEmpty);
      expect(
        apiKeyForRequest(config.copyWith(apiKey: 'user-key'), id),
        'user-key',
      );
    }
  });

  test(
    'auto sends tools and OpenAI reasoning controls on chat requests',
    () async {
      final requests = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        expect(request.uri.path, '/v1/chat/completions');
        expect(request.headers.value('authorization'), 'Bearer user-key');
        requests.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>,
        );
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'OK'},
                'finish_reason': 'stop',
              },
            ],
          })}\n\ndata: [DONE]\n\n',
        );
        await request.response.close();
      });
      // An OpenAI-compatible provider whose `auto` model reasons through the
      // effort dialect. Built here rather than borrowed from a retired
      // built-in: the point of the case is the request shape, not the vendor.
      final config = ProviderConfig(
        id: 'auto-provider',
        enabled: true,
        name: 'auto-provider',
        apiKey: 'user-key',
        baseUrl: 'http://${server.address.address}:${server.port}/v1',
        providerType: ProviderKind.openai,
        chatPath: '/chat/completions',
        models: const ['auto'],
        modelOverrides: const {
          'auto': {
            'type': 'chat',
            'input': ['text'],
            'output': ['text'],
            'abilities': ['tool', 'reasoning'],
            'reasoning': {'dialect': 'openaiReasoningEffort'},
          },
        },
      );
      const tools = [
        {
          'type': 'function',
          'function': {
            'name': 'echo',
            'description': 'Echo the input',
            'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
          },
        },
      ];
      for (final level in [ReasoningLevel.high, ReasoningLevel.off]) {
        await ChatApiService.sendMessageStream(
          config: config,
          modelId: 'auto',
          messages: const [
            {'role': 'user', 'content': 'Hello'},
          ],
          tools: tools,
          reasoning: ReasoningRequest(level),
        ).toList();
      }
      expect(requests, hasLength(2));
      expect(requests[0]['reasoning_effort'], 'high');
      expect(requests[1]['reasoning_effort'], 'none');
      for (final request in requests) {
        expect(request['model'], 'auto');
        expect(request['tools'], tools);
        expect(request['stream'], isTrue);
      }
    },
  );
}
