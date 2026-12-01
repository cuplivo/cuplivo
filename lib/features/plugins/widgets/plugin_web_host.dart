import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../core/services/plugins/plugin_renderer.dart';
import '../../../core/services/plugins/plugin_web_runtime.dart';

/// One plugin's page, in the engine the app already ships for its browser.
///
/// `addJavaScriptHandler` hands the Dart return value back to JavaScript as the
/// promise's result, so a host call is one round trip. The page's own `render()`
/// answers over the same handler: a platform call cannot await a JavaScript
/// promise, so the tree travels as a message rather than as a return value.
class InAppWebViewPluginView implements PluginWebView {
  InAppWebViewPluginView({required this.controller, this.onTerminated});

  static const String handlerName = 'cuplivo';

  final InAppWebViewController controller;

  /// The platform killed the page (Android renderer gone, or WebKit's content
  /// process terminated). The owner drops this runtime and rebuilds on the next
  /// render — there is no way to revive a dead page in place.
  final void Function()? onTerminated;

  Future<Object?> Function(Object? message)? _handler;

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {
    _handler = handler;
    controller.addJavaScriptHandler(
      handlerName: handlerName,
      callback: (args) async {
        final handler = _handler;
        if (handler == null) return null;
        return handler(args.isEmpty ? null : args.first);
      },
    );
  }

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    await controller.loadData(
      data: html,
      mimeType: 'text/html',
      encoding: 'utf-8',
      baseUrl: WebUri(baseUrl),
    );
  }

  @override
  Future<void> evaluate(String script) async {
    await controller.evaluateJavascript(source: script);
  }

  @override
  Future<void> dispose() async {
    // `dispose` is sync and returns nothing; awaiting it was a mistake the
    // analyzer caught, not a platform quirk.
    controller.dispose();
  }
}

/// Mounts the pages behind the pool.
///
/// A plugin's slot runtime is never visible — slots return a GenUI tree and
/// Flutter draws that — but a platform view still has to be in the tree for its
/// engine to exist. So each live plugin gets a one-pixel, non-interactive page
/// in an overlay, and nothing else on screen knows it is there.
///
/// The host is the only place that knows a plugin id has a page; the pool asks
/// for one and gets a view back.
class PluginWebHost extends StatefulWidget {
  const PluginWebHost({
    super.key,
    this.buildHost,
    required this.child,
    this.mountTimeout = const Duration(seconds: 15),
  });

  /// Called with the state so the app can request pages without holding the
  /// widget itself: `key.currentState!.viewFor(id)`.
  final void Function(PluginWebHostState state)? buildHost;

  /// How long a page may take to come up.
  ///
  /// A platform view that never calls back would otherwise leave every slot
  /// waiting forever — a spinner with no end is worse than an error the user
  /// can read and the next render can retry.
  final Duration mountTimeout;

  /// The app's own tree. The pages ride above it in a one-pixel overlay
  /// instead of beside it, so a plugin's engine cannot affect layout.
  final Widget child;

  @override
  State<PluginWebHost> createState() => PluginWebHostState();
}

class PluginWebHostState extends State<PluginWebHost> {
  final _mounted = <String, _MountedPlugin>{};

  /// The mounted host, or null when no app tree is running (a test, a unit
  /// probe). A static handle rather than a provider lookup on purpose: the
  /// host sits above the app's own `MaterialApp`, and reaching back up into a
  /// context from `initState` threw in a release build once already — the
  /// symptom was a grey window with no error on it.
  static PluginWebHostState? instance;

  @override
  void initState() {
    super.initState();
    instance = this;
    widget.buildHost?.call(this);
  }

  @override
  void dispose() {
    if (identical(instance, this)) instance = null;
    super.dispose();
  }

  /// The page for [pluginId], mounting one if there is none.
  Future<PluginWebView> viewFor(String pluginId) async {
    final existing = _mounted[pluginId];
    if (existing != null) return _awaitReady(pluginId, existing);
    final mounted = _MountedPlugin();
    _mounted[pluginId] = mounted;
    setState(() {});
    return _awaitReady(pluginId, mounted);
  }

  Future<PluginWebView> _awaitReady(String pluginId, _MountedPlugin mounted) {
    return mounted.ready.future.timeout(
      widget.mountTimeout,
      onTimeout: () {
        unmount(pluginId);
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin engine did not start within '
          '${widget.mountTimeout.inSeconds}s',
        );
      },
    );
  }

  /// The page died or the pool evicted it: drop it, so the next request mounts a
  /// fresh engine rather than handing back a corpse.
  void unmount(String pluginId) {
    final mounted = _mounted.remove(pluginId);
    if (mounted == null) return;
    if (!mounted.ready.isCompleted) {
      // Anyone already waiting must hear about it; a dropped page that leaves
      // its callers hanging is the bug this whole timeout exists for.
      mounted.ready.completeError(
        PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin page went away before it started',
        ),
      );
    }
    mounted.view?.dispose();
    setState(() {});
  }

  @visibleForTesting
  Set<String> get mountedIds => _mounted.keys.toSet();

  @override
  Widget build(BuildContext context) {
    if (_mounted.isEmpty) return widget.child;
    return Stack(
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            child: Stack(
              children: [
                for (final entry in _mounted.entries)
                  Positioned(
                    left: 0,
                    top: 0,
                    width: 1,
                    height: 1,
                    child: InAppWebView(
                      key: ValueKey(entry.key),
                      initialUrlRequest: URLRequest(url: WebUri('about:blank')),
                      initialSettings: InAppWebViewSettings(
                        javaScriptEnabled: true,
                        disableContextMenu: true,
                        transparentBackground: true,
                        supportZoom: false,
                        // The entry is inlined, so the page needs no file
                        // access at all — and without it the page cannot read
                        // a neighbouring plugin's data.
                        allowFileAccess: false,
                        allowContentAccess: false,
                        allowFileAccessFromFileURLs: false,
                        allowUniversalAccessFromFileURLs: false,
                        javaScriptCanOpenWindowsAutomatically: false,
                        supportMultipleWindows: false,
                        geolocationEnabled: false,
                        // No downloads, no media autoplay: a plugin renders
                        // GenUI, it does not get to start background audio.
                        allowBackgroundAudioPlaying: false,
                      ),
                      // Anything that would leave the document is a bug in
                      // the plugin, not a destination the user asked for.
                      shouldOverrideUrlLoading: (_, action) async =>
                          NavigationActionPolicy.CANCEL,
                      onWebViewCreated: (controller) {
                        final view = InAppWebViewPluginView(
                          controller: controller,
                          onTerminated: () => unmount(entry.key),
                        );
                        entry.value.view = view;
                        entry.value.ready.complete(view);
                      },
                      onWebContentProcessDidTerminate: (_) =>
                          unmount(entry.key),
                      onReceivedError: (_, __, ___) {},
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _MountedPlugin {
  final ready = Completer<PluginWebView>();
  InAppWebViewPluginView? view;
}
