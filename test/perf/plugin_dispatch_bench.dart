import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// What one dispatch costs, in the mode the suite runs in (JIT, no AOT).
///
/// Not a test: nothing here asserts, so it cannot fail. `flutter test` skips it
/// because the name does not end in `_test.dart`; run it by hand —
///
///     flutter test test/perf/plugin_dispatch_bench.dart
///
/// The number that matters is the *first* render (kernel boot) against the
/// steady-state ones, because a footer renders on a timer and a panel renders
/// when opened: if a steady render costs single-digit milliseconds even in
/// debug, the interpreter is not the thing to rewrite.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Uint8List kernel;
  late Directory temp;
  late Directory plugins;

  setUpAll(() async {
    final data = await rootBundle.load('assets/plugins/lua.wasm');
    kernel = data.buffer.asUint8List();
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<void> install(String id, String script, List<String> caps) async {
    final dir = Directory(p.join(plugins.path, id));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': id,
        'name': id,
        'description': 'bench',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'lua',
        'entry': 'main.lua',
        'capabilities': caps,
      }),
    );
    await File(p.join(dir.path, 'main.lua')).writeAsString(script);
  }

  test('timings', () async {
    temp = await Directory.systemTemp.createTemp('dispatch_bench');
    plugins = Directory(p.join(temp.path, 'plugins'));
    await plugins.create(recursive: true);

    // A footer: one line of GenUI, the shape the shipped sample draws.
    await install('cpl-footer', '''
function panel_state()
  local total = 0
  for i = 1, 200 do total = total + i end
  return cuplivo.genui({
    type = 'Row',
    children = {
      { type = 'Text', text = 'today ' .. total .. ' tok' },
      { type = 'Badge', text = 'ok', tone = 'neutral' },
    },
  })
end
''', <String>[]);

    // The smallest possible dispatch: one constant string. If this is also
    // seconds, the cost is the call boundary, not the plugin's own work.
    await install('cpl-min', '''
function panel_state()
  return cuplivo.genui({ type = 'Text', text = 'x' })
end
''', <String>[]);

    // A store round trip per render: the chatty shape, where the host bridge
    // rather than the interpreter decides the cost.
    await install('cpl-store', '''
function panel_state()
  local n = tonumber(cuplivo.store('get', 'n')) or 0
  cuplivo.store('set', 'n', n + 1)
  return cuplivo.genui({ type = 'Text', text = 'n=' .. n })
end
''', <String>['storage']);

    final host = PluginHost(
      catalog: PluginCatalog(directory: plugins),
      kernel: kernel,
      timeout: const Duration(minutes: 2),
    );

    Future<int> timeIt(String id, int rounds) async {
      final watch = Stopwatch()..start();
      for (var i = 0; i < rounds; i++) {
        final one = Stopwatch()..start();
        await host.render(id, slot: 'chat.footer');
        if (i < 3) {
          // ignore: avoid_print
          print('BENCH $id #$i ${one.elapsedMilliseconds}ms');
        }
      }
      watch.stop();
      return watch.elapsedMilliseconds;
    }

    // First render includes the isolate + kernel boot.
    final minBoot = await timeIt('cpl-min', 1);
    final minSteady = await timeIt('cpl-min', 5);
    final boot = await timeIt('cpl-footer', 1);
    const rounds = 20;
    final footer = await timeIt('cpl-footer', rounds);
    final storeBoot = await timeIt('cpl-store', 1);
    final store = await timeIt('cpl-store', rounds);

    // ignore: avoid_print
    print(
      'BENCH first render (kernel boot)   ${minBoot}ms\n'
      'BENCH tiny render                  '
      '${(minSteady / 5).toStringAsFixed(2)}ms (${minSteady}ms / 5)\n'
      'BENCH footer first render          ${boot}ms\n'
      'BENCH footer render                ${(footer / rounds).toStringAsFixed(2)}ms '
      '(${footer}ms / $rounds)\n'
      'BENCH first store render           ${storeBoot}ms\n'
      'BENCH store render                 ${(store / rounds).toStringAsFixed(2)}ms '
      '(${store}ms / $rounds)',
    );
    await host.dispose();
  }, timeout: const Timeout(Duration(minutes: 10)));
}
