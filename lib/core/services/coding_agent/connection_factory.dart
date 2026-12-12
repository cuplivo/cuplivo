import 'dart:async';

import '../../models/coding_agent_host.dart';
import '../harness/harness_tailcat_tunnels.dart';
import '../paseo_client/connection/hello.dart';
import '../paseo_client/connection/paseo_connection.dart';
import '../paseo_client/connection/server_info.dart';
import '../paseo_client/server_requirements.dart';
import '../paseo_client/transport/daemon_endpoints.dart';
import '../paseo_client/transport/direct_websocket_transport.dart';
import '../paseo_client/transport/paseo_transport.dart';
import '../paseo_client/transport/relay_protected_transport.dart';
import '../paseo_client/transport/unix_socket_transport.dart';
import 'host_secrets_store.dart';
import 'local_daemon_detector.dart';

/// How one connection attempt ended, in the vocabulary the pairing page and
/// the host provider share (plan §6.1 "先证明再保存").
///
/// Every value the UI might show has a home here; a raw exception never
/// reaches a snackbar. Messages never carry credential text.
enum CodingAgentConnectionFailure {
  /// Malformed input (the pairing field could not be read at all).
  invalidInput,

  /// Nothing answered at the address (DNS/TCP/TLS/socket, timeout).
  unreachable,

  /// The daemon rejected the hello because it needs a password we do not
  /// have on this device (or none was given at pair time).
  needsPassword,

  /// The stored/typed password was refused.
  incorrectPassword,

  /// The daemon speaks a protocol this build cannot (`incompatible_protocol`
  /// or the required-feature gate failed — see [needsUpgrade]).
  incompatibleProtocol,

  /// `server_info` arrived but required features are missing; the host must
  /// be upgraded (or this client is too old for it).
  needsUpgrade,

  /// The relay handshake failed closed (legacy-only ready, tampered ready,
  /// or a downgrade against the protected pin). Never falls back.
  protectedHandshakeFailed,

  /// The pinned daemon identity changed (`serverId` mismatch).
  identityMismatch,

  /// Anything else (transport died mid-handshake, internal error).
  unknown,
}

/// The outcome of one prove-it connection attempt.
class CodingAgentConnectionProbe {
  const CodingAgentConnectionProbe._({
    required this.success,
    this.failure,
    this.serverInfo,
    this.missingFeatures = const <String>[],
  });

  /// The daemon answered `server_info` and passed the feature gate.
  final bool success;

  /// Why the attempt failed; `null` iff [success].
  final CodingAgentConnectionFailure? failure;

  /// The accepted `server_info`, when the daemon got that far (success, or
  /// needsUpgrade — the identity facts are still useful).
  final PaseoServerInfo? serverInfo;

  /// Missing required features, for [CodingAgentConnectionFailure.needsUpgrade].
  final List<String> missingFeatures;

  static CodingAgentConnectionProbe succeeded(PaseoServerInfo info) =>
      CodingAgentConnectionProbe._(success: true, serverInfo: info);

  static CodingAgentConnectionProbe failed(
    CodingAgentConnectionFailure failure, {
    PaseoServerInfo? serverInfo,
    List<String> missingFeatures = const <String>[],
  }) => CodingAgentConnectionProbe._(
    success: false,
    failure: failure,
    serverInfo: serverInfo,
    missingFeatures: missingFeatures,
  );
}

/// One short-lived proof of "this host connects": dials one transport,
/// runs hello → `server_info` through a real [PaseoConnection], and reports
/// the verdict without keeping the socket.
///
/// The same factory serves the pairing page (prove before save) and
/// [CodingAgentHostProvider] (the lazy live connection): the host's stored
/// transports are tried in order, first success wins; a needsUpgrade or a
/// protected-handshake failure is terminal for the whole attempt (trying
/// the next transport would only degrade), while unreachable/needsPassword
/// fall through to the next address.
class CodingAgentConnectionFactory {
  CodingAgentConnectionFactory({
    required CodingAgentHostSecretsStore secrets,
    HarnessTailcatTunnels? tailcatTunnels,
    LocalCodingAgentDaemonDetector? localDetector,
    String Function()? clientIdFactory,
    Duration attemptTimeout = const Duration(seconds: 20),
  }) : // Injection parameter names intentionally omit the private-field
       // prefix (same convention as HarnessConnectionProvider).
       // ignore: prefer_initializing_formals
       _secrets = secrets,
       // ignore: prefer_initializing_formals
       _tailcatTunnels = tailcatTunnels,
       _localDetector = localDetector ?? const LocalCodingAgentDaemonDetector(),
       _clientIdFactory = clientIdFactory ?? _defaultClientId,
       // ignore: prefer_initializing_formals
       _attemptTimeout = attemptTimeout;

