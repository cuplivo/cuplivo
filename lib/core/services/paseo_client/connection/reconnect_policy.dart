/// Reconnect backoff and the no-reconnect rules (pure Dart).
///
/// All constants mirror `daemon-client-core.ts` (p1-protocol-notes §5).
/// Close codes mirror the daemon server
/// (`ref/paseo/packages/server/src/server/websocket-server.ts`):
///
/// - `4002` (`WS_CLOSE_INVALID_HELLO`) — the hello frame itself was invalid.
/// - `4003` (`WS_CLOSE_INCOMPATIBLE_PROTOCOL`) — protocol mismatch; also
///   the code older daemons use to close clients that sent an unsupported
///   hello shape (no `hello.rejected` frame follows).
/// - `4401` (`WS_CLOSE_DAEMON_AUTH_FAILED`) — password required / incorrect
///   password. Retrying with the same credentials cannot succeed.
///
/// A `hello.rejected` frame (any reason) is likewise terminal: the daemon
/// has made a decision the client must surface, not paper over with a
/// reconnect loop.

library;

/// WebSocket close codes after which the client must NOT reconnect.
///
/// 4002/4003/4401 are daemon-decided refusals; reconnecting with the same
/// hello would just be refused again.
abstract final class PaseoCloseCodes {
  /// Invalid hello (`WS_CLOSE_INVALID_HELLO`).
  static const int invalidHello = 4002;

  /// Incompatible protocol (`WS_CLOSE_INCOMPATIBLE_PROTOCOL`).
  static const int incompatibleProtocol = 4003;

  /// Daemon auth failed (`WS_CLOSE_DAEMON_AUTH_FAILED`).
  static const int authFailed = 4401;

  /// Close codes that never trigger a reconnect.
  static const Set<int> noReconnectCodes = <int>{
    invalidHello,
    incompatibleProtocol,
    authFailed,
  };

  static bool isNoReconnectCode(int code) => noReconnectCodes.contains(code);
}

/// Stateful backoff: `min(1500·2^n, 30000)` ms, `n` starting at 0 and
/// incremented per consecutive failed attempt; reset on a successful
/// handshake (`server_info` arrival also passes the requirements gate —
/// a needsUpgrade host is not a success and does not reset the counter,
/// though it also does not reconnect).
class ReconnectPolicy {
  ReconnectPolicy({
    this.baseDelay = const Duration(milliseconds: 1500),
    this.maxDelay = const Duration(seconds: 30),
  });

  final Duration baseDelay;
  final Duration maxDelay;

  int _attempt = 0;

  /// Consecutive failed attempts since the last success (0-based count of
  /// delays already handed out).
  int get attempt => _attempt;

  /// The delay before the next reconnect attempt, then advances [attempt].
  Duration nextDelay() {
    final delay = delayForAttempt(_attempt);
    _attempt += 1;
    return delay;
  }

  /// Pure form of the schedule: attempt 0 → 1500 ms, doubling to the cap.
  Duration delayForAttempt(int attempt) {
    final scaled = baseDelay * (1 << attempt.clamp(0, 30));
    return scaled > maxDelay ? maxDelay : scaled;
  }

  /// Resets the schedule after a successful handshake.
  void reset() {
    _attempt = 0;
  }
}

/// Whether a socket close should schedule a reconnect.
///
/// [helloRejected] is true when the attempt ended via a `hello.rejected`
/// frame (terminal regardless of code); [manuallyClosed] is true when the
/// user/app closed the connection on purpose.
bool shouldReconnect({
  required bool helloRejected,
  required bool manuallyClosed,
  int? closeCode,
}) {
  if (helloRejected || manuallyClosed) return false;
  if (closeCode != null && PaseoCloseCodes.isNoReconnectCode(closeCode)) {
    return false;
  }
  return true;
}
