import 'package:Cuplivo/core/services/plugins/plugin_creator.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> manifest({
  List<String> capabilities = const ['storage'],
  List<Map<String, Object?>> slots = const [],
}) {
  return <String, dynamic>{
    'schema': 1,
    'id': 'cpl-draft',
    'name': '今日用量',
    'description': '页脚里的一行：tokens、缓存命中率',
    'version': '0.1.0',
    'api': 1,
    'runtime': 'lua',
    'entry': 'main.lua',
    'capabilities': capabilities,
    if (slots.isNotEmpty) 'contributes': {'slots': slots},
  };
}

const String _renderer = '''
function panel_state()
  return cuplivo.genui({ type = 'Text', text = '1.2M tok' })
end
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Uint8List kernel;

  setUpAll(() async {
    final data = await rootBundle.load('assets/plugins/lua.wasm');
    kernel = data.buffer.asUint8List();
  });

  test('a good draft checks out and renders', () async {
    final creator = PluginCreator(
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    final result = await creator.check(
      manifest: manifest(
        slots: [
          {'slot': 'chat.footer'},
        ],
      ),
      script: _renderer,
    );
    expect(result.ok, isTrue, reason: result.problems.join('; '));
    expect(result.preview, contains('1.2M tok'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a bad manifest reports every field problem at once', () async {
    final creator = PluginCreator(
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    final bad = manifest()
      ..['runtime'] = 'wasm'
      ..remove('description')
      ..['icon'] = 'gauge';
    final result = await creator.check(manifest: bad, script: _renderer);
    expect(result.ok, isFalse);
    expect(result.problems.join('\n'), contains('runtime must be "lua"'));
    expect(result.problems.join('\n'), contains('description is required'));
    expect(result.problems.join('\n'), contains('icon must be an .svg file'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a capability call is denied during check, never reached', () async {
    final creator = PluginCreator(
      kernel: kernel,
      timeout: const Duration(minutes: 3),
    );
    final result = await creator.check(
      manifest: manifest(),
      script: '''
function panel_state()
  local words = cuplivo.store('get', 'words')
  return cuplivo.genui({ type = 'Text', text = tostring(words) })
end
''',
    );
    expect(result.ok, isFalse);
    expect(result.problems.join('\n'), contains('denied during check'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
