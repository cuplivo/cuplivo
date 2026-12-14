import '../../../core/models/coding_agent_host.dart';
import '../../../core/models/harness_tailcat_endpoint.dart';
import '../../../core/services/paseo_client/transport/host_target.dart';

/// What the pairing field was read as, in stored-host terms.
///
/// The pairing page reads one field for two methods (扫码/粘贴链接 and 直连
/// 地址): both grammars already exist in the protocol layer's
/// [parseHostTarget], so this reader only maps its verdict onto stored
/// [CodingAgentTransport]s. A relay offer carries its daemon key; a direct
/// target carries a URL (and maybe a lifted-out password); a tailcat paste
/// carries address + port. SSH is refused here — it is a P6 desktop
/// transport, and silently accepting it would store a host we cannot dial.
sealed class CodingAgentPairingInput {
  const CodingAgentPairingInput();
}

/// A relay pairing (offer URL, `relay://` URI, or `#connect=` form).
final class RelayPairingInput extends CodingAgentPairingInput {
  const RelayPairingInput({
    required this.serverId,
    required this.daemonPublicKeyB64,
    required this.relayEndpoint,
    this.relayUseTls,
    this.minimumSecurityMode,
    this.password,
  });

  final String serverId;
  final String daemonPublicKeyB64;
  final String relayEndpoint;
  final bool? relayUseTls;
  final String? minimumSecurityMode;

  /// A password lifted out of the input (never stored in the payload).
  final String? password;

  CodingAgentHost toHostCandidate() => CodingAgentHost(
    serverId: serverId,
    daemonPublicKeyB64: daemonPublicKeyB64,
    transports: <CodingAgentTransport>[
      RelayCodingAgentTransport(endpoint: relayEndpoint, useTls: relayUseTls),
    ],
    minimumSecurityMode: minimumSecurityMode,
  );
}

/// A direct daemon address (host:port, tcp://, ws(s)://, or a local socket).
final class DirectPairingInput extends CodingAgentPairingInput {
  const DirectPairingInput({required this.url, this.socketPath, this.password});

  /// WebSocket URL to dial (direct), or the `ws+unix://`/`ws://localhost/ws`
  /// spelling when [socketPath] is set.
  final String url;
  final String? socketPath;
  final String? password;

  bool get isLocalSocket => socketPath != null;

  CodingAgentHost toHostCandidate() => CodingAgentHost(
    serverId: '',
    transports: <CodingAgentTransport>[
      if (isLocalSocket)
        LocalCodingAgentTransport(listen: 'unix://$socketPath')
      else
        DirectCodingAgentTransport(url: url),
    ],
  );
}

/// A tailcat address (bare or pasted with its `forward` command).
final class TailcatPairingInput extends CodingAgentPairingInput {
  const TailcatPairingInput({required this.address, required this.port});

  final String address;
  final int port;

  CodingAgentHost toHostCandidate() => CodingAgentHost(
    serverId: '',
    transports: <CodingAgentTransport>[
      TailcatCodingAgentTransport(address: address, port: port),
    ],
  );
}

/// Reads [raw] as a pairing input, or returns `null` when it is none of the
/// recognized forms. Never echoes the input in an error — the caller shows
/// a fixed "invalid" message, because the text may carry a password.
CodingAgentPairingInput? parseCodingAgentPairingInput(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;

  // Tailcat first: a pasted `tailcat forward … <address> <l>:<r>` command
  // would otherwise be fed to the URL grammar and fail there anyway, but a
  // bare address is unambiguous and this keeps the direct field honest.
  final tailcat = parseHarnessTailcatInput(text);
  if (tailcat != null) {
    return TailcatPairingInput(address: tailcat.address, port: tailcat.port);
  }

  final HostTarget target;
  try {
    target = parseHostTarget(text);
  } catch (_) {
    return null;
  }

  return switch (target) {
    SshHostTarget() => null,
    SocketHostTarget socket when socket.isRelay => _relayInput(socket),
    SocketHostTarget socket when socket.socketPath != null =>
      DirectPairingInput(
        url: socket.url,
        socketPath: socket.socketPath,
        password: socket.password,
      ),
    SocketHostTarget socket => DirectPairingInput(
      url: socket.url,
      password: socket.password,
    ),
  };
}

RelayPairingInput _relayInput(SocketHostTarget socket) {
  final offer = socket.offer!;
  return RelayPairingInput(
    serverId: offer.serverId,
    daemonPublicKeyB64: offer.daemonPublicKeyB64,
    relayEndpoint: offer.relayEndpoint,
    relayUseTls: offer.relayUseTls,
    minimumSecurityMode: offer.minimumSecurityMode,
    password: socket.password,
  );
}
