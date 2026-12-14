import 'dart:convert';

import 'daemon_endpoints.dart';

/// The SSH leg of a host target (`ssh://[user@]host[:port][?daemonPort=…&password=…]`).
/// Dialing is a desktop concern (a later phase); parsing and validation live
/// here so the saved-host grammar is one shared definition.
class SshTransportTarget {
  const SshTransportTarget({
    required this.host,
    required this.daemonPort,
    this.sshPort,
  });

  /// `user@host` when a username was given, else the bare host.
  final String host;
  final int? sshPort;
  final int daemonPort;

  static const int defaultDaemonPort = 6767;
}

/// A normalized host connection string. Ported from
/// `ref/paseo/packages/protocol/src/host-target.ts`.
///
/// [description] is the only human-facing rendering and **never echoes
/// credentials**: it is built from the origin/endpoint only, so it is safe to
/// log and to show in discovery lists. The daemon [password], when present,
/// travels separately (auth header / hello), never inside [description].

/// Sealed so `switch`es over a target are exhaustive.
sealed class HostTarget {
  const HostTarget();

  /// Credential-free rendering for display.
  String get description;

  /// Daemon password extracted from the input, if any.
  String? get password;
}

/// An SSH-tunneled target. Not dialable yet (desktop phase).
class SshHostTarget extends HostTarget {
  const SshHostTarget({required this.ssh, this.daemonPassword});

  final SshTransportTarget ssh;
  final String? daemonPassword;

  @override
  String get description =>
      'ssh://${ssh.host}${ssh.sshPort == null ? '' : ':${ssh.sshPort}'} (daemon port ${ssh.daemonPort})';

  @override
  String? get password => daemonPassword;
}

/// A socket target: dial [url] directly, via a Unix socket / named pipe
/// ([socketPath]), or through a relay ([offer] set).
class SocketHostTarget extends HostTarget {
  const SocketHostTarget({
    required this.url,
    required this.description,
    this.socketPath,
    this.daemonPassword,
    this.offer,
  });

  /// WebSocket URL to dial. For a Unix socket this is the `ws+unix://…:/ws`
  /// spelling; for a pipe it is `ws://localhost/ws` (the pipe path in
  /// [socketPath] is what the transport actually connects to).
  final String url;

  /// Filesystem path for unix/pipe targets; null for TCP/WS/relay targets.
  final String? socketPath;

  final String? daemonPassword;

  /// Relay offer when this target reaches the daemon through a relay.
  final ConnectionOffer? offer;

  @override
  final String description;

  @override
  String? get password => daemonPassword;

  /// True when this target is a relay connection.
  bool get isRelay => offer != null;

  /// True when the connection's bytes never leave this machine. An SSH target
  /// dials a loopback tunnel and a relay forwards elsewhere, so neither is
  /// local.
  bool get isLocal => !isRelay && isLocalWebSocketUrl(url);
}

/// True when [target]'s bytes never leave this machine (socket targets
/// only; SSH and relay targets are not local).
bool isLocalHostTarget(HostTarget target) =>
    target is SocketHostTarget && target.isLocal;

/// The listen address a daemon on this machine records (`host:port`,
/// `unix://…`, `pipe://…`) when it serves this target, or null for targets
/// that reach the daemon through SSH or a relay.
String? localListenOfHostTarget(HostTarget target) {
  if (target is! SocketHostTarget || target.offer != null) return null;
  final socketPath = target.socketPath;
  if (socketPath != null) {
    return '${target.url.startsWith('ws+unix:') ? 'unix' : 'pipe'}://$socketPath';
  }
  final url = Uri.parse(target.url);
  final port = url.hasPort ? url.port : (url.scheme == 'wss' ? 443 : 80);
  final hostPart = url.host.contains(':') ? '[${url.host}]' : url.host;
  return '$hostPart:$port';
}

