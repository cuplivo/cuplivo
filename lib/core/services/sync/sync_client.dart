import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import 'sync_identity.dart';
import 'sync_models.dart';
import 'sync_server.dart';
import 'sync_store.dart';
import 'sync_transport.dart';

/// Collects the single digest a chunked hash conversion produces.
class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest data) => value = data;

  @override
  void close() {}
}

/// Raised when the peer answers a request with a refusal or an error status.
class SyncClientException implements Exception {
  final String message;
  final int? statusCode;
  const SyncClientException(this.message, {this.statusCode});

  @override
  String toString() => 'SyncClientException($statusCode): $message';
}

/// A transfer's budget ran out between two awaits.
///
/// A class of its own so the expiry is recognisable where it is thrown
/// (`left()`), rather than being reported as a peer refusal: the request must be
/// aborted on this path exactly as on a timed-out await, and `_transfer` cannot
/// see an exception it cannot name.
class _TransferBudgetSpent implements Exception {
  const _TransferBudgetSpent();
}

/// Default request budgets. The control beats are cheap over a warm tunnel; the
/// data beats are sized for a large push.
const Duration kSyncHelloDeadline = Duration(seconds: 60);
const Duration kSyncDataDeadline = Duration(minutes: 20);
const Duration kSyncBlobDeadline = Duration(minutes: 15);

/// Budget for one liveness probe over the tunnel. A relayed path is slow, not
/// gone, so this is not the old LAN ping budget: a probe that falsely answers
/// "offline" paints the card wrong.
const Duration kSyncPingDeadline = Duration(seconds: 30);

/// Budget for the pairing round: one control request against a device the user
/// is standing in front of, so the provider's `unreachable` wording stays
/// reachable instead of an `await` that never settles.
const Duration kSyncPairDeadline = Duration(seconds: 60);

/// The result of a hello: either the peer's hello or its refusal.
class SyncHelloOutcome {
  final SyncHello? hello;
  final SyncHelloRefusal? refusal;
  const SyncHelloOutcome(this.hello, this.refusal);
}

/// HTTP client for sync over the tailcat tunnel, with the app-layer pairing
/// authentication.
///
/// The tunnel authenticates and encrypts the peer; this client proves the
/// *pairing*: every request names this device and carries the per-peer secret
/// minted at pairing. The two exist as separate layers because the tunnel is
/// addressed by a capability (the tailcat address) while the pairing is the
/// user's authorization — a device that learns the address still cannot read a
/// byte of sync without the secret.
///
/// There is deliberately no URL per peer: a session's HTTP client is built for
/// one address, and its URL host is a fixed surrogate, so the address never
/// appears in a URL, a log line or an `HttpException`.
class SyncClient {
  SyncClient({required this.identity, required this.transport, this.myAddress});

  final SyncDeviceIdentity identity;
  final SyncTransport transport;

  /// This device's own tailcat address, advertised in the pairing request so
  /// the responder can dial back. Null while the listener is down.
  String? myAddress;

  static const _baseUrl = 'http://$kSyncTunnelUrlHost:$kSyncTunnelPort';

