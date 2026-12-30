import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/token_usage.dart';
import 'package:Cuplivo/core/services/plugins/plugin_events.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_usage_ledger.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../support/fake_plugin_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory plugins;
  late PluginProvider provider;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_generated_test');
    plugins = Directory(p.join(root.path, 'plugins'));
    final dir = Directory(p.join(plugins.path, 'cpl-events'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-events',
        'name': 'Events',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': ['events', 'usage', 'footer', 'storage'],
        'contributes': {
          'slots': [
            {'slot': 'sidebar.footer'},
          ],
        },
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString(
      'function render() { return "root = Text(text=\\"ok\\")"; }',
    );
    PluginPageEngines.instance.debugCreateEngine = (page, onTerminated) async {
      return FakePluginEngine(key: page);
    };
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
    );
    await provider.refresh();
  });

  tearDown(() async {
    provider.dispose();
    await PluginPageEngines.instance.debugReset();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'generatedRevision moves only after the event batch was evaluated',
    () async {
      final host = provider.client!;
      await host.render('cpl-events', slot: 'sidebar.footer');
      final engineForPage = PluginPageEngines.instance.mountedKeys;
      expect(engineForPage, hasLength(1));
      // The fake engine the client really mounted (the debug hook built it).
      // The render has answered, so the runtime is live.
      final at = DateTime(2026, 12, 13, 12);
      var sawEventAtBump = false;
      var renderedAfterBump = false;
      final bumped = Completer<void>();
      provider.addListener(() {
        if (provider.generatedRevision == 0 || bumped.isCompleted) return;
        // The debug hook built this engine; the evaluation of the batch set
        // sawEvent before the provider's listener could run.
        sawEventAtBump = _engineOf(provider).sawEvent;
        host.render('cpl-events', slot: 'sidebar.footer').then((_) {
          renderedAfterBump = true;
          if (!bumped.isCompleted) bumped.complete();
        });
      });

      PluginEvents.instance.emitMessage(
        ChatMessage(
          id: 'm1',
          role: 'assistant',
          conversationId: 'c1',
          content: 'answer',
          timestamp: at,
          providerId: 'deepseek',
          modelId: 'deepseek-v3',
          finishUsage: const TokenUsage(
            promptTokens: 100,
            completionTokens: 20,
            cachedTokens: 60,
            cacheWriteTokens: 5,
          ),
        ),
        conversation: Conversation(id: 'c1', title: '周报草稿', assistantId: 'a1'),
      );
      await bumped.future.timeout(const Duration(seconds: 5));

      expect(sawEventAtBump, isTrue);
      expect(renderedAfterBump, isTrue);
      final mounted = _engineOf(provider);
      final scripts = mounted.scripts;
      final emitIndex = scripts.lastIndexWhere(
        (script) => script.contains('__cuplivo.emitBatch'),
      );
      final renderIndex = scripts.lastIndexWhere(
        (script) => script.contains('__cuplivo.render'),
      );
      expect(emitIndex, isNonNegative);
      expect(renderIndex, greaterThan(emitIndex));
      expect(mounted.loads, 1, reason: 'no document reload for an event');

      final summary = File(
        p.joinAll([
          plugins.path,
          'cpl-events',
          'data',
          ...PluginUsageLedger.summaryKeyFor(at).split('/'),
        ]),
      );
      expect(summary.existsSync(), isTrue);
      final decoded = jsonDecode(await summary.readAsString()) as Map;
      expect(decoded['count'], 1);
    },
  );

  test(
    'ui.invalidate marks one declared slot dirty, throttled across live pages',
    () async {
      final host = provider.client!;
      await host.render('cpl-events', slot: 'sidebar.footer');
      final secondKey = PluginRuntimeKey.conversation('cpl-events', 'conv-1');
      await host.renderInstance(secondKey, slot: 'sidebar.footer');
      final mounted = _engineOf(provider);
      final other = host.runtimeForKey(secondKey)!.view as FakePluginEngine;
      Future<Map<String, Object?>> invalidate(
        FakePluginEngine engine,
        String slot,
      ) async {
        final answer = await engine.handler!(<String, Object?>{
          'kind': 'call',
          'op': 'ui',
          'payload': <String, Object?>{'action': 'invalidate', 'slot': slot},
        });
        return (answer! as Map).cast<String, Object?>();
      }

      final before = provider.slotRevision('cpl-events', 'sidebar.footer');
      final first = await invalidate(mounted, 'sidebar.footer');
      expect(first['ok'], isTrue);
      expect(first['result'], isTrue);
      expect(provider.slotRevision('cpl-events', 'sidebar.footer'), before + 1);

      // The second live page of the same plugin shares the 2 s rule.
      final second = await invalidate(other, 'sidebar.footer');
      expect(second['ok'], isTrue);
      expect(second['result'], isFalse);
      expect(provider.slotRevision('cpl-events', 'sidebar.footer'), before + 1);

      final undeclared = await invalidate(mounted, 'composer.header');
      expect(undeclared['ok'], isFalse);
      expect(undeclared['error'], contains('not declared by this plugin'));
      expect(mounted.loads, 1, reason: 'invalidate never reloads the page');
      expect(other.loads, 1, reason: 'the second page is not reloaded either');
    },
  );
}

/// The engine the provider's single runtime mounted. The test's debug hook
/// makes exactly one, so reading it from the pool keeps this file from caching
/// a second object that is not the one the client evaluates.
FakePluginEngine _engineOf(PluginProvider provider) {
  final client = provider.client!;
  final runtime = client.runtimeFor('cpl-events');
  final view = runtime!.view;
  expect(view, isA<FakePluginEngine>());
  return view as FakePluginEngine;
}
