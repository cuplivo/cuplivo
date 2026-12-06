import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_slot_view.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers instantly with a fixed source: the isolate path is covered by
/// `plugin_host_test`, which needs no widget tree.
class _FixedRenderer implements PluginRenderer {
  _FixedRenderer(this.source);

  final String source;

  @override
  Future<String> render(
    String pluginId, {
    String op = 'panel_state',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) async {
    return source;
  }
}

class _FailingRenderer implements PluginRenderer {
  @override
  Future<String> render(
    String pluginId, {
    String op = 'panel_state',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) async {
    throw StateError('插件清单有误：runtime must be "lua"');
  }
}

Widget wrap(Widget child) {
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('zh'),
    home: Scaffold(body: Center(child: child)),
  );
}

const String _rowSource = '''
ui 1 catalog "kelivo.native/1"
n1 = Text(text="1.2M tok")
n2 = Badge(text="峰时", tone="warning")
root = Row(children=[n1,n2], gap="small")
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders the tree a plugin produced', (tester) async {
    await tester.pumpWidget(
      wrap(PluginSlotView(host: _FixedRenderer(_rowSource), pluginId: 'cpl-x')),
    );
    // One frame of async so the first load completes, then rebuild.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(find.text('1.2M tok'), findsOneWidget);
    expect(find.text('峰时'), findsOneWidget);
  });

  testWidgets('a plugin that returns bare declarations still renders', (
    tester,
  ) async {
    // A plugin never writes the header: the protocol and catalog versions are
    // the app's to know, so the view supplies them (round U-Web-Client).
    const bare = '''
n1 = Text(text="bare works")
root = Row(children=[n1], gap="small")
''';
    await tester.pumpWidget(
      wrap(PluginSlotView(host: _FixedRenderer(bare), pluginId: 'cpl-bare')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(find.text('bare works'), findsOneWidget);
    expect(find.byType(PluginSlotError), findsNothing);
  });

  testWidgets('a plugin that brings its own header is not given a second', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(PluginSlotView(host: _FixedRenderer(_rowSource), pluginId: 'cpl-h')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    // A doubled header is a fatal parse error, so rendering at all proves it.
    expect(find.text('1.2M tok'), findsOneWidget);
    expect(find.byType(PluginSlotError), findsNothing);
  });

  testWidgets('a failing plugin gets one line, not a blank slot', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(PluginSlotView(host: _FailingRenderer(), pluginId: 'cpl-broken')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(find.byType(PluginSlotError), findsOneWidget);
    expect(find.textContaining('runtime must be "lua"'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('a source with a bad component still renders the rest', (
    tester,
  ) async {
    const source = '''
ui 1 catalog "kelivo.native/1"
n1 = Text(text="ok")
n2 = Metric(label="余额", value=42.8)
root = Column(children=[n1,n2])
''';
    await tester.pumpWidget(
      wrap(PluginSlotView(host: _FixedRenderer(source), pluginId: 'cpl-y')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    // The unknown/misplaced node degrades to its own line; the sibling survives.
    expect(find.text('ok'), findsOneWidget);
  });

  testWidgets('a Text tone is accepted by the parser and rendered', (
    tester,
  ) async {
    const source =
        'ui 1 catalog "kelivo.native/1"\n'
        'root = Text(text="峰价", tone="warning")\n';
    await tester.pumpWidget(
      wrap(PluginSlotView(host: _FixedRenderer(source), pluginId: 'cpl-tone')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(find.text('峰价'), findsOneWidget);
    // A rejected property would degrade the node into its own error line.
    expect(find.byType(PluginSlotError), findsNothing);
  });

  testWidgets('the shipped footer shape fits a 232 px sidebar', (tester) async {
    // Mirrors what cpl-token-ratio emits (U-Footer): two rows, no ratio.
    const source =
        'ui 1 catalog "kelivo.native/1"\n'
        'l1 = Text(text="今日", variant="caption")\n'
        'v1 = Text(text="16.2M tokens")\n'
        'r1 = Row(gap="small", children=[l1, v1])\n'
        'l2 = Text(text="峰价", variant="caption", tone="warning")\n'
        'v2 = Text(text="2h 14m 后切换", variant="caption")\n'
        'r2 = Row(gap="small", children=[l2, v2])\n'
        'root = Column(gap="small", children=[r1, r2])\n';
    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 232,
            child: PluginSlotView(
              host: _FixedRenderer(source),
              pluginId: 'cpl-token-ratio',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(tester.takeException(), isNull);
    expect(find.text('16.2M tokens'), findsOneWidget);
    expect(find.text('2h 14m 后切换'), findsOneWidget);
  });
}
