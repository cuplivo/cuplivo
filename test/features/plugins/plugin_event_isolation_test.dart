import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/token_usage.dart';
import 'package:Cuplivo/core/services/plugins/plugin_events.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../support/fake_plugin_engine.dart';

/// One plugin's page is stalled in a render round trip; the other plugin's
/// generated event must still settle and advance `generatedRevision`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory plugins;
  late PluginProvider provider;
  late Map<String, FakePluginEngine> engines;

  Future<void> writePlugin(String id) async {
    final dir = Directory(p.join(plugins.path, id));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': id,
        'name': id,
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
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_event_isolation');
    plugins = Directory(p.join(root.path, 'plugins'));
    await writePlugin('cpl-healthy');
    await writePlugin('cpl-stall');
    engines = <String, FakePluginEngine>{};
    PluginPageEngines.instance.debugCreateEngine = (page, onTerminated) async {
      final engine = FakePluginEngine(key: page);
      engines[page.pluginId] = engine;
      return engine;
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

  Future<void> waitFor(bool Function() condition, String what) async {
    final stopwatch = Stopwatch()..start();
    while (!condition() && stopwatch.elapsed < const Duration(seconds: 8)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: what);
  }

  test('a stalled render cannot freeze another plugin\'s revision', () async {
    final host = provider.client!;
    await host.render('cpl-healthy');
    await host.render('cpl-stall');
    final stalledEngine = engines['cpl-stall']!;
    stalledEngine.stallNextRender();
    var stalledRenderDone = false;
    final stalledRender = host.render('cpl-stall').whenComplete(() {
      stalledRenderDone = true;
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(stalledRenderDone, isFalse);
    final stalledBefore = provider.slotRevision('cpl-stall', 'sidebar.footer');
    final healthyBefore = provider.slotRevision(
      'cpl-healthy',
      'sidebar.footer',
    );

    PluginEvents.instance.emitMessage(
      ChatMessage(
        id: 'm-stall-isolation',
        role: 'assistant',
        conversationId: 'c1',
        content: 'answer',
        timestamp: DateTime(2026, 12, 13, 12),
        providerId: 'deepseek',
        modelId: 'deepseek-v3',
        finishUsage: const TokenUsage(
          promptTokens: 10,
          completionTokens: 2,
          cachedTokens: 0,
          cacheWriteTokens: 0,
        ),
      ),
      conversation: Conversation(id: 'c1', title: '周报草稿'),
    );

    // The healthy plugin's batch finishes at the normal 500 ms flush window.
    // The stalled plugin's page still has the render in flight, so its event is
    // queued behind it. The global revision must move anyway.
    await waitFor(
      () => provider.generatedRevision >= 1,
      'the healthy plugin never settled its event',
    );
    expect(provider.generatedRevision, 1);
    expect(
      provider.slotRevision('cpl-healthy', 'sidebar.footer'),
      healthyBefore + 1,
    );
    expect(
      provider.slotRevision('cpl-stall', 'sidebar.footer'),
      stalledBefore,
      reason: "another plugin's delivery must not move this plugin's slot",
    );
    expect(stalledRenderDone, isFalse);
    expect(
      stalledEngine.scripts.where(
        (script) => script.contains('__cuplivo.emitBatch'),
      ),
      isEmpty,
      reason: 'the stalled page must not be handed the event mid-render',
    );

    // Releasing the render lets the same plugin's event flush and settle too;
    // no other plugin is held back by its stall.
    stalledEngine.releaseRender();
    await stalledRender.timeout(const Duration(seconds: 5));
    await waitFor(
      () => provider.generatedRevision >= 2,
      'the stalled plugin never settled its event after release',
    );
    expect(provider.generatedRevision, 2);
    expect(
      provider.slotRevision('cpl-stall', 'sidebar.footer'),
      stalledBefore + 1,
    );
    expect(
      stalledEngine.scripts.where(
        (script) => script.contains('__cuplivo.emitBatch'),
      ),
      isNotEmpty,
    );
  });
}