  /// Pairs with the device at [address] showing [pin]. [expectedDeviceId] is
  /// the QR's device identity; the answer must name the same device, which is
  /// the check that makes a scanned code bind to one device's address.
  Future<SyncPairAnswer> pair({
    required String address,
    required String pin,
    String? expectedDeviceId,
    Duration deadline = kSyncPairDeadline,
  }) async {
    final myAddress = this.myAddress;
    if (myAddress == null) {
      throw const SyncClientException('pair_listener_unavailable');
    }
    final client = transport.httpClientFor(address);
    try {
      final request = await client
          .postUrl(Uri.parse('$_baseUrl/pair'))
          .timeout(deadline);
      request.headers.contentType = ContentType.json;
      _writeJson(request, {
        'pin': pin,
        'deviceId': identity.deviceId,
        'deviceName': identity.name,
        'platform': _platformTag(),
        'address': myAddress,
      });
      final response = await request.close().timeout(deadline);
      final body = await _readJson(response).timeout(deadline);
      if (response.statusCode != HttpStatus.ok) {
        final error = body?['error'];
        throw SyncClientException(
          error is String ? error : 'pair_failed',
          statusCode: response.statusCode,
        );
      }
      if (body == null) {
        throw const SyncClientException('pair_malformed_response');
      }
      // The answer is remote input that becomes a record key and a file name.
      // Validate it here, before the engine can save anything: a deviceId that
      // is not the 64-hex shape must never reach `SyncStore`.
      final rawDeviceId = body['deviceId'];
      final rawSecret = body['secret'];
      if (rawDeviceId is! String || rawSecret is! String || rawSecret.isEmpty) {
        throw const SyncClientException('pair_malformed_response');
      }
      final deviceId = rawDeviceId.toLowerCase();
      if (!isSyncDeviceId(deviceId)) {
        throw const SyncClientException('pair_malformed_response');
      }
      final deviceName = body['deviceName'];
      final platform = body['platform'];
      final answer = SyncPairAnswer(
        deviceId: deviceId,
        deviceName: deviceName is String ? deviceName : '',
        platform: platform is String ? platform : '',
        secret: rawSecret,
      );
      if (expectedDeviceId != null &&
          answer.deviceId != expectedDeviceId.toLowerCase()) {
        // The address answered as a different device than the QR named. That
        // is not a retry: the scanned code and the dialed address disagree.
        throw const SyncClientException(
          'pair_identity_mismatch',
          statusCode: HttpStatus.forbidden,
        );
      }
      return answer;
    } finally {
      client.close(force: true);
    }
  }

  /// Opens one bounded session against [peer], reusing or creating the tunnel
  /// to its stored address.
  ///
  /// The instance exists so a test can hand in a fake transport and exercise
  /// every beat without the native library; the HTTP shape is the production
  /// one (`http://tailcat:<port>` through the tunnel's connection factory).
  SyncClientSession openSession(
    SyncPeerRecord peer, {
    Duration helloDeadline = kSyncHelloDeadline,
    Duration dataDeadline = kSyncDataDeadline,
    Duration blobDeadline = kSyncBlobDeadline,
    Duration pingDeadline = kSyncPingDeadline,
  }) {
    return SyncClientSession(
      transport.httpClientFor(peer.address),
      _baseUrl,
      deviceId: identity.deviceId,
      token: peer.secret,
      helloDeadline: helloDeadline,
      dataDeadline: dataDeadline,
      blobDeadline: blobDeadline,
      pingDeadline: pingDeadline,
    );
  }

  /// Tells [peer] this device no longer holds the pairing. Best effort by
  /// design: the local record is already gone when this runs, and a peer that
  /// cannot be told refuses this device's next session as unpaired anyway.
  Future<void> revoke({required SyncPeerRecord peer}) async {
    final client = transport.httpClientFor(peer.address);
    try {
      final request = await client
          .postUrl(Uri.parse('$_baseUrl/sync/revoke'))
          .timeout(_revokeTimeout);
      request.headers.set(SyncServer.deviceHeader, identity.deviceId);
      request.headers.set(SyncServer.tokenHeader, peer.secret);
      request.headers.contentType = ContentType.json;
      request.add(const []);
      final response = await request.close().timeout(_revokeTimeout);
      await response.drain<void>().timeout(_revokeTimeout);
      if (response.statusCode != HttpStatus.ok) {
        throw SyncClientException(
          'revoke_failed',
          statusCode: response.statusCode,
        );
      }
    } finally {
      client.close(force: true);
    }
  }

  static const _revokeTimeout = Duration(seconds: 5);

  static String _platformTag() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  static void _writeJson(HttpClientRequest request, Map<String, dynamic> body) {
    final bytes = gzip.encode(utf8.encode(jsonEncode(body)));
    request.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
    request.headers.contentType = ContentType.json;
    request.add(bytes);
  }

