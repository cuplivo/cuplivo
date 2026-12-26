import 'dart:async';
import 'dart:io';

import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/core/services/sync/sync_transport.dart';

/// Shared fakes for the sync unit tests.
///
/// The transport is the one production seam that needs a native library
/// (libtailcat), so every test below the engine speaks through this stand-in:
/// plain HTTP over loopback sockets, behind the *production* `SyncTransport`
/// contract. Everything above the socket — routing, auth headers, protocol
/// bodies — is the production code in both cases.

/// A deterministic 64-lowercase-hex device id.
///
/// [seed] only has to be distinct per device; the value is expanded to the
/// shape a real id has so peer records and checkpoints key as they do in
/// production.
String testDeviceId([int seed = 1]) {
  final byte = (seed & 0xff).toRadixString(16).padLeft(2, '0');
  return byte * 32;
}

/// A deterministic string shaped like a tailcat address: base64url-ish,
/// whitespace-free and between 16 and 2048 characters.
String testTailcatAddress([String tag = 'a']) {
  final body = '$tag${'0123456789abcdef' * 3}';
  return 'tcat-test-$body';
}

/// A loopback listener for an engine's `start(listener)`.
Future<ServerSocket> bindTestListener() =>
    ServerSocket.bind(InternetAddress.loopbackIPv4, 0);

/// A peer record with the fields the wire and the store require, so a test
/// only spells out what it is actually about.
SyncPeerRecord testPeerRecord({
  String? deviceId,
  String? secret,
  String? address,
  String name = 'peer',
  String platform = 'test',
  String? customName,
}) => SyncPeerRecord(
  deviceId: deviceId ?? testDeviceId(2),
  secret: secret ?? 'peer-secret',
  address: address ?? testTailcatAddress('b'),
  name: name,
  platform: platform,
  customName: customName,
);

/// A `SyncTransport` whose tunnel is a plain loopback socket.
///
/// Registration is the test's job: a device that serves `address` binds a
/// listener (or an `HttpServer`) on loopback and registers its port. Every
/// request the production client builds then crosses the same plain HTTP a
/// test server answers, which is the point — TLS was deleted with the LAN
/// layer, so the test does not have to fake a handshake to exercise the
/// headers and the JSON.
class LoopbackTailcatTransport implements SyncTransport {
  final Map<String, int> _ports = {};

  /// How many path probes were asked for, and the last address asked about.
  int probeCount = 0;
  String? lastProbedAddress;

  /// How many HTTP clients the sync code opened (one per session/pair).
  int dialCount = 0;

  /// Answers `probePath`; defaults to a direct path with a deterministic
  /// latency. Set it to model a relayed path, and [probeError] to make the
  /// probe fail like a peer the tunnel cannot measure.
  SyncTunnelPath Function(String address)? pathFor;
  Object? probeError;

  /// How long a probe waits before answering, for tests that need two
  /// measurements to overlap.
  Duration? probeDelay;
  Future<void>? pathGate;

  /// Registers [address] as reachable at [port] on loopback.
  void register(String address, int port) => _ports[address] = port;

  /// Registers a listener already bound for [address].
  void registerListener(String address, ServerSocket listener) =>
      register(address, listener.port);

  @override
  HttpClient httpClientFor(String address) {
    final port = _ports[address];
    if (port == null) {
      throw StateError('loopback transport has no port for $address');
    }
    dialCount++;
    final client = HttpClient()
      // A tunneled request's URL host is the fixed surrogate and must never be
      // resolved through DNS or an environment proxy: the connectionFactory is
      // the route. Production's transport sets the same two.
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 10);
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(seconds: 10),
      );
      return ConnectionTask.fromSocket(Future<Socket>.value(socket), () {});
    };
    return client;
  }

  @override
  Future<SyncTunnelPath> probePath(String address) async {
    probeCount++;
    lastProbedAddress = address;
    if (pathGate != null) await pathGate;
    final delay = probeDelay;
    if (delay != null) await Future<void>.delayed(delay);
    final error = probeError;
    if (error != null) throw error;
    return pathFor?.call(address) ??
        const SyncTunnelPath(isDirect: true, latencyMs: 12);
  }
}

/// Polls [condition] until it holds, or fails naming what never happened.
///
/// Fixed sleeps are the wrong synchronisation for "the listener has read this
/// request yet": under a full test run they are either too short (a false red)
/// or too long (a slow suite), and they report the wait instead of the fact.
Future<void> waitUntil(
  Future<bool> Function() condition, {
  required String what,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('timed out after $timeout waiting until $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
