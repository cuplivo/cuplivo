/// Liveness probing: heartbeat ping, foreground windows (pure Dart).
///
/// Semantics ported from `daemon-client-core.ts` (p1-protocol-notes §5):
///
/// - Every [heartbeatInterval] the client sends `{"type":"ping"}` (a probe
///   is single-flight: if one is still unanswered, no second is sent).
///   Any inbound frame counts as proof of life and clears the failure
///   counter; a full [heartbeatTimeout] with no inbound frame increments
///   it. At [failureThreshold] consecutive failures the connection is
///   declared dead and the caller tears down + reconnects.
/// - On foregrounding, two back-to-back [foregroundWindow] windows run:
///   a window with zero inbound frames counts as a missed window, but a
///   window whose timer fired more than [suspendedSlack] late spanned
///   another suspension (or a blocked event loop) and its silence is no
///   evidence either way — it is voided, not counted. Two consecutive
///   missed windows declare the connection dead, because a socket that
///   silently died while suspended still looks OPEN and accepts sends.
///
/// The client heartbeat (`client_heartbeat` session message) is a separate
/// concern owned by the session layer; this module owns the WS-level
/// `ping`/`pong` probe only.

library;

import 'dart:async';

/// Timing / threshold constants, mirroring the daemon-client values.
abstract final class LivenessConstants {
  static const Duration heartbeatInterval = Duration(seconds: 10);
  static const Duration heartbeatTimeout = Duration(seconds: 15);
  static const Duration foregroundWindow = Duration(seconds: 5);
  static const Duration suspendedSlack = Duration(seconds: 2);
  static const int failureThreshold = 2;
}

/// The constants bundle carried by [LivenessMonitor] /
/// [ForegroundLivenessCheck]. Defaults mirror [LivenessConstants].
class LivenessConfig {
  const LivenessConfig({
    this.heartbeatInterval = LivenessConstants.heartbeatInterval,
    this.heartbeatTimeout = LivenessConstants.heartbeatTimeout,
    this.foregroundWindow = LivenessConstants.foregroundWindow,
    this.suspendedSlack = LivenessConstants.suspendedSlack,
    this.failureThreshold = LivenessConstants.failureThreshold,
  });

  /// Shared defaults, mirroring the daemon-client constants.
  static const LivenessConfig defaults = LivenessConfig();

  final Duration heartbeatInterval;
  final Duration heartbeatTimeout;
  final Duration foregroundWindow;
  final Duration suspendedSlack;
  final int failureThreshold;
}

/// Outcome of a liveness check.
enum LivenessVerdict {
  /// Still alive (some inbound frame was seen, or a window was voided).
  alive,

  /// Dead: tear down and let the reconnect policy take over.
  dead,
}

/// Periodic WS-level liveness probe. Driven by an injectable clock and
/// timers so tests can run in fake time.
class LivenessMonitor {
  LivenessMonitor({
    required this.sendPing,
    required this.onDead,
    this.constants = LivenessConfig.defaults,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? timerFactory,
  }) : _now = now ?? DateTime.now,
       _timerFactory = timerFactory ?? _defaultTimer;

  /// Sends one `{"type":"ping"}` frame.
  final void Function() sendPing;

  /// Called exactly once when the connection is declared dead.
  final void Function() onDead;

  final LivenessConfig constants;
  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _timerFactory;

  Timer? _intervalTimer;
  Timer? _probeTimer;
  DateTime? _probeSentAt;
  int _failures = 0;
  bool _running = false;

  /// Consecutive missed probes (reset by any inbound frame).
  int get failures => _failures;

  /// Whether a ping is currently unanswered.
  bool get probeInFlight => _probeSentAt != null;

  /// Starts (or restarts) periodic probing. The beat is anchored at the
  /// call: the first ping fires after [LivenessConfig.heartbeatInterval],
  /// matching the daemon-client heartbeat loop.
  void start() {
    stop();
    _running = true;
    _failures = 0;
    _probeSentAt = null;
    _intervalTimer = _timerFactory(constants.heartbeatInterval, _tick);
  }