  static Future<Map<String, dynamic>?> _readJson(
    HttpClientResponse response,
  ) async {
    // Every JSON answer this server writes is gzipped (a hello or a plan is
    // large even when the session is small). `HttpClient` normally decodes that
    // itself and leaves the `content-encoding: gzip` header in place, so the
    // header cannot decide this: asking `compressionState` is what distinguishes
    // "already decoded" from "a client that opted out of decoding".
    final gzipped =
        response.compressionState ==
        HttpClientResponseCompressionState.compressed;
    final Stream<List<int>> bytes = gzipped
        ? response.transform(gzip.decoder)
        : response;
    final text = await bytes.transform(utf8.decoder).join();
    if (text.isEmpty) return null;
    try {
      return jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }
}

/// One bounded sync session from the initiator's side.
///
/// Every request runs under a deadline. A peer that does not answer within one
/// is not slow — it is gone (the tunnel dropped, the process was killed).
/// Without a deadline the caller's `await` never settles: the provider's
/// `busyDeviceIds` would stay set and automatic rounds would stop for the life
/// of the process. The deadlines are injectable so a test can drive the
/// stalled-peer paths without waiting one out.
class SyncClientSession {
  SyncClientSession(
    this._client,
    this._baseUrl, {
    required String deviceId,
    required String token,
    this.helloDeadline = kSyncHelloDeadline,
    this.dataDeadline = kSyncDataDeadline,
    this.blobDeadline = kSyncBlobDeadline,
    this.pingDeadline = kSyncPingDeadline,
  }) : // Public names omit the private-field prefix (ChatService convention).
       // ignore: prefer_initializing_formals
       _deviceId = deviceId,
       // ignore: prefer_initializing_formals
       _token = token;

  final HttpClient _client;
  final String _baseUrl;
  final String _deviceId;
  final String _token;

  /// Budget for the control beats: the hello carries a manifest, nothing more.
  final Duration helloDeadline;

  /// Budget for a push or a fetch: rows for every conversation in play.
  final Duration dataDeadline;

  /// Budget for one blob: a file up to the import cap, or a skill's zip.
  final Duration blobDeadline;

  /// Budget for one liveness probe.
  final Duration pingDeadline;

  /// One authenticated liveness probe: a request answered with a bare 204.
  ///
  /// The value is the *answer*, not the body: success means the address
  /// answered **and** the peer still recognises this device's pairing secret,
  /// which is the pair of facts a sync will need. Idempotent — the listener
  /// writes nothing — so the caller may repeat it as often as it likes, and
  /// the caller measures the elapsed time itself.
  ///
  /// A 503 (`ping_busy`) is not a verdict: the listener is saturated, so the
  /// answer says nothing about the peer. It is reported as its own code so the
  /// caller keeps whatever it already knew instead of painting the peer
  /// offline.
  Future<void> ping() async {
    final request = await _client.postUrl(
      Uri.parse('$_baseUrl${SyncServer.pingPath}'),
    );
    _authenticate(request);
    request.contentLength = 0;
    final response = await request.close().timeout(pingDeadline);
    await response.drain<void>().timeout(pingDeadline);
    switch (response.statusCode) {
      case HttpStatus.noContent:
        return;
      case HttpStatus.serviceUnavailable:
        throw SyncClientException(
          'ping_busy',
          statusCode: HttpStatus.serviceUnavailable,
        );
      case HttpStatus.unauthorized:
        // This device's pairing is gone over there; the peer answered, which
        // is still an answer.
        throw SyncClientException(
          'not_paired',
          statusCode: HttpStatus.unauthorized,
        );
      default:
        throw SyncClientException(
          'ping_failed',
          statusCode: response.statusCode,
        );
    }
  }

