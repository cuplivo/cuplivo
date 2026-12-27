import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'plugin_page_origin.dart';
import 'plugin_renderer.dart';
import 'plugin_runtime_pool.dart';
import 'plugin_web_runtime.dart';

/// Whether a plugin page needs a private `WKWebsiteDataStore` (`incognito`).
///
/// Apple platforms only. They have one loopback host — 127.0.0.1 — so two
/// plugins differ by port, and a cookie jar is per host, not per port. With
/// `incognito: true` the vendored iOS/macOS engine sets
/// `WKWebsiteDataStore.nonPersistent()` for that WebView
/// (dependencies/flutter_inappwebview_ios/ios/Classes/InAppWebView/
/// InAppWebView.swift:617-618, and the macOS copy at InAppWebView.swift:260), so
/// each page gets a store of its own instead of the default store the in-app
/// browser and the Harness also use.
///
/// Windows and Android already give each plugin its own address, so their
/// settings do not change: one address is one cookie jar.
@visibleForTesting
bool pluginPageNeedsPrivateDataStore(TargetPlatform platform) =>
    platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;

/// The WebView settings for a plugin page.
///
/// One function because the headless engine and the visible one must not drift:
/// both reach it through `PluginPageEngine._settings`.
InAppWebViewSettings pluginPageWebViewSettings({
  TargetPlatform? platform,
}) => InAppWebViewSettings(
  javaScriptEnabled: true,
  disableContextMenu: true,
  // The page paints its own colours; the surface behind it is the host's
  // theme colour until the first paint, not a black native background.
  transparentBackground: true,
  supportZoom: false,
  // The document is served from this plugin's own loopback origin and its
  // entry and page are inlined into it, so the page needs no file access at
  // all — and without it the page cannot read anything beside it.
  allowFileAccess: false,
  allowContentAccess: false,
  allowFileAccessFromFileURLs: false,
  allowUniversalAccessFromFileURLs: false,
  javaScriptCanOpenWindowsAutomatically: false,
  supportMultipleWindows: false,
  geolocationEnabled: false,
  // No downloads, no media autoplay: a plugin renders GenUI, it does not get
  // to start background audio.
  allowBackgroundAudioPlaying: false,
  // Apple's only cookie isolation: see [pluginPageNeedsPrivateDataStore].
  incognito: pluginPageNeedsPrivateDataStore(platform ?? defaultTargetPlatform),
);

/// Decides which `onLoadStop` answers the plugin document.
///
/// A new WebView already owns an empty document, and its stop may arrive late.
/// The engine drains it first; after [beginDocument] only a stop that reports
/// the document's own URL answers the page, so a late empty-document stop or a
/// navigation the policy refused cannot complete it early.
class PluginDocumentLoad {
  final Completer<void> _ready = Completer<void>();
  final Completer<void> _initial = Completer<void>();
  bool _requested = false;
  bool _disposed = false;
  String? _documentUrl;

  /// The plugin document is in place and its scripts have run.
  Future<void> get ready => _ready.future;

  /// The empty document a new WebView owns has finished loading.
  Future<void> get initialLoad => _initial.future;

  bool get isReady => _ready.isCompleted;

  /// Waits for the empty document, bounded: a platform that never reports it
  /// must not delay every page for the whole drain window.
  Future<void> drainInitial({required Duration timeout}) async {
    if (_initial.isCompleted) return;
    await _initial.future.timeout(timeout, onTimeout: () {});
  }

  /// A load is about to be requested for [url]; a stop that reports it belongs
  /// to the page.
  void beginDocument(String url) {
    _documentUrl = url;
    _requested = true;
  }

  void onLoadStop(String? url) {
    if (_disposed) return;
    if (_requested && !_ready.isCompleted) {
      // The plugin document is served from the loopback origin, so the engine
      // reports that URL when it stops. A stop with anything else — the empty
      // document arriving late, a navigation the policy cancelled — is not
      // evidence that this document is in place.
      final expected = _documentUrl;
      if (expected == null || !_isSameDocument(url, expected)) return;
      _requested = false;
      _documentUrl = null;
      _ready.complete();
      return;
    }
    if (!_initial.isCompleted) _initial.complete();
  }

  /// Whether [url] is the document [expected] names.
  ///
  /// Compared as URIs, not as strings: the engines report the same navigation
  /// with the authority's case and any default port normalized, and a page that
  /// never matches its own stop is a spinner with no end.
  static bool _isSameDocument(String? url, String expected) {
    if (url == expected) return true;
    if (url == null) return false;
    final actual = Uri.tryParse(url);
    final wanted = Uri.tryParse(expected);
    return actual != null && wanted != null && actual == wanted;
  }

