import 'package:flutter/widgets.dart';

/// Whether the window is showing a conversation the side panel belongs to.
///
/// The panel belongs to a conversation, not to the window (round A11l), and the
/// window leaves a conversation in **two** ways — which is why this has two
/// inputs and one answer:
///
/// * a full-screen page in front of everything (`PageRoute`s counted by this
///   observer: a settings sub-page, search, a workspace);
/// * the desktop shell's main area showing another tab (`DesktopTab.settings`,
///   `translate`, …). That switch is an `IndexedStack`, not a route, so the
///   navigator never sees it — the shell reports it through [setChatTab].
///
/// A popup menu or a dialog is neither: it is a moment on the same screen, so
/// only `PageRoute`s are counted here.
class DesktopSidePanelScope extends NavigatorObserver {
  DesktopSidePanelScope();

  /// The app's scope. Registered where the app builds its navigator, so the
  /// route half is the real stack and not a second opinion about it.
  static final DesktopSidePanelScope instance = DesktopSidePanelScope();

  final List<Route<dynamic>> _pages = <Route<dynamic>>[];
  final Set<VoidCallback> _listeners = <VoidCallback>{};
  bool _chatTab = true;

  /// True when a page route sits above the app's own screen.
  bool get covered => _pages.length > 1;

  /// True when the shell's main area is showing the conversation (the default
  /// for every shell without tabs, which never calls [setChatTab]).
  bool get chatTab => _chatTab;

  /// Both halves: the conversation is on screen only when no page covers it and
  /// the main area is the chat.
  bool get onConversation => _chatTab && !covered;

  /// Called by the desktop shell when its main area switches tabs. The panel
  /// does not read a tab index — it reads this one answer.
  void setChatTab(bool value) {
    if (_chatTab == value) return;
    _chatTab = value;
    _notify();
  }

  void addListener(VoidCallback listener) => _listeners.add(listener);

  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is! PageRoute<dynamic>) return;
    if (previousRoute == null) {
      // A navigator's first route *is* the app's screen: whatever an earlier
      // navigator left here is history, not a page above this one.
      _pages
        ..clear()
        ..add(route);
      _notify();
      return;
    }
    _pages.add(route);
    _notify();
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
