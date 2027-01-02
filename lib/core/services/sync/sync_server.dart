import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'sync_admission.dart';
import 'sync_limits.dart';
import 'sync_models.dart';
import 'sync_socket.dart';
import 'sync_store.dart';
import 'sync_transport.dart';

part 'sync_socket_server.dart';

/// Handler surface the sync engine implements behind [SyncServer]. The server
/// is transport only: routing, the app-layer authentication, JSON/gzip codecs
/// and request budgets. The tunnel underneath is tailcat's, so there is no TLS
/// layer or certificate pin here any more.
///
/// Every method takes the request's [SyncAdmission]. It is the only way the
/// handler can know that the deadline already took this request: the transport
/// answers 504 at the deadline, and a handler that has not been told would keep
/// writing after its peer was told the request is over. A handler must call
/// `check()` at each commit point (before installing a session, writing a
/// checkpoint, landing a file — never inside a transaction) and must run every
/// await that can hang through `io()`/`ioStream()`.
abstract class SyncServerHandler {
  /// Returns this device's hello, or a refusal. [peerDeviceId] is the
  /// authenticated identity of the caller.
  Future<Object> handleHello(
    String peerDeviceId,
    SyncHello initiatorHello, {
    required SyncAdmission admission,
  });

  /// Everything this device owes the initiator for the request's conversations
  /// and business rows.
  Future<SyncDeltaBatch> handleFetchSubtrees(
    String peerDeviceId,
    SyncFetchRequest request, {
    required SyncAdmission admission,
  });

  /// Applies what the initiator sent (conversation subtrees + business rows).
  /// Returns the acknowledgement the initiator's checkpoint advance needs:
  /// what was applied, what was deferred, and whether the business apply was
  /// deferred as a whole.
  Future<SyncApplyAck> handleApplySubtrees(
    String peerDeviceId,
    SyncDeltaBatch batch, {
    required SyncAdmission admission,
  });

  /// The local file backing one blob this device published, or null when the
  /// hash is unknown here (or the file is gone). The server only ever streams
  /// a file the handler names — a request never supplies a path.
  Future<File?> handleFetchBlob(
    String peerDeviceId,
    String contentHash, {
    required SyncAdmission admission,
  });

  /// The local file backing one `(kind, root, path)` this device advertised in
  /// its file table for that peer, or null when it did not advertise it — or
  /// advertised a version the file is no longer.
  ///
  /// Same rule as [handleFetchBlob]: the request names something, it never
  /// supplies a path. The handler resolves the triple through the set it walked
  /// and published itself, so a crafted path cannot reach a file outside the
  /// root (slice 18).
  Future<File?> handleFetchFile(
    String peerDeviceId,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required SyncAdmission admission,
  });

  /// Receives one file this device asked the caller to push, as the raw request
  /// body (slice 23).
  ///
  /// [size] is the body's declared length. The handler accepts the triple only
  /// when this session asked for exactly that version — the request set the push
  /// beat built is the write authorization, and it can only name files the
  /// caller itself advertised. Returns whether the file landed.
  ///
  /// A refusal reads the body out to [size] before answering instead of
  /// closing on the peer mid-write: the peer has spent the send either way, and
  /// what it gets back is a status it can log rather than a connection reset.
  Future<bool> handlePutFile(
    String peerDeviceId,
    SyncFileRootKind kind,
    String rootId,
    String relPath, {
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  });

  /// Receives one blob this device asked the caller to push, as the raw request
  /// body (slice 24).
  ///
  /// [contentHash] is the route's own hash — the one this device asked for —
  /// and [kind] plus [key] name the entry it asked about, so the handler can
  /// find that exact request and refuse anything else. [size] is the body's
  /// declared length, which is what a file blob is checked against; a skill's
  /// zip has no length agreed in advance.
  ///
  /// Same rule as [handlePutWorkspaceFile]: the request set the push beat built
  /// is the write authorization. Returns whether the blob landed.
  Future<bool> handlePutBlob(
    String peerDeviceId,
    String contentHash, {
    required String kind,
    required String key,
    required int size,
    required Stream<List<int>> body,
    required SyncAdmission admission,
  });

  /// Pairing: validate the PIN, persist the peer, answer with our identity.
  /// Returns null when the PIN is wrong or pairing is not open.
  ///
  /// The request carries the initiator's own tailcat address, which is what lets
  /// the responder dial it back later; there is no source address to learn from
  /// an inbound tunneled socket.
  ///
  /// This route writes a peer record and a secret, so its admission matters more
  /// than most: a pairing abandoned at the deadline must not install the peer,
  /// because the peer never receives the answer and would hold a pairing this
  /// device granted but it cannot prove.
  Future<SyncPairAnswer?> handlePair(
    SyncPairRequest request, {
    required SyncAdmission admission,
  });

  /// Unpair propagation (slice 5): a paired peer presented its secret and
  /// asks this device to forget it. The handler drops the caller's peer
  /// record; only the caller's — the secret authenticates exactly that
  /// identity.
  Future<void> handleRevoke(
    String peerDeviceId, {
    required SyncAdmission admission,
  });
}

class SyncPairRequest {
  final String pin;
  final String deviceId;
  final String deviceName;
  final String platform;

  /// The initiator's own tailcat address. It is the only way this responder
  /// can dial the initiator back, and it never arrives from the socket: an
  /// inbound tunneled connection is relayed by tailcat, so its source says
  /// nothing about where the peer is.
  final String address;

  const SyncPairRequest({
    required this.pin,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.address,
  });

