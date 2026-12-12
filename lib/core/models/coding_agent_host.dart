/// Stored shape of a coding-agent host (plan §3.5, ADR-0023 §6 D2).
///
/// One coding-agent host is one `AssistantKind.codingAgentHost` assistant;
/// its connection facts travel inside the assistant payload as this value
/// object. Everything here is addressing or a trust anchor — the daemon
/// password deliberately never appears: it is a device-local credential
/// (see `CodingAgentHostSecretsStore`), and the payload carries only the
/// [passwordRequired] flag so a fresh device knows to prompt for it.
///
/// Tolerances mirror the harness fields in `assistant.dart`: unknown
/// transport kinds are dropped, blank strings normalize away, and a payload
/// that fails to parse yields `null` rather than throwing — an old reader
/// (Kelivo) that meets a `codingAgentHost` row degrades it to a local
/// assistant and ignores this object entirely (p0-kelivo-disposition.md).

library;

/// How a coding-agent host assistant reaches its daemon.
///
/// Mirrors the plan §3.5 transport list; a stored host keeps the transports
/// it was paired with, in pairing order, and dials them in that order.
enum CodingAgentTransportKind { relay, direct, tailcat, local }

/// One way to reach one daemon. Sealed so client code switches exhaustively;
/// a new transport kind is a compile error everywhere it must be handled.
sealed class CodingAgentTransport {
  const CodingAgentTransport();

  CodingAgentTransportKind get kind;

  /// Wire form inside `Assistant.toJson()['codingAgentHost']`.
  Map<String, dynamic> toJson();

  /// Tolerant read: unknown kinds and malformed entries return `null`
  /// (the caller drops them), never throw.
  static CodingAgentTransport? tryFromJson(Object? value) {
    if (value is! Map) return null;
    final map = Map<String, dynamic>.from(value);
    return switch (map['kind']) {
      'relay' => RelayCodingAgentTransport.tryFromJson(map),
      'direct' => DirectCodingAgentTransport.tryFromJson(map),
      'tailcat' => TailcatCodingAgentTransport.tryFromJson(map),
      'local' => LocalCodingAgentTransport.tryFromJson(map),
      _ => null,
    };
  }
}

/// Relay: dials the hosted/self-hosted relay socket and wraps it in the
/// Noise-protected channel ([daemonPublicKeyB64] on the host anchors it).
final class RelayCodingAgentTransport extends CodingAgentTransport {
  const RelayCodingAgentTransport({required this.endpoint, this.useTls});

  /// `host:port` (IPv6 bracketed) of the relay socket.
  final String endpoint;

  /// TLS choice carried by the pairing offer; `null` defers to the
  /// port-443 default rule in the protocol layer.
  final bool? useTls;

  @override
  CodingAgentTransportKind get kind => CodingAgentTransportKind.relay;

  static RelayCodingAgentTransport? tryFromJson(Map<String, dynamic> map) {
    final endpoint = _nonEmpty(map['endpoint']);
    if (endpoint == null) return null;
    final useTls = map['useTls'];
    return RelayCodingAgentTransport(
      endpoint: endpoint,
      useTls: useTls is bool ? useTls : null,
    );
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': 'relay',
    'endpoint': endpoint,
    if (useTls != null) 'useTls': useTls,
  };

  @override
  bool operator ==(Object other) =>
      other is RelayCodingAgentTransport &&
      other.endpoint == endpoint &&
      other.useTls == useTls;

  @override
  int get hashCode => Object.hash('relay', endpoint, useTls);
}

/// Direct: dials a daemon `ws(s)://` URL (LAN / Tailscale / VPN).
final class DirectCodingAgentTransport extends CodingAgentTransport {
  const DirectCodingAgentTransport({required this.url});

  /// Full daemon WebSocket URL (`ws://host:port/ws`).
  final String url;

  @override
  CodingAgentTransportKind get kind => CodingAgentTransportKind.direct;

  static DirectCodingAgentTransport? tryFromJson(Map<String, dynamic> map) {
    final url = _nonEmpty(map['url']);
    return url == null ? null : DirectCodingAgentTransport(url: url);
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': 'direct',
    'url': url,
  };

