import 'dart:async';

enum DesktopSettingsPane { backup, mcp, topicPosition, providers, defaultModel }

typedef DesktopSettingsNavigationTarget = ({
  DesktopSettingsPane pane,
  String? providerKey,
});

class DesktopSettingsNavigationBus {
  DesktopSettingsNavigationBus._();

  static final DesktopSettingsNavigationBus instance =
      DesktopSettingsNavigationBus._();

  final StreamController<DesktopSettingsNavigationTarget> _controller =
      StreamController<DesktopSettingsNavigationTarget>.broadcast();

  Stream<DesktopSettingsNavigationTarget> get stream => _controller.stream;

  DesktopSettingsNavigationTarget? _pending;

  /// A request can both open the settings tab for the first time and select a pane.
  int _listeners = 0;

  /// Whether a settings surface is mounted and will react to a request.
  ///
  /// A caller that could either reuse the live pane or open a shell for it asks
  /// this first: a second shell route over the first is the bug this prevents.
  bool get hasPaneListener => _listeners > 0;

  StreamSubscription<DesktopSettingsNavigationTarget> listenForPane(
    void Function(DesktopSettingsNavigationTarget) select,
  ) {
    final subscription = stream.listen((target) {
      if (_pending == target) _pending = null;
      select(target);
    });
    _listeners++;
    final pending = _pending;
    _pending = null;
    if (pending != null) select(pending);
    return _CountedSubscription(subscription, () => _listeners--);
  }

  void _open(DesktopSettingsPane pane, {String? providerKey}) {
    final target = (pane: pane, providerKey: providerKey);
    _pending = target;
    _controller.add(target);
  }

  void openTopicPosition() => _open(DesktopSettingsPane.topicPosition);
  void openBackup() => _open(DesktopSettingsPane.backup);
  void openMcp() => _open(DesktopSettingsPane.mcp);
  void openProviders({String? providerKey}) =>
      _open(DesktopSettingsPane.providers, providerKey: providerKey);
  void openDefaultModel() => _open(DesktopSettingsPane.defaultModel);
}

/// A subscription that reports its own cancellation, so [hasPaneListener] stays
/// true only while a surface is really mounted.
class _CountedSubscription
    implements StreamSubscription<DesktopSettingsNavigationTarget> {
  _CountedSubscription(this._inner, this._onCancel);

  final StreamSubscription<DesktopSettingsNavigationTarget> _inner;
  final void Function() _onCancel;
  bool _cancelled = false;

  @override
  Future<void> cancel() {
    if (!_cancelled) {
      _cancelled = true;
      _onCancel();
    }
    return _inner.cancel();
  }

  @override
  void onData(void Function(DesktopSettingsNavigationTarget)? handleData) =>
      _inner.onData(handleData);

  @override
  void onError(Function? handleError) => _inner.onError(handleError);

  @override
  void onDone(void Function()? handleDone) => _inner.onDone(handleDone);

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();

  @override
  bool get isPaused => _inner.isPaused;

  @override
  Future<E> asFuture<E>([E? futureValue]) => _inner.asFuture(futureValue);
}
