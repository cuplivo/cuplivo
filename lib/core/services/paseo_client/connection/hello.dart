/// `hello` construction and `hello.rejected` parsing (pure Dart).
///
/// Wire reference (p1-protocol-notes §1):
/// `WSHelloMessageSchema`
/// (`ref/paseo/packages/protocol/src/messages.ts:9208`) and
/// `WSHelloRejectedMessageSchema` (:9281). Client capabilities follow
/// `CLIENT_CAPS` in `ref/paseo/packages/protocol/src/client-capabilities.ts`.

library;

/// Client kinds the daemon understands (`WSClientTypeSchema`).
enum PaseoClientType {
  mobile('mobile'),
  browser('browser'),
  cli('cli'),
  mcp('mcp'),
  hub('hub');

  const PaseoClientType(this.wireValue);

  final String wireValue;
}

/// Hello `auth` payloads. When the host needs no password the field is
/// omitted entirely; there is no "empty auth" shape on the wire.
sealed class PaseoHelloAuth {
  const PaseoHelloAuth();

  Map<String, dynamic> toWire();
}

/// `{"kind":"password","password":"…"}` — daemon password auth.
final class PaseoPasswordAuth extends PaseoHelloAuth {
  const PaseoPasswordAuth(this.password);

  final String password;

  @override
  Map<String, dynamic> toWire() => <String, dynamic>{
    'kind': 'password',
    'password': password,
  };
}

/// `{"kind":"localCredential","token":"…"}` — local IPC credential auth.
final class PaseoLocalCredentialAuth extends PaseoHelloAuth {
  const PaseoLocalCredentialAuth(this.token);

  final String token;

  @override
  Map<String, dynamic> toWire() => <String, dynamic>{
    'kind': 'localCredential',
    'token': token,
  };
}

/// Optional `clientInfo` block (`HelloClientInfoSchema`). All fields are
/// display-only; omitted fields stay omitted.
class PaseoClientInfo {
  const PaseoClientInfo({
    this.name,
    this.platform,
    this.appKind,
    this.osName,
    this.osVersion,
    this.deviceModel,
    this.browserName,
  });

  final String? name;

  /// One of `macos|linux|windows|ios|android|web|unknown`.
  final String? platform;
  final String? appKind;
  final String? osName;
  final String? osVersion;
  final String? deviceModel;
  final String? browserName;

  Map<String, dynamic> toWire() => <String, dynamic>{
    if (name != null) 'name': name,
    if (platform != null) 'platform': platform,
    if (appKind != null) 'appKind': appKind,
    if (osName != null) 'osName': osName,
    if (osVersion != null) 'osVersion': osVersion,
    if (deviceModel != null) 'deviceModel': deviceModel,
    if (browserName != null) 'browserName': browserName,
  };
}

/// Client capabilities this build actually implements (P1 set,
/// p1-protocol-notes §3). Only these keys are ever declared in
/// `hello.capabilities` — the daemon uses them to decide which message
/// shapes it may send, so declaring an unimplemented capability would make
/// the daemon emit frames this client cannot consume.
///
/// Kept as the single source of truth: [buildHello] declares exactly this
/// set unless the caller passes an explicit override.
abstract final class PaseoClientCapabilities {
  /// `owned_subscriptions` — subscriptions re-register from the owned table.
  static const String ownedSubscriptions = 'owned_subscriptions';

  /// `explicit_event_subscriptions` — only subscribed events are received.
  static const String explicitEventSubscriptions =
      'explicit_event_subscriptions';

  /// `selective_agent_timeline` — only the viewed agent's stream arrives.
  static const String selectiveAgentTimeline = 'selective_agent_timeline';

  /// `hello_rejection` — knows the `hello.rejected` frame.
  static const String helloRejection = 'hello_rejection';

  /// `evolvable_hello_rejection` — accepts open-ended rejection reasons,
  /// `accepts` lists and human-readable `message` text.
  static const String evolvableHelloRejection = 'evolvable_hello_rejection';

  /// The P1 implemented set, in declaration order.
  static const List<String> implemented = <String>[
    ownedSubscriptions,
    explicitEventSubscriptions,
    selectiveAgentTimeline,
    helloRejection,
    evolvableHelloRejection,
  ];

  /// Wire form: every implemented capability maps to `true`.
  static Map<String, dynamic> toWire() => <String, dynamic>{
    for (final capability in implemented) capability: true,
  };
}

/// Builds the `hello` frame sent as the first message on a fresh socket.
///
/// [clientId] is the session identifier (non-empty). [clientType] defaults
/// to [PaseoClientType.mobile] — the app-client semantics the daemon uses
/// to trim desktop-only surfaces. [protocolVersion] defaults to `1`, the
/// value official clients hardcode. [auth] is omitted when null.
/// [capabilities] defaults to [PaseoClientCapabilities.toWire]; pass an
/// explicit map only to declare a subset (e.g. in tests).
Map<String, dynamic> buildHello({
  required String clientId,
  PaseoClientType clientType = PaseoClientType.mobile,
  int protocolVersion = 1,
  PaseoHelloAuth? auth,
  String? appVersion,
  Map<String, dynamic>? capabilities,
  PaseoClientInfo? clientInfo,
}) {
  assert(clientId.isNotEmpty, 'clientId must be non-empty');
  return <String, dynamic>{
    'type': 'hello',
    'clientId': clientId,
    'clientType': clientType.wireValue,
    'protocolVersion': protocolVersion,
    if (auth != null) 'auth': auth.toWire(),
    if (appVersion != null) 'appVersion': appVersion,
    'capabilities': capabilities ?? PaseoClientCapabilities.toWire(),
    if (clientInfo != null) 'clientInfo': clientInfo.toWire(),
  };
}

/// Reasons the daemon is known to reject a hello with
/// (`KNOWN_HELLO_REJECTED_REASONS`). Clients that declare
/// `evolvable_hello_rejection` must also tolerate *open* reasons — see
/// [HelloRejected.reason], which is kept as a string.
abstract final class HelloRejectedReasons {
  static const String passwordRequired = 'password_required';
  static const String incorrectPassword = 'incorrect_password';
  static const String incompatibleProtocol = 'incompatible_protocol';

  static const Set<String> known = <String>{
    passwordRequired,
    incorrectPassword,
    incompatibleProtocol,
  };
}

/// A parsed `hello.rejected` frame (p1-protocol-notes §1):
/// `{type:"hello.rejected", reason, accepts?, message?}`.
///
/// [reason] is open-ended: known values are in [HelloRejectedReasons], but
/// any non-empty string is preserved verbatim. [accepts] lists the auth
/// kinds the daemon would accept next (e.g. `["password"]`) and [message]
/// is the human-readable explanation when the daemon provides one.
class HelloRejected implements Exception {
  const HelloRejected({required this.reason, this.accepts, this.message});

  final String reason;
  final List<String>? accepts;
  final String? message;

  /// Parses a decoded frame, or returns null when [frame] is not a valid
  /// `hello.rejected` (wrong type, missing/empty reason).
  static HelloRejected? tryParse(Map<String, dynamic> frame) {
    if (frame['type'] != 'hello.rejected') return null;
    final reason = frame['reason'];
    if (reason is! String || reason.isEmpty) return null;
    final acceptsRaw = frame['accepts'];
    final messageRaw = frame['message'];
    return HelloRejected(
      reason: reason,
      accepts: acceptsRaw is List
          ? acceptsRaw.whereType<String>().toList()
          : null,
      message: messageRaw is String ? messageRaw : null,
    );
  }

  @override
  String toString() =>
      'HelloRejected(reason: $reason, accepts: $accepts, message: $message)';
}