/// Parses any saved-host / CLI connection string into a [HostTarget].
///
/// Grammar (first match wins):
/// - `ssh://…` → SSH target
/// - `relay://…`, anything containing `#connect=`, or a pairing URL with
///   `#offer=` → relay target carrying a [ConnectionOffer]
/// - `unix://…`, `pipe://…`, `/path`, `~/…`, `\\.\pipe\…` → socket-path target
/// - `tcp://host:port[?ssl=true&password=…]` → daemon WebSocket URL
/// - `ws(s)://…` → used as-is (bare `/` path becomes `/ws`; `password` query
///   is lifted out and never appears in the URL or description)
/// - bare `host:port` / `[ipv6]:port`, or a bare port number
///   (`6767` → `127.0.0.1:6767`)
///
/// Throws [InvalidHostTargetError] on anything else. The error message is a
/// fixed string — it never echoes the (possibly credential-bearing) input.
HostTarget parseHostTarget(String input) {
  try {
    return _parse(input.trim());
  } on InvalidHostTargetError {
    rethrow;
  } catch (_) {
    throw const InvalidHostTargetError();
  }
}

/// The one error [parseHostTarget] throws. Its message is deliberately
/// generic: echoing the input could leak a password pasted into it.
class InvalidHostTargetError extends FormatException {
  const InvalidHostTargetError()
    : super(
        'Invalid host connection. Use host:port, ws(s)://, tcp://, unix://, pipe://, ssh:// or a pairing URL.',
      );
}

