/// Endpoint / connection-URI helpers ported from
/// `ref/paseo/packages/protocol/src/daemon-endpoints.ts` and the offer
/// parsing of `connection-offer-wire.ts`.
///
/// Pure Dart (no Flutter import). Everything here treats the input as
/// hostile: failures throw [FormatException] with messages that never echo
/// credential-bearing input (a password may ride in a query string).

/// A connection offer: the pairing payload that routes a client to a daemon
/// through a relay (`ConnectionOfferV2`).
class ConnectionOffer {
  const ConnectionOffer({
    required this.serverId,
    required this.daemonPublicKeyB64,
    required this.relayEndpoint,
    this.relayUseTls,
    this.minimumSecurityMode,
  });

  /// Wire version; always 2 in the current protocol.
  static const int version = 2;

  final String serverId;
  final String daemonPublicKeyB64;
  final String relayEndpoint;

  /// Explicit TLS choice from the offer, when the offer carries one.
  final bool? relayUseTls;

  /// `"protected"` when the daemon requires protected endpoint security,
  /// else null.
  final String? minimumSecurityMode;

  bool get requiresProtected => minimumSecurityMode == 'protected';
}

/// Host/port split of an endpoint string (`host:port` or `[ipv6]:port`).
typedef HostPortParts = ({String host, int port, bool isIpv6});

/// A parsed `tcp://` connection URI.
typedef ConnectionUriParts = ({
  String host,
  int port,
  bool isIpv6,
  bool useTls,
  String? password,
});

/// A parsed `relay://` connection URI (or a `#connect=` wrapper around one).
typedef ParsedRelayUri = ({ConnectionOffer offer, String? password});

/// The hosted relay endpoint Paseo ships by default.
const String defaultRelayEndpoint = 'relay.paseo.sh:443';

/// Current relay protocol version, sent as the `v` query parameter.
const String currentRelayProtocolVersion = '2';

const int _minPort = 1;
const int _maxPort = 65535;

int _parsePort(String portStr, String context) {
  final port = int.tryParse(portStr);
  if (port == null || port < _minPort || port > _maxPort) {
    throw FormatException('$context: port must be between 1 and 65535');
  }
  return port;
}

/// Splits `host:port` / `[ipv6]:port`. Throws [FormatException] on garbage.
HostPortParts parseHostPort(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty) throw const FormatException('Host is required');

  if (trimmed.startsWith('[')) {
    final match = RegExp(r'^\[([^\]]+)\]:(\d{1,5})$').firstMatch(trimmed);
    if (match == null) {
      throw const FormatException('Invalid host:port (expected [::1]:6767)');
    }
    final host = match.group(1)!.trim();
    if (host.isEmpty) throw const FormatException('Host is required');
    return (
      host: host,
      port: _parsePort(match.group(2)!, 'Invalid host:port'),
      isIpv6: true,
    );
  }

  final match = RegExp(r'^(.+):(\d{1,5})$').firstMatch(trimmed);
  if (match == null) {
    throw const FormatException('Invalid host:port (expected localhost:6767)');
  }
  final host = match.group(1)!.trim();
  if (host.isEmpty) throw const FormatException('Host is required');
  return (
    host: host,
    port: _parsePort(match.group(2)!, 'Invalid host:port'),
    isIpv6: false,
  );
}

/// Canonical `host:port` form (IPv6 bracketed).
String normalizeHostPort(String input) {
  final parts = parseHostPort(input);
  return parts.isIpv6
      ? '[${parts.host}]:${parts.port}'
      : '${parts.host}:${parts.port}';
}

