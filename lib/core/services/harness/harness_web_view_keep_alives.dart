import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// The identity of one kept-alive DeepSeek Harness page.
///
/// The assistant scopes the page to one saved Harness, and the origin and path
/// scope it to one server instance: a tailcat tunnel binds a new loopback port
/// after a restart, and a page pointed at the old port could never be
/// reattached. The launch token is deliberately left out: a new token for the
/// same origin means the same running server, and the page already holds the
/// cookie that token would mint. It is also a capability, and a widget key is
/// not a place for one.
String harnessWebViewPageKey({required String assistantId, required Uri url}) {
  final origin = Uri(
    scheme: url.scheme,
    host: url.host,
    port: url.hasPort ? url.port : null,
    path: url.path.isEmpty ? '/' : url.path,
  );
  return '$assistantId|$origin';
}

/// Keeps the native WebView — and with it the page, its scroll position and
/// its client-side state — alive between visits to the same Harness.
///
/// Closing the Harness screen only detaches the native view. Opening that
/// Harness again reattaches the same page instead of loading the root URL from
/// scratch, which is what makes a remote DSH usable as an assistant rather than
/// a page that restarts on every glance. One page is kept per assistant: it is
/// the only one that could be reattached, and a stale origin must not stay
/// alive behind a new one.
///
/// The cache owns no lifecycle of its own. [HarnessConnectionProvider] calls
/// [retainOnly] when the assistant list changes, so a deleted assistant takes
/// its page with it, and the provider graph calls [dispose] at app exit.
class HarnessWebViewKeepAlives {
  HarnessWebViewKeepAlives({
    Future<void> Function(InAppWebViewKeepAlive keepAlive)? dispose,
  }) : _dispose = dispose ?? InAppWebViewController.disposeKeepAlive;

  final Future<void> Function(InAppWebViewKeepAlive keepAlive) _dispose;
  final Map<String, InAppWebViewKeepAlive> _alive =
      <String, InAppWebViewKeepAlive>{};
  bool _disposed = false;

  /// The number of pages currently kept alive.
  int get liveCount => _alive.length;

  /// Whether [key] already has a page waiting to be reattached.
  bool isLive(String key) => _alive.containsKey(key);

  /// Returns the kept-alive page for [key], creating it on the first visit to
  /// that Harness origin.
  ///
  /// A page already kept for another origin of the same assistant is released
  /// first: the new link/port cannot reattach it.
  InAppWebViewKeepAlive acquire({
    required String assistantId,
    required String key,
  }) {
    assert(!_disposed, 'a disposed harness page cache cannot acquire');
    final restored = _alive[key];
    if (restored != null) return restored;
    releaseAssistant(assistantId);
    final created = InAppWebViewKeepAlive();
    _alive[key] = created;
    return created;
  }

  /// Releases the page kept for [key], if any.
  void release(String key) {
    final keepAlive = _alive.remove(key);
    if (keepAlive != null) unawaited(_dispose(keepAlive));
  }

  /// Releases every page kept for [assistantId], whatever origin it names.
  void releaseAssistant(String assistantId) {
    final prefix = '$assistantId|';
    for (final key
        in _alive.keys
            .where((key) => key.startsWith(prefix))
            .toList(growable: false)) {
      release(key);
    }
  }

  /// Releases every page whose assistant is not in [assistantIds].
  ///
  /// Called when the assistant list changes: a deleted harness must not leave
  /// a native view (and its cookies) alive for the rest of the app run.
  void retainOnly(Set<String> assistantIds) {
    for (final key in _alive.keys.toList(growable: false)) {
      if (!assistantIds.contains(key.split('|').first)) release(key);
    }
  }

  /// Releases every kept page. Idempotent.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final key in _alive.keys.toList(growable: false)) {
      release(key);
    }
  }
}
