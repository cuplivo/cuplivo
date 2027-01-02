import 'dart:async';

import 'package:Cuplivo/core/services/plugins/plugin_page_engine.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_sandbox.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_theme_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// The registry replaces the app-level `PluginWebHost` as the one owner of a
/// plugin page. These pin the parts a widget test can reach: a mount that never
/// comes up fails instead of hanging, a build with no engine refuses at once,
/// and one page has exactly one visible host.
void main() {
  setUp(() {
    PluginPageEngines.instance.mountTimeout = const Duration(milliseconds: 50);
  });

  tearDown(() async {
    await PluginPageEngines.instance.debugReset();
  });

  test('a page that never starts fails instead of waiting forever', () async {
    final key = PluginRuntimeKey.plugin('cpl-stalled');
    var dropped = 0;
    PluginPageEngines.instance.onPageDropped = (_) => dropped++;
    PluginPageEngines.instance.debugCreateEngine = (key, onTerminated) =>
        Completer<PluginPageEngine>().future;

    // Nothing ever answers: exactly the shape of a stalled engine. The
    // expectation is attached before the timeout fires.
    final pending = expectLater(
      PluginPageEngines.instance.viewFor(key),
      throwsA(
        isA<PluginHostException>().having(
          (error) => error.toString(),
          'detail',
          contains('did not start'),
        ),
      ),
    );
    await pending;

    // A dead page is not remembered, so the next render mounts a fresh one.
    expect(PluginPageEngines.instance.mountedKeys, isEmpty);
    // And whoever was waiting on it hears that it went away.
    expect(dropped, 1);
  });

  testWidgets(
    'a stale start failure does not drop the engine that replaced it',
    (tester) async {
      final previous = InAppWebViewPlatform.instance;
      final platform = _FakePluginPlatform(stallFirst: true);
      InAppWebViewPlatform.instance = platform;
      addTearDown(() {
        if (previous != null) InAppWebViewPlatform.instance = previous;
      });
      final key = PluginRuntimeKey.plugin('cpl-replaced');
      var dropped = 0;
      // This drives the real registry path with a fake platform. The Linux CI
      // host has no embedded WebView, so open the mount seam explicitly.
      PluginPageEngines.instance.mountable = true;
      PluginPageEngines.instance.onPageDropped = (_) => dropped++;
      PluginPageEngines.instance.mountTimeout = const Duration(seconds: 5);

      // The first engine never gets a controller. Its host replaces it before
      // the disposed engine's start future fails.
      final first = PluginPageEngines.instance.viewFor(key);
      final firstFailed = expectLater(
        first,
        throwsA(isA<PluginHostException>()),
      );
      // Creating the platform view is not guaranteed to have completed by the
      // time viewFor returns. Wait for the stalled first run itself before
      // replacing the engine, or the replacement's start becomes the stalled
      // one instead.
      for (var frame = 0; frame < 20 && platform.runs == 0; frame++) {
        await tester.pump();
      }
      expect(platform.headless, isNotNull);
      expect(platform.runs, 1);
      PluginPageEngines.instance.unmount(key);
      PluginPageEngines.instance.claim(key, 'new-host');
      final second = await PluginPageEngines.instance.viewFor(key);
      await firstFailed;

      expect(dropped, 0, reason: 'the stale failure is not the current engine');
      expect(PluginPageEngines.instance.isClaimed(key), isTrue);
      expect(PluginPageEngines.instance.mountedKeys, contains(key));
      expect(second.isDisposed, isFalse);
    },
  );

  test(
    'a stale hook failure does not drop the engine that replaced it',
    () async {
      final key = PluginRuntimeKey.plugin('cpl-theme');
      var dropped = 0;
      PluginPageEngines.instance.onPageDropped = (_) => dropped++;
      PluginPageEngines.instance.mountTimeout = const Duration(seconds: 5);
      final first = Completer<PluginPageEngine>();
      final replacement = _RecordingEngine();
      var calls = 0;
      PluginPageEngines.instance.debugCreateEngine = (key, onTerminated) {
        calls++;
        return calls == 1
            ? first.future
            : Future<PluginPageEngine>.value(replacement);
      };

      final firstView = PluginPageEngines.instance.viewFor(key);
      final firstFailed = expectLater(firstView, throwsA(isA<StateError>()));
      PluginPageEngines.instance.unmount(key);
      final second = await PluginPageEngines.instance.viewFor(key);
      first.completeError(StateError('stale start'));
      await firstFailed;

      expect(dropped, 0, reason: 'the newer attempt is still the current one');
      expect(identical(second, replacement), isTrue);
      expect(second.isDisposed, isFalse);
      expect(PluginPageEngines.instance.mountedKeys, contains(key));
    },
  );

  test('without an engine the registry refuses at once, never hangs', () async {
    PluginPageEngines.instance.mountable = false;
    await expectLater(
      PluginPageEngines.instance.viewFor(
        PluginRuntimeKey.plugin('cpl-no-engine'),
      ),
      throwsA(
        isA<PluginHostException>().having(
          (error) => error.toString(),
          'detail',
          contains('no plugin engine'),
        ),
      ),
    );
    expect(PluginPageEngines.instance.mountedKeys, isEmpty);
  });

  test('one page has one visible host', () async {
    final key = PluginRuntimeKey.plugin('cpl-claim');
    final engines = PluginPageEngines.instance;
    var changes = 0;
    final subscription = engines.claimChanges.listen((_) => changes++);
    addTearDown(subscription.cancel);

    expect(engines.claim(key, 'first'), isTrue);
    expect(engines.claim(key, 'second'), isFalse);
    // The same host asking twice is still one host.
    expect(engines.claim(key, 'first'), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(changes, 1, reason: 'one claim appeared');

    engines.releaseClaim(key, 'second');
    expect(engines.isClaimed(key), isTrue, reason: 'not the owner');
    engines.releaseClaim(key, 'first');
    expect(engines.isClaimed(key), isFalse);
    expect(engines.claim(key, 'second'), isTrue);
    engines.releaseClaim(key, 'second');
  });

  test('a theme switch reaches every live engine without a reload', () async {
    final engine = _RecordingEngine();
    PluginPageEngines.instance.debugCreateEngine = (key, onTerminated) async =>
        engine;
    await PluginPageEngines.instance.viewFor(
      PluginRuntimeKey.plugin('cpl-theme'),
    );

    await PluginPageEngines.instance.updateTheme(<String, String>{
      '--cpl-bg': '#101010',
    });

    expect(engine.scripts, hasLength(1));
    expect(engine.scripts.single, contains('--cpl-bg:#101010'));
    expect(engine.scripts.single, contains(PluginSandbox.themeStyleId));
  });

  test('a stalled theme evaluate cannot starve the other pages', () async {
    PluginPageEngines.instance.evaluateTimeout = const Duration(
      milliseconds: 30,
    );
    final hanging = _HangingEngine();
    final live = _RecordingEngine();
    PluginPageEngines.instance.debugCreateEngine = (key, onTerminated) async =>
        key.pluginId == 'cpl-hang' ? hanging : live;
    await PluginPageEngines.instance.viewFor(
      PluginRuntimeKey.plugin('cpl-hang'),
    );
    await PluginPageEngines.instance.viewFor(
      PluginRuntimeKey.plugin('cpl-live'),
    );

    final stopwatch = Stopwatch()..start();
    await PluginPageEngines.instance.updateTheme(<String, String>{
      '--cpl-bg': '#202020',
    });
    stopwatch.stop();

    // One page never answers; the wait is bounded and the other page still got
    // the new colours.
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(live.scripts, hasLength(1));
    expect(live.scripts.single, contains('--cpl-bg:#202020'));
  });

  group('which load stop answers the document', () {
    test('drains the empty document first', () async {
      final load = PluginDocumentLoad();
      load.onLoadStop(null);
      await load.drainInitial(timeout: const Duration(milliseconds: 50));
      expect(load.isReady, isFalse);
    });

    test('a blank stop after loadData completes the document', () async {
      final load = PluginDocumentLoad();
      load.beginDocument();
      // Windows: NavigateToString completes with `about:blank` and no start.
      // After the drain, the next stop is the document's.
      load.onLoadStop('about:blank');
      await expectLater(load.ready, completes);
      expect(load.isReady, isTrue);
    });

    test('a stop before beginDocument is only the empty document', () async {
      final load = PluginDocumentLoad();
      var state = 'pending';
      unawaited(
        load.ready.then(
          (_) => state = 'ready',
          onError: (Object _) => state = 'error',
        ),
      );
      load.onLoadStop('about:blank');
      await Future<void>.delayed(Duration.zero);
      expect(state, 'pending');
      // It answered the empty-document wait instead; the plugin document was
      // never requested yet.
      await expectLater(load.initialLoad, completes);
      load.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(state, 'error');
    });

    test('a pending document fails when the engine is disposed', () async {
      final load = PluginDocumentLoad();
      load.beginDocument();
      load.dispose();
      await expectLater(load.ready, throwsA(isA<PluginHostException>()));
    });
  });

  testWidgets('a Windows-shaped loadData stop still loads the page', (
    tester,
  ) async {
    final previous = InAppWebViewPlatform.instance;
    final platform = _FakePluginPlatform();
    InAppWebViewPlatform.instance = platform;
    addTearDown(() {
      if (previous != null) InAppWebViewPlatform.instance = previous;
    });
    final engine = PluginPageEngine(
      key: const PluginRuntimeKey(pluginId: 'cpl-stop'),
    );
    addTearDown(engine.dispose);

    await engine.start();
    await engine.loadDocument(
      html: '<html></html>',
      baseUrl: 'file:///plugins/cpl-stop/',
    );

    // The fake engine delivered the Windows shape: loadData completed with an
    // `about:blank` stop and no onLoadStart. The page must still become ready.
    await expectLater(engine.ready, completes);
    expect(platform.headless, isNotNull);
    expect(platform.loads, 1);
    expect(platform.headless!.starts, 0);
  });

  test('the nine colours come from the app theme, not from the page', () {
    final light = pluginThemeTokens(ThemeData.light());
    final dark = pluginThemeTokens(ThemeData.dark());

    // The same names the sandbox injects: one list, so a tenth value cannot be
    // added in one place and forgotten in the other.
    expect(light.keys, PluginSandbox.themeVariables);
    expect(dark.keys, PluginSandbox.themeVariables);
    for (final entry in light.entries) {
      if (entry.key == '--cpl-text-scale') {
        expect(entry.value, '1.000');
        continue;
      }
      expect(
        RegExp(r'^#[0-9a-f]{6}$').hasMatch(entry.value),
        isTrue,
        reason: '${entry.key}: ${entry.value}',
      );
    }
    expect(
      pluginThemeTokens(ThemeData.light(), textScale: 1.25)['--cpl-text-scale'],
      '1.250',
    );
    // A light app and a dark app must not produce the same background.
    expect(light['--cpl-bg'], isNot(dark['--cpl-bg']));
  });
}

final class _RecordingEngine extends PluginPageEngine {
  _RecordingEngine()
    : super(key: const PluginRuntimeKey(pluginId: 'cpl-theme'));

  final scripts = <String>[];
  var _disposed = false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> evaluate(String script) async => scripts.add(script);

  @override
  Future<void> dispose() async => _disposed = true;
}

final class _HangingEngine extends PluginPageEngine {
  _HangingEngine() : super(key: const PluginRuntimeKey(pluginId: 'cpl-hang'));

  final _never = Completer<void>();

  @override
  Future<void> evaluate(String script) => _never.future;

  @override
  bool get isDisposed => false;

  @override
  Future<void> dispose() async {}
}

/// The smallest platform that can drive one headless page: it delivers the
/// empty document's stop, then a `loadData` stop without a start.
class _FakePluginPlatform extends InAppWebViewPlatform {
  _FakePluginPlatform({this.stallFirst = false});

  final bool stallFirst;
  _FakePluginHeadless? headless;
  int loads = 0;
  int runs = 0;

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) => headless = _FakePluginHeadless(params, this);

  @override
  PlatformInAppWebViewController createPlatformInAppWebViewController(
    PlatformInAppWebViewControllerCreationParams params,
  ) => _FakePluginController(params, this);
}

