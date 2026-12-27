import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_page_origin.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engine.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_engines.dart';
import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_sandbox.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_theme_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;

/// The registry replaces the app-level `PluginWebHost` as the one owner of a
/// plugin page. These pin the parts a widget test can reach: a mount that never
/// comes up fails instead of hanging, a build with no engine refuses at once,
/// and one page has exactly one visible host.
void main() {
  // The page engine reads `WidgetsBinding.instance.platformDispatcher.views` to
  // start the headless view at the window's size, and the origin below is real
  // I/O: a plain `test` plus the binding, not fake async.
  TestWidgetsFlutterBinding.ensureInitialized();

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
    const document = 'http://127.0.0.2:41000/';

    test('drains the empty document first', () async {
      final load = PluginDocumentLoad();
      load.onLoadStop(null);
      await load.drainInitial(timeout: const Duration(milliseconds: 50));
      expect(load.isReady, isFalse);
    });

    test('a stop that reports the document completes the page', () async {
      final load = PluginDocumentLoad();
      load.beginDocument(document);
      load.onLoadStop(document);
      await expectLater(load.ready, completes);
      expect(load.isReady, isTrue);
    });

    test('a stop that reports anything else leaves the page loading', () async {
      // This is the rule the Windows `loadData` concession weakened: every page
      // is navigated to now, so the stop that answers it must be the document's
      // own URL. An empty document arriving late, or a navigation the policy
      // cancelled, must not complete the page early.
      final load = PluginDocumentLoad();
      load.beginDocument(document);
      load.onLoadStop('about:blank');
      await Future<void>.delayed(Duration.zero);
      expect(load.isReady, isFalse);

      // The document's own stop still answers it afterwards.
      load.onLoadStop(document);
      await expectLater(load.ready, completes);
    });

    test('the same URL spelled differently still answers the page', () async {
      final load = PluginDocumentLoad();
      load.beginDocument(document);
      // An engine normalizes the scheme's case; a page that never matches its
      // own stop would be a spinner with no end.
      load.onLoadStop(document.replaceFirst('http:', 'HTTP:'));
      await expectLater(load.ready, completes);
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
      load.beginDocument(document);
      load.dispose();
      await expectLater(load.ready, throwsA(isA<PluginHostException>()));
    });
  });

  test('Apple pages get a private data store, other platforms do not', () {
    for (final platform in <TargetPlatform>[
      TargetPlatform.iOS,
      TargetPlatform.macOS,
    ]) {
      // Apple has one loopback host, so two plugins differ only by port — and a
      // cookie jar is per host. `incognito: true` is the only isolation Apple
      // offers: the vendored engine sets WKWebsiteDataStore.nonPersistent().
      expect(pluginPageNeedsPrivateDataStore(platform), isTrue);
      expect(pluginPageWebViewSettings(platform: platform).incognito, isTrue);
    }
    for (final platform in <TargetPlatform>[
      TargetPlatform.android,
      TargetPlatform.windows,
      TargetPlatform.linux,
    ]) {
      // One address per plugin already partitions the jar here.
      expect(pluginPageNeedsPrivateDataStore(platform), isFalse);
      expect(pluginPageWebViewSettings(platform: platform).incognito, isFalse);
    }
  });

  group('the origin a page is served from', () {
    late Directory root;
    late Directory plugins;
    late InAppWebViewPlatform? previous;
    late _FakePluginPlatform platform;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('cuplivo-plugin-origin-');
      plugins = await Directory(
        p.join(root.path, 'plugins'),
      ).create(recursive: true);
      PluginPageOrigins.start(
        pluginsRoot: plugins,
        draftsRoot: Directory(p.join(plugins.path, '.drafts')),
        policy: LoopbackHostPolicy.dedicated,
      );
      platform = _FakePluginPlatform();
      previous = InAppWebViewPlatform.instance;
      InAppWebViewPlatform.instance = platform;
    });

    tearDown(() async {
      if (previous != null) InAppWebViewPlatform.instance = previous;
      await PluginPageOrigins.close();
      try {
        await root.delete(recursive: true);
      } catch (_) {
        // A listener already gave the folder back; nothing to act on.
      }
    });

    const document = '<html><body>composed</body></html>';

    Future<Uri> load(String pluginId) async {
      final folder = await Directory(
        p.join(plugins.path, pluginId),
      ).create(recursive: true);
      final engine = PluginPageEngine(key: PluginRuntimeKey.plugin(pluginId));
      addTearDown(engine.dispose);
      await engine.start();
      await engine.loadDocument(
        html: document,
        folder: folder,
        page: 'ui/index.html',
      );
      await engine.ready;
      return Uri.parse(platform.requested.last.toString());
    }

    test('the document is navigated from the loopback origin', () async {
      final url = await load('cpl-stop');

      // Not a `data:` document and not `about:blank`: a real, potentially
      // trustworthy origin is what makes `isSecureContext`, `localStorage` and
      // the native date/time pickers work — and its own address is what makes it
      // this plugin's origin alone.
      expect(url.scheme, 'http');
      expect(RegExp(r'^127\.0\.0\.[0-9]+$').hasMatch(url.host), isTrue);
      expect(url.hasPort, isTrue);
      expect(url.port, isNot(0));
      expect(url.path, '/ui/index.html');
      expect(url.query, isEmpty);
    });

    test('two pages of one plugin share the origin', () async {
      final first = await load('cpl-stop');
      final second = await load('cpl-stop');

      expect(second.origin, first.origin, reason: 'one listener, one origin');
      expect(second.path, first.path);
      // A pool can hold two instances of one plugin; both read the same origin.
      expect(platform.requested, hasLength(2));
    });

    test('two plugins are two origins', () async {
      final first = await load('cpl-one');
      final second = await load('cpl-two');

      expect(second.origin, isNot(first.origin));
      expect(
        second.host,
        isNot(first.host),
        reason: 'Windows and Android separate plugins by address',
      );
    });

    test('a page dropped while its document loads gives its origin back', () async {
      final folder = await Directory(
        p.join(plugins.path, 'cpl-race'),
      ).create(recursive: true);
      final engine = PluginPageEngine(
        key: const PluginRuntimeKey(pluginId: 'cpl-race'),
      );
      await engine.start();
      final load = engine.loadDocument(
        html: '<html><body>draft secret</body></html>',
        folder: folder,
        page: 'ui/index.html',
      );
      // The surface leaves while the document is still being served: the page is
      // dropped, and the origin it just asked for must not outlive it. One turn
      // gets `loadDocument` past its checks and into `origins.publish`, which
      // awaits the folder and the bind.
      await Future<void>.delayed(Duration.zero);
      await engine.dispose();
      await expectLater(
        load,
        throwsA(
          isA<PluginHostException>().having(
            (error) => error.toString(),
            'message',
            contains('the plugin page is gone'),
          ),
        ),
      );

      // The hold went with it: a page published now is a new origin under one
      // holder, so releasing it closes it. A leaked hold would leave it at two
      // holders and it would keep serving the draft.
      final again = await PluginPageOrigins.current!.publish(
        folder: folder,
        document: '<html><body>second</body></html>',
        page: 'ui/index.html',
      );
      await again.release();
      expect(
        again.hold,
        throwsA(isA<PluginHostException>()),
        reason: 'the dropped page gave its hold back',
      );
    });

    test(
      'no channel between two plugin pages: a page cannot navigate away',
      () async {
        final page = await load('cpl-stop');
        final view = platform.views.single;

        // A second browsing context is the only way to obtain another page's
        // WindowProxy — and with it `window.name` or a `postMessage` target. The
        // engine refuses to create one.
        final settings = view.params.initialSettings;
        expect(settings, isNotNull);
        expect(settings!.supportMultipleWindows, isFalse);
        expect(settings.javaScriptCanOpenWindowsAutomatically, isFalse);

        Future<NavigationActionPolicy?> policyFor(String url) =>
            view.params.shouldOverrideUrlLoading!(
              view.wrapper,
              NavigationAction(
                request: URLRequest(url: WebUri(url)),
                isForMainFrame: true,
              ),
            );

        // Once the document has landed, every navigation is cancelled: a page
        // cannot leave for another document, its own included, so there is no
        // second page it could ever meet.
        expect(
          await policyFor('https://example.com/'),
          NavigationActionPolicy.CANCEL,
        );
        expect(await policyFor(page.toString()), NavigationActionPolicy.CANCEL);
        // Neither request reached the engine as a load.
        expect(platform.requested, hasLength(1));
      },
    );

    test(
      'a plugin folder that is not a plugin folder is a page error',
      () async {
        final engine = PluginPageEngine(
          key: const PluginRuntimeKey(pluginId: 'cpl-outside'),
        );
        addTearDown(engine.dispose);
        await engine.start();
        final outside = await Directory(
          p.join(root.path, 'elsewhere'),
        ).create(recursive: true);

        await expectLater(
          engine.loadDocument(
            html: '<html></html>',
            folder: outside,
            page: 'ui/index.html',
          ),
          throwsA(isA<PluginHostException>()),
        );
        // The same exception a failed load reports, so the panel shows an error
        // instead of a blank page.
        await expectLater(engine.ready, throwsA(isA<PluginHostException>()));
      },
    );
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