  @override
  bool operator ==(Object other) =>
      other is DirectCodingAgentTransport && other.url == url;

  @override
  int get hashCode => Object.hash('direct', url);
}

/// Tailcat: reaches the daemon through a tailcat tunnel to [address] on
/// [port]. The address is a capability like the harness tailcat address:
/// stored in the payload (it travels), never rendered back into a field.
final class TailcatCodingAgentTransport extends CodingAgentTransport {
  const TailcatCodingAgentTransport({
    required this.address,
    this.port = kCodingAgentDefaultDaemonPort,
  });

  final String address;
  final int port;

  @override
  CodingAgentTransportKind get kind => CodingAgentTransportKind.tailcat;

  static TailcatCodingAgentTransport? tryFromJson(Map<String, dynamic> map) {
    final address = _nonEmpty(map['address']);
    if (address == null) return null;
    return TailcatCodingAgentTransport(
      address: address,
      port: _validPort(map['port']),
    );
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': 'tailcat',
    'address': address,
    'port': port,
  };

  @override
  bool operator ==(Object other) =>
      other is TailcatCodingAgentTransport &&
      other.address == address &&
      other.port == port;

  @override
  int get hashCode => Object.hash('tailcat', address, port);
}

/// Local: the daemon on this machine (desktop only, plan D3).
///
/// The stored fields are facts about the *last* local detection (the listen
/// target recorded in `$PASEO_HOME/paseo.pid` and the pid file itself), so a
/// saved host can be re-detected on launch; the local credential is read
/// fresh from disk at connect time and never stored here.
final class LocalCodingAgentTransport extends CodingAgentTransport {
  const LocalCodingAgentTransport({this.listen, this.paseoHome});

  /// The `listen` target from `paseo.pid` (`host:port`, or
  /// `unix://`/`pipe://` for socket listeners), when last detected.
  final String? listen;

  /// The PASEO_HOME the daemon was detected under, when customized.
  final String? paseoHome;

  @override
  CodingAgentTransportKind get kind => CodingAgentTransportKind.local;

  static LocalCodingAgentTransport? tryFromJson(Map<String, dynamic> map) =>
      LocalCodingAgentTransport(
        listen: _nonEmpty(map['listen']),
        paseoHome: _nonEmpty(map['paseoHome']),
      );

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'kind': 'local',
    if (listen != null) 'listen': listen,
    if (paseoHome != null) 'paseoHome': paseoHome,
  };

  @override
  bool operator ==(Object other) =>
      other is LocalCodingAgentTransport &&
      other.listen == listen &&
      other.paseoHome == paseoHome;

  @override
  int get hashCode => Object.hash('local', listen, paseoHome);
}

/// The daemon's default port, for forms that only name a host.
const int kCodingAgentDefaultDaemonPort = 6767;

/// The stored connection facts of one coding-agent host assistant.
class CodingAgentHost {
  const CodingAgentHost({
    required this.serverId,
    required this.transports,
    this.daemonPublicKeyB64,
    this.minimumSecurityMode,
    this.pinnedProtected = false,
    this.passwordRequired = false,
    this.lastSeenVersion,
  });

  /// Stable daemon identity (`serverId`, scoped to its PASEO_HOME).
  final String serverId;

  /// How to reach this daemon, in dial order; at least one once paired.
  /// An unprompted shell (before pairing) has an empty list.
  final List<CodingAgentTransport> transports;

  /// The daemon static key (base64), the relay trust anchor. `null` for
  /// hosts paired without a relay; never a credential — the matching
  /// private key never leaves the daemon.
  final String? daemonPublicKeyB64;

  /// `"protected"` when the pairing requires the protected relay mode.
  final String? minimumSecurityMode;

  /// True once a protected relay handshake has completed for this host:
  /// the pin is permanent (ADR-0023 §5), a legacy ready after this point
  /// fails closed even if [minimumSecurityMode] was never set.
  final bool pinnedProtected;

  /// Whether the daemon is known to require a password. The password
  /// itself lives only in the device-local secrets store (D2).
  final bool passwordRequired;

  /// Daemon version last seen in `server_info`; display only.
  final String? lastSeenVersion;

  bool get hasTransports => transports.isNotEmpty;