  static SyncPairRequest fromJson(Map<String, dynamic> json) => SyncPairRequest(
    pin: json['pin'] as String,
    deviceId: (json['deviceId'] as String).toLowerCase(),
    deviceName: (json['deviceName'] as String?) ?? '',
    platform: (json['platform'] as String?) ?? '',
    address: normalizeTailcatAddress(json['address'] as String),
  );
}

class SyncPairAnswer {
  final String deviceId;
  final String deviceName;
  final String platform;

  /// The per-peer secret this responder minted for the pairing. The initiator
  /// stores it and presents it on every later `/sync/*` request; it never
  /// travels outside the tunnel.
  final String secret;

  const SyncPairAnswer({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.secret,
  });

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'deviceName': deviceName,
    'platform': platform,
    'secret': secret,
  };
}

/// The lanes a request can be served on, decided by `SyncServer._laneOf`.
enum _Lane { ping, pair, read, write }

/// Every route this listener serves. One row per route in [_classify], and the
/// subject of [_route]'s exhaustive switch: adding a route is adding an arm
/// there, and that arm cannot compile without a lane here.
enum _Route { ping, pair, hello, revoke, file, blob }

/// HTTP server for sync, listening on a tailcat tunneled socket.
///
/// One listener serves both pairing and sync routes. The transport
/// authenticates the peer and encrypts the channel (tailcat's WireGuard
/// tunnel); the app layer authenticates the *pairing*: every `/sync/*` request
/// names the caller's device and proves it with the per-peer secret minted at
/// pairing, compared in constant time against the peer store. There is no TLS
/// handshake and no certificate pin — those were the transport's redundant
/// second layer (ADR-0022).
///
/// Files and blobs stream separately from the WebSocket session. The pairing
/// route (`/pair`) and the liveness probe (`/sync/ping`) are the two faces that
/// answer before a session exists — and the pairing PIN remains the human gate.
class SyncServer {
  SyncServer({
    required this.store,
    required this.handler,
    this.onDisconnect,
    Duration Function(String path)? deadlineFor,
    Duration? sessionIdleWindow,
  }) : _deadlineForOverride = deadlineFor,
       _sessionIdleWindow = sessionIdleWindow ?? kSyncSessionStallWindow;

  final SyncStore store;
  final SyncServerHandler handler;

  /// The exact hello instance identifies the session whose socket closed.
  final void Function(SyncHello hello)? onDisconnect;

  /// Test seam for the route budgets: a test that proves the recovery from a
  /// stalled request must not wait a real one out. Production leaves it null
  /// and gets [_defaultDeadlineFor].
  final Duration Function(String path)? _deadlineForOverride;

  /// How long an upgraded WebSocket session may sit idle between frames when no
  /// HTTP file or blob upload beat is active.
  final Duration _sessionIdleWindow;

  HttpServer? _server;

  /// The socket [start] was handed. `HttpServer.listenOn` does not close it
  /// when the HTTP server closes, so [stop] closes it itself: "stopped" must
  /// mean the address refuses connections, not just that nothing reads them.
  ServerSocket? _listener;

  /// deviceId → shared secret for every paired peer. Held in memory because it
  /// is consulted on every `/sync/*` request: a disk read per request would put
  /// a file write race on the authentication path. Both pairing roles call
  /// [rememberPeer], so a peer paired while the listener runs is accepted at
  /// once and [forgetPeer] refuses an unpaired one at once.
  final Map<String, String> _peerSecrets = {};

  /// Header names of the app-layer peer authentication.
  static const deviceHeader = 'x-cuplivo-device';
  static const tokenHeader = 'x-cuplivo-token';

  final _channels = <String, _SessionChannel>{};

  void rememberPeer(SyncPeerRecord peer) {
    if (_peerSecrets[peer.deviceId] != peer.secret) {
      _channels.remove(peer.deviceId)?.close();
    }
    _peerSecrets[peer.deviceId] = peer.secret;
  }

  void forgetPeer(String deviceId) {
    _channels.remove(deviceId)?.close();
    _peerSecrets.remove(deviceId);
  }

  /// Starts serving on [listener], the tunneled socket the tailcat service
  /// opened.
  ///
  /// The peer secrets are re-read from the store on every start, so a start
  /// after a key reset reloads the pairings that still exist (none, after a
  /// reset: a new address is a new pairing for every peer).
  Future<void> start(ServerSocket listener) async {
    await stop();
    _peerSecrets
      ..clear()
      ..addEntries(
        (await store.listPeers()).map(
          (peer) => MapEntry(peer.deviceId, peer.secret),
        ),
      );
    _listener = listener;
    final server = HttpServer.listenOn(listener);
    _server = server;
    unawaited(_serve(server));
  }

  /// The port the HTTP server is listening on, or 0 before [start].
  ///
  /// Production always serves on the tunnel's own listener; the tests bind a
  /// loopback socket on an ephemeral port and dial it directly, so they need
  /// the number the OS picked.
  int get port => _server?.port ?? 0;

  Future<void> stop() async {
    final server = _server;
    final listener = _listener;
    _server = null;
    for (final channel in _channels.values.toList()) {
      channel.close();
    }
    _channels.clear();
    _listener = null;
    if (server != null) await server.close(force: true);
    if (listener != null) {
      try {
        await listener.close();
      } catch (_) {
        // The tailcat service closes its own listener on the way down; the
        // duplicate close is the service's to forgive, and nothing here can
        // act on it.
      }
    }
  }