  /// Where live push messages go. The workbench controller sets this to
  /// its `PaseoApi.handlePushMessage` once a live connection exists (the
  /// api cannot be named before the connection it wraps, so the binding
  /// is a late slot rather than a constructor value). Cleared by the
  /// owner when its surface goes away. Probes never read it.
  void Function(Map<String, dynamic> message)? pushHandler;

  final CodingAgentHostSecretsStore _secrets;
  final HarnessTailcatTunnels? _tailcatTunnels;
  final LocalCodingAgentDaemonDetector _localDetector;
  final String Function() _clientIdFactory;
  final Duration _attemptTimeout;

  static String _defaultClientId() =>
      'cuplivo-${DateTime.now().microsecondsSinceEpoch}';

  /// Proves connectivity to [candidate] (the stored host, or the pairing
  /// candidate before it is saved) under the row [assistantId] — the id the
  /// device-local password is filed under.
  ///
  /// [expectedServerId], when given, pins the daemon identity: a different
  /// daemon answering is an identity mismatch. [passwordOverride] is the
  /// just-typed password at pair time; the stored password is used otherwise.
  Future<CodingAgentConnectionProbe> probe(
    String assistantId,
    CodingAgentHost candidate, {
    String? expectedServerId,
    String? passwordOverride,
  }) async {
    if (candidate.transports.isEmpty) {
      return CodingAgentConnectionProbe.failed(
        CodingAgentConnectionFailure.invalidInput,
      );
    }
    CodingAgentConnectionProbe? last;
    for (final transport in candidate.transports) {
      final result = await _probeTransport(
        assistantId,
        candidate,
        transport,
        expectedServerId: expectedServerId,
        passwordOverride: passwordOverride,
      );
      if (result.success) return result;
      // needsUpgrade and a failed protected handshake are verdicts about
      // the daemon, not the address: do not shop them across transports.
      final failure = result.failure!;
      if (failure == CodingAgentConnectionFailure.needsUpgrade ||
          failure == CodingAgentConnectionFailure.protectedHandshakeFailed ||
          failure == CodingAgentConnectionFailure.identityMismatch) {
        return result;
      }
      last = result;
    }
    return last ??
        CodingAgentConnectionProbe.failed(
          CodingAgentConnectionFailure.invalidInput,
        );
  }

  /// Builds (but does not start) the live connection for [host] over its
  /// first usable transport, or `null` when no transport can be built now.
  ///
  /// The provider owns the returned connection's lifecycle; the factory only
  /// resolves the transport + auth for the current device state (stored
  /// password, fresh local credential).
  Future<PaseoConnection?> buildConnection(
    String assistantId,
    CodingAgentHost host,
  ) async {
    for (final transport in host.transports) {
      final built = await _tryBuild(assistantId, host, transport);
      if (built != null) return built;
    }
    return null;
  }

  Future<PaseoConnection?> _tryBuild(
    String assistantId,
    CodingAgentHost host,
    CodingAgentTransport transport,
  ) async {
    final dialed = await _dial(transport, host);
    if (dialed == null) return null;
    final auth = await _authFor(assistantId, transport);
    return PaseoConnection(
      transportFactory: () => dialed.transport,
      kind: dialed.kind,
      clientId: _clientIdFactory(),
      auth: auth,
      clientInfo: const PaseoClientInfo(name: 'Cuplivo'),
      onPushMessage: (message) => pushHandler?.call(message),
    );
  }