/// Parses a `tcp://host:port[?ssl=true&password=…]` connection URI.
ConnectionUriParts parseConnectionUri(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty)
    throw const FormatException('Connection URI is required');

  final Uri parsed;
  try {
    parsed = Uri.parse(trimmed);
  } on FormatException {
    throw const FormatException('Invalid connection URI');
  }

  if (parsed.scheme != 'tcp') {
    throw const FormatException('Connection URI protocol must be tcp:');
  }
  if (parsed.host.isEmpty) {
    throw const FormatException('Connection URI host is required');
  }
  if (!parsed.hasPort) {
    throw const FormatException('Connection URI port is required');
  }
  if (parsed.userInfo.isNotEmpty) {
    throw const FormatException('Connection URI userinfo is not supported');
  }

  final host = parsed.host;
  final isIpv6 = host.contains(':');
  final password = parsed.queryParameters['password'];
  return (
    host: host,
    port: _parsePort('${parsed.port}', 'Invalid connection URI'),
    isIpv6: isIpv6,
    useTls: parsed.queryParameters['ssl'] == 'true',
    password: (password == null || password.isEmpty) ? null : password,
  );
}

/// `wss://host:port/ws` / `ws://host:port/ws` for a daemon endpoint.
String buildDaemonWebSocketUrl(String endpoint, {required bool useTls}) {
  final parts = parseHostPort(endpoint);
  final protocol = useTls ? 'wss' : 'ws';
  final hostPart = parts.isIpv6 ? '[${parts.host}]' : parts.host;
  return '$protocol://$hostPart:${parts.port}/ws';
}

/// The relay WebSocket URL a client dials: `/ws` plus the routing query
/// (`serverId`, `role`, protocol `v`). Carries no Authorization header —
/// routing, not auth (auth is the password / Noise layer above it).
String buildRelayWebSocketUrl({
  required String endpoint,
  required bool useTls,
  required String serverId,
  required String role,
  String? connectionId,
}) {
  final parts = parseHostPort(endpoint);
  final protocol = useTls ? 'wss' : 'ws';
  final hostPart = parts.isIpv6 ? '[${parts.host}]' : parts.host;
  final query = <String, String>{
    'serverId': serverId,
    'role': role,
    'v': currentRelayProtocolVersion,
    if (connectionId != null) 'connectionId': connectionId,
  };
  return Uri(
    scheme: protocol,
    host: parts.host,
    port: parts.port,
    path: '/ws',
    queryParameters: query,
  ).toString();
}

/// Migration fallback for stored relay offers that predate an explicit
/// `useTls`: the default hosted relay speaks TLS on port 443.
bool shouldUseTlsForDefaultHostedRelay(String endpoint) {
  try {
    return parseHostPort(endpoint).port == 443;
  } on FormatException {
    return false;
  }
}

final RegExp _ipv4Loopback = RegExp(
  r'^127(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}$',
);

/// True when a daemon WebSocket URL never leaves this machine: a Unix socket
/// (`ws+unix:`) or a loopback host (localhost, *.localhost, ::1, 127.0.0.0/8).
bool isLocalWebSocketUrl(String url) {
  final Uri parsed;
  try {
    parsed = Uri.parse(url);
  } on FormatException {
    return false;
  }
  if (parsed.scheme == 'ws+unix') return true;
  final host = parsed.host.toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
  return host == 'localhost' ||
      host.endsWith('.localhost') ||
      host == '::1' ||
      _ipv4Loopback.hasMatch(host);
}

/// `127.0.0.1:port` / `[::1]:port` / `0.0.0.0:port` / `[::]:port` spellings of
/// "this machine" collapse to `localhost:port`; anything else is returned
/// unchanged.
String normalizeLoopbackToLocalhost(String endpoint) {
  final parts = parseHostPort(endpoint);
  if (parts.host == '127.0.0.1' ||
      (!parts.isIpv6 && parts.host == '0.0.0.0') ||
      (parts.isIpv6 && (parts.host == '::1' || parts.host == '::'))) {
    return 'localhost:${parts.port}';
  }
  return endpoint;
}

