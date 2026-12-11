/// `server_info` parsing (pure Dart).
///
/// Wire reference: `ServerInfoStatusPayloadSchema`
/// (`ref/paseo/packages/protocol/src/messages.ts:4346`), delivered inside a
/// `{type:"status", payload:{...}}` session message. Arrival of a valid
/// payload is the handshake-success signal (p1-protocol-notes §2).
///
/// This module only *parses*; the required-feature gate itself lives in
/// `../server_requirements.dart`.

/// A parsed `server_info` status payload.
class PaseoServerInfo {
  const PaseoServerInfo({
    required this.serverId,
    this.hostname,
    this.version,
    this.machineKind,
    this.protocolVersion,
    this.passwordConfigured,
    this.passwordManagedByEnv,
    this.localCredentialAuth,
    this.features = const <String, dynamic>{},
  });

  /// Non-empty daemon identity (`serverId`, required by the schema).
  final String serverId;

  final String? hostname;
  final String? version;

  /// Best-effort machine kind (`laptop`, `mini`, `cloud`, ...); free-form
  /// so unknown future kinds stay parseable.
  final String? machineKind;

  final int? protocolVersion;
  final bool? passwordConfigured;
  final bool? passwordManagedByEnv;
  final bool? localCredentialAuth;

  /// The `features` boolean map (plus `frameCodecs: string[]`). A missing
  /// `features` object parses to an empty map, which the requirements gate
  /// treats as "nothing advertised".
  final Map<String, dynamic> features;

  /// Parses a status [payload], or returns null when it is not a valid
  /// `server_info` (wrong `status`, missing/empty `serverId`).
  static PaseoServerInfo? tryParseStatusPayload(Map<String, dynamic> payload) {
    if (payload['status'] != 'server_info') return null;
    final serverId = payload['serverId'];
    if (serverId is! String || serverId.trim().isEmpty) return null;

    final featuresRaw = payload['features'];
    final protocolVersionRaw = payload['protocolVersion'];

    return PaseoServerInfo(
      serverId: serverId,
      hostname: _asString(payload['hostname']),
      version: _asString(payload['version']),
      machineKind: _asString(payload['machineKind']),
      protocolVersion: protocolVersionRaw is int ? protocolVersionRaw : null,
      passwordConfigured: _asBool(payload['passwordConfigured']),
      passwordManagedByEnv: _asBool(payload['passwordManagedByEnv']),
      localCredentialAuth: _asBool(payload['localCredentialAuth']),
      features: featuresRaw is Map
          ? Map<String, dynamic>.from(featuresRaw)
          : const <String, dynamic>{},
    );
  }

  /// Extracts the `server_info` payload from a decoded session message, or
  /// returns null when [message] is not a `status`/`server_info` frame.
  static PaseoServerInfo? tryParseMessage(Map<String, dynamic> message) {
    if (message['type'] != 'status') return null;
    final payload = message['payload'];
    if (payload is! Map) return null;
    return tryParseStatusPayload(Map<String, dynamic>.from(payload));
  }

  static String? _asString(Object? value) => value is String ? value : null;

  static bool? _asBool(Object? value) => value is bool ? value : null;

  @override
  String toString() =>
      'PaseoServerInfo(serverId: $serverId, version: $version, '
      'protocolVersion: $protocolVersion, features: ${features.length} keys)';
}

library;
