/// Server feature requirements gate for the Paseo client (pure Dart).
///
/// Mirrors `docs/design/cupaseo/p1-protocol-notes.md` §2: after the handshake,
/// `server_info.features` decides whether the host can serve this build.
/// Missing a required feature puts the connection into a `needsUpgrade`
/// state — the client must never silently degrade and keep going.
///
/// Wire reference: `ServerInfoStatusPayloadSchema` in
/// `ref/paseo/packages/protocol/src/messages.ts` (`features` is a boolean
/// map; unknown keys are ignored).

library;

/// Which transport path the hello/server_info exchange travels over.
///
/// Only the relay path additionally requires `relayProtectedSecurity`
/// (plan §4.4): a relay session without protected endpoint security must be
/// refused by the upgraded client rather than treated as secure.
enum PaseoTransportKind {
  /// Direct WebSocket (`ws(s)://host:port/ws`) or local IPC.
  direct,

  /// End-to-end encrypted relay session.
  relay,
}

/// The outcome of checking a `server_info.features` map against the
/// requirements of this build.
class ServerRequirementResult {
  const ServerRequirementResult({
    required this.satisfied,
    required this.missingFeatures,
  });

  /// True when every required feature is advertised (`true`).
  final bool satisfied;

  /// Feature keys that are absent or explicitly `false`, in declaration
  /// order (the order they are checked in
  /// [ServerRequirements.missingFeatures]).
  final List<String> missingFeatures;

  @override
  String toString() => satisfied
      ? 'ServerRequirementResult(satisfied)'
      : 'ServerRequirementResult(missing: $missingFeatures)';
}

/// The frozen P1 required-feature set (p1-protocol-notes §2).
abstract final class ServerRequirements {
  /// `ownedSubscriptions` — the client drives subscriptions through the
  /// owned registration table (`connection/owned_subscriptions.dart`).
  static const String ownedSubscriptions = 'ownedSubscriptions';

  /// `timelineFreshnessCheck` — freshness checks for agent timelines.
  static const String timelineFreshnessCheck = 'timelineFreshnessCheck';

  /// `wholeTurnTimeline` — whole-turn timeline windows.
  static const String wholeTurnTimeline = 'wholeTurnTimeline';

  /// `providerOptionControls` — provider option controls on agents.
  static const String providerOptionControls = 'providerOptionControls';

  /// `directorySync` — incremental directory synchronisation.
  static const String directorySync = 'directorySync';

  /// `relayProtectedSecurity` — relay path only (see [PaseoTransportKind]).
  static const String relayProtectedSecurity = 'relayProtectedSecurity';

  /// `binaryChunkingV1` — NOT required (older daemons omit it and stay
  /// unchunked); advertised true means the daemon may send `0x31`
  /// envelopes, which the connection's frame assembler then accepts.
  /// The wire key is camelCase in `server_info.features` (messages.ts),
  /// unlike the snake_case hello capability of the same name.
  static const String binaryChunkingV1 = 'binaryChunkingV1';

  /// Features every path requires, in check order.
  static const List<String> alwaysRequired = <String>[
    ownedSubscriptions,
    timelineFreshnessCheck,
    wholeTurnTimeline,
    providerOptionControls,
    directorySync,
  ];

  /// Features required only on the given [kind].
  static List<String> requiredFor(PaseoTransportKind kind) {
    return <String>[
      ...alwaysRequired,
      if (kind == PaseoTransportKind.relay) relayProtectedSecurity,
    ];
  }

  /// Returns the required features missing from [features].
  ///
  /// A feature counts as present only when the map carries the explicit
  /// boolean `true` — absent keys and `false` both count as missing, so a
  /// host that simply omits a key cannot slip past the gate.
  static List<String> missingFeatures(
    Map<String, dynamic> features,
    PaseoTransportKind kind,
  ) {
    return <String>[
      for (final required in requiredFor(kind))
        if (features[required] != true) required,
    ];
  }

  /// Evaluates [features] for [kind]; see [ServerRequirementResult].
  static ServerRequirementResult evaluate(
    Map<String, dynamic> features,
    PaseoTransportKind kind,
  ) {
    final missing = missingFeatures(features, kind);
    return ServerRequirementResult(
      satisfied: missing.isEmpty,
      missingFeatures: missing,
    );
  }
}