  bool get requiresProtected =>
      minimumSecurityMode == 'protected' || pinnedProtected;

  CodingAgentHost copyWith({
    String? serverId,
    List<CodingAgentTransport>? transports,
    String? daemonPublicKeyB64,
    bool clearDaemonPublicKeyB64 = false,
    String? minimumSecurityMode,
    bool clearMinimumSecurityMode = false,
    bool? pinnedProtected,
    bool? passwordRequired,
    String? lastSeenVersion,
    bool clearLastSeenVersion = false,
  }) => CodingAgentHost(
    serverId: serverId ?? this.serverId,
    transports: transports ?? this.transports,
    daemonPublicKeyB64: clearDaemonPublicKeyB64
        ? null
        : (daemonPublicKeyB64 ?? this.daemonPublicKeyB64),
    minimumSecurityMode: clearMinimumSecurityMode
        ? null
        : (minimumSecurityMode ?? this.minimumSecurityMode),
    pinnedProtected: pinnedProtected ?? this.pinnedProtected,
    passwordRequired: passwordRequired ?? this.passwordRequired,
    lastSeenVersion: clearLastSeenVersion
        ? null
        : (lastSeenVersion ?? this.lastSeenVersion),
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'serverId': serverId,
    if (daemonPublicKeyB64 != null) 'daemonPublicKeyB64': daemonPublicKeyB64,
    'transports': <Map<String, dynamic>>[
      for (final transport in transports) transport.toJson(),
    ],
    if (minimumSecurityMode != null) 'minimumSecurityMode': minimumSecurityMode,
    if (pinnedProtected) 'pinnedProtected': true,
    if (passwordRequired) 'passwordRequired': true,
    if (lastSeenVersion != null) 'lastSeenVersion': lastSeenVersion,
  };

  /// Tolerant read: a missing/blank `serverId` or a non-map payload yields
  /// `null`; unknown transport entries are dropped, never fatal. Never
  /// throws — a half-written payload degrades to "not paired yet".
  static CodingAgentHost? tryFromJson(Object? value) {
    if (value is! Map) return null;
    final map = Map<String, dynamic>.from(value);
    final serverId = _nonEmpty(map['serverId']);
    if (serverId == null) return null;
    final rawTransports = map['transports'];
    final transports = <CodingAgentTransport>[
      if (rawTransports is List)
        for (final entry in rawTransports)
          if (CodingAgentTransport.tryFromJson(entry) case final t?) t,
    ];
    final minimumSecurityMode = map['minimumSecurityMode'];
    return CodingAgentHost(
      serverId: serverId,
      transports: List.unmodifiable(transports),
      daemonPublicKeyB64: _nonEmpty(map['daemonPublicKeyB64']),
      minimumSecurityMode: minimumSecurityMode is String
          ? minimumSecurityMode
          : null,
      pinnedProtected: map['pinnedProtected'] == true,
      passwordRequired: map['passwordRequired'] == true,
      lastSeenVersion: _nonEmpty(map['lastSeenVersion']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CodingAgentHost &&
      other.serverId == serverId &&
      other.daemonPublicKeyB64 == daemonPublicKeyB64 &&
      _transportsEqual(other.transports, transports) &&
      other.minimumSecurityMode == minimumSecurityMode &&
      other.pinnedProtected == pinnedProtected &&
      other.passwordRequired == passwordRequired &&
      other.lastSeenVersion == lastSeenVersion;

  @override
  int get hashCode => Object.hash(
    serverId,
    daemonPublicKeyB64,
    Object.hashAll(transports),
    minimumSecurityMode,
    pinnedProtected,
    passwordRequired,
    lastSeenVersion,
  );

  static bool _transportsEqual(
    List<CodingAgentTransport> a,
    List<CodingAgentTransport> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  String toString() =>
      'CodingAgentHost(serverId: $serverId, '
      'transports: ${transports.length}, '
      'pinnedProtected: $pinnedProtected, '
      'passwordRequired: $passwordRequired)';
}

String? _nonEmpty(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

int _validPort(Object? value) {
  final port = value is num ? value.toInt() : null;
  if (port == null || port < 1 || port > 65535) {
    return kCodingAgentDefaultDaemonPort;
  }
  return port;
}
