import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/assistant.dart';
import '../models/coding_agent_host.dart';
import '../services/coding_agent/connection_factory.dart';
import '../services/coding_agent/host_secrets_store.dart';
import '../services/harness/harness_tailcat_tunnels.dart';
import '../services/paseo_client/connection/hello.dart';
import '../services/paseo_client/connection/paseo_connection.dart';
import 'assistant_provider.dart';

/// What the app currently knows about one coding-agent host's link.
///
/// Mirrors [HarnessConnectionPhase] so the assistants list shows the same
/// online dot for both kinds of remote host pointer. The `needsUpgrade` and
/// `needsAuth` verdicts are host facts (the daemon is too old / this device
/// lacks the password), not transient probe noise — they stay until the
/// host is re-proved or the credential changes.
enum HostPhase {
  /// Never asked (the row has not been shown, or not paired yet).
  unknown,

  /// A connection attempt is running.
  connecting,

  /// `server_info` accepted and the feature gate satisfied.
  connected,

  /// The last proof failed for a transient reason.
  failed,

  /// The daemon lacks required features; upgrade the host.
  needsUpgrade,

  /// The daemon needs a password this device does not have (yet).
  needsAuth,
}

/// Live connection state for every `codingAgentHost` assistant.
///
/// One lazy connection per host (plan §5.1): created when a surface asks
/// ([ensureChecked], [connectionFor], [probeNow]), kept while any surface
/// holds it, and closed when the assistant goes away. The [phaseOf] answer
/// is the same shape the harness provider exposes, so list rows share one
/// presentation.
///
/// The phase is deliberately not persisted: a host goes offline when the
/// app dies, and "connected" is something to re-prove, not remember. The
/// assistants list re-proves lazily when a host row is shown; the settings
/// page re-proves on open — the same posture as the harness provider.
///
/// State-changing writes (pinning protected, recording the daemon version,
/// flipping `passwordRequired`) go through [AssistantProvider.updateAssistant]
/// so the payload stays the single store of host facts.
class CodingAgentHostProvider extends ChangeNotifier {
  CodingAgentHostProvider({
    required AssistantProvider assistants,
    required CodingAgentHostSecretsStore secrets,
    HarnessTailcatTunnels? tailcatTunnels,
    CodingAgentConnectionFactory? factory,
  }) : // Injection parameter names intentionally omit the private-field
       // prefix (same convention as HarnessConnectionProvider).
       // ignore: prefer_initializing_formals
       _assistants = assistants,
       _secrets = secrets,
       _factory =
           factory ??
           CodingAgentConnectionFactory(
             secrets: secrets,
             tailcatTunnels: tailcatTunnels,
           ) {
    _assistants.addListener(_prune);
  }

  final AssistantProvider _assistants;
  final CodingAgentHostSecretsStore _secrets;
  final CodingAgentConnectionFactory _factory;

  /// The live connections, one per assistant id.
  final Map<String, PaseoConnection> _connections = <String, PaseoConnection>{};
  final Map<String, StreamSubscription<PaseoConnectionState>> _subs =
      <String, StreamSubscription<PaseoConnectionState>>{};

  /// The last verdict per assistant, keyed like the harness answers.
  final Map<String, HostPhase> _phases = <String, HostPhase>{};
  final Map<String, CodingAgentConnectionFailure?> _failures =
      <String, CodingAgentConnectionFailure?>{};

  /// The connection fingerprint each kept connection/answer was built
  /// against; an edit to the stored host (re-pair, transport change)
  /// invalidates it in [_prune].
  ///
  /// Deliberately covers only the facts the pairing page writes and the
  /// user can change: serverId, trust anchor, minimum mode, transports.
  /// `pinnedProtected`, `passwordRequired` and `lastSeenVersion` are this
  /// provider's own write-backs (see [proveAndStore]/[_recordSuccess]) —
  /// keying on them would self-invalidate on every successful probe.
  final Map<String, String> _builtFor = <String, String>{};
  final Map<String, int> _generations = <String, int>{};
  bool _disposed = false;