HostTarget _parse(String input) {
  if (input.isEmpty) throw const FormatException('empty');

  if (input.startsWith('ssh://')) return _sshTarget(input);

  if (input.startsWith('relay://') || input.contains('#connect=')) {
    final relay = parseRelayConnectionUri(input);
    return _relayTarget(relay.offer, relay.password);
  }
  final offer = _parseOfferFromUrl(input);
  if (offer != null) return _relayTarget(offer);

  if (input.startsWith('unix://') ||
      input.startsWith('pipe://') ||
      input.startsWith('/') ||
      input.startsWith('~') ||
      input.startsWith(r'\\.\pipe\')) {
    final socketPath = input.replaceFirst(RegExp(r'^(unix|pipe)://'), '');
    if (socketPath.isEmpty || socketPath == '~') {
      throw const FormatException('empty socket');
    }
    final pipe = input.startsWith('pipe://') || input.startsWith(r'\\.\pipe\');
    return SocketHostTarget(
      socketPath: socketPath,
      url: pipe ? 'ws://localhost/ws' : 'ws+unix://$socketPath:/ws',
      description: '${pipe ? 'pipe' : 'unix'}://$socketPath',
    );
  }

  if (input.startsWith('tcp://')) return _tcpTarget(input);
  if (RegExp(r'^wss?://').hasMatch(input)) return _websocketTarget(input);

  final endpoint = _validatedEndpoint(
    RegExp(r'^\d+$').hasMatch(input) ? '127.0.0.1:$input' : input,
  );
  return SocketHostTarget(
    url: buildDaemonWebSocketUrl(endpoint, useTls: false),
    description: 'tcp://$endpoint',
  );
}

SocketHostTarget _relayTarget(ConnectionOffer offer, [String? password]) {
  final endpoint = _validatedEndpoint(offer.relayEndpoint);
  return SocketHostTarget(
    url: buildRelayWebSocketUrl(
      endpoint: endpoint,
      serverId: offer.serverId,
      role: 'client',
      useTls: offer.relayUseTls ?? shouldUseTlsForDefaultHostedRelay(endpoint),
    ),
    offer: offer,
    daemonPassword: password,
    description: 'relay://$endpoint/${Uri.encodeComponent(offer.serverId)}',
  );
}

SocketHostTarget _tcpTarget(String input) {
  final uri = Uri.parse(input);
  if (uri.path.isNotEmpty && uri.path != '/') {
    throw const FormatException('Unexpected TCP path');
  }
  if (uri.hasFragment) throw const FormatException('Unexpected TCP fragment');
  final parts = parseConnectionUri(input);
  final endpoint = _validatedEndpoint(
    '${parts.isIpv6 ? '[${parts.host}]' : parts.host}:${parts.port}',
  );
  return SocketHostTarget(
    url: buildDaemonWebSocketUrl(endpoint, useTls: parts.useTls),
    daemonPassword: parts.password,
    description: 'tcp://$endpoint',
  );
}

SocketHostTarget _websocketTarget(String input) {
  final url = Uri.parse(input);
  if (url.host.isEmpty || url.userInfo.isNotEmpty || url.hasFragment) {
    throw const FormatException('invalid url');
  }
  final password = url.queryParameters['password'];
  // Unknown query parameters may themselves contain credentials; discovery
  // shows only the origin, and the password (lifted out below) rides auth.
  final query = Map<String, String>.from(url.queryParameters)
    ..remove('password');
  // Fresh construction (not replace): Uri.replace(query: '') still marks
  // hasQuery and renders a trailing '?', and queryParameters:{} does too.
  // The constructor omits '?' for an empty query map.
  final cleaned = Uri(
    scheme: url.scheme,
    host: url.host,
    port: url.hasPort ? url.port : null,
    path: url.path == '/' || url.path.isEmpty ? '/ws' : url.path,
    queryParameters: query.isEmpty ? null : query,
  );
  return SocketHostTarget(
    url: cleaned.toString(),
    daemonPassword: (password == null || password.isEmpty) ? null : password,
    description: _websocketOriginOf(url),
  );
}

SshHostTarget _sshTarget(String input) {
  final uri = Uri.parse(input);
  if (uri.queryParametersAll['password']?.length != null &&
      uri.queryParametersAll['password']!.length > 1) {
    throw const FormatException('Duplicate daemon password');
  }
  final password = uri.queryParameters['password'];
  final query = Map<String, String>.from(uri.queryParameters)
    ..remove('password');
  final ssh = _parseSshTransportUri(
    // NOTE: Uri.replace(queryParameters: null) keeps the old query, so the
    // password-stripped URI is rebuilt from parts instead.
    Uri(
      scheme: uri.scheme,
      userInfo: uri.userInfo,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
      queryParameters: query.isEmpty ? null : query,
    ).toString(),
  );
  return SshHostTarget(
    ssh: ssh,
    daemonPassword: (password == null || password.isEmpty) ? null : password,
  );
}

SshTransportTarget _parseSshTransportUri(String value) {
  final url = Uri.parse(value);
  if (url.scheme != 'ssh' ||
      url.userInfo.contains(':') ||
      (url.path.isNotEmpty && url.path != '/')) {
    throw const FormatException('Invalid SSH host URI');
  }
  for (final key in url.queryParameters.keys) {
    if (key != 'daemonPort') {
      throw FormatException('Unsupported SSH host option: $key');
    }
  }
  final daemonPorts = url.queryParametersAll['daemonPort'] ?? const <String>[];
  if (daemonPorts.length > 1) {
    throw const FormatException('daemonPort may only be specified once');
  }

  final hostname = _validateSshHost(url.host);
  final username = url.userInfo.isEmpty
      ? ''
      : Uri.decodeComponent(url.userInfo);
  final host = _validateSshHost(
    username.isEmpty ? hostname : '$username@$hostname',
  );
  return SshTransportTarget(
    host: host,
    sshPort: url.hasPort ? _validatePort(url.port, 'SSH port') : null,
    daemonPort: daemonPorts.isEmpty
        ? SshTransportTarget.defaultDaemonPort
        : _validatePort(int.parse(daemonPorts.first), 'Daemon port'),
  );
}

String _validateSshHost(String host) {
  final normalized = host.trim();
  if (normalized.isEmpty) throw const FormatException('SSH host is required');
  if (RegExp(r'\s').hasMatch(normalized) || normalized.startsWith('-')) {
    throw const FormatException('SSH host is invalid');
  }
  return normalized;
}

int _validatePort(int port, String label) {
  if (port < 1 || port > 65535) {
    throw FormatException('$label must be between 1 and 65535');
  }
  return port;
}

/// A bare endpoint has exactly one authority; URL syntax must use an
/// explicit supported scheme. The regex admits an optional authority and a
/// 1–5 digit port; [Uri.parse] then validates IPv6 literals and rejects
/// invalid authority/port encodings.
String _validatedEndpoint(String input) {
  if (!RegExp(
    r'^(?:[a-zA-Z0-9_][a-zA-Z0-9_.-]*|\[[0-9a-fA-F:.]+\]):[0-9]{1,5}$',
  ).hasMatch(input)) {
    throw const FormatException('Invalid endpoint');
  }
  // URL parsing validates IPv6 literals and rejects invalid authority/port encodings.
  final url = Uri.parse('http://$input');
  if (url.host.isEmpty || !url.hasPort) {
    throw const FormatException('Missing endpoint host');
  }
  // A port above 65535 still matches the regex (up to 99999); reject it here
  // through the same path normalizeHostPort uses.
  return normalizeHostPort(input);
}

/// Parses a pairing-offer URL of the form `https://app.paseo.sh/#offer=<base64url>`.
/// Returns null when there is no `#offer=` fragment; throws when the fragment
/// exists but the payload is malformed or fails validation.
ConnectionOffer? _parseOfferFromUrl(String input) {
  const prefix = '#offer=';
  final index = input.indexOf(prefix);
  if (index == -1) return null;
  final encoded = input.substring(index + prefix.length).trim();
  if (encoded.isEmpty) return null;
  return _parseConnectionOffer(_decodeBase64UrlJson(encoded));
}

Object? _decodeBase64UrlJson(String encoded) {
  var normalized = encoded.replaceAll('-', '+').replaceAll('_', '/');
  final remainder = normalized.length % 4;
  if (remainder != 0) {
    normalized = normalized.padRight(normalized.length + 4 - remainder, '=');
  }
  try {
    return jsonDecode(utf8.decode(base64Decode(normalized)));
  } on FormatException {
    throw const FormatException('Invalid connection offer payload');
  }
}

ConnectionOffer _parseConnectionOffer(Object? payload) {
  if (payload is! Map) {
    throw const FormatException('Invalid connection offer payload');
  }
  if (payload['v'] != 2) {
    throw const FormatException('Unsupported connection offer version');
  }
  final serverId = payload['serverId'];
  if (serverId is! String || serverId.isEmpty) {
    throw const FormatException('Invalid connection offer serverId');
  }
  final publicKey = payload['daemonPublicKeyB64'];
  if (publicKey is! String || publicKey.isEmpty) {
    throw const FormatException('Invalid connection offer daemonPublicKeyB64');
  }
  final relay = payload['relay'];
  if (relay is! Map) {
    throw const FormatException('Invalid connection offer relay');
  }
  final endpoint = relay['endpoint'];
  if (endpoint is! String || endpoint.isEmpty) {
    throw const FormatException('Invalid connection offer relay endpoint');
  }
  final useTls = relay['useTls'];
  if (useTls != null && useTls is! bool) {
    throw const FormatException('Invalid connection offer relay useTls');
  }
  final minimumSecurityMode = payload['minimumSecurityMode'];
  if (minimumSecurityMode != null && minimumSecurityMode != 'protected') {
    throw const FormatException('Invalid connection offer minimumSecurityMode');
  }
  return ConnectionOffer(
    serverId: serverId,
    daemonPublicKeyB64: publicKey,
    relayEndpoint: endpoint,
    relayUseTls: useTls is bool ? useTls : null,
    minimumSecurityMode: minimumSecurityMode is String
        ? minimumSecurityMode
        : null,
  );
}

/// Credential-free `scheme://host[:port]` for ws(s) URLs. `Uri.origin`
/// throws StateError for non-http(s) schemes, so this is built by hand;
/// IPv6 hosts keep their brackets.
String _websocketOriginOf(Uri url) {
  final hostPart = url.host.contains(':') ? '[${url.host}]' : url.host;
  final portPart = url.hasPort ? ':${url.port}' : '';
  return '${url.scheme}://$hostPart$portPart';
}
