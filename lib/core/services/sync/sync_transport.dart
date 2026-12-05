import 'dart:async';
import 'dart:io';

import 'package:libtailcat/libtailcat.dart';

/// The port a sync device's tailcat listener accepts tunnels on.
///
/// Every device listens on the same number: a tunnel is addressed by the
/// device's tailcat address, not by the listener port, so no two devices can
/// collide and the port is a protocol constant rather than a setting.
const int kSyncTunnelPort = 9527;

/// The URL host a tunneled request is built with.
///
/// It is never resolved: the tunnel's `connectionFactory` ignores the host and
/// dials the address the transport was opened for, using only the URI's port.
/// Keeping a fixed surrogate is what keeps the peer's tailcat address out of
/// every URL, log line and exception the HTTP stack shapes.
const String kSyncTunnelUrlHost = 'tailcat';

/// How long a tunnel connect may take for one request. The first connection of
/// a session may pay a relay round trip and a NAT traversal attempt, so the old
/// LAN connect budget would report a healthy peer unreachable.
const Duration kSyncTunnelConnectTimeout = Duration(seconds: 45);

/// How long a path probe (tailcat `discoPing`) may take. The probe also nudges
/// NAT traversal, which is why it is not as short as the authenticated ping.
const Duration kSyncPathProbeTimeout = Duration(seconds: 20);

/// The tailcat path to a peer, as the UI shows it: peer-to-peer or through a
/// relay, and what the probe measured.
class SyncTunnelPath {
  const SyncTunnelPath({
    required this.isDirect,
    required this.latencyMs,
    this.relayRegion,
  });

  /// Whether packets travel peer to peer rather than through a relay.
  final bool isDirect;

  /// Round-trip time of the path probe.
  final int latencyMs;

  /// The relay region code (such as `nyc`) when the path is relayed.
  final String? relayRegion;

  @override
  String toString() => isDirect
      ? 'SyncTunnelPath(direct, ${latencyMs}ms)'
      : 'SyncTunnelPath(relay ${relayRegion ?? '?'}, ${latencyMs}ms)';
}

/// The client side seam over tailcat.
///
/// It exists as an interface for one reason: the engine and the provider are
/// tested with a loopback implementation that speaks plain HTTP, while
/// production speaks tailcat. Everything above the socket — routing, auth
/// headers, protocol bodies — is the production code in both cases.
abstract interface class SyncTransport {
  /// An [HttpClient] whose requests to [address] cross the tunnel. The caller
  /// closes it; closing a session's client does not close the tunnel itself.
  ///
  /// The returned client is plain HTTP: the tunnel is already encrypted, and
  /// libtailcat refuses a TLS upgrade on a tunneled socket.
  HttpClient httpClientFor(String address);

  /// Probes the path to [address] (tailcat's native `discoPing`), giving both
  /// the latency the UI shows and whether the path is direct or relayed.
  Future<SyncTunnelPath> probePath(String address);
}

/// The production transport: one cached [TailcatClient] per peer address.
///
/// The client is cached because the tunnel is not just a pipe — its first
/// connection establishes the WireGuard path and NAT traversal, and throwing it
/// away per request would pay that cost on every beat. Clients are per address,
/// so a device reaches each peer through its own tunnel.
class TailcatTransport implements SyncTransport {
  TailcatTransport();

  final Map<String, TailcatClient> _clients = {};
  bool _closed = false;

  TailcatClient _clientFor(String address) {
    if (_closed) throw const TailcatClosedException('transport closed');
    return _clients.putIfAbsent(
      address,
      () =>
          TailcatClient(TailcatClientConfig(address: TailcatAddress(address))),
    );
  }

  @override
  HttpClient httpClientFor(String address) {
    final tunnel = _clientFor(address);
    final factory = tunnel.connectionFactory;
    final client = HttpClient()
      // The surrogate host must never be resolved through an environment
      // proxy: the tunnel is the route.
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = ((uri, proxyHost, proxyPort) => factory(
        uri,
        proxyHost,
        proxyPort,
      ).timeout(kSyncTunnelConnectTimeout));
    return client;
  }

  @override
  Future<SyncTunnelPath> probePath(String address) async {
    final path = await _clientFor(
      address,
    ).discoPing(timeout: kSyncPathProbeTimeout);
    return SyncTunnelPath(
      isDirect: path.isDirect,
      latencyMs: path.latency.inMilliseconds,
      relayRegion: path.isDirect ? null : path.derpRegionCode,
    );
  }

  /// Closes every tunnel this transport opened. A later call fails: the
  /// service creates a new transport when it starts again.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final clients = _clients.values.toList(growable: false);
    _clients.clear();
    for (final client in clients) {
      try {
        await client.close(drain: false);
      } catch (_) {
        // A client that was already gone is not a failure of the shutdown.
      }
    }
  }
}

/// Strips whitespace a pasted address may carry: phone keyboards and chat
/// clients insert newlines and spaces mid-string, and neither is part of the
/// encoding.
String normalizeTailcatAddress(String raw) =>
    raw.replaceAll(RegExp(r'\s+'), '');

/// Whether [raw] can be a tailcat address text.
///
/// Deliberately permissive about the alphabet — the address is an opaque
/// encoding owned by tailcat, and the authoritative parser is
/// `TailcatAddress.parse()`. This only rules out values that are obviously
/// truncated or carry characters no encoding uses, so the pair dialog can say
/// "that doesn't look like an address" before a tunnel dial times out.
bool looksLikeTailcatAddress(String raw) {
  final address = normalizeTailcatAddress(raw);
  if (address.length < 16 || address.length > 2048) return false;
  return RegExp(r'^[A-Za-z0-9_\-+=.~]+$').hasMatch(address);
}

/// Scrubs a tailcat address out of [text] before it reaches a log line, a
/// report body or a user-visible error.
///
/// The address is the capability to reach this device, so it must not leak.
/// libtailcat guarantees its own exception messages never contain one, and this
/// code base never puts the bare address into text; the two shapes that do wrap
/// it are the pairing QR payload and the legacy `tcat:` endpoint marker, which
/// an old peer file or an old log line can still carry.
String redactSyncText(String text) {
  return text
      .replaceAll(_pairingQrRe, 'cuplivo-tailcat:<redacted>')
      .replaceAll(_legacyEndpointRe, 'tcat:<redacted>');
}

/// Matches the pairing QR payload, whose base64 body carries the address.
final RegExp _pairingQrRe = RegExp(r'cuplivo-tailcat:v1:[A-Za-z0-9_\-=]+');

/// Matches the LAN-era stored endpoint form, so a stale diagnostic from an old
/// build that still reaches a log is scrubbed too.
final RegExp _legacyEndpointRe = RegExp(r'tcat:[A-Za-z0-9_\-+=.~]{16,2048}');
