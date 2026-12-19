import 'dart:async';

import 'package:Cuplivo/features/plugins/pages/plugin_panel_page.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_web_host.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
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

  testWidgets('a panel is confined to the box its page reports', (
    tester,
  ) async {
    PluginWebHostState? host;
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          mountable: false,
          buildHost: (state) => host = state,
          child: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (context, open, _) => Scaffold(
              body: !open
                  ? const SizedBox.shrink()
                  : Center(
                      child: SizedBox(
                        width: 320,
                        height: 480,
                        child: PluginPanelPage(
                          pluginId: 'cpl-panel',
                          title: 'Panel',
                          owner: PluginPageOwner.settingsPanel,
                          onClose: () {},
                          prepare: () async => true,
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // The page measures itself first and opens the panel second: a window-
    // sized box for one frame is exactly what this ordering avoids.
    expect(host!.panelOpen, isTrue);
    final frame = host!.panelFrame;
    expect(frame, isNotNull);
    expect(frame!.width, closeTo(320, 1));
    // The app bar is not the panel's: the plugin draws below it.
    expect(frame.height, closeTo(480 - kToolbarHeight, 1));

    // Closing the page is the pane's job, and it must release both the frame
    // and the pin, or the next plugin would open in the last one's box.
    visible.value = false;
    await tester.pump();
    await tester.pump();
    expect(host!.panelOpen, isFalse);
    expect(host!.panelFrame, isNull);
  });

  testWidgets('a full-window panel gets a bar with the plugin name', (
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

    // A page the host shows full screen cannot draw its own way back: it does
    // not know it is on top of the app. The bar is the host's, and it is the
    // only thing standing between the user and a page with no exit.
    await host!.openPanel('cpl-panel', title: '用量与峰谷');
    await tester.pump();
    expect(find.text('用量与峰谷'), findsOneWidget);

    host!.closePanel();
    await tester.pump();
    expect(find.text('用量与峰谷'), findsNothing);
  });

  testWidgets('a page the platform takes away is mounted again, once', (
    tester,
  ) async {
    PluginWebHostState? host;
    var prepares = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: PluginWebHost(
          // No engine in a widget test; the drop is simulated with the same
          // host method the platform callbacks use.
          mountable: false,
          buildHost: (state) => host = state,
          child: PluginPanelPage(
            pluginId: 'cpl-panel',
            title: 'Panel',
            owner: PluginPageOwner.settingsPanel,
            onClose: () {},
            prepare: () async {
              prepares++;
              return true;
            },
          ),
        ),
      ),
    );
    // One frame to measure the box, one for the prepare future.
    await tester.pump();
    await tester.pump();
    expect(prepares, 1);
    expect(host!.panelOpen, isTrue);

    // Android kills a renderer, WebKit terminates a content process: the host
    // drops the page, and a panel that kept the frame would be a transparent
    // rectangle forever.
    host!.debugDropPage('cpl-panel');
    await tester.pump();
    await tester.pump();
    expect(prepares, 2, reason: 'the panel must ask for a new page');

    // The replacement dies too. That is a broken plugin, not something to
    // remount in a loop.
    host!.debugDropPage('cpl-panel');
    await tester.pump();
    await tester.pump();
    expect(prepares, 2);
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;
    expect(find.text(l10n.pluginStateBroken), findsOneWidget);
  });

  testWidgets('a workspace opens on its own route and fills the window', (
    tester,
  ) async {
    PluginWebHostState? host;
    final navigator = GlobalKey<NavigatorState>();
    var prepares = 0;

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: Text('chat')),
        // The host sits above the navigator, as it does in main.dart: an
        // overlay inside the route would be covered by the next route.
        builder: (context, child) => PluginWebHost(
          mountable: false,
          buildHost: (state) => host = state,
          child: child!,
        ),
      ),
    );

    unawaited(
      navigator.currentState!.push<void>(
        pluginWorkspaceRoute(
          pluginId: 'cpl-mini-phone',
          title: '小手机',
          prepare: () async {
            prepares++;
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(prepares, 1);
    expect(find.text('小手机'), findsOneWidget);
    expect(host!.panelOpen, isTrue);
    final size = tester.view.physicalSize / tester.view.devicePixelRatio;
    final frame = host!.panelFrame!;
    expect(frame.width, closeTo(size.width, 1));
    // The title bar is the page's own; the plugin draws below it.
    expect(frame.height, closeTo(size.height - kToolbarHeight, 1));

    // Leaving closes the box. `prepare` is the only thing that could mount the
    // document, and it ran once: reopening is the same page, not a new one.
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(host!.panelOpen, isFalse);
    expect(host!.panelFrame, isNull);
    expect(prepares, 1);
  });

  testWidgets('a hidden page hides its panel without being disposed', (
    tester,
  ) async {
    PluginWebHostState? host;
    final visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: PluginWebHost(
          mountable: false,
          buildHost: (state) => host = state,
          child: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (context, on, child) =>
                TickerMode(enabled: on, child: child!),
            child: PluginPanelPage(
              pluginId: 'cpl-panel',
              title: 'Panel',
              owner: PluginPageOwner.settingsPanel,
              onClose: () {},
              prepare: () async => true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(host!.panelOpen, isTrue);
    expect(host!.panelFrame, isNotNull);

    // The shell changes area. `IndexedStack` keeps this subtree alive on
    // purpose, so nothing is disposed and a fix that waits for `dispose` never
    // runs — the page has to notice that it stopped being on screen.
    visible.value = false;
    await tester.pump();
    expect(
      find.byType(PluginPanelPage),
      findsOneWidget,
      reason: 'hidden, not disposed',
    );
    expect(host!.panelOpen, isFalse);
    expect(host!.panelFrame, isNull);

    // Back: the same page shows again, not a second one.
    visible.value = true;
    await tester.pump();
    await tester.pump();
    expect(host!.panelOpen, isTrue);
    expect(host!.panelFrame, isNotNull);
    expect(find.byType(PluginPanelPage), findsOneWidget);
  });
}
