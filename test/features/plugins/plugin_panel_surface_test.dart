import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engine.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/pages/plugin_panel_page.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_tool_page_opener.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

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
  });

  tearDown(() async {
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
    // One frame for the post-frame prepare, one for the view it builds.
    await tester.pump();
    await tester.pump();
    await tester.pump();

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
    var prepares = 0;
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
          prepare: () async {
            prepares++;
            // The first prepare succeeds; the recovery's does not.
            return prepares == 1;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(prepares, 1);
    expect(find.text('engine-view'), findsOneWidget);

    // `PluginPages.release` -> `unmount` while the surface is still mounted.
    PluginPageEngines.instance.unmount(key);
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(prepares, 2, reason: 'one remount attempt');
    expect(find.text('engine-view'), findsNothing, reason: 'not a dead view');
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PluginPanelPage)),
    )!;
    expect(find.text(l10n.pluginStateBroken), findsOneWidget);
  });

  testWidgets('opening a page for a visible key reuses it, never pushes', (
    tester,
  ) async {
    final provider = _ReadyProvider();
    addTearDown(provider.dispose);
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

  testWidgets('a visible page answers a second wait call without a route', (
    tester,
  ) async {
    final provider = _ReadyProvider();
    addTearDown(provider.dispose);
    final key = PluginRuntimeKey.conversation('cpl-game', 'c1');
    final pageContext = const PluginPageContext(
      conversationId: 'c1',
      conversationTitle: 'Game',
      callId: 'call-2',
      messageIndex: 2,
      params: <String, Object?>{},
      locale: 'en',
    );
    const summary = PluginSummary(
      id: 'cpl-game',
      name: 'Game',
      description: '',
      installed: true,
      enabled: true,
      availableBuiltin: false,
    );
    const tool = PluginToolSpec(
      name: 'play',
      description: '',
      parameters: <String, dynamic>{},
      page: 'ui/index.html',
      wait: 'user',
    );
    late BuildContext page;
    await tester.pumpWidget(
      ChangeNotifierProvider<PluginProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              page = context;
              return const Scaffold(body: Text('chat'));
            },
          ),
        ),
      ),
    );

    PluginPageEngines.instance.reportVisibility(key, 'host', true);
    final opened = await openPluginToolPage(
      page,
      provider,
      summary: summary,
      tool: tool,
      pageContext: pageContext,
    );
    await tester.pumpAndSettle();

    expect(opened, isTrue);
    expect(provider.prepares, 1);
    expect(provider.keys.single, key);
    expect(
      provider.contexts.single?.callId,
      'call-2',
      reason: 'the new call context reached the page already on screen',
    );
    expect(
      find.byType(PluginPanelPage),
      findsNothing,
      reason: 'a second route would put a second host on one engine',
    );
  });

  testWidgets('a workspace opens on its own route and closes back to the app', (
    tester,
  ) async {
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
  _FakeEngine() : super(key: const PluginRuntimeKey(pluginId: 'cpl-panel')) {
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