  Future<void> _serve(HttpServer server) async {
    // The *loop* must not block waiting for a request: a data beat can run for
    // twenty minutes, and a request the loop never reads is a request nothing
    // can answer. Each request is handed to a lane straight from the loop, and
    // its budget starts here — at the instant the listener read it — so the time
    // it spends queued is time it has spent.
    //
    // Authentication is decided here too, once, before any lane: a `/sync/*`
    // request that cannot name a paired caller is answered 401 without ever
    // occupying a place in a queue. Answering it on the write lane — which is
    // where an unauthenticated `POST /sync/hello` used to be refused — let a
    // stranger's flood of forged requests queue in front of a paired peer's.
    var writeTail = Future<void>.value();
    void enqueue(Future<void> Function() work) {
      writeTail = writeTail.then((_) => work());
    }

    await for (final request in server) {
      final admission = SyncAdmission(budget: _deadlineFor(request.uri.path));
      final lane = _laneOf(request);
      if (lane == _Lane.pair) {
        // Unauthenticated by nature — a pairing has no secret yet — so it
        // answers on a lane of its own, capped: a stranger who fills it gets a
        // 503 that says so, and the data routes keep running beside it. What the
        // cap does *not* do is spare this device's own pairing — in the responder
        // role that request is the fifth one, and it is refused too. The refusal
        // is why it is worth retrying rather than queueing, and why the client
        // renders `pair_busy` as "busy, try again" instead of an unreachable
        // address.
        unawaited(_servePair(request, admission));
        continue;
      }
      final peer = request.uri.path.startsWith('/sync/')
          ? _authenticatedPeer(request)
          : null;
      if (peer == null && request.uri.path.startsWith('/sync/')) {
        _safeRespond(request, HttpStatus.unauthorized, {
          'error': SyncRefusalReason.notPaired.wire,
        });
        continue;
      }
      if (peer != null &&
          request.uri.path == SyncFrame.path &&
          WebSocketTransformer.isUpgradeRequest(request)) {
        unawaited(_upgrade(server, request, peer, enqueue));
        continue;
      }
      if (lane == _Lane.ping) {
        // Idempotent, no session state, bounded concurrency: safe beside the
        // lanes. A probe queued behind a running session would report the peer
        // offline for the whole session, every tick, for every peer.
        unawaited(_servePing(request, peer!));
        continue;
      }
      if (lane == _Lane.read) {
        // A read serves what a running write *published*, never what it is in
        // the middle of building, so it needs no place in the write order. This
        // is what a peer's blob pull rides on: a session's push beat pulls
        // attachments from the other side, and that pull used to queue behind
        // this device's own inbound session — three devices then waited on each
        // other in a ring.
        unawaited(_serveOne(request, peer, admission));
      } else {
        enqueue(() => _serveOne(request, peer, admission));
      }
    }
    await writeTail;
  }

  /// How many `/pair` requests this listener answers at once.
  int _pairsInFlight = 0;

  /// One pairing request, on the capped pairing lane.
  ///
  /// Past the cap the caller is answered 503 `pair_busy`: a refusal it can act
  /// on ("try again", or the other device is busy), not a place in a queue it
  /// cannot see. The refusal is the same shape `ping_busy` has, because it says
  /// the same thing — the listener is loaded, not that the peer is wrong.
  Future<void> _servePair(HttpRequest request, SyncAdmission admission) async {
    if (_pairsInFlight >= kMaxPairRequestsInFlight) {
      _safeRespond(request, HttpStatus.serviceUnavailable, {
        'error': 'pair_busy',
      });
      return;
    }
    _pairsInFlight++;
    try {
      await _serveOne(request, null, admission);
    } finally {
      _pairsInFlight--;
    }
  }

  /// Which lane one request belongs to: **by effect, not by path**.
  ///
  /// Reads the same table [_route] dispatches from, so a route is classified
  /// exactly once — the lane and the handler are two answers about one row.
  _Lane _laneOf(HttpRequest request) =>
      _classify(request.method, request.uri.path)?.$2 ?? _Lane.read;

  /// Every route this listener serves: which one it is, and which lane it takes.
  ///
  /// One table, read by [_laneOf] and by [_route]. It used to be two — a
  /// `_writesState` that answered read/write and a `switch` that answered
  /// "which handler" — and the gap between them was **fail-open**: a mutating
  /// route added to the dispatch and forgotten in `_writesState` ran on the
  /// concurrent read lane, beside a write beat, with nothing failing loudly. The
  /// enum is what closes it: the dispatch is an exhaustive `switch` over it, so
  /// a route cannot be served without a row here, and a row cannot exist without
  /// a lane.
  ///
  /// Classification is by *effect*, not by path: `POST /sync/wsfile` streams a
  /// file this device advertised (a read) while `PUT` on the same path lands one
  /// (a write). WebSocket upgrades leave the HTTP loop before dispatch.
  /// Each authenticated frame enters the same write queue. A method a route does not serve still gets a row
  /// — on the read lane, where it answers its 405 — so a wrong method can never
  /// queue on the lane it would have taken.
  ///
  /// What the read lane's concurrency rests on, and both facts predate it:
  /// a read resolves against state that is *swapped whole* when it changes
  /// (`WorkspaceContentSync.publish` builds a new table and assigns it), and no
  /// write runs a network await inside a database transaction (`_fetchOne` is
  /// network, then file, then DB) — so a read waiting on the database waits for
  /// one transaction, not for a transfer.
  static (_Route, _Lane)? _classify(String method, String path) {
    if (path == pingPath) return (_Route.ping, _Lane.ping);
    if (path == '/pair') return const (_Route.pair, _Lane.pair);
    if (path == SyncFrame.path) return (_Route.hello, _Lane.read);
    if (path == '/sync/revoke') {
      return (_Route.revoke, method == 'POST' ? _Lane.write : _Lane.read);
    }
    if (path == filePath) {
      return (_Route.file, method == 'PUT' ? _Lane.write : _Lane.read);
    }
    if (path.startsWith(blobPathPrefix)) {
      return (_Route.blob, method == 'PUT' ? _Lane.write : _Lane.read);
    }
    // Served by nothing: it answers its 404 beside the lanes.
    return null;
  }