  /// Stops all timers. Safe to call when already stopped.
  void stop() {
    _running = false;
    _intervalTimer?.cancel();
    _intervalTimer = null;
    _probeTimer?.cancel();
    _probeTimer = null;
    _probeSentAt = null;
  }

  /// Records an inbound frame: proof of life. Cancels any pending probe
  /// deadline and resets the consecutive-failure counter.
  void recordInbound() {
    if (!_running) return;
    _failures = 0;
    _probeSentAt = null;
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  void _tick() {
    if (!_running) return;
    _intervalTimer = _timerFactory(constants.heartbeatInterval, _tick);
    // Single-flight: an unanswered probe already has a deadline armed.
    if (_probeSentAt != null) return;
    _probeSentAt = _now();
    sendPing();
    _probeTimer = _timerFactory(constants.heartbeatTimeout, _onProbeTimeout);
  }

  void _onProbeTimeout() {
    _probeTimer = null;
    if (!_running || _probeSentAt == null) return;
    _probeSentAt = null;
    // A frame arriving after the deadline but before this callback ran is
    // still proof of life (recordInbound clears _probeSentAt, handled
    // above); here silence is real.
    _failures += 1;
    if (_failures >= constants.failureThreshold) {
      stop();
      onDead();
    }
  }

  static Timer _defaultTimer(Duration duration, void Function() callback) {
    return Timer(duration, callback);
  }
}

/// Runs the two foreground windows after the app returns to the foreground.
///
/// The caller reports inbound frames via [recordInbound] while the check
/// runs; [onVerdict] fires once both windows resolve, or immediately when
/// a frame arrives (the socket is provably alive).
///
/// Void rule: a window whose timer fires more than
/// `window + suspendedSlack` after it started spanned another suspension;
/// its silence proves nothing and the window is voided (a fresh window is
/// armed instead of counting a miss).
class ForegroundLivenessCheck {
  ForegroundLivenessCheck({
    required this.onVerdict,
    this.constants = LivenessConfig.defaults,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? timerFactory,
  }) : _now = now ?? DateTime.now,
       _timerFactory = timerFactory ?? ForegroundLivenessCheck._defaultTimer;

  /// Called once with the verdict.
  final void Function(LivenessVerdict verdict) onVerdict;

  final LivenessConfig constants;
  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _timerFactory;

  Timer? _timer;
  DateTime? _windowStartedAt;
  int _missedWindows = 0;
  bool _done = false;

  /// Runs window 1. The caller records inbound frames via [recordInbound]
  /// while the check runs.
  void start() {
    cancel();
    _done = false;
    _missedWindows = 0;
    _armWindow();
  }

  /// Cancels without a verdict (e.g. app backgrounded again).
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _windowStartedAt = null;
  }

  /// An inbound frame arrived during the check: the socket is alive.
  void recordInbound() {
    if (_done || _windowStartedAt == null) return;
    _finish(LivenessVerdict.alive);
  }

  void _armWindow() {
    _windowStartedAt = _now();
    _timer = _timerFactory(constants.foregroundWindow, _onWindowElapsed);
  }

  void _onWindowElapsed() {
    if (_done || _windowStartedAt == null) return;
    final elapsed = _now().difference(_windowStartedAt!);
    if (elapsed > constants.foregroundWindow + constants.suspendedSlack) {
      // Spanned another suspension: silence is no evidence. Restart with a
      // fresh window rather than counting a miss.
      _armWindow();
      return;
    }
    _missedWindows += 1;
    if (_missedWindows >= 2) {
      _finish(LivenessVerdict.dead);
    } else {
      _armWindow();
    }
  }

  void _finish(LivenessVerdict verdict) {
    if (_done) return;
    _done = true;
    cancel();
    onVerdict(verdict);
  }

  static Timer _defaultTimer(Duration duration, void Function() callback) {
    return Timer(duration, callback);
  }
}