  /// The requested load failed before it could stop. The caller rethrows.
  void failDocument(Object error) {
    _requested = false;
    _documentUrl = null;
    if (!_ready.isCompleted) _ready.completeError(error);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _documentUrl = null;
    if (!_ready.isCompleted) {
      _ready.completeError(
        PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin page was dropped before it loaded',
        ),
      );
    }
    if (!_initial.isCompleted) _initial.complete();
  }
}

/// One plugin document, in the engine the app already ships for its browser.
///
/// The native WebView starts headless at a real viewport (round U-WebView-Host
/// A), so the document's first layout is the size it will be shown at instead of
/// a one-pixel box that is stretched afterwards (issue #1169). The first visible
/// attach converts that headless engine in place; every later attach uses the
/// keep-alive token, so hiding, showing and reopening never reload the document.
///
/// The controller is this object's own: the widget that hosts the platform view
/// disposes *its* Dart controller when it leaves the tree, and the page's JS
/// handler map would go with it. Re-adopting the platform controller on every
/// attach is what keeps `cuplivo.*` answering across a panel close (see
/// `browser_native_engine.dart`'s `_onCreated`, the same mechanism).
class PluginPageEngine implements PluginWebView {
  PluginPageEngine({required this.key, this.onTerminated, this.onDisposed}) {
    // A page can be dropped before anyone waits on one of these (a prepare that
    // fails, a surface that leaves while the engine is still starting). Without
    // this, completing one with an error would be reported as an unhandled
    // asynchronous error instead of the caller's to read.
    _load.ready.ignore();
    _load.initialLoad.ignore();
    _created.future.ignore();
  }

  /// The one handler name a plugin page calls. Same value the old app-level
  /// host used, so the shim and the page do not care who owns the view.
  static const String handlerName = 'cuplivo';

  /// How long the empty document may take before the plugin document is loaded
  /// anyway. It is the late stop, not this wait, that `PluginDocumentLoad`
  /// guards against.
  static const Duration _initialLoadTimeout = Duration(seconds: 2);

  final PluginRuntimeKey key;

  /// The platform took the page away (Android renderer gone, WebKit content
  /// process terminated). The owner drops this engine and rebuilds on demand —
  /// there is no way to revive a dead page in place.
  final void Function()? onTerminated;

  /// This engine was disposed. The registry forgets it; nothing crashed.
  final void Function()? onDisposed;

  HeadlessInAppWebView? _headless;
  InAppWebViewController? _controller;
  final InAppWebViewKeepAlive _keepAlive = InAppWebViewKeepAlive();

  bool _converted = false;
  bool _disposed = false;
  bool _visible = true;
  Future<void> _visibilityUpdate = Future<void>.value();

  /// Which load stop answers [ready]. See [PluginDocumentLoad].
  final PluginDocumentLoad _load = PluginDocumentLoad();

  /// The visible platform view exists. One per attach.
  Completer<void>? _viewReady;

  /// The URL of the plugin document itself, while it is still loading.
  ///
  /// The document is navigated to, so its own navigation reaches
  /// [shouldOverrideUrlLoading] before the load stops, and the rule that
  /// cancels "anything that would leave the page" would cancel it. One URL is
  /// exempt until it lands.
  String? _documentUrl;

  /// This plugin's origin, while this page holds it. Released by [dispose].
  PluginPageOrigin? _origin;

  /// The platform created a controller (headless or visible).
  final Completer<void> _created = Completer<void>();

  Future<Object?> Function(Object? message)? _handler;

  InAppWebViewSettings get _settings => pluginPageWebViewSettings();

  bool get isDisposed => _disposed;

  /// The controller this engine keeps its own handle on. Null before the
  /// platform created one, and after disposal.
  InAppWebViewController? get controller => _controller;

  /// Completes when the visible platform view exists. Awaited by the page host
  /// after it builds [buildView].
  Future<void> get viewReady => (_viewReady ??= Completer<void>()).future;