/// The smallest platform that can drive a page: it delivers the empty
/// document's stop, then asks the navigation policy about every navigation the
/// way the engines do, and reports the stop for the URL it was asked to load.
class _FakePluginPlatform extends InAppWebViewPlatform {
  final views = <_FakePluginHeadless>[];
  final requested = <WebUri>[];

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) {
    final view = _FakePluginHeadless(
      params,
      this,
      'plugin-headless-${views.length + 1}',
    );
    views.add(view);
    return view;
  }

  @override
  PlatformInAppWebViewController createPlatformInAppWebViewController(
    PlatformInAppWebViewControllerCreationParams params,
  ) {
    // The engine rebuilds its own Dart controller from the params it already
    // holds (`fromPlatformCreationParams`), so the id is the only link back to
    // the fake view behind it.
    for (final view in views) {
      if (view.id == params.id) return _FakePluginController(params, view);
    }
    throw StateError('no fake view for controller ${params.id}');
  }
}

class _FakePluginHeadless extends PlatformHeadlessInAppWebView {
  _FakePluginHeadless(super.params, this.platform, this.id)
    : super.implementation();

  final _FakePluginPlatform platform;

  @override
  final String id;

  late final _FakePluginController controller = _FakePluginController(
    PlatformInAppWebViewControllerCreationParams(id: id),
    this,
  );