  Future<CodingAgentConnectionProbe> _probeTransport(
    String assistantId,
    CodingAgentHost candidate,
    CodingAgentTransport transport, {
    required String? expectedServerId,
    required String? passwordOverride,
  }) async {
    final dialed = await _dial(transport, candidate);
    if (dialed == null) {
      return CodingAgentConnectionProbe.failed(
        CodingAgentConnectionFailure.unreachable,
      );
    }
    final auth = await _authFor(
      assistantId,
      transport,
      override: passwordOverride,
    );
    final connection = PaseoConnection(
      transportFactory: () => dialed.transport,
      kind: dialed.kind,
      clientId: _clientIdFactory(),
      auth: auth,
      clientInfo: const PaseoClientInfo(name: 'Cuplivo'),
    );
    try {
      final verdict = await _awaitVerdict(connection).timeout(_attemptTimeout);
      return _verdictToProbe(verdict, expectedServerId);
    } on TimeoutException {
      return CodingAgentConnectionProbe.failed(
        CodingAgentConnectionFailure.unreachable,
      );
    } catch (_) {
      return CodingAgentConnectionProbe.failed(
        CodingAgentConnectionFailure.unknown,
      );
    } finally {
      unawaited(connection.close());
    }
  }

  /// Waits for the first terminal state of [connection] and packages what
  /// the verdict needs. Connected, needsUpgrade and rejected are terminal
  /// for a probe; disconnected also settles it (the transport died).
  Future<
    ({
      PaseoConnectionState state,
      PaseoServerInfo? info,
      HelloRejected? rejection,
      List<String> missing,
    })
  >
  _awaitVerdict(PaseoConnection connection) async {
    final done = Completer<PaseoConnectionState>();
    late final StreamSubscription<PaseoConnectionState> sub;
    sub = connection.states.listen((state) {
      final terminal =
          state == PaseoConnectionState.connected ||
          state == PaseoConnectionState.needsUpgrade ||
          state == PaseoConnectionState.rejected ||
          state == PaseoConnectionState.disconnected;
      if (terminal && !done.isCompleted) done.complete(state);
    });
    connection.connect();
    try {
      final state = await done.future;
      return (
        state: state,
        info: connection.serverInfo,
        rejection: connection.rejection,
        missing: connection.missingFeatures,
      );
    } finally {
      await sub.cancel();
    }
  }

  CodingAgentConnectionProbe _verdictToProbe(
    ({
      PaseoConnectionState state,
      PaseoServerInfo? info,
      HelloRejected? rejection,
      List<String> missing,
    })
    verdict,
    String? expectedServerId,
  ) {
    switch (verdict.state) {
      case PaseoConnectionState.connected:
        final info = verdict.info;
        if (info == null) {
          return CodingAgentConnectionProbe.failed(
            CodingAgentConnectionFailure.unknown,
          );
        }
        if (expectedServerId != null &&
            expectedServerId.isNotEmpty &&
            info.serverId != expectedServerId) {
          return CodingAgentConnectionProbe.failed(
            CodingAgentConnectionFailure.identityMismatch,
            serverInfo: info,
          );
        }
        return CodingAgentConnectionProbe.succeeded(info);
      case PaseoConnectionState.needsUpgrade:
        return CodingAgentConnectionProbe.failed(
          CodingAgentConnectionFailure.needsUpgrade,
          serverInfo: verdict.info,
          missingFeatures: verdict.missing,
        );
      case PaseoConnectionState.rejected:
        return CodingAgentConnectionProbe.failed(
          _failureForRejection(verdict.rejection),
          serverInfo: verdict.info,
        );
      case PaseoConnectionState.disconnected:
        return CodingAgentConnectionProbe.failed(
          CodingAgentConnectionFailure.unreachable,
        );
      case PaseoConnectionState.connecting:
      case PaseoConnectionState.reconnecting:
        return CodingAgentConnectionProbe.failed(
          CodingAgentConnectionFailure.unreachable,
        );
    }
  }

  CodingAgentConnectionFailure _failureForRejection(HelloRejected? rejection) {
    return switch (rejection?.reason) {
      HelloRejectedReasons.passwordRequired =>
        CodingAgentConnectionFailure.needsPassword,
      HelloRejectedReasons.incorrectPassword =>
        CodingAgentConnectionFailure.incorrectPassword,
      HelloRejectedReasons.incompatibleProtocol =>
        CodingAgentConnectionFailure.incompatibleProtocol,
      _ =>
        rejection == null
            ? CodingAgentConnectionFailure.unknown
            : CodingAgentConnectionFailure.unknown,
    };
  }