  /// Starts the headless engine at the current window's viewport, clamped the
  /// way the browser clamps it: never 1×1, never larger than a window.
  Future<void> start() async {
    if (_disposed) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final view = views.isEmpty ? null : views.first;
    final viewport = view == null
        ? const Size(1024, 768)
        : view.physicalSize / view.devicePixelRatio;
    _headless = HeadlessInAppWebView(
      initialSize: Size(
        viewport.width.clamp(320, 1280),
        viewport.height.clamp(320, 1024),
      ),
      // Name the empty document instead of relying on the platform's default:
      // WebView2 creates its controller without navigating anywhere, so without
      // this there is no first `onLoadStop` to drain on Windows and every page
      // would pay the drain timeout. With it, the first stop is a real event on
      // every engine, and `loadDocument` waits for it instead of guessing.
      initialUrlRequest: URLRequest(url: WebUri('about:blank')),
      initialSettings: _settings,
      onWebViewCreated: _adopt,
      onLoadStop: _onLoadStop,
      onConsoleMessage: _onConsole,
      onReceivedError: _onError,
      shouldOverrideUrlLoading: _onNavigation,
      onRenderProcessGone: (_, _) => _terminated(),
      onWebContentProcessDidTerminate: (_) => _terminated(),
    );
    await _headless!.run();
    await _created.future;
  }

  /// The first visible attach converts the headless engine in place; later
  /// attaches only re-use the keep-alive token. The returned widget must be
  /// mounted once — a second live host for one key is the registry's job to
  /// refuse, not this method's.
  Widget buildView() {
    final ready = _viewReady = Completer<void>();
    ready.future.ignore();
    final headless = _headless;
    return InAppWebView(
      initialSettings: _settings,
      keepAlive: _keepAlive,
      headlessWebView: headless,
      onWebViewCreated: (controller) {
        _converted = true;
        _headless = null;
        _adopt(controller);
        if (!ready.isCompleted) ready.complete();
      },
      onLoadStop: _onLoadStop,
      onConsoleMessage: _onConsole,
      onReceivedError: _onError,
      shouldOverrideUrlLoading: _onNavigation,
      onRenderProcessGone: (_, _) => _terminated(),
      onWebContentProcessDidTerminate: (_) => _terminated(),
    );
  }

  /// Keeps one Dart controller of our own on the native view.
  ///
  /// The widget that hosts the platform view disposes its controller when it
  /// leaves the tree even though the native view survives; a Dart controller
  /// that is disposed cannot carry JavaScript handlers. So every attach adopts
  /// the platform controller again and re-installs the one handler.
  void _adopt(InAppWebViewController controller) {
    if (_disposed) return;
    final previous = _controller;
    _controller = InAppWebViewController.fromPlatformCreationParams(
      params: controller.platform.params,
    );
    previous?.dispose(isKeepAlive: true);
    _installHandler();
    if (!_created.isCompleted) _created.complete();
  }