  bool _running = false;
  bool _disposed = false;

  @override
  bool isRunning() => _running && !_disposed;

  @override
  PlatformInAppWebViewController get webViewController => controller;

  InAppWebViewController _wrapper(PlatformInAppWebViewController controller) =>
      params.controllerFromPlatform!(controller) as InAppWebViewController;

  /// The Dart controller the platform callbacks hand to the engine.
  InAppWebViewController get wrapper => _wrapper(controller);

  @override
  Future<void> run() async {
    _running = true;
    params.onWebViewCreated!(_wrapper(controller));
    // The empty document every new WebView owns.
    params.onLoadStop!(_wrapper(controller), WebUri('about:blank'));
  }

  @override
  Future<void> dispose() async => _disposed = true;
}

class _FakePluginController extends PlatformInAppWebViewController {
  _FakePluginController(super.params, this.headless) : super.implementation();

  final _FakePluginHeadless headless;

  _FakePluginPlatform get platform => headless.platform;

  InAppWebViewController get _wrapper => headless._wrapper(this);

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    final url = urlRequest.url!;
    // Windows and the WebKit engines ask the policy about a document
    // navigation before it lands, so a policy that cancels the app's own
    // `loadUrl` leaves a page that never loads. The fake reproduces that order.
    final policy = await headless.params.shouldOverrideUrlLoading!(
      _wrapper,
      NavigationAction(request: urlRequest, isForMainFrame: true),
    );
    if (policy == NavigationActionPolicy.CANCEL) return;
    platform.requested.add(url);
    headless.params.onLoadStop!(_wrapper, url);
  }

  @override
  void dispose({bool isKeepAlive = false}) {}
}