  HostPhase phaseOf(String assistantId) =>
      _phases[assistantId] ?? HostPhase.unknown;

  CodingAgentConnectionFailure? failureOf(String assistantId) =>
      _failures[assistantId];

  bool isConnected(String assistantId) =>
      phaseOf(assistantId) == HostPhase.connected;

  /// The live connection for [assistantId], or `null` when none is running.
  /// Surfaces that need RPCs (the workbench) use this; the list only needs
  /// [phaseOf].
  PaseoConnection? connectionFor(String assistantId) =>
      _connections[assistantId];

  /// Covers only pairing-owned facts (see [_builtFor]): serverId, trust
  /// anchor, minimum mode and the dialed transports. Provider write-backs
  /// (`pinnedProtected`, `passwordRequired`, `lastSeenVersion`) stay out so
  /// a successful proof never invalidates its own answer.
  static String _fingerprint(Assistant assistant) {
    final host = assistant.codingAgentHost;
    if (host == null) return 'unpaired';
    final transports = host.transports
        .map((t) => t.toJson().toString())
        .join(';');
    return 'host|${host.serverId}|${host.daemonPublicKeyB64 ?? ''}'
        '|${host.minimumSecurityMode ?? ''}|$transports';
  }

  /// Starts a proof for every paired host that has no answer yet. Called
  /// from list surfaces, so showing the page once is enough.
  void ensureChecked(Iterable<Assistant> assistants) {
    for (final assistant in assistants) {
      if (!assistant.isCodingAgentHost) continue;
      final host = assistant.codingAgentHost;
      if (host == null || !host.hasTransports) continue;
      if (phaseOf(assistant.id) != HostPhase.unknown) continue;
      unawaited(probeNow(assistant.id));
    }
  }

  /// Proves [assistantId]'s stored host again (also the settings page's
  /// on-open re-proof). Returns when the verdict is known; concurrent calls
  /// are serialized by generation, last one wins.
  Future<void> probeNow(String assistantId) async {
    final assistant = _assistants.getById(assistantId);
    if (assistant == null || !assistant.isCodingAgentHost) return;
    final host = assistant.codingAgentHost;
    if (host == null || !host.hasTransports) return;

    // A host we already hold a live connection for is proved by it.
    final live = _connections[assistantId];
    if (live != null && live.state == PaseoConnectionState.connected) {
      _setPhase(assistantId, HostPhase.connected, failure: null);
      return;
    }

    final generation = (_generations[assistantId] ?? 0) + 1;
    _generations[assistantId] = generation;
    _setPhase(assistantId, HostPhase.connecting, failure: null);

    final result = await _factory.probe(
      assistantId,
      host,
      expectedServerId: host.serverId.isEmpty ? null : host.serverId,
    );
    if (_disposed || _generations[assistantId] != generation) return;

    if (result.success) {
      await _recordSuccess(assistant, result);
      if (_disposed || _generations[assistantId] != generation) return;
      await _openLiveConnection(assistantId, generation);
      return;
    }
    _setPhase(
      assistantId,
      _phaseForFailure(result.failure),
      failure: result.failure,
    );
  }

  /// Stores the just-typed [password] for [assistantId] after proving it —
  /// the pairing page's confirm path. Returns the probe verdict; on success
  /// the host row is updated (pin, version, passwordRequired) and the
  /// password lands in the device-local store.
  Future<CodingAgentConnectionProbe> proveAndStore(
    Assistant assistant,
    CodingAgentHost candidate, {
    String? password,
  }) async {
    final result = await _factory.probe(
      assistant.id,
      candidate,
      expectedServerId: candidate.serverId.isEmpty ? null : candidate.serverId,
      passwordOverride: password,
    );
    if (!result.success) {
      _setPhase(
        assistant.id,
        _phaseForFailure(result.failure),
        failure: result.failure,
      );
      return result;
    }
    if (password != null && password.isNotEmpty) {
      await _secrets.storePassword(assistant.id, password);
    }
    final info = result.serverInfo;
    final needsPin = candidate.transports.any(
      (t) => t is RelayCodingAgentTransport,
    );
    final updated = assistant.copyWith(
      codingAgentHost: candidate.copyWith(
        serverId: info?.serverId ?? candidate.serverId,
        daemonPublicKeyB64: candidate.daemonPublicKeyB64,
        pinnedProtected: candidate.pinnedProtected || needsPin,
        passwordRequired:
            info?.passwordConfigured ?? candidate.passwordRequired,
        lastSeenVersion: info?.version,
      ),
    );
    await _assistants.updateAssistant(updated);
    _setPhase(assistant.id, HostPhase.connected, failure: null);
    return result;
  }