  /// One request, on whichever lane the loop put it, bounded by its budget.
  ///
  /// The deadline is spent through [SyncAdmission], not through a bare
  /// `.timeout()`: it must both end the wait here *and* take the handler's right
  /// to write, because a `.timeout()` alone leaves the abandoned handler running
  /// — writing a checkpoint, installing a session — after the peer has been told
  /// the request is over. The budget is what is *left* of the request's, so a
  /// request that queued behind a long beat starts already spent.
  ///
  /// A request whose budget ran out while it waited is answered 504 without
  /// reaching its handler. This method never throws — the write lane is a future
  /// chain, and one uncaught error would break every request queued behind it.
  Future<void> _serveOne(
    HttpRequest request,
    String? peerDeviceId,
    SyncAdmission admission,
  ) async {
    try {
      admission.check();
      await admission.io(() => _route(request, peerDeviceId, admission));
    } on SyncAdmissionLost {
      _safeRespond(request, HttpStatus.gatewayTimeout, {'error': 'timeout'});
    } on _RequestBodyTooLarge {
      _safeRespond(request, HttpStatus.requestEntityTooLarge, {
        'error': 'body_too_large',
      });
    } on SyncRequestRefusal catch (refusal) {
      // A request the handler refused before touching any state, with the status
      // that says *why*: a beat that belongs to no live session is a 409 the
      // caller can act on, where the 500 every other failure produced named an
      // exception the peer has no use for.
      _safeRespond(request, refusal.statusCode, {'error': refusal.error});
    } catch (error, stack) {
      // A handler exception can name the request URL. The URL host is the
      // fixed surrogate, not the peer's address, but a diagnostic from lower in
      // the stack may still carry a capability-shaped string; scrub before it
      // reaches either the response or the log.
      final reason = redactSyncText('$error');
      _safeRespond(request, HttpStatus.internalServerError, {'error': reason});
      // ignore: avoid_print
      print('sync server: $reason\n$stack');
    }
  }

  /// Answers one liveness probe beside the request lanes.
  ///
  /// Idempotent by construction: no body, no session lookup, no write. The
  /// answer is the point — an authenticated status line proves both halves a
  /// sync needs (the address answers *and* this device's secret is still good),
  /// which a bare TCP connect cannot say. The caller measures the latency
  /// itself, so the response carries nothing.
  ///
  /// [peerDeviceId] is the caller's authenticated identity, decided once at the
  /// loop before this is dispatched: an unauthenticated probe is answered 401
  /// there, so it never takes one of the lane's slots.
  Future<void> _servePing(HttpRequest request, String peerDeviceId) async {
    if (_pingsInFlight >= kMaxPingsInFlight) {
      _safeRespond(request, HttpStatus.serviceUnavailable, {
        'error': 'ping_busy',
      });
      return;
    }
    _pingsInFlight++;
    try {
      if (request.method != 'POST') {
        _safeRespond(request, HttpStatus.methodNotAllowed, {
          'error': 'post_only',
        });
        return;
      }
      // Drained and ignored: an empty body is the contract, and a caller that
      // sent one must not be left with a half-read request.
      await request.drain<void>().timeout(_pingDeadline);
      await _respondNoContent(request, HttpStatus.noContent);
    } catch (_) {
      // A probe's caller is the one that classifies a failed answer; there is
      // nothing to salvage on this side. What must *not* happen is closing a
      // response that was never given a status: HTTP then sends 200 OK, and the
      // caller reads a stalled body as "the peer answered in 5 s", which is the
      // one thing a liveness probe must never invent. The deadline is named
      // instead, so the caller sees a slow address as a slow address.
      try {
        await _respondNoContent(request, HttpStatus.requestTimeout);
      } catch (_) {}
    } finally {
      _pingsInFlight--;
    }
  }

  /// Probes in flight. Bounded so a peer (or a bug) cannot open thousands of
  /// connections: the probe path answers 503 past the cap, which the caller
  /// reads as "not now" instead of queueing it behind the session it is
  /// supposed to outlive. The ceiling itself lives in `sync_limits.dart`; there
  /// is no longer a peer-side fan-out constant to keep it in step with.
  int _pingsInFlight = 0;

  /// Path of the liveness probe. Authenticated like every other `/sync/*`
  /// route, so a success is reachability *and* pairing, in one round trip.
  static const String pingPath = '/sync/ping';

  /// A route's total budget. These are backstops against a peer that stops
  /// answering, not performance targets: the data routes are sized for a large
  /// push and the reverse blob pulls the responder performs inside it, and the
  /// numbers live in `sync_limits.dart` because the session's stall window is
  /// derived from the two longest of them.
  static const _pairDeadline = kSyncPairDeadline;
  static const _helloDeadline = kSyncHelloDeadline;
  static const _revokeDeadline = Duration(seconds: 30);
  static const _dataDeadline = kSyncServerDataDeadline;

  /// A probe that has not answered in seconds is not slow, it is gone; it runs
  /// on its own fast lane, so this deadline only bounds how long one of them
  /// may hold a connection slot.
  static const Duration _pingDeadline = Duration(seconds: 5);

  Duration _deadlineFor(String path) =>
      _deadlineForOverride?.call(path) ?? _defaultDeadlineFor(path);

  static Duration _defaultDeadlineFor(String path) => switch (path) {
    '/pair' => _pairDeadline,
    '/sync/hello' => _helloDeadline,
    '/sync/revoke' => _revokeDeadline,
    pingPath => _pingDeadline,
    _ => _dataDeadline,
  };