  void _installHandler() {
    final controller = _controller;
    final handler = _handler;
    if (controller == null || handler == null) return;
    controller.addJavaScriptHandler(
      handlerName: handlerName,
      callback: (args) async {
        final current = _handler;
        if (current == null) return null;
        return current(args.isEmpty ? null : args.first);
      },
    );
  }

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
    _installHandler();
  }

  @override
  Future<void> loadDocument({
    required String html,
    required Directory folder,
    required String page,
  }) async {
    if (_disposed) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    final controller = _controller;
    if (controller == null) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page has no engine',
      );
    }
    // A new WebView already loaded an empty document. Let it finish first: its
    // late stop must not complete `ready` before the plugin document's own stop.
    await _load.drainInitial(timeout: _initialLoadTimeout);
    if (_disposed) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    final origins = PluginPageOrigins.current;
    if (origins == null) {
      final error = PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page origin is not running',
      );
      _load.failDocument(error);
      throw error;
    }
    final PluginPageOrigin origin;
    try {
      // A navigated document, not an injected one: `loadData` gives the page an
      // opaque origin (`location.origin` is null, `isSecureContext` false, no
      // `localStorage`, no native date/time picker). Loopback is a potentially
      // trustworthy origin, so the page behaves like one a browser fetched —
      // and it is this plugin's own origin, not one every plugin shares.
      origin = await origins.publish(
        folder: folder,
        document: html,
        page: page,
      );
    } catch (error) {
      final failure = error is PluginHostException
          ? error
          : PluginHostException(
              PluginHostErrorCode.failed,
              'the plugin page could not be served: $error',
            );
      _load.failDocument(failure);
      throw failure;
    }
    // The page can be released while `publish` awaits — a surface that left
    // while its document was still loading is a supported state. `dispose()`
    // found no origin to release then, and the `loadUrl` after it is a silent
    // no-op on a disposed controller, so nothing else would ever give this
    // origin back: its document would stay served for the rest of the process.
    if (_disposed) {
      await origin.release();
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    _origin = origin;
    final documentUrl = origin.url.toString();
    _documentUrl = documentUrl;
    _load.beginDocument(documentUrl);
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(documentUrl)),
      );
    } catch (error) {
      _documentUrl = null;
      // The page never loaded, so it must not keep its origin alive. `dispose`
      // clears `_origin` before it releases, so anything else means this page
      // still owns the hold — which keeps a double release from closing an
      // origin another page of the same plugin is still using.
      if (identical(_origin, origin)) {
        _origin = null;
        await origin.release();
      }
      _load.failDocument(
        PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin page could not be loaded: $error',
        ),
      );
      rethrow;
    }
  }

  @override
  Future<void> evaluate(String script) async {
    final controller = _controller;
    if (_disposed || controller == null) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page is gone',
      );
    }
    await controller.evaluateJavascript(source: script);
  }

  @override
  Future<void> get ready => _load.ready;

  /// Mirrors the browser's inactive-tab rule: stop playback and drop focus, but
  /// never `pauseTimers` — a plugin that is merely not on screen still answers
  /// tool calls and events.
  Future<void> setVisible(bool visible) {
    _visible = visible;
    final update = _visibilityUpdate.then((_) async {
      if (_disposed || _visible != visible) return;
      if (visible) return _resume();
      if (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android) {
        await _controller?.clearFocus();
      }
      if (!_disposed && !_visible) await _pause();
    });
    // A rapid switch back must resume after any older pause, not race it.
    _visibilityUpdate = update.catchError((Object _) {});
    return update;
  }

  Future<void> _pause() async {
    if (_disposed) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      await _controller?.pause();
    } else if (defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      await _controller?.pauseAllMediaPlayback();
    }
  }

  Future<void> _resume() async {
    if (_disposed) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      await _controller?.resume();
    }
  }

  void _onLoadStop(InAppWebViewController controller, WebUri? url) {
    if (_disposed) return;
    _load.onLoadStop(url?.toString());
    // Once the document has stopped, no navigation is exempt any more: a plugin
    // script that tries to leave the page is cancelled like any other.
    if (_load.isReady) _documentUrl = null;
  }

  void _onConsole(InAppWebViewController controller, ConsoleMessage message) {
    debugPrint('${key.id} console: ${message.message}');
  }

  void _onError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceError error,
  ) {
    debugPrint('${key.id}: ${error.description} (${request.url})');
  }

  Future<NavigationActionPolicy> _onNavigation(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    // Anything that would leave the document is a bug in the plugin, not a
    // destination the user asked for. The one exception is the empty document
    // this engine starts on: a navigation policy callback is not guaranteed to
    // exempt a programmatic `about:blank`, and cancelling it would leave the
    // initial-load drain with nothing to wait for.
    final url = action.request.url?.toString() ?? '';
    // Only before the plugin document is asked for: that window belongs to the
    // empty document, and nothing a plugin script does afterwards gets to
    // navigate.
    if (!_load.isReady &&
        (url.isEmpty || url == 'about:blank' || url == _documentUrl)) {
      return NavigationActionPolicy.ALLOW;
    }
    return NavigationActionPolicy.CANCEL;
  }

  void _terminated() {
    if (_disposed) return;
    onTerminated?.call();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final gone = PluginHostException(
      PluginHostErrorCode.failed,
      'the plugin page was dropped before it loaded',
    );
    _load.dispose();
    _documentUrl = null;
    // A document lives exactly as long as the page that owns it: the last page
    // of a plugin closes its listener, so a rendered draft is not readable for
    // the rest of the process.
    final origin = _origin;
    _origin = null;
    if (origin != null) {
      try {
        await origin.release();
      } catch (error) {
        debugPrint('${key.id}: page origin release failed: $error');
      }
    }
    final viewReady = _viewReady;
    if (viewReady != null && !viewReady.isCompleted) {
      viewReady.completeError(gone);
    }
    if (!_created.isCompleted) _created.completeError(gone);
    final headless = _headless;
    _headless = null;
    if (headless != null) {
      try {
        await headless.dispose();
      } catch (error) {
        debugPrint('${key.id}: headless dispose failed: $error');
      }
    }
    if (_converted) {
      try {
        await InAppWebViewController.disposeKeepAlive(_keepAlive);
      } catch (error) {
        debugPrint('${key.id}: keep-alive dispose failed: $error');
      }
    }
    try {
      _controller?.dispose();
    } catch (error) {
      debugPrint('${key.id}: controller dispose failed: $error');
    }
    _controller = null;
    onDisposed?.call();
  }
}