  /// Forgets one assistant's connection and verdict — e.g. its stored host
  /// is about to change (re-pair), so the old answer must not describe the
  /// new host. Device-local credentials are kept: only [forget] drops them.
  void reset(String assistantId) {
    _generations[assistantId] = (_generations[assistantId] ?? 0) + 1;
    final connection = _connections.remove(assistantId);
    final sub = _subs.remove(assistantId);
    _phases.remove(assistantId);
    _failures.remove(assistantId);
    _builtFor.remove(assistantId);
    unawaited(sub?.cancel() ?? Future<void>.value());
    if (connection != null) unawaited(connection.close());
    _notify();
  }

  /// Drops every trace of [assistantId] (the assistant is gone). Also drops
  /// the device-local password: a deleted host leaves nothing behind, and a
  /// recycle restore never revives it (D2).
  void forget(String assistantId) {
    reset(assistantId);
    _generations.remove(assistantId);
    unawaited(_secrets.forget(assistantId));
  }

  Future<void> _recordSuccess(
    Assistant assistant,
    CodingAgentConnectionProbe result,
  ) async {
    final info = result.serverInfo;
    final host = assistant.codingAgentHost;
    if (host == null || info == null) {
      _setPhase(assistant.id, HostPhase.connected, failure: null);
      return;
    }
    final needsPinFlip =
        !host.pinnedProtected &&
        host.transports.any((t) => t is RelayCodingAgentTransport);
    final passwordRequired = info.passwordConfigured ?? host.passwordRequired;
    if (!needsPinFlip &&
        host.lastSeenVersion == info.version &&
        host.passwordRequired == passwordRequired) {
      return;
    }
    final updated = assistant.copyWith(
      codingAgentHost: host.copyWith(
        pinnedProtected: host.pinnedProtected || needsPinFlip,
        passwordRequired: passwordRequired,
        lastSeenVersion: info.version,
        clearLastSeenVersion: info.version == null,
      ),
    );
    await _assistants.updateAssistant(updated);
  }

  /// Opens the kept-alive connection for [assistantId] after a successful
  /// probe. The probe socket is already closed; the live one reuses the
  /// same factory path so auth/transport resolution stays in one place.
  Future<void> _openLiveConnection(String assistantId, int generation) async {
    final assistant = _assistants.getById(assistantId);
    if (assistant == null) return;
    final host = assistant.codingAgentHost;
    if (host == null) return;
    final connection = await _factory.buildConnection(assistantId, host);
    if (connection == null) {
      // The probe proved the host; a failed live dial just means the dot
      // stays connected until the next proof — the connection layer will
      // retry on its own once a surface opens it. Record the fingerprint
      // anyway: the answer describes this stored host, and an edit to the
      // transports must invalidate it like any other answer.
      _builtFor[assistantId] = _fingerprint(assistant);
      _setPhase(assistantId, HostPhase.connected, failure: null);
      return;
    }
    if (_disposed || _generations[assistantId] != generation) {
      unawaited(connection.close());
      return;
    }
    final previous = _connections[assistantId];
    if (previous != null) {
      _subs.remove(assistantId)?.cancel();
      unawaited(previous.close());
    }
    _connections[assistantId] = connection;
    _builtFor[assistantId] = _fingerprint(assistant);
    final sub = connection.states.listen((state) {
      if (_disposed) return;
      switch (state) {
        case PaseoConnectionState.connected:
          _setPhase(assistantId, HostPhase.connected, failure: null);
        case PaseoConnectionState.needsUpgrade:
          _setPhase(
            assistantId,
            HostPhase.needsUpgrade,
            failure: CodingAgentConnectionFailure.needsUpgrade,
          );
        case PaseoConnectionState.rejected:
          final failure = _failureForRejection(connection.rejection);
          _setPhase(assistantId, _phaseForFailure(failure), failure: failure);
        case PaseoConnectionState.connecting:
        case PaseoConnectionState.reconnecting:
          if (phaseOf(assistantId) != HostPhase.connected) {
            _setPhase(assistantId, HostPhase.connecting, failure: null);
          }
        case PaseoConnectionState.disconnected:
          if (phaseOf(assistantId) == HostPhase.connected) {
            _setPhase(assistantId, HostPhase.failed, failure: null);
          }
      }
    });
    _subs[assistantId] = sub;
    connection.connect();
    _setPhase(assistantId, HostPhase.connecting, failure: null);
  }

