import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/mcp_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engine.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:Cuplivo/features/plugins/pages/plugin_panel_page.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
import 'package:Cuplivo/features/plugins/services/plugin_wait_call.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_page_view.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_tool_page_opener.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/home/services/tool_handler_service.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../support/business_test_harness.dart';

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  required String reason,
}) async {
  for (var frame = 0; frame < 200; frame++) {
    if (condition()) return;
    await tester.pump(const Duration(milliseconds: 16));
  }
  fail('timed out waiting for $reason');
}

/// The page is the plugin's own document given a box — never a second one.
///
/// These pin the parts that make that true after round U-WebView-Host A: the
/// route's body hosts the view, showing and hiding only changes visibility, a
/// second route on one key takes the view over instead of showing a blank page,
/// and a page whose engine goes away is rebuilt once and then reported as broken.
void main() {
  final key = PluginRuntimeKey.plugin('cpl-panel');

  setUp(() {
    // A widget test has no platform view; the page-view bookkeeping is what
    // these cases measure.
    PluginPageEngines.instance.mountable = false;
    PluginPageEngines.instance.mountTimeout = const Duration(milliseconds: 50);
    // The pins are process-wide. Tests that do not exercise the stop path get a
    // no-op binding so a page dispose cannot reach the previous test's state.
    PluginPages.instance.bind(
      cancelWaits: (key, reason) {},
      unmount: (key) {},
      stop: (key) async {},
    );
    // The opener remembers the route it pushed and the wait registry is
    // process-wide; neither may leak from one case into the next.
    debugResetPluginToolPageRoutes();
    PluginToolReplies.instance.cancelAll(reason: 'test reset');
  });

  tearDown(() async {
    debugResetPluginToolPageRoutes();
    PluginToolReplies.instance.cancelAll(reason: 'test reset');
    await PluginPageEngines.instance.debugReset();
  });

  Widget app(Widget home) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('en'),
    home: home,
  );

  testWidgets('a panel tells the provider how long its page is on screen', (
    tester,
  ) async {
    final factory = _FakeEngineFactory();
    PluginPageEngines.instance.debugCreateEngine = factory.create;
    final events = <String>[];
    PluginPageEngines.instance.onVisibilityChanged = (page, open) =>
        events.add('${page.id}:${open ? 'open' : 'close'}');

    await tester.pumpWidget(
      app(
        PluginPanelPage(
          pluginId: 'cpl-panel',
          title: 'Panel',
          owner: PluginPageOwner.settingsPanel,
          onClose: () {},
          prepare: () async => true,
        ),
      ),
    );
    await _pumpUntil(
      tester,
      () =>
          factory.engines.length == 1 &&
          find.text('engine-view').evaluate().isNotEmpty,
      reason: 'the mounted page',
    );

    expect(events, ['plugin:cpl-panel:default:open']);
    expect(PluginPageEngines.instance.isClaimed(key), isTrue);
    expect(PluginPageEngines.instance.isVisible(key), isTrue);

    // Closing the surface is the other half: the pin must go with it.
    await tester.pumpWidget(const SizedBox.shrink());
    expect(events, [
      'plugin:cpl-panel:default:open',
      'plugin:cpl-panel:default:close',
    ]);
    expect(PluginPageEngines.instance.isClaimed(key), isFalse);
    expect(PluginPageEngines.instance.isVisible(key), isFalse);
  });

  testWidgets('a hidden page only changes visibility, never remounts', (
    tester,
  ) async {
    final show = ValueNotifier<bool>(true);
    addTearDown(show.dispose);
    final engine = _FakeEngine();
    PluginPageEngines.instance.debugCreateEngine = (page, onTerminated) async =>
        engine;
    var prepares = 0;
    var loaded = false;

    Future<bool> prepare() async {
      prepares++;
      if (!loaded) {
        loaded = true;
        await engine.loadDocument(html: '<html></html>', baseUrl: 'file:///');
      }
      return true;
    }

    await tester.pumpWidget(
      app(
        ValueListenableBuilder<bool>(
          valueListenable: show,
          builder: (context, open, child) =>
              TickerMode(enabled: open, child: child!),
          child: PluginPanelPage(
            pluginId: 'cpl-panel',
            title: 'Panel',
            owner: PluginPageOwner.settingsPanel,
            onClose: () {},
            prepare: prepare,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(engine.builds, 1, reason: 'the page mounted once');
    expect(engine.documents, 1, reason: 'the document loaded once');

    show.value = false;
    await tester.pump();
    await tester.pump();
    expect(
      engine.visible,
      isFalse,
      reason: 'the engine was paused, not killed',
    );
    expect(
      find.byType(PluginPanelPage),
      findsOneWidget,
      reason: 'not disposed',
    );

    show.value = true;
    await tester.pump();
    await tester.pump();
    expect(engine.visible, isTrue);
    expect(
      engine.builds,
      1,
      reason: 'showing it again is the same platform view, not a second one',
    );
    expect(prepares, 1, reason: 'a hide/show never re-prepares the runtime');
    expect(engine.documents, 1, reason: 'the document was never reloaded');
  });

  testWidgets(
    'a second route for one key takes the view over and gives it back',
    (tester) async {
      final engine = _FakeEngine();
      PluginPageEngines.instance.debugCreateEngine =
          (page, onTerminated) async => engine;
      final navigator = GlobalKey<NavigatorState>();
      var loaded = false;
      var stops = 0;
      final events = <bool>[];
      PluginPageEngines.instance.onVisibilityChanged = (page, open) {
        if (page == key) events.add(open);
      };
      PluginPages.instance.bind(
        cancelWaits: (key, reason) {},
        unmount: PluginPageEngines.instance.unmount,
        stop: (key) async {
          stops++;
        },
      );

      Future<bool> prepare() async {
        if (!loaded) {
          loaded = true;
          await engine.loadDocument(html: '<html></html>', baseUrl: 'file:///');
        }
        return true;
      }

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: Text('chat')),
        ),
      );

      Future<void> open(String title) async {
        unawaited(
          navigator.currentState!.push<void>(
            pluginWorkspaceRoute(
              pluginId: key.pluginId,
              title: title,
              instanceKey: key,
              prepare: prepare,
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await open('one');
      expect(find.text('engine-view'), findsOneWidget);
      expect(engine.builds, 1);
      expect(engine.documents, 1);
      expect(PluginPages.instance.isPinned(key), isTrue);
      expect(events, [true]);

      // A second route on the same key: the first host is offstage, so it lets
      // go and the visible route takes the one platform view over.
      await open('two');
      expect(find.text('two'), findsOneWidget);
      expect(
        find.text('engine-view'),
        findsOneWidget,
        reason: 'the second route shows the page, not a bare colour',
      );
      expect(engine.builds, 2, reason: 'the visible host took the view over');
      expect(engine.documents, 1, reason: 'the document was not reloaded');
      expect(PluginPages.instance.isPinned(key), isTrue);
      expect(events, [
        true,
        false,
        true,
      ], reason: 'the old host hid, the new host reported itself visible');

      // Back: the first route is on screen again and reattaches the same document.
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(find.text('engine-view'), findsOneWidget);
      expect(engine.builds, 3);
      expect(engine.documents, 1, reason: 'going back does not reload either');
      expect(
        engine.isDisposed,
        isFalse,
        reason: 'the surviving page still owns the runtime',
      );
      expect(stops, 0, reason: 'popping one of two routes stops nothing');
      expect(PluginPages.instance.isPinned(key), isTrue);
      expect(events.last, isTrue, reason: 'the surviving page is pinned again');

      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(engine.isDisposed, isTrue);
      expect(stops, greaterThan(0));
      expect(PluginPages.instance.isPinned(key), isFalse);
    },
  );

  testWidgets('a visible competing host leaves a readable placeholder', (
    tester,
  ) async {
    // A claim that is not a page view: no one will let go of it. The view must
    // say something rather than paint a bare surface colour.
    PluginPageEngines.instance.claim(key, 'other-host');
    final engine = _FakeEngine();
    PluginPageEngines.instance.debugCreateEngine = (page, onTerminated) async =>
        engine;

    await tester.pumpWidget(
      app(
        PluginPanelPage(
          pluginId: 'cpl-panel',
          title: 'Panel',
          owner: PluginPageOwner.settingsPanel,
          onClose: () {},
          prepare: () async => true,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    // A refusal is covered while the hand-off is negotiated; the label is only
    // for a claim that stays held.
    await tester.pump(const Duration(milliseconds: 700));

    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;
    expect(find.text(l10n.pluginStateBroken), findsOneWidget);
    expect(find.text('engine-view'), findsNothing);
  });

  testWidgets('the take-over never flashes the broken label', (tester) async {
    final engine = _FakeEngine();
    PluginPageEngines.instance.debugCreateEngine = (page, onTerminated) async =>
        engine;
    final navigator = GlobalKey<NavigatorState>();
    var loaded = false;

    Future<bool> prepare() async {
      if (!loaded) {
        loaded = true;
        await engine.loadDocument(html: '<html></html>', baseUrl: 'file:///');
      }
      return true;
    }

    Route<void> route(String title) => pluginWorkspaceRoute(
      pluginId: key.pluginId,
      title: title,
      instanceKey: key,
      prepare: prepare,
    );

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: Text('chat')),
      ),
    );
    unawaited(navigator.currentState!.push<void>(route('one')));
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;

    unawaited(navigator.currentState!.push<void>(route('two')));
    var brokenFrames = 0;
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 8));
      if (find.text(l10n.pluginStateBroken).evaluate().isNotEmpty) {
        brokenFrames++;
      }
    }
    await tester.pumpAndSettle();

    expect(brokenFrames, 0, reason: 'a hand-off is not a broken plugin');
    expect(find.text('engine-view'), findsOneWidget);
    expect(engine.documents, 1);
  });

  testWidgets('an engine disposed under its page rebuilds once, then breaks', (
    tester,
  ) async {
    final factory = _FakeEngineFactory();
    PluginPageEngines.instance.debugCreateEngine = factory.create;
    var prepares = 0;

    await tester.pumpWidget(
      app(
        PluginPanelPage(
          pluginId: 'cpl-panel',
          title: 'Panel',
          owner: PluginPageOwner.settingsPanel,
          onClose: () {},
          prepare: () async {
            prepares++;
            // The first prepare succeeds; the recovery's does not.
            return prepares == 1;
          },
        ),
      ),
    );
    await _pumpUntil(
      tester,
      () =>
          factory.engines.length == 1 &&
          find.text('engine-view').evaluate().isNotEmpty,
      reason: 'the first page',
    );
    expect(prepares, 1);
    expect(find.text('engine-view'), findsOneWidget);

    // `PluginPages.release` -> `unmount` while the surface is still mounted.
    PluginPageEngines.instance.unmount(key);
    // The view burns its one retry, then the panel spends its one automatic
    // rebuild; both prepares fail, so the panel shows the terminal label.
    await _pumpUntil(
      tester,
      () => prepares == 3,
      reason: 'the automatic rebuild',
    );
    await tester.pump();

    expect(prepares, 3, reason: 'one view retry and one panel retry');
    expect(find.text('engine-view'), findsNothing, reason: 'not a dead view');
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;
    expect(find.text(l10n.pluginStateBroken), findsOneWidget);
    final broken = tester.widget<Text>(find.text(l10n.pluginStateBroken));
    expect(
      broken.style?.fontWeight,
      FontWeight.w700,
      reason: 'the panel failure uses the same bold label',
    );
  });

  testWidgets(
    'the title bar keeps the standard refresh action in every state',
    (tester) async {
      final gate = Completer<bool>();
      var prepares = 0;
      await tester.pumpWidget(
        app(
          PluginPanelPage(
            pluginId: 'cpl-panel',
            title: 'Panel',
            owner: PluginPageOwner.settingsPanel,
            onClose: () {},
            prepare: () {
              prepares++;
              return gate.future;
            },
          ),
        ),
      );
      // The post-frame start schedules its own rebuild with the button busy.
      await tester.pump();
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(PluginPanelPage)),
      )!;
      final buttonFinder = find.widgetWithIcon(
        IconButton,
        LucideIcons.rotateCw,
      );
      expect(buttonFinder, findsOneWidget);
      expect(find.byTooltip(l10n.browserReload), findsOneWidget);
      final loadingButton = tester.widget<IconButton>(buttonFinder);
      expect(loadingButton.tooltip, l10n.browserReload);
      expect(
        (loadingButton.icon as Icon).color,
        isNull,
        reason: 'the icon keeps the AppBar foreground colour',
      );
      expect(
        loadingButton.onPressed,
        isNull,
        reason: 'the action is disabled while a load is in flight',
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text(l10n.pluginStateBroken), findsNothing);

      gate.complete(false);
      await _pumpUntil(
        tester,
        () =>
            prepares == 2 &&
            find.text(l10n.pluginStateBroken).evaluate().isNotEmpty,
        reason: 'the failed automatic retry',
      );
      await tester.pump();
      expect(buttonFinder, findsOneWidget);
      expect(find.byTooltip(l10n.browserReload), findsOneWidget);
      final failedButton = tester.widget<IconButton>(buttonFinder);
      expect(failedButton.onPressed, isNotNull);
    },
  );

  testWidgets(
    'refresh removes the old view and reloads through the ownership path once',
    (tester) async {
      final factory = _FakeEngineFactory();
      PluginPageEngines.instance.debugCreateEngine = factory.create;
      var cancels = 0;
      var unmounts = 0;
      var stops = 0;
      PluginPages.instance.bind(
        cancelWaits: (page, reason) {
          if (page == key) cancels++;
        },
        unmount: (page) {
          if (page == key) unmounts++;
          PluginPageEngines.instance.unmount(page);
        },
        stop: (page) async {
          if (page == key) stops++;
        },
      );
      var prepares = 0;
      final refresh = Completer<bool>();
      Future<bool> prepare() {
        prepares++;
        if (prepares == 1) return Future<bool>.value(true);
        return refresh.future;
      }

      await tester.pumpWidget(
        app(
          PluginPanelPage(
            pluginId: 'cpl-panel',
            title: 'Panel',
            owner: PluginPageOwner.settingsPanel,
            onClose: () {},
            prepare: prepare,
          ),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            factory.engines.length == 1 &&
            find.text('engine-view').evaluate().isNotEmpty,
        reason: 'the first view',
      );
      final l10n = AppLocalizations.of(
        tester.element(find.byType(PluginPanelPage)),
      )!;
      final oldKey = tester
          .widget<PluginPageView>(find.byType(PluginPageView))
          .key;
      final oldEngine = factory.engines.single;

      await tester.tap(find.byTooltip(l10n.browserReload));
      await _pumpUntil(
        tester,
        () => prepares == 2,
        reason: 'the reload prepare',
      );
      await tester.pump();
      expect(cancels, 1);
      expect(unmounts, 1);
      expect(stops, 1);
      expect(
        oldEngine.isDisposed,
        isTrue,
        reason: 'reload unmounted the old engine through ownership',
      );
      expect(find.byType(PluginPageView), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final busyButton = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, LucideIcons.rotateCw),
      );
      expect(busyButton.onPressed, isNull, reason: 'one reload at a time');
      expect(
        find.text(l10n.pluginStateBroken),
        findsNothing,
        reason: 'rebuilding shows only the spinner',
      );

      await tester.tap(find.byTooltip(l10n.browserReload), warnIfMissed: false);
      await tester.pump();
      expect(prepares, 2, reason: 'a second press while busy is ignored');

      refresh.complete(true);
      await _pumpUntil(
        tester,
        () =>
            factory.engines.length == 2 &&
            find.text('engine-view').evaluate().isNotEmpty,
        reason: 'the refreshed view',
      );
      expect(
        tester.widget<PluginPageView>(find.byType(PluginPageView)).key,
        isNot(oldKey),
        reason: 'a refresh never reuses the old view key',
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
    },
  );

  testWidgets('a failed prepare can be retried from the title-bar refresh', (
    tester,
  ) async {
    final factory = _FakeEngineFactory();
    PluginPageEngines.instance.debugCreateEngine = factory.create;
    var prepares = 0;
    await tester.pumpWidget(
      app(
        PluginPanelPage(
          pluginId: 'cpl-panel',
          title: 'Panel',
          owner: PluginPageOwner.settingsPanel,
          onClose: () {},
          prepare: () async {
            prepares++;
            return prepares >= 3;
          },
        ),
      ),
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;
    // The first failure is retried automatically once, and fails again.
    await _pumpUntil(
      tester,
      () =>
          prepares == 2 &&
          find.text(l10n.pluginStateBroken).evaluate().isNotEmpty,
      reason: 'the exhausted automatic retry',
    );
    await tester.pump();
    expect(find.byTooltip(l10n.browserReload), findsOneWidget);
    final broken = tester.widget<Text>(find.text(l10n.pluginStateBroken));
    expect(broken.style?.fontWeight, FontWeight.w700);
    final button = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, LucideIcons.rotateCw),
    );
    expect(button.onPressed, isNotNull);

    await tester.tap(find.byTooltip(l10n.browserReload));
    await _pumpUntil(
      tester,
      () => prepares == 3 && find.text('engine-view').evaluate().isNotEmpty,
      reason: 'the manual retry',
    );
    expect(find.text(l10n.pluginStateBroken), findsNothing);
  });

  testWidgets(
    'a background drop stays pending and does not spend the recovery budget',
    (tester) async {
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      final factory = _FakeEngineFactory();
      PluginPageEngines.instance.debugCreateEngine = factory.create;
      var prepares = 0;
      await tester.pumpWidget(
        app(
          PluginPanelPage(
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
      );
      await _pumpUntil(
        tester,
        () =>
            factory.engines.length == 1 &&
            find.text('engine-view').evaluate().isNotEmpty,
        reason: 'the first view',
      );
      final engine = factory.engines.single;
      expect(engine.visible, isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(
        engine.visible,
        isFalse,
        reason: 'the engine pauses in background',
      );
      expect(
        PluginPages.instance.isPinned(key),
        isTrue,
        reason: 'backgrounding does not release the page pin',
      );
      expect(
        PluginPageEngines.instance.isVisible(key),
        isTrue,
        reason: 'the provider still sees the page as open',
      );

      PluginPageEngines.instance.debugDrop(key);
      await tester.pump();
      await tester.pump();
      expect(prepares, 1, reason: 'no prepare while the app is not resumed');
      expect(factory.engines, hasLength(1));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpUntil(
        tester,
        () => prepares == 2,
        reason: 'the pending foreground recovery',
      );
      await _pumpUntil(
        tester,
        () =>
            factory.engines.length == 2 &&
            find.text('engine-view').evaluate().isNotEmpty,
        reason: 'the recovered view',
      );
      expect(prepares, 2);

      // A second background drop is pending again: neither the drop nor the
      // resume consumes more than the one recovery each foreground entry has.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      PluginPageEngines.instance.debugDrop(key);
      await tester.pump();
      await tester.pump();
      expect(prepares, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpUntil(
        tester,
        () => prepares == 3,
        reason: 'the next foreground recovery',
      );
      await _pumpUntil(
        tester,
        () =>
            factory.engines.length == 3 &&
            find.text('engine-view').evaluate().isNotEmpty,
        reason: 'the recovered view again',
      );
      expect(prepares, 3);
    },
  );

  testWidgets(
    'a terminal view failure auto-refreshes once, then waits for the user',
    (tester) async {
      final factory = _FakeEngineFactory();
      PluginPageEngines.instance.debugCreateEngine = factory.create;
      var prepares = 0;
      await tester.pumpWidget(
        app(
          PluginPanelPage(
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
      );
      Future<void> waitForView(int engines) => _pumpUntil(
        tester,
        () =>
            factory.engines.length == engines &&
            find.text('engine-view').evaluate().isNotEmpty &&
            PluginPageEngines.instance.isClaimed(key),
        reason: 'view $engines',
      );

      await waitForView(1);
      expect(prepares, 1);

      // The view recovers its first drop itself.
      PluginPageEngines.instance.debugDrop(key);
      await waitForView(2);
      expect(prepares, 2);

      // The second drop exhausts the view's budget and becomes a terminal
      // failure; the panel spends its one automatic rebuild.
      PluginPageEngines.instance.debugDrop(key);
      await waitForView(3);
      expect(prepares, 3);

      // The fresh view has its own budget again; its retry works, then the next
      // terminal failure arrives after the panel's automatic attempt is spent.
      PluginPageEngines.instance.debugDrop(key);
      await waitForView(4);
      expect(prepares, 4);
      PluginPageEngines.instance.debugDrop(key);
      final l10n = AppLocalizations.of(
        tester.element(find.byType(PluginPanelPage)),
      )!;
      await _pumpUntil(
        tester,
        () => find.text(l10n.pluginStateBroken).evaluate().isNotEmpty,
        reason: 'the terminal label',
      );
      await tester.pump();
      await tester.pump();
      expect(prepares, 4, reason: 'the automatic rebuild does not loop');
      final broken = tester.widget<Text>(find.text(l10n.pluginStateBroken));
      expect(
        broken.style?.fontWeight,
        FontWeight.w700,
        reason: 'the view failure is the same bold label',
      );

      await tester.tap(find.byTooltip(l10n.browserReload));
      await waitForView(5);
      expect(prepares, 5);
      expect(find.text(l10n.pluginStateBroken), findsNothing);
    },
  );

  testWidgets('a duplicate claim does not trigger an automatic reload', (
    tester,
  ) async {
    PluginPageEngines.instance.claim(key, 'other-host');
    final factory = _FakeEngineFactory();
    PluginPageEngines.instance.debugCreateEngine = factory.create;
    var prepares = 0;
    await tester.pumpWidget(
      app(
        PluginPanelPage(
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
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;
    await _pumpUntil(
      tester,
      () =>
          prepares == 1 &&
          find.text(l10n.pluginStateBroken).evaluate().isNotEmpty,
      reason: 'the duplicate-claim placeholder',
    );
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    await tester.pump();
    expect(prepares, 1, reason: 'the placeholder is not a terminal failure');
    final broken = tester.widget<Text>(find.text(l10n.pluginStateBroken));
    expect(broken.style?.fontWeight, FontWeight.w700);
    expect(find.byTooltip(l10n.browserReload), findsOneWidget);
  });

  testWidgets('opening a page for a visible key reuses it, never pushes', (
    tester,
  ) async {
    final provider = _ReadyProvider();
    addTearDown(provider.dispose);
    PluginPageEngines.instance.debugCreateEngine = _FakeEngineFactory().create;
    final navigator = GlobalKey<NavigatorState>();

    await tester.pumpWidget(
      ChangeNotifierProvider<PluginProvider>.value(
        value: provider,
        child: MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(
                openPluginPageRoute(
                  context,
                  pluginId: 'cpl-panel',
                  title: 'Panel',
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    PluginPageEngines.instance.reportVisibility(key, 'host', true);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(provider.prepares, 1);
    expect(provider.keys.single, key);
    expect(
      find.byType(PluginPanelPage),
      findsNothing,
      reason: 'the page on screen already answers for the key',
    );

    PluginPageEngines.instance.reportVisibility(key, 'host', false);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(provider.prepares, 2);
    expect(find.byType(PluginPanelPage), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'two opens in one transition push one route, and a later open pushes again',
    (tester) async {
      final provider = _ReadyProvider();
      addTearDown(provider.dispose);
      final pageKey = PluginRuntimeKey.conversation('cpl-game', 'c1');
      final navigator = GlobalKey<NavigatorState>();
      final pushes = <Route<dynamic>>[];
      late BuildContext page;

      await tester.pumpWidget(
        ChangeNotifierProvider<PluginProvider>.value(
          value: provider,
          child: MaterialApp(
            navigatorKey: navigator,
            navigatorObservers: [_RouteLog(pushes)],
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: Builder(
              builder: (context) {
                page = context;
                return const Scaffold(body: Text('chat'));
              },
            ),
          ),
        ),
      );
      final before = pushes.length;

      final first = openPluginToolPage(
        page,
        provider,
        summary: _gameSummary,
        tool: _playTool,
        pageContext: _gameContext('call-1'),
      );
      final second = openPluginToolPage(
        page,
        provider,
        summary: _gameSummary,
        tool: _playTool,
        pageContext: _gameContext('call-2'),
      );
      expect(await first, isTrue);
      expect(await second, isTrue);
      // The window the old guard could not see: the route is remembered, the
      // page view has not reported itself visible yet.
      expect(debugHasPluginToolPageRoute(pageKey), isTrue);
      expect(PluginPageEngines.instance.isVisible(pageKey), isFalse);
      expect(pushes.length - before, 1, reason: 'one route for the page key');

      await tester.pump();
      // The first frame of a push builds the new route offstage (Flutter's
      // Hero-measurement frame), so the mid-transition count must include it.
      expect(
        find.byType(PluginPanelPage, skipOffstage: false),
        findsOneWidget,
        reason: 'a second route would put a second host on one engine',
      );
      await tester.pumpAndSettle();

      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(
        debugHasPluginToolPageRoute(pageKey),
        isFalse,
        reason: 'the entry goes when the route completes',
      );

      final third = await openPluginToolPage(
        page,
        provider,
        summary: _gameSummary,
        tool: _playTool,
        pageContext: _gameContext('call-3'),
      );
      await tester.pumpAndSettle();
      expect(third, isTrue);
      expect(pushes.length - before, 2, reason: 'a popped page opens again');
      expect(find.byType(PluginPanelPage), findsOneWidget);

      navigator.currentState!.pop();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a second open returns to the page instead of stacking a route', (
    tester,
  ) async {
    final provider = _ReadyProvider();
    addTearDown(provider.dispose);
    final navigator = GlobalKey<NavigatorState>();
    final pushes = <Route<dynamic>>[];
    late BuildContext page;

    await tester.pumpWidget(
      ChangeNotifierProvider<PluginProvider>.value(
        value: provider,
        child: MaterialApp(
          navigatorKey: navigator,
          navigatorObservers: [_RouteLog(pushes)],
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: Builder(
            builder: (context) {
              page = context;
              return const Scaffold(body: Text('chat'));
            },
          ),
        ),
      ),
    );

    await openPluginToolPage(
      page,
      provider,
      summary: _gameSummary,
      tool: _playTool,
      pageContext: _gameContext('call-1'),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PluginPanelPage), findsOneWidget);

    // Something unrelated above the page, as a result card or a dialog would be.
    unawaited(
      navigator.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('above')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('above'), findsOneWidget);
    final before = pushes.length;

    final reopened = await openPluginToolPage(
      page,
      provider,
      summary: _gameSummary,
      tool: _playTool,
      pageContext: _gameContext('call-2'),
    );
    await tester.pumpAndSettle();
    expect(reopened, isTrue);
    expect(
      find.text('above'),
      findsNothing,
      reason: 'it came back to the page',
    );
    expect(find.byType(PluginPanelPage), findsOneWidget);
    expect(pushes.length, before, reason: 'and pushed no second page');

    navigator.currentState!.pop();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'a second wait on one page is refused, and another plugin may wait',
    (tester) async {
      // #1166: a page is (plugin, conversation) and holds one call context, so
      // a second wait on it must be refused before it registers, pins or
      // pushes — while a different plugin's page may still wait. This drives
      // the real tool handler rather than calling the opener directly.
      final preferences = createBusinessTestPreferences();
      final settings = SettingsProvider(preferences);
      final assistants = AssistantProvider(preferences: preferences);
      final mcp = McpProvider(preferences: preferences);
      final mcpTools = McpToolService();
      final approvals = ToolApprovalService();
      addTearDown(settings.dispose);
      addTearDown(assistants.dispose);
      addTearDown(mcp.dispose);
      addTearDown(mcpTools.dispose);
      addTearDown(approvals.dispose);
      await tester.runAsync(
        () => Future.wait([settings.loaded, assistants.loaded, mcp.loaded]),
      );

      final provider = _WaitToolProvider();
      addTearDown(provider.dispose);
      final navigator = GlobalKey<NavigatorState>();
      final pushes = <Route<dynamic>>[];
      late BuildContext page;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settings),
            ChangeNotifierProvider<AssistantProvider>.value(value: assistants),
            ChangeNotifierProvider<McpProvider>.value(value: mcp),
            ChangeNotifierProvider<McpToolService>.value(value: mcpTools),
            ChangeNotifierProvider<PluginProvider>.value(value: provider),
          ],
          child: MaterialApp(
            navigatorKey: navigator,
            navigatorObservers: [_RouteLog(pushes)],
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: Builder(
              builder: (context) {
                page = context;
                return const Scaffold(body: Text('chat'));
              },
            ),
          ),
        ),
      );
      final handler = ToolHandlerService(contextProvider: page)
          .buildToolCallHandler(
            settings,
            const Assistant(
              id: 'a1',
              name: 'Assistant',
              localToolIds: <String>[
                'plg__cpl_game__play',
                'plg__cpl_other__play',
              ],
            ),
            approvalService: approvals,
            conversationId: 'c1',
          )!;
      final before = pushes.length;
      const args = <String, dynamic>{'move': 'e4'};

      final first = handler('plg__cpl_game__play', args, toolCallId: 'call-1');
      await tester.pumpAndSettle();
      expect(find.byType(PluginPanelPage), findsOneWidget);
      expect(
        pushes.length - before,
        1,
        reason: 'the first wait opens the page',
      );

      final second = await handler(
        'plg__cpl_game__play',
        args,
        toolCallId: 'call-2',
      );
      expect(jsonDecode(second! as String), {
        'ok': false,
        'error': 'another call is already waiting on this page',
      });
      expect(pushes.length - before, 1, reason: 'the refusal opened no page');
      expect(
        find.byType(PluginPanelPage),
        findsOneWidget,
        reason: 'a second route would put a second host on one engine',
      );
      expect(PluginToolReplies.instance.pendingCount, 1);
      expect(PluginToolReplies.instance.isWaiting('c1', 'call-2'), isFalse);

      // Another plugin in the same conversation owns another page and may wait.
      final other = handler('plg__cpl_other__play', args, toolCallId: 'call-3');
      await tester.pumpAndSettle();
      expect(
        find.byType(PluginPanelPage, skipOffstage: false),
        findsNWidgets(2),
        reason: 'another plugin opens its own page',
      );
      expect(pushes.length - before, 2, reason: 'and its own route');
      expect(PluginToolReplies.instance.pendingCount, 2);

      // Both pages still answer their own call, and neither call is orphaned.
      expect(
        PluginToolReplies.instance.reply(
          conversationId: 'c1',
          callId: 'call-1',
          pluginId: 'cpl-game',
          payload: const <String, Object?>{'move': 'd3'},
        )['ok'],
        isTrue,
      );
      expect(
        PluginToolReplies.instance.reply(
          conversationId: 'c1',
          callId: 'call-3',
          pluginId: 'cpl-other',
          payload: const <String, Object?>{'move': 'e5'},
        )['ok'],
        isTrue,
      );
      expect(jsonDecode((await first)! as String), {'ok': true, 'move': 'd3'});
      expect(jsonDecode((await other)! as String), {'ok': true, 'move': 'e5'});
      expect(PluginToolReplies.instance.pendingCount, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'a page mid-answer is not rebound by an older call reopening it',
    (tester) async {
      // The review probe for #1166: the one-call rule belongs to the writer.
      // With call-1 waiting and the route backed out (the wait's pin keeps the
      // page alive), tapping a finished call-0 card re-enters
      // openPluginToolPage -> preparePageInstance. If that overwrote the page's
      // context, the user's answer would resolve to call-0 and call-1 would
      // wait forever (there is no timeout on purpose).
      late Directory root;
      late PluginWebClient client;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('plugin_rebind_test');
        final catalogRoot = Directory(p.join(root.path, 'plugins'));
        final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-game'));
        await pluginDir.create(recursive: true);
        await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'schema': 1,
            'id': 'cpl-game',
            'name': 'Game',
            'description': 'test',
            'version': '1.0.0',
            'api': 1,
            'runtime': 'js',
            'entry': 'main.js',
            'ui': 'ui/index.html',
            'capabilities': <String>['storage', 'workspace'],
          }),
        );
        await File(
          p.join(pluginDir.path, 'main.js'),
        ).writeAsString('var ok = 1;');
        await Directory(p.join(pluginDir.path, 'ui')).create();
        await File(p.join(pluginDir.path, 'ui', 'index.html')).writeAsString(
          '<!doctype html><html><body><p id="root"></p></body></html>',
        );
        client = PluginWebClient(
          catalog: PluginCatalog(directory: catalogRoot),
          storeRoot: (_) => p.join(root.path, 'store'),
          mountView: (_) async => _SurfaceView(),
        );
      });
      var disposed = false;
      addTearDown(() async {
        if (!disposed) await client.dispose();
        if (await root.exists()) await root.delete(recursive: true);
      });
      final provider = _ClientPageProvider(client);
      addTearDown(provider.dispose);
      final key = PluginRuntimeKey.conversation('cpl-game', 'c1');
      final navigator = GlobalKey<NavigatorState>();
      late BuildContext page;
      await tester.pumpWidget(
        ChangeNotifierProvider<PluginProvider>.value(
          value: provider,
          child: MaterialApp(
            navigatorKey: navigator,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: Builder(
              builder: (context) {
                page = context;
                return const Scaffold(body: Text('chat'));
              },
            ),
          ),
        ),
      );

      // Trigger first: with nothing waiting, a different call id *does*
      // replace the stored context, so the guard below is what keeps call-1.
      await tester.runAsync(() async {
        await client.prepareInstance(key, context: _gameContext('call-1'));
        await client.prepareInstance(key, context: _gameContext('call-0'));
      });
      expect(client.contextFor(key)?.callId, 'call-0');

      // call-1 opens the page and starts waiting; the call holds its own pin.
      final answer = awaitToolReply(
        pluginId: 'cpl-game',
        conversationId: 'c1',
        callId: 'call-1',
        openPage: () => openPluginToolPage(
          page,
          provider,
          summary: _gameSummary,
          tool: _playTool,
          pageContext: _gameContext('call-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PluginPanelPage), findsOneWidget);
      expect(
        client.contextFor(key)?.callId,
        'call-1',
        reason: 'an un-waited page still takes the open call',
      );

      // The user backs out of the route; the waiting call is what keeps the
      // page (and its context) alive.
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(PluginPages.instance.ownersOf(key), {PluginPageOwner.wait});

      // A finished older call's card reopens the same page while call-1 waits.
      final reopened = await openPluginToolPage(
        page,
        provider,
        summary: _gameSummary,
        tool: _playTool,
        pageContext: _gameContext('call-0'),
      );
      await tester.pumpAndSettle();
      expect(reopened, isTrue);
      expect(find.byType(PluginPanelPage), findsOneWidget);
      expect(
        client.contextFor(key)?.callId,
        'call-1',
        reason: 'a page that is mid-answer is not rebound to another call',
      );
      expect(PluginToolReplies.instance.isWaiting('c1', 'call-1'), isTrue);

      // The page can still answer the call it was opened for.
      expect(
        PluginToolReplies.instance.reply(
          conversationId: 'c1',
          callId: 'call-1',
          pluginId: 'cpl-game',
          payload: const <String, Object?>{'move': 'd3'},
        )['ok'],
        isTrue,
      );
      expect(await answer, {'move': 'd3'});

      disposed = true;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await client.dispose();
    },
  );

  testWidgets('a workspace opens on its own route and closes back to the app', (
    tester,
  ) async {
    PluginPageEngines.instance.debugCreateEngine = _FakeEngineFactory().create;
    final navigator = GlobalKey<NavigatorState>();
    var prepares = 0;

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: Text('chat')),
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
    // The route's body is the page, not a hole the app shell paints over.
    expect(find.byType(PluginPanelPage), findsOneWidget);

    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(prepares, 1, reason: 'closing a route does not prepare a new page');
  });

  testWidgets('the first attach waits for the route transition', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    final engine = _FakeEngine();
    PluginPageEngines.instance.debugCreateEngine = (page, onTerminated) async =>
        engine;

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: Text('chat')),
      ),
    );

    unawaited(
      navigator.currentState!.push<void>(
        pluginWorkspaceRoute(
          pluginId: 'cpl-panel',
          title: 'Panel',
          prepare: () async {
            await PluginPageEngines.instance.viewFor(key);
            return true;
          },
        ),
      ),
    );
    // The page is built during the transition; it must not create a visible
    // WKWebView there (issue #1170).
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(engine.builds, 0, reason: 'no platform view mid-transition');

    await tester.pumpAndSettle();
    expect(engine.builds, 1, reason: 'attached once the route settled');
  });
}

/// An engine with no platform view: enough to count attaches and real loads.
final class _FakeEngine extends PluginPageEngine {
  _FakeEngine([PluginRuntimeKey? key])
    : super(key: key ?? const PluginRuntimeKey(pluginId: 'cpl-panel')) {
    _ready.complete();
  }

  final _ready = Completer<void>();
  int builds = 0;
  int documents = 0;
  bool visible = true;
  bool _disposed = false;

  @override
  Future<void> get ready => _ready.future;

  @override
  Future<void> get viewReady => Future<void>.value();

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    documents++;
  }

  @override
  Widget buildView() {
    builds++;
    return const SizedBox.expand(child: Text('engine-view'));
  }

  @override
  Future<void> setVisible(bool visible) async => this.visible = visible;

  @override
  Future<void> evaluate(String script) async {}

  @override
  Future<void> dispose() async => _disposed = true;
}

final class _FakeEngineFactory {
  final engines = <_FakeEngine>[];

  Future<PluginPageEngine> create(
    PluginRuntimeKey key,
    void Function() onTerminated,
  ) async {
    final engine = _FakeEngine(key);
    engines.add(engine);
    return engine;
  }
}

final class _ReadyProvider extends PluginProvider {
  _ReadyProvider() : super(directoryLoader: () async => Directory.systemTemp);

  int prepares = 0;
  final keys = <PluginRuntimeKey>[];
  final contexts = <PluginPageContext?>[];

  @override
  Future<bool> preparePageInstance(
    PluginRuntimeKey key, {
    PluginPageContext? context,
  }) async {
    prepares++;
    keys.add(key);
    contexts.add(context);
    return true;
  }
}

/// A provider with one waiting plugin tool installed, answering every call with
/// a successful opening snapshot and never touching a client.
final class _WaitToolProvider extends _ReadyProvider {
  _WaitToolProvider() {
    installed = const <PluginSummary>[
      _gameSummaryWithTools,
      _otherSummaryWithTools,
    ];
  }

  int pushes = 0;

  @override
  Future<String> invokeTool(
    String pluginId,
    String toolName,
    Map<String, Object?> args, {
    Map<String, Object?> context = const <String, Object?>{},
  }) async {
    return jsonEncode(<String, Object?>{'ok': true, 'turn': 'white'});
  }

  @override
  Future<bool> pushResult({
    required String pluginId,
    required String conversationId,
    required String callId,
    required Map<String, Object?> params,
  }) async {
    pushes++;
    return true;
  }
}

/// A provider whose page preparation is the real client's — no fake — so the
/// context writer is the code under test.
final class _ClientPageProvider extends PluginProvider {
  _ClientPageProvider(this._pageClient)
    : super(directoryLoader: () async => Directory.systemTemp);

  final PluginWebClient _pageClient;

  @override
  Future<bool> preparePageInstance(
    PluginRuntimeKey key, {
    PluginPageContext? context,
  }) async {
    await _pageClient.prepareInstance(key, context: context);
    return true;
  }
}

/// A page with no browser behind it: enough for the real client to load a
/// document and keep one context.
final class _SurfaceView implements PluginWebView {
  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {}

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {}

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {}

  @override
  Future<void> dispose() async {}
}

/// Counts the routes a navigator pushed, so "one route" is a number.
final class _RouteLog extends NavigatorObserver {
  _RouteLog(this.pushes);

  final List<Route<dynamic>> pushes;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushes.add(route);
  }
}

const _gameSummary = PluginSummary(
  id: 'cpl-game',
  name: 'Game',
  description: '',
  installed: true,
  enabled: true,
  availableBuiltin: false,
);

const _playTool = PluginToolSpec(
  name: 'play',
  description: '',
  parameters: <String, dynamic>{},
  page: 'ui/index.html',
  wait: 'user',
);

const _gameSummaryWithTools = PluginSummary(
  id: 'cpl-game',
  name: 'Game',
  description: '',
  installed: true,
  enabled: true,
  availableBuiltin: false,
  tools: <PluginToolSpec>[_playTool],
);

const _otherSummaryWithTools = PluginSummary(
  id: 'cpl-other',
  name: 'Other',
  description: '',
  installed: true,
  enabled: true,
  availableBuiltin: false,
  tools: <PluginToolSpec>[_playTool],
);

PluginPageContext _gameContext(String callId) => PluginPageContext(
  conversationId: 'c1',
  conversationTitle: 'Game',
  callId: callId,
  messageIndex: 1,
  params: const <String, Object?>{},
  locale: 'en',
);
