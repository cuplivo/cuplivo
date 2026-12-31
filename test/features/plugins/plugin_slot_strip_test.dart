import 'package:Cuplivo/features/plugins/widgets/plugin_slot_strip.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _TextRenderer implements PluginRenderer {
  int calls = 0;
  final List<Map<String, Object?>> received = <Map<String, Object?>>[];
  final List<String> renderedPluginIds = <String>[];

  @override
  Future<String> render(
    String pluginId, {
    String op = 'panel_state',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) async {
    calls++;
    renderedPluginIds.add(pluginId);
    received.add(Map<String, Object?>.of(inputs));
    return '''
ui 1 catalog "kelivo.native/1"
root = Text(text="$pluginId")
''';
  }
}

Widget wrap(Widget child) {
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('zh'),
    home: Scaffold(body: child),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('stacks one line per plugin, with a hairline between', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        PluginSlotStrip(
          renderer: _TextRenderer(),
          pluginIds: const ['cpl-a', 'cpl-b'],
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(find.text('cpl-a'), findsOneWidget);
    expect(find.text('cpl-b'), findsOneWidget);
    expect(find.byType(Divider), findsOneWidget);
  });

  testWidgets('an empty slot leaves no gap', (tester) async {
    await tester.pumpWidget(
      wrap(PluginSlotStrip(renderer: _TextRenderer(), pluginIds: const [])),
    );
    await tester.pump();
    expect(find.byType(SizedBox), findsWidgets);
    expect(tester.getSize(find.byType(PluginSlotStrip)).height, 0);
  });

  testWidgets('a declared cadence re-asks the plugin; no cadence asks once', (
    tester,
  ) async {
    final ticking = _TextRenderer();
    await tester.pumpWidget(
      wrap(
        PluginSlotStrip(
          renderer: ticking,
          pluginIds: const ['cpl-tick'],
          refreshSeconds: const {'cpl-tick': 30},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(ticking.calls, 1);

    await tester.pump(const Duration(seconds: 31));
    await tester.pump(const Duration(milliseconds: 10));
    expect(ticking.calls, greaterThan(1));

    // The timer must be gone once the strip is unmounted.
    await tester.pumpWidget(wrap(const SizedBox.shrink()));
    final settled = ticking.calls;
    await tester.pump(const Duration(seconds: 61));
    expect(ticking.calls, settled);
  });

  testWidgets('a revision re-asks the plugin without remounting', (
    tester,
  ) async {
    final renderer = _TextRenderer();
    Widget strip(int revision) => wrap(
      PluginSlotStrip(
        renderer: renderer,
        pluginIds: const ['cpl-live'],
        revision: revision,
      ),
    );

    await tester.pumpWidget(strip(0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(renderer.calls, 1);

    await tester.pumpWidget(strip(1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(renderer.calls, 2);
  });

  testWidgets('the strip hands every contributor the slot inputs', (
    tester,
  ) async {
    final renderer = _TextRenderer();
    await tester.pumpWidget(
      wrap(
        PluginSlotStrip(
          renderer: renderer,
          pluginIds: const ['cpl-a', 'cpl-b'],
          inputs: const <String, Object?>{
            'conversationId': 'conv-1',
            'conversationTitle': 'Title',
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(renderer.received, hasLength(2));
    for (final inputs in renderer.received) {
      expect(inputs['conversationId'], 'conv-1');
      expect(inputs['conversationTitle'], 'Title');
    }
  });

  testWidgets('per-plugin inputs override only the named contributor', (
    tester,
  ) async {
    final renderer = _TextRenderer();
    await tester.pumpWidget(
      wrap(
        PluginSlotStrip(
          renderer: renderer,
          pluginIds: const ['cpl-global', 'cpl-conversation'],
          inputs: const <String, Object?>{'shared': true},
          inputsByPlugin: const <String, Map<String, Object?>>{
            'cpl-conversation': <String, Object?>{
              'shared': true,
              'conversationId': 'conv-1',
            },
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(renderer.received, hasLength(2));
    expect(renderer.received[0], <String, Object?>{'shared': true});
    expect(renderer.received[1], <String, Object?>{
      'shared': true,
      'conversationId': 'conv-1',
    });
  });

  testWidgets('a per-plugin revision reloads only that plugin', (tester) async {
    final renderer = _TextRenderer();
    Widget strip(Map<String, int> revisions) => wrap(
      PluginSlotStrip(
        renderer: renderer,
        pluginIds: const ['cpl-a', 'cpl-b'],
        revisions: revisions,
      ),
    );
    await tester.pumpWidget(strip(const {'cpl-a': 0, 'cpl-b': 0}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(renderer.renderedPluginIds, ['cpl-a', 'cpl-b']);

    await tester.pumpWidget(strip(const {'cpl-a': 0, 'cpl-b': 1}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(renderer.renderedPluginIds, [
      'cpl-a',
      'cpl-b',
      'cpl-b',
    ], reason: "another plugin's revision change must not reload cpl-a");
  });
}
