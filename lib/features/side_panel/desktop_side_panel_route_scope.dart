import 'package:flutter/widgets.dart';

/// Whether a full-screen page stands in front of the app's own screen.
///
/// The side panel belongs to a conversation, not to the window (round A11l):
/// entering settings, search or any full-screen page leaves the conversation, so
/// the panel stops showing its pages and they are released. A popup menu or a
/// dialog is not leaving — it is a moment on the same screen — which is why this
/// counts [`PageRoute`]s only, and not every route that covers the panel.
///
/// It counts rather than guesses: a `PageRoute` is pushed and popped through
/// this observer, and the app's own screen is the first one. Anything above it
/// means the window is showing something else.
class DesktopSidePanelRouteScope extends NavigatorObserver {
  DesktopSidePanelRouteScope();

  /// The app's observer. Registered where the app builds its navigator, so the
  /// count is the real stack and not a second opinion about it.
  static final DesktopSidePanelRouteScope instance =
      DesktopSidePanelRouteScope();

  final List<Route<dynamic>> _pages = <Route<dynamic>>[];
  final Set<VoidCallback> _listeners = <VoidCallback>{};

  /// True when a page route sits above the app's own screen.
  bool get covered => _pages.length > 1;

  void addListener(VoidCallback listener) => _listeners.add(listener);

  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute<dynamic>) {
      _pages.add(route);
      _notify();
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_pages.remove(route)) _notify();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_pages.remove(route)) _notify();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _pages.indexOf(oldRoute);
    if (index < 0) {
      if (newRoute is PageRoute<dynamic>) {
        _pages.add(newRoute);
        _notify();
      }
      return;
    }
    if (newRoute is PageRoute<dynamic>) {
      _pages[index] = newRoute;
    } else {
      _pages.removeAt(index);
    }
    _notify();
  }

  void _notify() {
    for (final listener in _listeners.toList(growable: false)) {
      listener();
    }
  }
}
