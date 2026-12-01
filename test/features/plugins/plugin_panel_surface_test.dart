import 'package:Cuplivo/features/plugins/widgets/plugin_web_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The panel is the plugin's own page given a bigger box — never a second
/// document. These pin the two things that make that true: the page count stays
/// one, and opening or closing tells the pool so it stops evicting what the user
/// is looking at.
void main() {
  testWidgets('opening a panel pins the plugin and closing releases it', (
    tester,
  ) async {
    final events = <String>[];
    PluginWebHostState.onPanelChanged = (id, open) =>
        events.add('$id:${open ? 'open' : 'close'}');
    addTearDown(() => PluginWebHostState.onPanelChanged = null);

    PluginWebHostState? host;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          // No engine in a widget test: the panel wiring is what is under
          // test here, not the platform view.
          mountable: false,
          buildHost: (state) => host = state,
          child: const Scaffold(body: Text('outside')),
        ),
      ),
    );

    host!.openPanel('cpl-panel');
    await tester.pump();

    expect(events, ['cpl-panel:open']);
    expect(host!.panelOpen, isTrue);

    host!.closePanel();
    await tester.pump();

    expect(events, ['cpl-panel:open', 'cpl-panel:close']);
    expect(host!.panelOpen, isFalse);
  });

  testWidgets('a panel is not routed: closing never pops a page', (
    tester,
  ) async {
    PluginWebHostState? host;
    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          mountable: false,
          buildHost: (state) => host = state,
          child: const Scaffold(body: Text('outside')),
        ),
      ),
    );

    host!.openPanel('cpl-panel');
    await tester.pump();
    // The app's own tree is still mounted under the panel; a route push would
    // have covered it and a pop would be the only way back.
    expect(find.text('outside'), findsOneWidget);

    host!.closePanel();
    await tester.pump();
    expect(find.text('outside'), findsOneWidget);
  });
}
