import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../../../core/services/harness/harness_web_view_keep_alives.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../../../utils/app_directories.dart';
import 'harness_status.dart';

/// Whether the DeepSeek Harness WebUI can be embedded on [platform].
///
/// Only platforms with a native WebView implementation can host it: the
/// plugin has none for Linux, and a web build cannot embed itself. This reads
/// [defaultTargetPlatform] / [kIsWeb] at the call site instead of dart:io so
/// widget tests can drive it through [debugDefaultTargetPlatformOverride].
@visibleForTesting
bool harnessWebViewSupported(TargetPlatform platform, {required bool isWeb}) {
  if (isWeb) return false;
  return switch (platform) {
    TargetPlatform.android ||
    TargetPlatform.iOS ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    TargetPlatform.linux || TargetPlatform.fuchsia => false,
  };
}

/// The WebView2 profile directory of the embedded DSH view on Windows.
///
/// Deliberately separate from the browser feature's `<appData>/browser/webview2`
/// profile: the DSH WebUI is a remote product's own surface, not a browser tab,
/// so its cookies, cache and history must not mix with the in-app browser's.
@visibleForTesting
String harnessWindowsProfilePath(String appDataDirectory) =>
    p.join(appDataDirectory, 'harness', 'webview2');

/// The remote DeepSeek Harness WebUI, embedded in the app.
///
/// [url] is the tokenized launch link printed by `dsh web`. The native WebView
/// follows DSH's own 303/302 chain and keeps the cookies those responses set,
/// so the page authenticates itself; this widget only shows progress and load
/// failures, and lets the user retry or fall back to an external browser.
///
/// [keepAlives] keeps the native page alive after this widget leaves the tree.
/// Returning to the same [url] reattaches it instead of loading the launch
/// link again — the WebUI keeps its scroll position, its open conversation and
/// its own client state, which is what makes a remote Harness usable as an
/// assistant rather than a page that restarts on every visit.
///
/// A link that opens a second window (DSH's own "open in new window" actions)
/// gets an in-app window rather than a silent no-op, and a 401/403 on the main
/// document is treated as an expired cookie: the page deletes the origin's
/// cookies and loads the launch link once more, which mints a fresh one.
///
/// On Windows the view runs on its own WebView2 profile under the app data
/// directory instead of the default profile next to the executable, which an
/// installed app may not be allowed to create.
///
/// It fills the space its parent gives it; the parent owns any top bar.
class HarnessWebView extends StatefulWidget {
  const HarnessWebView({
    super.key,
    required this.assistantId,
    required this.url,
    required this.keepAlives,
  });

  /// The assistant this page belongs to. It scopes the kept-alive page: one
  /// assistant owns at most one live Harness page.
  final String assistantId;

  /// The tokenized DSH WebUI launch link, including its `token` parameter.
  final String url;

  /// The app-wide store of pages that survive this widget.
  final HarnessWebViewKeepAlives keepAlives;

  @override
  State<HarnessWebView> createState() => _HarnessWebViewState();
}

class _HarnessWebViewState extends State<HarnessWebView> {
  // Shared by every instance: the settings never depend on widget state, and
  // a new object on each build would ask the plugin to reappraise them.
  static final InAppWebViewSettings _settings = InAppWebViewSettings(
    javaScriptEnabled: true,
    // The WebUI keeps its operator session in browser storage/cookies.
    domStorageEnabled: true,
    // DSH opens some links in a new window. Without this the native view
    // silently drops the request, and the in-app window below never appears.
    supportMultipleWindows: true,
    javaScriptCanOpenWindowsAutomatically: true,
  );

  InAppWebViewController? _controller;
  bool _loading = true;
  bool _failed = false;
  int _progress = 0;

  /// Memoized one-time WebView2 environment of this view (Windows only).
  Future<WebViewEnvironment?>? _environment;
  WebViewEnvironment? _webViewEnvironment;
  bool _environmentReady = false;

  /// The cache entry this page is attached to. `null` when the platform has
  /// no embedded view or the URL cannot be parsed.
  InAppWebViewKeepAlive? _keepAlive;

  /// The page identity, shared with the cache. It excludes the launch token.
  String _pageKey = '';

  /// Whether the first build attached an already-live page. That page starts
  /// mid-state: it emits no progress events, so the strip must stay hidden
  /// until the user actually navigates.
  bool _restored = false;

