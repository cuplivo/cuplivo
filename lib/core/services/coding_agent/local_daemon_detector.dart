import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// The local daemon discovered on this machine (plan D3, "connect only").
///
/// Desktop detects an already-running daemon by reading its pid lock
/// (`$PASEO_HOME/paseo.pid`: `listen`, pid) and the local credential file
/// (`$PASEO_HOME/local-credential`); Cuplivo neither bundles a daemon nor
/// starts one in P2 (P6 adds start/stop behind confirmation).
///
/// Every read here is best-effort and total: a missing home, a stale lock or
/// an unreadable credential yields "not running", never an exception with
/// credential text in it. The token itself is only ever handed to the
/// connection layer as hello auth; it is never rendered or logged.

/// One detected local daemon.
class LocalCodingAgentDaemon {
  const LocalCodingAgentDaemon({
    required this.listen,
    required this.paseoHome,
    required this.pid,
    required this.localCredential,
  });

  /// The `listen` target from `paseo.pid` (`host:port` or
  /// `unix://`/`pipe://…`).
  final String listen;

  /// The PASEO_HOME this daemon was found under.
  final String paseoHome;

  final int pid;

  /// The local credential token (`local-credential` file contents trimmed).
  /// A capability: never rendered, never logged, never persisted.
  final String localCredential;

  @override
  String toString() =>
      'LocalCodingAgentDaemon(listen: $listen, pid: $pid, '
      'paseoHome: $paseoHome)';
}

/// Detects a running local daemon under a candidate PASEO_HOME.
class LocalCodingAgentDaemonDetector {
  const LocalCodingAgentDaemonDetector({
    String? Function(String pid)? isPidAlive,
  }) : _isPidAlive = isPidAlive ?? _defaultIsPidAlive;

  /// Env var that overrides the home directory (upstream `resolvePaseoHome`).
  static const String homeEnvVar = 'PASEO_HOME';

  /// Default home when the env var is unset (`~/.paseo` upstream).
  static const String defaultHomeDirName = '.paseo';

  final String? Function(String pid) _isPidAlive;

  static String? _defaultIsPidAlive(String pid) {
    // Existence probe only: SIGUSR2's default action is ignored by
    // well-behaved daemons and, unlike SIGTERM, it never asks the daemon
    // to shut down. killPid reports whether the signal was delivered; a
    // dead (or foreign) pid reports false / throws and reads as not alive.
    final parsed = int.tryParse(pid);
    if (parsed == null || parsed <= 0) return null;
    try {
      final alive = Process.killPid(parsed, ProcessSignal.sigusr2);
      return alive ? pid : null;
    } catch (_) {
      return null;
    }
  }

  /// The home directories to probe, in order: the env override, then the
  /// default under the user's home. An explicitly set env wins outright —
  /// upstream resolves exactly one home, so we never scan further when set.
  List<String> candidateHomes({
    Map<String, String>? environment,
    String? homeDirectory,
  }) {
    final env = environment ?? Platform.environment;
    final override = env[homeEnvVar]?.trim();
    if (override != null && override.isNotEmpty) {
      return <String>[_expandHome(override, homeDirectory)];
    }
    final home = homeDirectory ?? Platform.environment['HOME'];
    if (home == null || home.isEmpty) return const <String>[];
    return <String>[p.join(home, defaultHomeDirName)];
  }

  static String _expandHome(String path, String? homeDirectory) {
    if (path == '~') return homeDirectory ?? path;
    if (path.startsWith('~/')) {
      final home = homeDirectory ?? Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        return p.join(home, path.substring(2));
      }
    }
    return path;
  }

  /// Finds the running local daemon, or `null` when none is detected.
  ///
  /// [homeDirectory] overrides `$HOME` (tests); [paseoHome] pins one exact
  /// home (a stored host re-detecting under its recorded home).
  Future<LocalCodingAgentDaemon?> detect({
    String? paseoHome,
    String? homeDirectory,
    Map<String, String>? environment,
  }) async {
    final homes = paseoHome != null
        ? <String>[paseoHome]
        : candidateHomes(
            environment: environment,
            homeDirectory: homeDirectory,
          );
    for (final home in homes) {
      final daemon = await _detectAt(home);
      if (daemon != null) return daemon;
    }
    return null;
  }

  Future<LocalCodingAgentDaemon?> _detectAt(String home) async {
    final lock = await _readPidLock(home);
    if (lock == null) return null;
    final cred = await _readLocalCredential(home);
    if (cred == null) return null;
    return LocalCodingAgentDaemon(
      listen: lock.listen,
      paseoHome: home,
      pid: lock.pid,
      localCredential: cred,
    );
  }

  Future<({int pid, String listen})?> _readPidLock(String home) async {
    try {
      final file = File(p.join(home, 'paseo.pid'));
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final pidRaw = decoded['pid'];
      final pid = pidRaw is num ? pidRaw.toInt() : null;
      if (pid == null || pid <= 0) return null;
      final listenRaw = decoded['listen'];
      if (listenRaw is! String || listenRaw.trim().isEmpty) return null;
      // A stale lock (daemon died without cleaning up) must not read as a
      // running daemon: the pid has to be alive on this machine.
      if (_isPidAlive('$pid') == null) return null;
      return (pid: pid, listen: listenRaw.trim());
    } catch (_) {
      return null;
    }
  }

  Future<String?> _readLocalCredential(String home) async {
    try {
      final file = File(p.join(home, 'local-credential'));
      if (!await file.exists()) return null;
      final token = (await file.readAsString()).trim();
      // Upstream mints 32 random bytes as base64url (43 chars) behind a
      // newline; anything else is not a credential we can present.
      if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) return null;
      return token;
    } catch (_) {
      return null;
    }
  }
}