  HostPhase _phaseForFailure(CodingAgentConnectionFailure? failure) =>
      switch (failure) {
        CodingAgentConnectionFailure.needsPassword ||
        CodingAgentConnectionFailure.incorrectPassword => HostPhase.needsAuth,
        CodingAgentConnectionFailure.needsUpgrade ||
        CodingAgentConnectionFailure.incompatibleProtocol =>
          HostPhase.needsUpgrade,
        _ => HostPhase.failed,
      };

  CodingAgentConnectionFailure _failureForRejection(HelloRejected? rejection) {
    return switch (rejection?.reason) {
      HelloRejectedReasons.passwordRequired =>
        CodingAgentConnectionFailure.needsPassword,
      HelloRejectedReasons.incorrectPassword =>
        CodingAgentConnectionFailure.incorrectPassword,
      HelloRejectedReasons.incompatibleProtocol =>
        CodingAgentConnectionFailure.incompatibleProtocol,
      _ => CodingAgentConnectionFailure.unknown,
    };
  }

  void _setPhase(
    String assistantId,
    HostPhase phase, {
    required CodingAgentConnectionFailure? failure,
  }) {
    final changed =
        _phases[assistantId] != phase || _failures[assistantId] != failure;
    _phases[assistantId] = phase;
    _failures[assistantId] = failure;
    if (changed) _notify();
  }

  void _prune() {
    final live = <String, Assistant>{
      for (final assistant in _assistants.assistants)
        if (assistant.isCodingAgentHost) assistant.id: assistant,
    };
    final stale =
        <String>{
          ..._connections.keys,
          ..._phases.keys,
          ..._builtFor.keys,
        }.where((id) {
          final assistant = live[id];
          if (assistant == null) return true;
          final built = _builtFor[id];
          return built != null && built != _fingerprint(assistant);
        }).toList();
    if (stale.isEmpty) return;
    for (final id in stale) {
      // A stale *answer* (deleted row or re-paired host) loses its
      // connection state only. The device-local password is dropped by
      // [forget] alone — an edit must not silently erase the credential
      // the user just typed for the new host.
      if (live.containsKey(id)) {
        _dropConnection(id);
      } else {
        forget(id);
      }
    }
  }

  /// Closes [assistantId]'s live connection and verdict without touching
  /// device-local credentials. Used when the row still exists but its
  /// stored host changed underneath the kept connection.
  void _dropConnection(String assistantId) {
    _generations[assistantId] = (_generations[assistantId] ?? 0) + 1;
    final connection = _connections.remove(assistantId);
    final sub = _subs.remove(assistantId);
    _phases.remove(assistantId);
    _failures.remove(assistantId);
    _builtFor.remove(assistantId);
    unawaited(sub?.cancel() ?? Future<void>.value());
    if (connection != null) unawaited(connection.close());
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _assistants.removeListener(_prune);
    for (final sub in _subs.values) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    for (final connection in _connections.values) {
      unawaited(connection.close());
    }
    _connections.clear();
    super.dispose();
  }
}