  /// Bumped for every native view this widget creates. A retry must replace
  /// the failed view, not reattach it, so the [ValueKey] has to change even
  /// though the page identity stays the same.
  int _generation = 0;

  /// The plugin window id of the in-app popup, or `null` when none is open.
  int? _popupWindowId;
  bool _popupLoading = true;

  /// A stale auth cookie is healed once per page. A second 401/403 means the
  /// launch link itself is no longer accepted, and retrying would loop.
  bool _authRetried = false;

  bool get _supported =>
      harnessWebViewSupported(defaultTargetPlatform, isWeb: kIsWeb);

  @override
  void initState() {
    super.initState();
    _preparePage();
    // The native view must be created with its environment already resolved,
    // so this runs before the first build that mounts it; elsewhere it is a
    // no-op that simply marks the view ready.
    unawaited(_initializeEnvironment());
  }

  @override
  void didUpdateWidget(HarnessWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.url == oldWidget.url &&
        widget.assistantId == oldWidget.assistantId) {
      return;
    }
    // A different server (or a different assistant) cannot reattach the old
    // page. Release it before the new identity is acquired.
    if (_keepAlive != null) widget.keepAlives.release(_pageKey);
    _keepAlive = null;
    _pageKey = '';
    _restored = false;
    _failed = false;
    _loading = true;
    _progress = 0;
    _authRetried = false;
    _popupWindowId = null;
    _popupLoading = true;
    _generation++;
    _preparePage();
  }

  /// Claims the page this widget shows, creating it on the first visit to
  /// this assistant and server.
  void _preparePage() {
    if (!_supported) return;
    final uri = Uri.tryParse(widget.url);
    if (uri == null || uri.host.isEmpty) return;
    final key = harnessWebViewPageKey(
      assistantId: widget.assistantId,
      url: uri,
    );
    _pageKey = key;
    _restored = widget.keepAlives.isLive(key);
    _keepAlive = widget.keepAlives.acquire(
      assistantId: widget.assistantId,
      key: key,
    );
    if (_restored) {
      _loading = false;
      _progress = 100;
    }
  }

  Future<void> _initializeEnvironment() async {
    final environment = await _ensureEnvironment();
    if (!mounted) return;
    setState(() {
      _webViewEnvironment = environment;
      _environmentReady = true;
    });
  }

  Future<WebViewEnvironment?> _ensureEnvironment() =>
      _environment ??= _createEnvironment();

  Future<WebViewEnvironment?> _createEnvironment() async {
    // Only WebView2 has a user-selectable profile; the other platforms use
    // the plugin's default environment.
    if (defaultTargetPlatform != TargetPlatform.windows) return null;
    try {
      final dataDirectory = await AppDirectories.getAppDataDirectory();
      final profile = harnessWindowsProfilePath(dataDirectory.path);
      await Directory(profile).create(recursive: true);
      return await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(userDataFolder: profile),
      );
    } catch (_) {
      // A profile that cannot be created must not throw out of the widget
      // tree. Forget the memoized future so a later mount retries, and let the
      // view start on the plugin's default environment: its load then reports
      // the failure through the error state instead of a blank red screen.
      _environment = null;
      return null;
    }
  }

  @override
  void dispose() {
    // Detach only: the cache owns the page now, and the next visit reattaches
    // it. Releasing here would turn every back navigation into a reload.
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return KeyedSubtree(
      key: const Key('harness-web-view'),
      child: _supported
          ? _buildEmbedded(context, l10n)
          : _buildUnsupported(context, l10n),
    );
  }

  Widget _buildEmbedded(BuildContext context, AppLocalizations l10n) {
    if (!_environmentReady) {
      // Windows creates its WebView2 profile before the native view exists;
      // the same slim strip covers that one-time preparation.
      return const Column(
        children: [
          LinearProgressIndicator(minHeight: 2),
          Expanded(child: SizedBox.shrink()),
        ],
      );
    }
    final popupId = _popupWindowId;
    return PopScope(
      // The app bar's back button pops the route. With a Harness window open,
      // back closes that window first, exactly like a browser tab.
      canPop: popupId == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closePopup();
      },
      child: Column(
        children: [
          // Kept in layout rather than stacked over the native view: the
          // Flutter strip is guaranteed to paint on every platform, while an
          // overlay above a platform view depends on how the view is
          // composited.
          if (_loading && !_failed)
            LinearProgressIndicator(
              key: const Key('harness-web-view-loading'),
              minHeight: 2,
              value: _progress / 100,
            ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                InAppWebView(
                  // The generation is part of the identity on purpose: a retry
                  // must create a new native view, while a rebuilt tree must
                  // keep the same one.
                  key: ValueKey('harness-web-view-$_pageKey#$_generation'),
                  keepAlive: _keepAlive,
                  initialUrlRequest: URLRequest(url: WebUri(widget.url)),
                  initialSettings: _settings,
                  webViewEnvironment: _webViewEnvironment,
                  onWebViewCreated: _onWebViewCreated,
                  onLoadStart: _onLoadStart,
                  onProgressChanged: _onProgressChanged,
                  onLoadStop: _onLoadStop,
                  onReceivedError: _onReceivedError,
                  onReceivedHttpError: _onReceivedHttpError,
                  onCreateWindow: _onCreateWindow,
                ),
                if (_failed)
                  Positioned.fill(
                    child: ColoredBox(
                      color: Theme.of(context).colorScheme.surface,
                      child: HarnessStatus(
                        key: const Key('harness-web-view-error'),
                        icon: LucideIcons.cloudOff,
                        title: l10n.assistantHarnessLoadFailed,
                        actions: [
                          IosTextButton(
                            key: const Key('harness-web-view-retry'),
                            label: l10n.assistantHarnessRetry,
                            icon: LucideIcons.rotateCw,
                            onPressed: () => unawaited(_retry()),
                          ),
                          _openInBrowserButton(l10n),
                        ],
                      ),
                    ),
                  ),
                if (popupId != null)
                  Positioned.fill(child: _buildPopup(context, l10n, popupId)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPopup(
    BuildContext context,
    AppLocalizations l10n,
    int windowId,
  ) {
    final cs = Theme.of(context).colorScheme;
    return ColoredBox(
      key: const Key('harness-web-view-popup'),
      color: cs.surface,
      child: Column(
        children: [
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 12, 4),
              child: Row(
                children: [
                  IosIconButton(
                    key: const Key('harness-web-view-popup-close'),
                    icon: LucideIcons.x,
                    size: 20,
                    minSize: 40,
                    semanticLabel: l10n.commonClose,
                    tooltip: l10n.commonClose,
                    onTap: _closePopup,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      l10n.assistantHarnessDefaultName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  if (_popupLoading)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
            ),
          ),
          Divider(height: 0.6, color: cs.outlineVariant),
          Expanded(
            child: InAppWebView(
              key: ValueKey('harness-web-view-popup-$windowId'),
              windowId: windowId,
              initialSettings: _settings,
              onLoadStop: (_, _) {
                if (mounted && _popupLoading) {
                  setState(() => _popupLoading = false);
                }
              },
              onReceivedError: (_, _, _) {
                if (mounted && _popupLoading) {
                  setState(() => _popupLoading = false);
                }
              },
              onCloseWindow: (_) => _closePopup(),
            ),
          ),
        ],
      ),
    );
  }

  void _onWebViewCreated(InAppWebViewController controller) {
    _controller = controller;
    if (!_restored) return;
    // A kept-alive page normally reattaches with its document intact. If the
    // engine dropped it (an OS kill, a plugin restart), the page would be
    // blank and no load event would ever arrive: load the launch link again.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_loadIfDetached(controller));
    });
  }

  Future<void> _loadIfDetached(InAppWebViewController controller) async {
    if (!mounted) return;
    try {
      final current = await controller.getUrl();
      if (!mounted || (current != null && current.toString().isNotEmpty)) {
        return;
      }
      setState(() {
        _restored = false;
        _loading = true;
        _progress = 0;
      });
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(widget.url)));
    } catch (_) {
      // The view reports a failed load through its own callbacks; a probe of
      // the current URL must never throw out of a frame.
    }
  }

  Future<bool?> _onCreateWindow(
    InAppWebViewController controller,
    CreateWindowAction action,
  ) async {
    if (!mounted) return false;
    setState(() {
      _popupWindowId = action.windowId;
      _popupLoading = true;
    });
    // The plugin creates the window only when this returns true; the popup
    // below then attaches to that window id.
    return true;
  }

  void _closePopup() {
    if (!mounted || _popupWindowId == null) return;
    setState(() => _popupWindowId = null);
  }

  Widget _buildUnsupported(BuildContext context, AppLocalizations l10n) {
    return ColoredBox(
      color: Theme.of(context).colorScheme.surface,
      child: HarnessStatus(
        key: const Key('harness-web-view-unsupported'),
        icon: LucideIcons.monitorOff,
        title: l10n.assistantHarnessUnsupportedPlatform,
        actions: [_openInBrowserButton(l10n)],
      ),
    );
  }

  Widget _openInBrowserButton(AppLocalizations l10n) {
    return IosTextButton(
      key: const Key('harness-web-view-open-browser'),
      label: l10n.assistantHarnessOpenInBrowser,
      icon: LucideIcons.externalLink,
      onPressed: () => unawaited(_openInBrowser()),
    );
  }

  Future<void> _retry() async {
    if (!_supported) return;
    // A page that failed is not a page worth reattaching: release it and let
    // the build acquire a fresh one. The generation makes the native view new
    // even though the page identity did not change.
    if (_keepAlive != null) widget.keepAlives.release(_pageKey);
    _keepAlive = null;
    _pageKey = '';
    _restored = false;
    setState(() {
      _failed = false;
      _loading = true;
      _progress = 0;
      _authRetried = false;
      _popupWindowId = null;
      _popupLoading = true;
      _generation++;
      _preparePage();
    });
  }

  Future<void> _openInBrowser() async {
    final uri = Uri.tryParse(widget.url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // No external browser handler: the in-app retry stays the only action.
    }
  }

  void _onLoadStart(InAppWebViewController controller, WebUri? url) {
    if (!mounted) return;
    setState(() {
      _failed = false;
      _loading = true;
      _progress = 0;
      _restored = false;
    });
  }

  void _onProgressChanged(InAppWebViewController controller, int progress) {
    if (!mounted || _failed) return;
    final next = progress.clamp(0, 100);
    if (next == _progress) return;
    setState(() {
      _progress = next;
      if (next >= 100) _loading = false;
    });
  }

  void _onLoadStop(InAppWebViewController controller, WebUri? url) {
    if (!mounted || _failed) return;
    setState(() {
      _loading = false;
      _progress = 100;
    });
  }

  void _onReceivedError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceError error,
  ) {
    // Only the main document failing is a load error; a missing image or an
    // unreachable subresource must not replace the page the user is reading.
    if (!mounted || request.isForMainFrame != true) return;
    // Superseded navigations (a reload or redirect that cancelled the previous
    // request) are reported here too, but they are not a page the user sees.
    if (error.type == WebResourceErrorType.CANCELLED) return;
    _failLoad();
  }

  void _onReceivedHttpError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceResponse response,
  ) {
    if (!mounted || request.isForMainFrame != true) return;
    final status = response.statusCode ?? 0;
    if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
      unawaited(_healAuth());
      return;
    }
    if (status < HttpStatus.badRequest) return;
    _failLoad();
  }

  /// Re-mints the WebUI cookie by loading the launch link again.
  ///
  /// The launch token is still in [HarnessWebView.url]; only the cookie it
  /// minted expired (the remote DSH restarted, or the cookie aged out). The
  /// cookie is deleted for this origin alone — deleting every cookie would
  /// sign the user out of the separate in-app browser — and the tokenized link
  /// performs the 303/302 exchange again.
  Future<void> _healAuth() async {
    if (!mounted) return;
    if (_authRetried) {
      _failLoad();
      return;
    }
    _authRetried = true;
    final uri = Uri.tryParse(widget.url);
    final controller = _controller;
    if (uri == null || uri.host.isEmpty || controller == null) {
      _failLoad();
      return;
    }
    try {
      final origin = Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: '/',
      );
      await CookieManager.instance().deleteCookies(
        url: WebUri(origin.toString()),
      );
      if (!mounted) return;
      setState(() {
        _failed = false;
        _loading = true;
        _progress = 0;
      });
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(widget.url)));
    } catch (_) {
      if (mounted) _failLoad();
    }
  }

  void _failLoad() {
    if (!mounted) return;
    setState(() {
      _failed = true;
      _loading = false;
    });
  }
}
