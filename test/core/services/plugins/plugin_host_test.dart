import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:Cuplivo/core/services/plugins/plugin_runtime.dart';

Future<void> writePlugin(
  Directory root,
  String id, {
  required String script,
  List<String> capabilities = const [],
}) async {
  final dir = Directory(p.join(root.path, id));
  await dir.create(recursive: true);
  await File(p.join(dir.path, 'plugin.json')).writeAsString(
    jsonEncode(<String, Object?>{
      'schema': 1,
      'id': id,
      'name': id,
      'description': '测试插件',
      'version': '0.1.0',
      'api': 1,
      'runtime': 'lua',
      'entry': 'main.lua',
      'capabilities': capabilities,
    }),
  );
  await File(p.join(dir.path, 'main.lua')).writeAsString(script);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Uint8List kernel;
  late Directory temp;
  late Directory plugins;

  setUpAll(() async {
    final data = await rootBundle.load('assets/plugins/lua.wasm');
    kernel = data.buffer.asUint8List();
  });

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('host_test');
    plugins = Directory(p.join(temp.path, 'plugins'));
    await plugins.create(recursive: true);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test(
    'renders a slot, and the second render reuses the same Lua state',
    () async {
      await writePlugin(
        plugins,
        'cpl-counter',
        script: '''
local calls = 0
function panel_state()
  calls = calls + 1
  return cuplivo.genui({
    type = 'Row',
    children = {
      { type = 'Text', text = 'call ' .. calls },
      { type = 'Badge', text = '1.2M tok', tone = 'neutral' },
    },
  })
end
''',
      );
      final host = PluginHost(
        catalog: PluginCatalog(directory: plugins),
        kernel: kernel,
        timeout: const Duration(minutes: 3),
      );
      addTearDown(host.dispose);

      final first = await host.render('cpl-counter');
      expect(first.split('\n').first, 'ui 1 catalog "kelivo.native/1"');
      expect(first, contains('call 1'));
      expect(first, contains('1.2M tok'));

      // Same isolate, same globals: a fresh state would render "call 1" again.
      expect(await host.render('cpl-counter'), contains('call 2'));
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test('a denied call surfaces as a plugin-side error', () async {
    await writePlugin(
      plugins,
      'cpl-nostore',
      script: '''
function panel_state()
  local value = cuplivo.store('get', 'k')
  return cuplivo.genui({ type = 'Text', text = tostring(value) })
end
''',
    );
    final host = PluginHost(
      catalog: PluginCatalog(directory: plugins),
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    addTearDown(host.dispose);

    await expectLater(
      host.render('cpl-nostore'),
      throwsA(
        isA<PluginHostException>()
            .having((e) => e.code, 'code', PluginHostErrorCode.failed)
            .having(
              (e) => e.detail,
              'detail',
              contains('requires the "storage" capability'),
            ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a broken manifest is reported without starting a runtime', () async {
    final dir = Directory(p.join(plugins.path, 'cpl-broken'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode({
        'schema': 1,
        'id': 'cpl-broken',
        'name': 'Broken',
        'description': '测试插件',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'wasm',
        'entry': 'main.lua',
        'capabilities': <String>[],
      }),
    );
    final host = PluginHost(
      catalog: PluginCatalog(directory: plugins),
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    addTearDown(host.dispose);

    await expectLater(
      host.render('cpl-broken'),
      throwsA(
        isA<PluginHostException>()
            .having((e) => e.code, 'code', PluginHostErrorCode.brokenManifest)
            .having(
              (e) => e.detail,
              'detail',
              contains('runtime must be "lua"'),
            ),
      ),
    );
  });

  test('a disabled plugin refuses to render', () async {
    await writePlugin(
      plugins,
      'cpl-off',
      script: '''
function panel_state()
  return cuplivo.genui({ type = 'Text', text = 'on' })
end
''',
    );
    final catalog = PluginCatalog(directory: plugins);
    final host = PluginHost(catalog: catalog, kernel: kernel);
    addTearDown(host.dispose);
    await catalog.setEnabled('cpl-off', false);
    await expectLater(
      host.render('cpl-off'),
      throwsA(
        isA<PluginHostException>().having(
          (e) => e.code,
          'code',
          PluginHostErrorCode.disabled,
        ),
      ),
    );
  });

  test('the shipped usage sample renders from its own ledger', () async {
    final catalog = PluginCatalog(directory: plugins);
    await catalog.installBuiltin('cpl-token-ratio');

    // The host appends to <id>/data/ledger/; seed one record and its summary.
    final now = DateTime.now();
    final day =
        '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
    final ledger = Directory(
      p.join(plugins.path, 'cpl-token-ratio', 'data', 'ledger'),
    );
    await ledger.create(recursive: true);
    await File(p.join(ledger.path, '$day.json')).writeAsString(
      '[{"at":1,"input":40,"output":20,"cacheRead":60,'
      '"cacheWrite":5,"total":125}]',
    );
    // The footer reads the host-written summary, not the growing day file.
    await File(p.join(ledger.path, '$day.sum.json')).writeAsString(
      '{"count":1,"input":40,"output":20,"cacheRead":60,'
      '"cacheWrite":5,"total":125}',
    );

    final host = PluginHost(
      catalog: catalog,
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    addTearDown(host.dispose);

    final source = await host.render('cpl-token-ratio');
    expect(source, contains('125 tokens'));
    expect(source, contains('后切换'));
    // U-Footer: one line, no ratio.
    expect(source, isNot(contains('命中')));
    expect(source, isNot(contains('Row(')));
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('a selection action gets the text it was invoked for', () async {
    final catalog = PluginCatalog(directory: plugins);
    await catalog.installBuiltin('cpl-new-words');
    final host = PluginHost(
      catalog: catalog,
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    addTearDown(host.dispose);

    // The slot and its input are the whole contract: the plugin reads
    // `config.slot` and `config.inputs.text`, and writes what it keeps.
    final source = await host.render(
      'cpl-new-words',
      slot: 'selection.actions',
      inputs: const <String, Object?>{
        'text': 'Serendipity is a happy accident.',
      },
    );
    expect(source, contains('Serendipity'));
    expect(source, contains('已记下'));

    final stored = File(
      p.join(plugins.path, 'cpl-new-words', 'data', 'words.json'),
    );
    expect(await stored.exists(), isTrue);
    expect(await stored.readAsString(), contains('Serendipity'));

    // The same plugin, asked for its panel, now has one word due today.
    final panel = await host.render('cpl-new-words', slot: 'panel');
    expect(panel, contains('今天要复习 · 1'));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('a stop during a start leaves no isolate behind', () async {
    await writePlugin(
      plugins,
      'cpl-race',
      script:
          "function panel_state() return cuplivo.genui({type='Text', text='up'}) end",
    );
    final host = PluginHost(
      catalog: PluginCatalog(directory: plugins),
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    addTearDown(host.dispose);

    // Disabling while the isolate is still coming up used to leave it running
    // with a gate nobody could revoke: the start landed after `stop` returned.
    final first = host.render('cpl-race');
    // Wait until the start is genuinely in flight, rather than racing the
    // microtasks that lead to it — a stop before it begins is a different
    // case, and a legitimate one.
    for (var i = 0; i < 200 && !host.isStarting('cpl-race'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      host.isStarting('cpl-race'),
      isTrue,
      reason: 'the start never began',
    );
    final stopping = host.stop('cpl-race');
    await expectLater(first, throwsA(isA<PluginHostException>()));
    await stopping;

    // And the plugin is not poisoned: a later render starts it clean.
    final again = await host.render('cpl-race');
    expect(again, contains('ui 1'));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('a runtime past the guest memory cap is named and refused', () {
    // The watchdog itself (one comparison at a dispatch boundary) is wired in
    // `_WasmKernel.invoke`; what is worth testing is the verdict, because
    // growing a Lua string past 64 MiB takes minutes in wasd and no one would
    // keep such a test.
    expect(guestMemoryBreach(4 * 1024 * 1024, 'cpl-x'), isNull);
    expect(
      guestMemoryBreach(PluginRuntime.maxGuestMemoryBytes, 'cpl-x'),
      isNull,
      reason: 'the cap itself is inside the cap',
    );
    final breach = guestMemoryBreach(
      PluginRuntime.maxGuestMemoryBytes + 1,
      'cpl-hungry',
    );
    expect(breach, isNotNull);
    expect(breach, contains('cpl-hungry'));
    expect(breach, contains('64 MiB'));
    expect(breach, contains('memory_limit'));
  });

  test('the word book uses the model when one is wired', () async {
    final catalog = PluginCatalog(directory: plugins);
    await catalog.installBuiltin('cpl-new-words');
    final prompts = <String>[];
    final host = PluginHost(
      catalog: catalog,
      kernel: kernel,
      timeout: const Duration(minutes: 3),
      // Stands in for the app: the gate only knows the shape of the answer.
      complete: (pluginId, prompt, role) async {
        prompts.add(prompt);
        return '1) serendipity\n'
            '2) 意外发现美好事物的能力 | the occurrence of a happy discovery\n'
            '3) 词源助记：源自《锡兰三王子》的童话\n';
      },
    );
    addTearDown(host.dispose);

    final source = await host.render(
      'cpl-new-words',
      slot: 'selection.actions',
      inputs: const <String, Object?>{
        'text': 'Serendipity is a happy accident.',
      },
    );

    // The prompt reached the model, and the plugin drew the three lines it was
    // designed around rather than the two-line fallback.
    expect(prompts, hasLength(1));
    expect(prompts.single, contains('Serendipity'));
    expect(source, contains('意外发现美好事物的能力'));
    expect(source, contains('词源助记'));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('a failed render drops the runtime, so the next one rebuilds', () async {
    await writePlugin(
      plugins,
      'cpl-flaky',
      script: 'function panel_state() error("boom") end',
    );
    final host = PluginHost(
      catalog: PluginCatalog(directory: plugins),
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    addTearDown(host.dispose);

    await expectLater(
      host.render('cpl-flaky'),
      throwsA(isA<PluginHostException>()),
    );

    // Fixing the script must be enough: a kept runtime would still hold the
    // broken one and fail for the rest of the session.
    await File(p.join(plugins.path, 'cpl-flaky', 'main.lua')).writeAsString(
      'function panel_state() return cuplivo.genui({type="Text", text="ok"}) end',
    );
    final source = await host.render('cpl-flaky');
    expect(source, contains('Text'));
    expect(source, contains('ok'));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