  /// Routes one already-authenticated request, over the same table that chose
  /// its lane.
  ///
  /// [peerDeviceId] is null only for `/pair`, the one route that answers before
  /// any authentication exists. The authentication decision itself is made once,
  /// at the loop (see [_serve]) — not here as well.
  Future<void> _route(
    HttpRequest request,
    String? peerDeviceId,
    SyncAdmission admission,
  ) async {
    final match = _classify(request.method, request.uri.path);
    if (match == null) {
      _safeRespond(request, HttpStatus.notFound, {'error': 'not_found'});
      return;
    }
    final route = match.$1;
    if (route == _Route.pair) {
      await _handlePair(request, admission);
      return;
    }
    final peer = peerDeviceId;
    if (peer == null) {
      _safeRespond(request, HttpStatus.notFound, {'error': 'not_found'});
      return;
    }
    switch (route) {
      case _Route.ping:
        // Answered at the loop, on its own lane: it never reaches this method,
        // and the arm is here so the switch stays exhaustive over the table.
        _safeRespond(request, HttpStatus.notFound, {'error': 'not_found'});
      case _Route.pair:
        // Handled above, before the peer is needed: pairing has no secret yet.
        _safeRespond(request, HttpStatus.notFound, {'error': 'not_found'});
      case _Route.hello:
        // A pre-v18 caller gets the existing update-both-devices refusal.
        if (request.method == 'POST') {
          await admission.io(() => request.drain<void>());
          _respondJson(
            request,
            HttpStatus.conflict,
            const SyncHelloRefusal(
              SyncRefusalReason.protocolUnknown,
              'WebSocket required',
            ).toJson(),
          );
        } else {
          _safeRespond(request, HttpStatus.methodNotAllowed, {
            'error': 'upgrade_required',
          });
        }
      case _Route.revoke:
        await _handleRevoke(request, peer, admission);
      case _Route.file:
        await _handleFile(request, peer, admission);
      case _Route.blob:
        await _handleBlob(request, peer, admission);
    }
  }

  /// /sync/* authentication: the caller must name a paired device and present
  /// that peer's pairing-established secret. Compared in constant time so the
  /// comparison itself leaks nothing.
  String? _authenticatedPeer(HttpRequest request) {
    final deviceId = request.headers.value(deviceHeader);
    final token = request.headers.value(tokenHeader);
    if (deviceId == null || token == null) return null;
    final expected = _peerSecrets[deviceId];
    if (expected == null || expected.isEmpty) return null;
    return syncSecretsMatch(expected, token) ? deviceId : null;
  }

  /// Path prefix of the blob route: `/sync/blob/<sha256>`.
  static const blobPathPrefix = '/sync/blob/';

  /// The file route: one advertised `(kind, root, relative path)` per request,
  /// streamed back as bytes. A POST rather than a GET because the request has a
  /// body (the triple) and a path that must not be squeezed into a URL: a file
  /// path holds spaces, `#`, `%` and non-ASCII, and every one of them would be
  /// an encoding question on one side and a decoding bug on the other.
  ///
  /// One route for every root kind, with the kind in the body: the two roots
  /// move bytes identically, and a second route would be a second place for the
  /// landing rules to drift.
  static const String filePath = '/sync/file';

  /// The push direction of the same route (slice 23): the initiator streams the
  /// bytes of one file this device asked for. The triple travels in headers —
  /// base64url for the two ids and the path, whose spaces, `#`, `%` and
  /// non-ASCII would each be an encoding question in a header — and the body is
  /// the raw file, so a large one streams through instead of being buffered as
  /// JSON.
  static const String fileKindHeader = 'x-sync-file-kind';
  static const String fileRootHeader = 'x-sync-root';
  static const String fileRelPathHeader = 'x-sync-path';

  /// The push direction of the blob route (slice 24). The hash travels in the
  /// path — it is the request's whole subject — and the entry's kind and key
  /// travel beside it, because the receiver has to find *the entry it asked
  /// about* rather than guess which target a hash belongs to when the same
  /// content sits under two names. The key is base64url for the same reason a
  /// workspace path is: it is a URI, and a header has no place to put an
  /// encoding question.
  static const String blobKindHeader = 'x-sync-blob-kind';
  static const String blobKeyHeader = 'x-sync-blob-key';