class _FakePluginHeadless extends PlatformHeadlessInAppWebView {
  _FakePluginHeadless(super.params, this.platform) : super.implementation();

  final _FakePluginPlatform platform;
  late final _FakePluginController controller = _FakePluginController(
    PlatformInAppWebViewControllerCreationParams(id: 'plugin-headless'),
    platform,
  );
  bool _running = false;
  bool _disposed = false;
  int starts = 0;

  @override
  String get id => 'plugin-headless';

  @override
  bool isRunning() => _running && !_disposed;

  @override
  PlatformInAppWebViewController get webViewController => controller;

  InAppWebViewController _wrapper(PlatformInAppWebViewController controller) =>
      params.controllerFromPlatform!(controller) as InAppWebViewController;

  @override
  Future<void> run() async {
    _running = true;
    if (platform.stallFirst && platform.runs++ == 0) return;
    params.onWebViewCreated!(_wrapper(controller));
    // The empty document every new WebView owns.
    params.onLoadStop!(_wrapper(controller), WebUri('about:blank'));
  }

  @override
  Future<void> dispose() async => _disposed = true;
}

class _FakePluginController extends PlatformInAppWebViewController {
  _FakePluginController(super.params, this.platform) : super.implementation();

  final _FakePluginPlatform platform;
  int starts = 0;

  InAppWebViewController get _wrapper => platform.headless!._wrapper(this);

  @override
  Future<void> loadData({
    required String data,
    String mimeType = 'text/html',
    String encoding = 'utf8',
    WebUri? baseUrl,
    Uri? androidHistoryUrl,
    WebUri? historyUrl,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    platform.loads++;
    // The Windows behaviour: NavigateToString ignores baseUrl, reports
    // `about:blank`, and raises no start this engine can see.
    platform.headless!.params.onLoadStop!(_wrapper, WebUri('about:blank'));
  }

  @override
  void dispose({bool isKeepAlive = false}) {}
}