/// Extracts the `host:port` endpoint from a daemon WebSocket URL. The path
/// must be `/ws` (trailing slashes tolerated); the port defaults to 80/443.
String extractHostPortFromWebSocketUrl(String wsUrl) {
  final parsed = Uri.parse(wsUrl);
  if (parsed.scheme != 'ws' && parsed.scheme != 'wss') {
    throw const FormatException('Invalid WebSocket URL protocol');
  }
  if (parsed.path.replaceAll(RegExp(r'/+$'), '') != '/ws') {
    throw const FormatException('Invalid WebSocket URL (expected /ws path)');
  }
  if (parsed.host.isEmpty) {
    throw const FormatException('Invalid WebSocket URL (missing hostname)');
  }
  final port = parsed.hasPort
      ? parsed.port
      : (parsed.scheme == 'wss' ? 443 : 80);
  if (port < _minPort || port > _maxPort) {
    throw const FormatException('Invalid WebSocket URL (invalid port)');
  }
  return parsed.host.contains(':')
      ? '[${parsed.host}]:$port'
      : '${parsed.host}:$port';
}

/// True for a relay client URL (role=client with a serverId). Such a URL
/// must never be treated as a direct daemon endpoint.
bool isRelayClientWebSocketUrl(String url) {
  try {
    final parsed = Uri.parse(url);
    return parsed.queryParameters['role'] == 'client' &&
        parsed.queryParameters.containsKey('serverId');
  } on FormatException {
    return false;
  }
}

/// Parses a relay connection URI:
/// `relay://endpoint/serverId?key=…&ssl=true&security=protected&password=…`,
/// optionally wrapped as `<anything>#connect=<url-encoded relay URI>`.
ParsedRelayUri parseRelayConnectionUri(String input) {
  final trimmed = input.trim();
  final connectIndex = trimmed.indexOf('#connect=');
  final String uriText;
  if (connectIndex >= 0) {
    try {
      uriText = Uri.decodeComponent(
        trimmed.substring(connectIndex + '#connect='.length),
      );
    } on FormatException {
      throw const FormatException('Invalid relay connection URI');
    }
  } else {
    uriText = trimmed;
  }

  final Uri url;
  try {
    url = Uri.parse(uriText);
  } on FormatException {
    throw const FormatException('Invalid relay connection URI');
  }

  if (url.scheme != 'relay' ||
      url.host.isEmpty ||
      !url.hasPort ||
      url.userInfo.isNotEmpty) {
    throw const FormatException('Invalid relay connection URI');
  }

  final serverId = _decodePathSegment(url.path);
  final key = url.queryParameters['key'];
  if (serverId.isEmpty ||
      key == null ||
      key.isEmpty ||
      serverId.contains('/')) {
    throw const FormatException(
      'Relay connection URI requires a server id and key',
    );
  }

  final endpoint = normalizeHostPort(
    url.host.contains(':')
        ? '[${url.host}]:${url.port}'
        : '${url.host}:${url.port}',
  );
  final password = url.queryParameters['password'];
  final security = url.queryParameters['security'];
  if (security != null && security != 'protected') {
    throw const FormatException(
      'Relay connection URI has an unsupported security mode',
    );
  }

  return (
    offer: ConnectionOffer(
      serverId: serverId,
      daemonPublicKeyB64: key,
      relayEndpoint: endpoint,
      relayUseTls: url.queryParameters['ssl'] == 'true',
      minimumSecurityMode: security == 'protected' ? 'protected' : null,
    ),
    password: (password == null || password.isEmpty) ? null : password,
  );
}

/// Serializes a relay connection URI (inverse of [parseRelayConnectionUri]).
String serializeRelayConnectionUri({
  required ConnectionOffer offer,
  String? password,
}) {
  final parts = parseHostPort(offer.relayEndpoint);
  final query = <String, String>{'key': offer.daemonPublicKeyB64};
  if (offer.relayUseTls == true) query['ssl'] = 'true';
  if (offer.minimumSecurityMode != null)
    query['security'] = offer.minimumSecurityMode!;
  if (password != null) query['password'] = password;
  return Uri(
    scheme: 'relay',
    host: parts.host,
    port: parts.port,
    path: '/${Uri.encodeComponent(offer.serverId)}',
    queryParameters: query,
  ).toString();
}

String _decodePathSegment(String path) {
  final segment = path.startsWith('/') ? path.substring(1) : path;
  try {
    return Uri.decodeComponent(segment);
  } on FormatException {
    return segment;
  }
}