  /// Whether [value] is the 64-hex shape a deviceId has always had. The
  /// tailcat address is the transport identity now, but a deviceId still keys
  /// peer records, checkpoints and the merge tie-break, so a malformed one is a
  /// client error before it reaches any file.
  static bool _isDeviceId(String value) =>
      RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  Future<void> _handlePair(HttpRequest request, SyncAdmission admission) async {
    if (request.method != 'POST') {
      _safeRespond(request, HttpStatus.methodNotAllowed, {
        'error': 'post_only',
      });
      return;
    }
    // /pair is the one route that answers before any authentication, so its
    // body is the only unauthenticated input this listener ever folds into
    // memory: a pairing request is metadata plus an address (a few KB), and
    // anything past the cap is answered, not buffered.
    final Map<String, dynamic>? body;
    try {
      body = await _readJson(request, admission, maxBytes: _pairMaxBodyBytes);
    } on _RequestBodyTooLarge {
      _safeRespond(request, HttpStatus.requestEntityTooLarge, {
        'error': 'body_too_large',
      });
      return;
    }
    if (body == null) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_json'});
      return;
    }
    final SyncPairRequest pairRequest;
    try {
      pairRequest = SyncPairRequest.fromJson(body);
    } catch (_) {
      // Malformed but authenticated-shape JSON: a 4xx answer, not a 500 with
      // the server's stack trace in the log.
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_request'});
      return;
    }
    if (!_isDeviceId(pairRequest.deviceId) ||
        !looksLikeTailcatAddress(pairRequest.address)) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_request'});
      return;
    }
    final answer = await handler.handlePair(pairRequest, admission: admission);
    if (answer == null) {
      _safeRespond(request, HttpStatus.forbidden, {'error': 'invalid_pin'});
      return;
    }
    _respondJson(request, HttpStatus.ok, answer.toJson());
  }

  Future<void> _upgrade(
    HttpServer server,
    HttpRequest request,
    String peer,
    void Function(Future<void> Function()) enqueue,
  ) async {
    try {
      final socket = await WebSocketTransformer.upgrade(
        request,
        maxPayloadLength: SyncFrame.maxBytes,
      );
      if (_server != server || _authenticatedPeer(request) != peer) {
        socket.close().ignore();
        return;
      }
      _channels.remove(peer)?.close();
      final channel = _SessionChannel(this, peer, socket, enqueue);
      _channels[peer] = channel;
      channel.start();
    } catch (_) {
      // The HTTP connection may have gone away during the upgrade.
    }
  }

  /// One blob, in either direction.
  ///
  /// `GET` streams the content this device published for the hash. `PUT` is the
  /// other direction (slice 24): the initiator pushing a blob this device asked
  /// for because it could not fetch it. The handler resolves which local file
  /// (if any) backs a served hash. A peer-supplied file entry is only ever
  /// remembered for a managed blob root — that bounds *where* a request may name
  /// a file from, not *what* the file is: the peer supplies the digest with the
  /// path, so the resolution also proves the bytes hash to the requested value.
  /// A managed root is not content verification (ADR-0003, the read-scope
  /// amendment).
  Future<void> _handleBlob(
    HttpRequest request,
    String peerDeviceId,
    SyncAdmission admission,
  ) async {
    if (request.method == 'PUT') {
      await _receiveBlob(request, peerDeviceId, admission);
      return;
    }
    if (request.method != 'GET') {
      _safeRespond(request, HttpStatus.methodNotAllowed, {
        'error': 'get_or_put',
      });
      return;
    }
    final hash = Uri.decodeComponent(
      request.uri.path.substring(blobPathPrefix.length),
    );
    if (!isBlobHash(hash)) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_hash'});
      return;
    }
    final file = await admission.io(
      () => handler.handleFetchBlob(peerDeviceId, hash, admission: admission),
    );
    await _streamFile(
      request,
      file,
      admission: admission,
      error: 'blob_unavailable',
    );
  }

  /// Receives one pushed blob. The hash is the route's subject, the entry's
  /// kind and key are in headers, and the body is the raw bytes with a declared
  /// length — nothing is buffered as JSON, so an attachment streams through.
  Future<void> _receiveBlob(
    HttpRequest request,
    String peerDeviceId,
    SyncAdmission admission,
  ) async {
    if (request.headers.value(HttpHeaders.contentEncodingHeader) != null) {
      // The bytes are the content the hash names; a coded body would have to be
      // decoded before its length or its digest meant anything.
      _safeRespond(request, HttpStatus.badRequest, {'error': 'unencoded_only'});
      return;
    }
    final hash = Uri.decodeComponent(
      request.uri.path.substring(blobPathPrefix.length),
    );
    final kind = request.headers.value(blobKindHeader);
    final key = _decodedHeader(request, blobKeyHeader);
    final size = request.contentLength;
    if (!isBlobHash(hash) ||
        kind == null ||
        !SyncBlobEntry.kinds.contains(kind) ||
        key == null ||
        key.isEmpty) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_request'});
      return;
    }
    if (size < 0) {
      // A chunked push declares no length, and the length is part of what the
      // receiver checks a file blob against.
      _safeRespond(request, HttpStatus.lengthRequired, {
        'error': 'length_required',
      });
      return;
    }
    final channel = _channels[peerDeviceId];
    channel?.beginExternalBeat();
    try {
      final landed = await handler.handlePutBlob(
        peerDeviceId,
        hash,
        kind: kind,
        key: key,
        size: size,
        // The body is the one await here that can hang forever: a peer that
        // sends a length and then stops arriving. Wrapped so the handler's own
        // read throws at the budget instead of holding the lane.
        body: admission.ioStream(request),
        admission: admission,
      );
      await _respondNoContent(
        request,
        landed ? HttpStatus.noContent : HttpStatus.notFound,
      );
    } finally {
      channel?.endExternalBeat();
    }
  }

  /// One file, in either direction.
  ///
  /// `POST` streams back a file this device advertised to the caller. The triple
  /// is resolved by the handler against the table it walked and published; a
  /// triple it did not advertise — including one whose file changed since the
  /// walk — is answered 404, which the caller counts as an unapplied file and
  /// retries next session.
  ///
  /// `PUT` is the other direction: the initiator pushing a file this device
  /// asked for, because it could not fetch it (slice 23).
  Future<void> _handleFile(
    HttpRequest request,
    String peerDeviceId,
    SyncAdmission admission,
  ) async {
    if (request.method == 'PUT') {
      await _receiveFile(request, peerDeviceId, admission);
      return;
    }
    if (request.method != 'POST') {
      _safeRespond(request, HttpStatus.methodNotAllowed, {
        'error': 'post_or_put',
      });
      return;
    }
    final body = await _readJson(
      request,
      admission,
      maxBytes: _fileMaxBodyBytes,
    );
    if (body == null) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_json'});
      return;
    }
    final kind = SyncFileRootKind.tryParse(body['kind']);
    final rootId = body['root'];
    final relPath = body['path'];
    if (kind == null ||
        rootId is! String ||
        rootId.isEmpty ||
        relPath is! String ||
        relPath.isEmpty) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_request'});
      return;
    }
    final file = await admission.io(
      () => handler.handleFetchFile(
        peerDeviceId,
        kind,
        rootId,
        relPath,
        admission: admission,
      ),
    );
    await _streamFile(
      request,
      file,
      admission: admission,
      error: 'file_unavailable',
    );
  }

  /// Receives one pushed file. The metadata is in the headers and the bytes are
  /// the body, so nothing is buffered and the declared length is what the
  /// handler checks the file against.
  Future<void> _receiveFile(
    HttpRequest request,
    String peerDeviceId,
    SyncAdmission admission,
  ) async {
    if (request.headers.value(HttpHeaders.contentEncodingHeader) != null) {
      // The body is bytes, not a codec: a compressed one would have to be
      // decompressed before its length means anything, and the length is the
      // whole check.
      _safeRespond(request, HttpStatus.badRequest, {'error': 'unencoded_only'});
      return;
    }
    final kind = SyncFileRootKind.tryParse(
      request.headers.value(fileKindHeader),
    );
    final rootId = _decodedHeader(request, fileRootHeader);
    final relPath = _decodedHeader(request, fileRelPathHeader);
    final size = request.contentLength;
    if (kind == null ||
        rootId == null ||
        rootId.isEmpty ||
        relPath == null ||
        relPath.isEmpty) {
      _safeRespond(request, HttpStatus.badRequest, {'error': 'bad_request'});
      return;
    }
    if (size < 0) {
      // A chunked push declares no length, and this route exists to check the
      // bytes against a length that was agreed in advance.
      _safeRespond(request, HttpStatus.lengthRequired, {
        'error': 'length_required',
      });
      return;
    }
    final channel = _channels[peerDeviceId];
    channel?.beginExternalBeat();
    try {
      final landed = await handler.handlePutFile(
        peerDeviceId,
        kind,
        rootId,
        relPath,
        size: size,
        body: admission.ioStream(request),
        admission: admission,
      );
      await _respondNoContent(
        request,
        landed ? HttpStatus.noContent : HttpStatus.notFound,
      );
    } finally {
      channel?.endExternalBeat();
    }
  }

  /// One header's base64url-decoded UTF-8 value, or null when it is absent or
  /// not that. Peer input, so it never throws.
  static String? _decodedHeader(HttpRequest request, String name) {
    final raw = request.headers.value(name);
    if (raw == null || raw.isEmpty) return null;
    try {
      return utf8.decode(base64Url.decode(raw));
    } catch (_) {
      return null;
    }
  }

  /// One file, streamed with its length. A refusal (null or a file that
  /// vanished) is a 404 with [error] as its code; a peer that hangs up
  /// mid-stream is not an error this side can act on.
  Future<void> _streamFile(
    HttpRequest request,
    File? file, {
    required SyncAdmission admission,
    required String error,
  }) async {
    if (file == null || !await file.exists()) {
      _safeRespond(request, HttpStatus.notFound, {'error': error});
      return;
    }
    try {
      final length = await file.length();
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType.binary;
      request.response.headers.set(HttpHeaders.contentLengthHeader, '$length');
      // A peer that stops reading never completes `addStream`, so this is the
      // await that would hold the read lane forever without the budget.
      await admission.io(
        () => request.response.addStream(admission.ioStream(file.openRead())),
      );
      await admission.io(() => request.response.close());
    } on SyncAdmissionLost {
      // The budget died mid-file, and the status line went out as `200` with the
      // full length before the first chunk did: no 504 can follow it now, and
      // `_serveOne`'s arm never runs because this method returns normally. What
      // the peer holds is a truncated body under a 200 — its client reads that
      // as a stream error and re-fetches, which is the retry this side wants.
      // (An earlier note here claimed the peer "was told 504"; it was not, and
      // the status is decided before the first await for exactly that reason.)
      try {
        await request.response.close().timeout(const Duration(seconds: 5));
      } catch (_) {}
    } catch (_) {
      // The peer hung up mid-stream; nothing to salvage.
      try {
        await request.response.close().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  /// Unpair propagation. The auth gate already proved the caller holds the
  /// paired secret, so this is the minimal "forget me" — one status, no body
  /// semantics to version.
  Future<void> _handleRevoke(
    HttpRequest request,
    String peerDeviceId,
    SyncAdmission admission,
  ) async {
    if (request.method != 'POST') {
      _safeRespond(request, HttpStatus.methodNotAllowed, {
        'error': 'post_only',
      });
      return;
    }
    await handler.handleRevoke(peerDeviceId, admission: admission);
    _safeRespond(request, HttpStatus.ok, {'revoked': true});
  }

  // ---- codecs ----

  /// Cap on a `/pair` request body. The route is reachable without a pairing,
  /// so this is the one body an unauthenticated host controls; a real pairing
  /// request (device metadata plus the initiator's address) is a few KB.
  static const int _pairMaxBodyBytes = 64 * 1024;

  // The cap on an authenticated `/sync/*` JSON body, counted after
  // decompression, is [kSyncMaxBodyBytes]. It lives in `sync_limits.dart`
  // because the client's push budget is derived from it: a sender that built a
  // body this side refuses would stall the pair for good.

  /// Cap on a workspace file request body: one workspace id and one relative
  /// path. A path can be long, but nothing legitimate here is a kilobyte.
  static const int _fileMaxBodyBytes = 64 * 1024;

  /// Reads and decodes one JSON object body. Null means the body was not a
  /// decodable JSON object (the caller answers 400). A body whose wire or
  /// decompressed size exceeds [maxBytes] throws [_RequestBodyTooLarge]
  /// instead — only after the body has been read to the end (an HttpRequest
  /// allows a single listen, and abandoning it mid-stream aborts the
  /// connection before the refusal can be delivered), while nothing past the
  /// cap is buffered.
  ///
  /// The read is *not* wrapped in the admission's stream deadline, and that is
  /// deliberate. Cancelling a request body's subscription makes the server drop
  /// the connection, which takes the 504 down with it — a peer that announces a
  /// length and then stalls still deserves to be told the request is over (the
  /// half-sent `/pair` case is exactly this). Such a route opens no beat and
  /// commits nothing before its body is parsed, so an abandoned read leaves no
  /// state behind; the route's own `io()` is what returns the 504. Bodies that
  /// stream *inside* a handler (the two `PUT`s) are bounded with `ioStream`,
  /// where unwinding matters and a peer that is not reading its own upload is
  /// not owed an answer.
  Future<Map<String, dynamic>?> _readJson(
    HttpRequest request,
    SyncAdmission admission, {
    int? maxBytes,
  }) async {
    final buffer = <int>[];
    var received = 0;
    var tooLarge = false;
    try {
      final source = request.headers.value('content-encoding') == 'gzip'
          ? gzip.decoder.bind(request)
          : request;
      await for (final chunk in source) {
        received += chunk.length;
        if (maxBytes != null && received > maxBytes) {
          if (!tooLarge) buffer.clear();
          tooLarge = true;
          continue;
        }
        buffer.addAll(chunk);
      }
    } catch (_) {
      return null;
    }
    // A body that finished arriving after the deadline took the request must not
    // reach its handler: the peer has been told the request is over.
    admission.check();
    if (tooLarge) throw const _RequestBodyTooLarge();
    try {
      return jsonDecode(utf8.decode(buffer)) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  void _respondJson(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) {
    _safeRespond(request, status, body);
  }

  /// A status line and nothing else. 204 forbids a body, and the probe's whole
  /// answer is the status: the caller measures the round trip itself.
  Future<void> _respondNoContent(HttpRequest request, int status) async {
    try {
      request.response.statusCode = status;
      request.response.headers.removeAll(HttpHeaders.contentEncodingHeader);
      request.response.headers.contentType = null;
      request.response.headers.contentLength = 0;
      await request.response.close();
    } catch (_) {
      // The peer hung up first; nothing to salvage.
    }
  }

  void _safeRespond(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) {
    try {
      final bytes = gzip.encode(utf8.encode(jsonEncode(body)));
      request.response.statusCode = status;
      request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      request.response.headers.contentType = ContentType.json;
      request.response.add(bytes);
      request.response.close();
    } catch (_) {
      // The peer hung up mid-response; nothing to salvage.
    }
  }
}

/// Raised by `_readJson` when a body exceeded its cap. A class of its own so
/// the size refusal can surface as 413 while every other malformed body stays
/// a 400.
class _RequestBodyTooLarge implements Exception {
  const _RequestBodyTooLarge();
}

/// Whether two secrets are equal, in time independent of how much of [a]
/// matches.
///
/// A plain `==` (or a byte comparison that returns on the first mismatch)
/// finishes sooner the earlier the difference is: an attacker who can time the
/// answer learns the matching prefix a character at a time, which turns a
/// 32-byte secret into a sequence of trivial guesses. The whole length is
/// always read, and the result is the OR of every byte's difference.
///
/// One implementation, two callers: the per-peer secret that authenticates
/// every `/sync/*` request, and the pairing PIN (a 6-digit code is short enough
/// that a timing oracle would matter far more than for a 32-byte secret).
bool syncSecretsMatch(String a, String b) {
  final left = utf8.encode(a);
  final right = utf8.encode(b);
  if (left.length != right.length) return false;
  var difference = 0;
  for (var index = 0; index < left.length; index++) {
    difference |= left[index] ^ right[index];
  }
  return difference == 0;
}

/// A request the handler refuses *before* touching any session state, carrying
/// the status the peer should read it as.
///
/// [SyncServerHandler] returns payloads, not status lines, so a beat that
/// belongs to no session could previously only be reported by throwing a
/// `StateError` — which the server answered as a 500 and the peer classified as
/// an internal error, naming neither the session nor the fix. A refusal the peer
/// can act on has to name itself.
class SyncRequestRefusal implements Exception {
  const SyncRequestRefusal(this.statusCode, this.error);

  /// A fetch beat that arrived before the push it belongs to.
  ///
  /// The responder's workspace ledger is what the push beat produced, so
  /// answering the fetch without it would advance the checkpoint with an *empty*
  /// ledger — which the content plan reads as "we never agreed about these
  /// files" and re-transfers, and which reads a file this device deleted as a
  /// file the peer never had.
  const SyncRequestRefusal.pushRequired()
    : statusCode = HttpStatus.conflict,
      error = 'push_required';

  /// The beat belongs to no live session for this peer: it was never accepted
  /// here, or it has already ended (see the engine's session sweeps).
  const SyncRequestRefusal.sessionMissing()
    : statusCode = HttpStatus.conflict,
      error = 'sync_session_missing';

  /// The session this beat belongs to was cancelled here by the user. The peer
  /// must report a cancellation, not a failure: the code is how it can tell the
  /// two apart when the session it was driving is gone.
  const SyncRequestRefusal.sessionCancelled()
    : statusCode = HttpStatus.conflict,
      error = 'sync_session_cancelled';

  final int statusCode;
  final String error;

  @override
  String toString() => 'SyncRequestRefusal($statusCode): $error';
}