  Future<SyncHelloOutcome> hello(SyncHello mine) async {
    final response = await _post(
      '/sync/hello',
      mine.toJson(),
    ).timeout(helloDeadline);
    final body = await SyncClient._readJson(response).timeout(helloDeadline);
    if (response.statusCode == HttpStatus.conflict && body != null) {
      return SyncHelloOutcome(null, SyncHelloRefusal.fromJson(body));
    }
    if (response.statusCode == HttpStatus.unauthorized) {
      // The peer's auth gate refused our secret: from this side the pairing
      // is gone — unpaired over there, or re-paired with a rotated secret.
      // Surfacing it as a refusal keeps the localized wording reachable
      // instead of a raw `SyncClientException(401)` on the peer card.
      return const SyncHelloOutcome(
        null,
        SyncHelloRefusal(SyncRefusalReason.notPaired, 'unauthenticated'),
      );
    }
    if (response.statusCode != HttpStatus.ok || body == null) {
      throw SyncClientException(
        (body?['error'] ?? 'hello_failed').toString(),
        statusCode: response.statusCode,
      );
    }
    return SyncHelloOutcome(SyncHello.fromJson(body), null);
  }

  /// Fetches the conversation subtrees and business rows the peer owes this
  /// device. Runs even for an empty request: the responder finalises its own
  /// plan (deletions, checkpoint, report) inside this beat.
  Future<SyncDeltaBatch> fetchSubtrees(SyncFetchRequest request) async {
    final response = await _post(
      '/sync/subtrees',
      request.toJson(),
    ).timeout(dataDeadline);
    final body = await SyncClient._readJson(response).timeout(dataDeadline);
    if (response.statusCode != HttpStatus.ok || body == null) {
      throw SyncClientException(
        (body?['error'] ?? 'fetch_failed').toString(),
        statusCode: response.statusCode,
      );
    }
    return SyncDeltaBatch.fromJson(body);
  }

  /// Sends this device's changed conversation subtrees and business rows.
  /// The answer is an acknowledgement, not a receipt: the responder reports
  /// what it deferred, and only confirmed state may advance the checkpoint.
  Future<SyncApplyAck> pushDelta(SyncDeltaBatch batch) async {
    final response = await _put(
      '/sync/subtrees',
      batch.toJson(),
    ).timeout(dataDeadline);
    final body = await SyncClient._readJson(response).timeout(dataDeadline);
    if (response.statusCode != HttpStatus.ok || body == null) {
      throw SyncClientException(
        (body?['error'] ?? 'push_failed').toString(),
        statusCode: response.statusCode,
      );
    }
    return SyncApplyAck.fromJson(body);
  }