  Future<PaseoHelloAuth?> _authFor(
    String assistantId,
    CodingAgentTransport transport, {
    String? override,
  }) async {
    if (transport is LocalCodingAgentTransport) {
      // The local credential is read fresh and never stored: it rotates
      // with the daemon and belongs to this machine only.
      final daemon = await _localDetector.detect(
        paseoHome: transport.paseoHome,
      );
      if (daemon == null) return null;
      return PaseoLocalCredentialAuth(daemon.localCredential);
    }
    final password = override ?? await _secrets.passwordFor(assistantId);
    if (password == null || password.isEmpty) return null;
    return PaseoPasswordAuth(password);
  }

  Future<({PaseoTransport transport, PaseoTransportKind kind})?> _dial(
    CodingAgentTransport transport,
    CodingAgentHost host,
  ) async {
    try {
      return switch (transport) {
        RelayCodingAgentTransport relay => await _dialRelay(relay, host),
        DirectCodingAgentTransport direct => (
          transport: await DirectWebSocketTransport.connect(direct.url),
          kind: PaseoTransportKind.direct,
        ),
        TailcatCodingAgentTransport tailcat => await _dialTailcat(tailcat),
        LocalCodingAgentTransport local => await _dialLocal(local),
      };
    } catch (_) {
      // Every dial failure is "unreachable" at this layer; the detailed
      // cause stays in the transport error, never in UI copy.
      return null;
    }
  }

  Future<({PaseoTransport transport, PaseoTransportKind kind})> _dialRelay(
    RelayCodingAgentTransport relay,
    CodingAgentHost host,
  ) async {
    final daemonPublicKey = host.daemonPublicKeyB64;
    if (daemonPublicKey == null || daemonPublicKey.isEmpty) {
      throw const FormatException('relay host without daemon public key');
    }
    final offer = ConnectionOffer(
      serverId: host.serverId,
      daemonPublicKeyB64: daemonPublicKey,
      relayEndpoint: relay.endpoint,
      relayUseTls: relay.useTls,
      minimumSecurityMode: host.minimumSecurityMode,
    );
    final useTls =
        relay.useTls ?? shouldUseTlsForDefaultHostedRelay(relay.endpoint);
    final url = buildRelayWebSocketUrl(
      endpoint: relay.endpoint,
      useTls: useTls,
      serverId: host.serverId,
      role: 'client',
    );
    final inner = await DirectWebSocketTransport.connect(url);
    try {
      final protected = await RelayProtectedTransport.connect(inner, offer);
      return (transport: protected, kind: PaseoTransportKind.relay);
    } catch (_) {
      await inner.close();
      rethrow;
    }
  }

  Future<({PaseoTransport transport, PaseoTransportKind kind})> _dialTailcat(
    TailcatCodingAgentTransport tailcat,
  ) async {
    final tunnels = _tailcatTunnels;
    if (tunnels == null) {
      throw const FormatException('tailcat transport without tunnels');
    }
    final origin = await tunnels.ensureOpen(
      tailcat.address,
      remotePort: tailcat.port,
    );
    final url = Uri(
      scheme: 'ws',
      host: origin.host,
      port: origin.port,
      path: '/ws',
    ).toString();
    return (
      transport: await DirectWebSocketTransport.connect(url),
      kind: PaseoTransportKind.direct,
    );
  }

  Future<({PaseoTransport transport, PaseoTransportKind kind})> _dialLocal(
    LocalCodingAgentTransport local,
  ) async {
    final daemon = await _localDetector.detect(paseoHome: local.paseoHome);
    if (daemon == null) {
      throw const FormatException('local daemon not detected');
    }
    final listen = daemon.listen;
    if (listen.startsWith('unix://') || listen.startsWith('/')) {
      final path = listen.startsWith('unix://')
          ? listen.substring('unix://'.length)
          : listen;
      return (
        transport: await UnixSocketTransport.connect(path),
        kind: PaseoTransportKind.direct,
      );
    }
    // TCP listen ("127.0.0.1:6767") or a full ws URL.
    final url = listen.startsWith('ws://') || listen.startsWith('wss://')
        ? listen
        : buildDaemonWebSocketUrl(listen, useTls: false);
    return (
      transport: await DirectWebSocketTransport.connect(url),
      kind: PaseoTransportKind.direct,
    );
  }
}
