import 'package:Cuplivo/core/services/plugins/plugin_runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Uint8List kernel;

  setUpAll(() async {
    final data = await rootBundle.load('assets/plugins/lua.wasm');
    kernel = data.buffer.asUint8List();
  });

  test('parses the script once and renders through the same isolate', () async {
    final runtime = await PluginRuntime.start(
      kernel: kernel,
      pluginId: 'cpl-test',
      hostCall: (kind, payload) async => <String, Object?>{
        'ok': true,
        'result': <String, Object?>{'seen': kind},
      },
    );
    addTearDown(runtime.dispose);

    await runtime.load('''
function panel_state()
  return cuplivo.genui({ type = 'Text', text = 'hello' })
end
''');

    final first = await runtime.call('panel_state');
    expect(first['ok'], isTrue);
    final firstSource = first['result'] as String;
    expect(firstSource, contains('root = Text(text="hello")'));
    expect(firstSource.split('\n').first, 'ui 1 catalog "kelivo.native/1"');

    // The second call must not re-run the script: a counter kept at module
    // level only survives because the Lua state is long-lived (round 2d, 乙).
    await runtime.load('''
local calls = 0
function panel_state()
  calls = calls + 1
  return cuplivo.genui({ type = 'Text', text = 'call ' .. calls })
end
''');
    final second = await runtime.call('panel_state');
    final third = await runtime.call('panel_state');
    expect(second['result'], contains('call 1'));
    expect(third['result'], contains('call 2'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