  /// Streams one blob into [destination]. A file blob is hashed while it
  /// writes and refused when the digest does not match [entry]'s content hash.
  ///
  /// A skill-directory entry is *not* byte-verified: its hash describes the
  /// unpacked tree (see `SkillDirectorySync`), and the zip bytes have no
  /// published digest of their own. That entry is verified by re-hashing the
  /// extracted directory before it is swapped in, which is strictly stronger
  /// than a transport checksum. Returns the received byte size; [destination]
  /// is deleted on any failure.
  Future<int> fetchBlob(SyncBlobEntry entry, File destination) async {
    final request = await _client.getUrl(
      Uri.parse('$_baseUrl${SyncServer.blobPathPrefix}${entry.contentHash}'),
    );
    _authenticate(request);
    final response = await request.close().timeout(blobDeadline);
    if (response.statusCode != HttpStatus.ok) {
      // Drain so the connection can be reused/closed cleanly — bounded, because
      // a body that never ends is the same stalled peer one step later.
      await response.drain<void>().timeout(blobDeadline);
      throw SyncClientException(
        'blob_unavailable',
        statusCode: response.statusCode,
      );
    }
    final digestSink = _DigestSink();
    final conversion = crypto.sha256.startChunkedConversion(digestSink);
    var received = 0;
    final sink = destination.openWrite();
    try {
      // A stream that goes silent is the stalled-peer case: inactivity, not
      // total size, is what a blob transfer must not wait out forever.
      await for (final chunk in response.timeout(blobDeadline)) {
        conversion.add(chunk);
        received += chunk.length;
        sink.add(chunk);
      }
      conversion.close();
      await sink.flush();
      await sink.close();
    } catch (_) {
      await sink.close();
      await _deleteQuietly(destination);
      rethrow;
    }
    final mustVerifyBytes = entry.kind == SyncBlobEntry.kindFile;
    if (mustVerifyBytes && digestSink.value?.toString() != entry.contentHash) {
      await _deleteQuietly(destination);
      throw const SyncClientException('blob_digest_mismatch');
    }
    return received;
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Streams one workspace file into [destination] (slice 18).
  ///
  /// [workspaceId] and [relPath] name a file the peer advertised in its table
  /// for this session; anything else is refused there. There is no content hash
  /// to verify against — a workspace file's identity is its size and mtime, and
  /// the caller checks the size after landing (a truncated body throws here,
  /// because the response carries its length).
  Future<int> fetchWorkspaceFile({
    required String workspaceId,
    required String relPath,
    required File destination,
  }) async {
    final request = await _client.postUrl(
      Uri.parse('$_baseUrl${SyncServer.workspaceFilePath}'),
    );
    _authenticate(request);
    SyncClient._writeJson(request, {'ws': workspaceId, 'path': relPath});
    final response = await request.close().timeout(blobDeadline);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().timeout(blobDeadline);
      throw SyncClientException(
        'workspace_file_unavailable',
        statusCode: response.statusCode,
      );
    }
    var received = 0;
    final sink = destination.openWrite();
    try {
      // Inactivity, not total size, is what a transfer must not wait out
      // forever: a stalled stream is a peer that went away mid-file.
      await for (final chunk in response.timeout(blobDeadline)) {
        received += chunk.length;
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
    } catch (_) {
      await sink.close();
      await _deleteQuietly(destination);
      rethrow;
    }
    return received;
  }

  /// One pushed transfer, from its first byte to its last drain, under **one**
  /// budget.
  ///
  /// `addStream` used to sit outside every timer: a peer that stopped reading a
  /// 200 MB upload left this `await` pending forever, and the session's own
  /// `busyDeviceIds` with it. A per-await `.timeout` is not the fix either — the
  /// budget belongs to the transfer, so a peer that reads a byte a minute is as
  /// gone as one that reads nothing.
  ///
  /// The request is *aborted* when the budget runs out, whichever way it ran
  /// out. `.timeout` alone only stops waiting: the socket stays open, the peer
  /// keeps the connection, and this session's next request queues behind it.
  /// The budget can also be found already spent by the *next* `left()` — an
  /// await can complete in the same turn its timer would have fired — so both
  /// ways out abort.
  ///
  /// [body] receives the remaining budget as a function rather than a duration,
  /// so each await inside it spends what is actually left.
  Future<void> _transfer(
    HttpClientRequest request,
    Duration budget,
    Future<void> Function(Duration Function() left) body,
  ) async {
    final watch = Stopwatch()..start();
    Duration left() {
      final remaining = budget - watch.elapsed;
      if (remaining <= Duration.zero) throw const _TransferBudgetSpent();
      return remaining;
    }

    try {
      await body(left);
    } on TimeoutException {
      request.abort(TimeoutException('transfer_timeout', budget));
      throw const SyncClientException('transfer_timeout');
    } on _TransferBudgetSpent {
      request.abort(const SyncClientException('transfer_timeout'));
      throw const SyncClientException('transfer_timeout');
    } finally {
      watch.stop();
    }
  }

  /// Pushes one workspace file the peer asked for (slice 23).
  ///
  /// The pair travels base64url in headers and the bytes are the raw body with a
  /// declared length, which is what the receiver checks the file against. No
  /// content hash is involved for the same reason a fetched file has none: a
  /// workspace file's identity is its size and mtime, and the mtime travels
  /// beside the bytes so the receiver can stamp what it lands.
  Future<void> pushWorkspaceFile({
    required String workspaceId,
    required String relPath,
    required File source,
    required WorkspaceFileStamp advertised,
  }) async {
    final request = await _client.putUrl(
      Uri.parse('$_baseUrl${SyncServer.workspaceFilePath}'),
    );
    _authenticate(request);
    request.headers.set(
      SyncServer.workspaceIdHeader,
      base64Url.encode(utf8.encode(workspaceId)),
    );
    request.headers.set(
      SyncServer.workspaceRelPathHeader,
      base64Url.encode(utf8.encode(relPath)),
    );
    request.headers.contentType = ContentType.binary;
    request.headers.contentLength = advertised.size;
    await _transfer(request, blobDeadline, (left) async {
      // `left()` is taken *before* the future it bounds, every time. `f.timeout(g())`
      // evaluates `f` first, so asking for the budget in the argument position
      // creates the request body — or the close future — with nobody to listen
      // to it: the budget then throws, `_transfer` aborts, and the abort
      // completes an unlistened future, which reports to the zone instead of to
      // the caller.
      final sendWait = left();
      await request.addStream(source.openRead()).timeout(sendWait);
      final closeWait = left();
      final response = await request.close().timeout(closeWait);
      if (response.statusCode != HttpStatus.noContent) {
        // The refusal *is* the answer, so a body that then stalls — or a
        // connection the peer tears down under it — must not turn it into a
        // generic transport error: the socket is aborted and the peer's status
        // is what the caller hears.
        try {
          final refuseWait = left();
          await response.drain<void>().timeout(refuseWait);
        } catch (_) {
          request.abort(const SyncClientException('transfer_timeout'));
        }
        throw SyncClientException(
          'workspace_push_refused',
          statusCode: response.statusCode,
        );
      }
      final drainWait = left();
      await response.drain<void>().timeout(drainWait);
    });
  }

  /// Pushes one blob the peer asked for (slice 24).
  ///
  /// The hash is the route's subject and the entry's kind and key travel in
  /// headers, so the receiver matches the push to the exact entry it asked
  /// about. [size] is declared as the body's length, which is what a file blob
  /// is checked against; the bytes are the file's own, streamed rather than
  /// buffered.
  Future<void> pushBlob({
    required SyncBlobEntry entry,
    required File source,
    required int size,
  }) async {
    final request = await _client.putUrl(
      Uri.parse('$_baseUrl${SyncServer.blobPathPrefix}${entry.contentHash}'),
    );
    _authenticate(request);
    request.headers.set(SyncServer.blobKindHeader, entry.kind);
    request.headers.set(
      SyncServer.blobKeyHeader,
      base64Url.encode(utf8.encode(entry.key)),
    );
    request.headers.contentType = ContentType.binary;
    request.headers.contentLength = size;
    await _transfer(request, blobDeadline, (left) async {
      // Same rule as the workspace push: the budget is read before the future it
      // bounds, so a spent one starts no body and leaves no unlistened future.
      final sendWait = left();
      await request.addStream(source.openRead()).timeout(sendWait);
      final closeWait = left();
      final response = await request.close().timeout(closeWait);
      if (response.statusCode != HttpStatus.noContent) {
        try {
          final refuseWait = left();
          await response.drain<void>().timeout(refuseWait);
        } catch (_) {
          request.abort(const SyncClientException('transfer_timeout'));
        }
        throw SyncClientException(
          'blob_push_refused',
          statusCode: response.statusCode,
        );
      }
      final drainWait = left();
      await response.drain<void>().timeout(drainWait);
    });
  }

  void close() => _client.close(force: true);

  Future<HttpClientResponse> _post(
    String path,
    Map<String, dynamic> body,
  ) async {
    final request = await _client.postUrl(Uri.parse('$_baseUrl$path'));
    _authenticate(request);
    SyncClient._writeJson(request, body);
    return request.close();
  }

  Future<HttpClientResponse> _put(
    String path,
    Map<String, dynamic> body,
  ) async {
    final request = await _client.putUrl(Uri.parse('$_baseUrl$path'));
    _authenticate(request);
    SyncClient._writeJson(request, body);
    return request.close();
  }

  /// Every `/sync/*` request names this device and proves the pairing with its
  /// secret; the listener has no TLS client certificate to check.
  void _authenticate(HttpClientRequest request) {
    request.headers.set(SyncServer.deviceHeader, _deviceId);
    request.headers.set(SyncServer.tokenHeader, _token);
  }
}
