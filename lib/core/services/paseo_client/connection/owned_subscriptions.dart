/// Owned-subscriptions registration table (pure Dart).
///
/// Dart port of `ref/paseo/packages/client/src/connection/owned.ts`
/// (`OwnedSubscriptions` / `ConnectionSubscriptions`), following the
/// semantics documented in p1-protocol-notes §9:
///
/// - `observe` returns a stable local handle; the server-side
///   `subscriptionId` arrives inside the snapshot and can change on every
///   reconnect. Legacy/local ids identify listeners only.
/// - The routing table maps server `subscriptionId` → registration;
///   `owns`/`receive` route session messages by `payload.subscriptionId`,
///   binary frames by explicit id.
/// - During bootstrap (before the snapshot lands) updates are buffered up
///   to 128 entries; overflow drops the whole buffer and marks the
///   registration overflowed. A *new* observer joining an overflowed
///   registration releases the old server id and re-starts the request.
/// - `disconnected()` clears routes, wipes snapshots/buffers and bumps the
///   generation — late callbacks from a previous generation are discarded.
/// - `restore()` re-starts every live registration (already-registered
///   ones are not re-bootstrapped).
/// - Bootstrap failure rejects `ready`, notifies observers via `error`,
///   releases the handle, reports to the host `failed`, and invokes
///   `requestFailed`.
/// - Observer exceptions are reported to the host, never swallowed.
///
/// Message shapes: session messages are decoded JSON maps. The snapshot
/// itself is never replayed to observers (`Object.is(payload, snapshot)`
/// in the reference). Host `release(subscriptionId)` is the seam where the
/// session layer sends the unsubscribe request carrying that id.

library;

import 'dart:async';
import 'dart:typed_data';

/// Maximum buffered updates during bootstrap before overflow
/// (`MAX_BOOTSTRAP_UPDATES` in owned.ts).
const int kMaxBootstrapUpdates = 128;

/// Observer callbacks for an owned subscription.
///
/// [snapshot] delivers the bootstrap snapshot (a map containing at least
/// `subscriptionId`). [update] delivers a routed session message (the full
/// decoded frame). [binary] delivers a routed binary frame (a view the
/// caller must not retain). [error] reports a bootstrap failure.
class OwnedSubscriptionObserver {
  const OwnedSubscriptionObserver({
    required this.snapshot,
    required this.update,
    this.binary,
    this.error,
  });

  final void Function(Map<String, dynamic> snapshot) snapshot;
  final void Function(Map<String, dynamic> message) update;
  final void Function(Uint8List payload)? binary;
  final void Function(Object error)? error;
}

/// Host hooks the registry needs from the session layer.
abstract interface class OwnedSubscriptionsHost {
  /// Releases a server-side subscription by id (send unsubscribe).
  Future<void> release(String subscriptionId);

  /// Reports failures that must not be swallowed (observer exceptions,
  /// bootstrap failures, release failures).
  void failed(Object error);
}

/// A stable local handle for one owned subscription.
abstract interface class OwnedSubscription {
  /// The current server-side subscription id, or null before the snapshot
  /// lands / while disconnected.
  String? get subscriptionId;

  /// Completes with the bootstrap snapshot. Rejects when the bootstrap
  /// request fails or the handle is released before readiness.
  Future<Map<String, dynamic>> get ready;

  /// Registers [observer] and replays the current snapshot + buffered
  /// updates. Returns an unsubscribe function. Throws [StateError] after
  /// release.
  void Function() subscribe(OwnedSubscriptionObserver observer);

  /// Releases the subscription (idempotent).
  Future<void> release();
}

/// One buffered update: either a session message or a binary frame.
sealed class _BufferedUpdate {
  const _BufferedUpdate();
}

final class _BufferedMessage extends _BufferedUpdate {
  const _BufferedMessage(this.message);

  final Map<String, dynamic> message;
}

final class _BufferedBinary extends _BufferedUpdate {
  const _BufferedBinary(this.payload);

  final Uint8List payload;
}

/// Internal per-registration state machine (TS `Registration`).
class _OwnedRegistration {
  _OwnedRegistration({
    required this.registry,
    required this.request,
    required this.requestFailed,
  });

  final OwnedSubscriptions registry;
  final Future<Map<String, dynamic>> Function(
    void Function(Map<String, dynamic> snapshot) accept,
  )
  request;
  final void Function()? requestFailed;

  String? id;
  Map<String, dynamic>? snapshot;
  Future<void>? pending;
  Future<void>? teardown;
  bool disposed = false;
  bool overflow = false;
  final List<_BufferedUpdate> buffered = <_BufferedUpdate>[];
  final Set<OwnedSubscriptionObserver> observers =
      <OwnedSubscriptionObserver>{};

  late final OwnedSubscription handle = _OwnedHandle(this);

  void start() {
    if (disposed || pending != null || id != null || !registry.connected) {
      return;
    }
    final generation = registry.generation;
    pending = _runBootstrap(generation);
  }

  Future<void> _runBootstrap(int generation) async {
    try {
      await request((value) {
        if (generation != registry.generation) return;
        _assertSnapshot(value);
        id = value['subscriptionId'] as String;
        snapshot = value;
        buffered.clear();
        overflow = false;
        if (disposed) return;
        registry._routes[id!] = this;
        for (final observer in observers) {
          registry._deliver(observer, this);
        }
        // (snapshot delivery above uses the registration overload)
      });
      if (generation == registry.generation && !disposed) {
        final readySnapshot = snapshot;
        if (readySnapshot == null) {
          throw StateError('The host omitted its subscription snapshot');
        }
        _resolveReady(readySnapshot);
      }
    } catch (error) {
      if (generation != registry.generation) return;
      _rejectReady(error);
      for (final observer in observers) {
        try {
          observer.error?.call(error);
        } catch (failure) {
          registry.host.failed(failure);
        }
      }
      unawaited(
        handle.release().catchError((Object e) {
          registry.host.failed(e);
          return null;
        }),
      );
      registry.host.failed(error);
      requestFailed?.call();
    } finally {
      pending = null;
      if (generation != registry.generation && !disposed) {
        start();
      }
    }
  }

  void disconnected() {
    id = null;
    snapshot = null;
    buffered.clear();
    overflow = false;
  }

  void receive(Map<String, dynamic> message) {
    if (disposed) return;
    final currentSnapshot = snapshot;
    if (currentSnapshot != null &&
        identical(message['payload'], currentSnapshot)) {
      return;
    }
    _buffer(_BufferedMessage(message));
    for (final observer in observers) {
      registry._deliver(observer, this, _BufferedMessage(message));
    }
  }

  void receiveBinary(Uint8List payload) {
    if (disposed) return;
    // Bytes wait only for the first observer; retaining them after would
    // hold every frame (owned.ts comment).
    if (observers.isEmpty) _buffer(_BufferedBinary(payload));
    for (final observer in observers) {
      registry._deliver(observer, this, _BufferedBinary(payload));
    }
  }

  Future<void> release() {
    final existing = teardown;
    if (existing != null) return existing;
    disposed = true;
    observers.clear();
    buffered.clear();
    final currentId = id;
    if (currentId != null) registry._routes.remove(currentId);
    // A host that already accepted keeps `ready` resolved, even if
    // released in the same tick.
    final currentSnapshot = snapshot;
    if (currentSnapshot != null) {
      _resolveReady(currentSnapshot);
    } else {
      _rejectReady(StateError('Subscription released'));
    }
    teardown = _teardown();
    return teardown!;
  }

  Future<void> _teardown() async {
    final inFlight = pending;
    if (inFlight != null) await inFlight;
    await _releaseId();
    registry._registrations.remove(this);
  }

  Future<void> _releaseId() async {
    final released = id;
    id = null;
    if (released == null) return;
    registry._routes.remove(released);
    await registry.host.release(released);
  }

  void _buffer(_BufferedUpdate update) {
    if (buffered.length < kMaxBootstrapUpdates && !overflow) {
      buffered.add(update);
    } else if (!overflow) {
      buffered.clear();
      overflow = true;
    }
    // Already overflowed: drop (TS keeps the flag, discards further updates).
  }

  // ---- ready completer (owned by the handle) ----

  Completer<Map<String, dynamic>>? _readyCompleter;

  Completer<Map<String, dynamic>> _ensureReady() {
    final completer = _readyCompleter ??= Completer<Map<String, dynamic>>();
    return completer;
  }

  void _resolveReady(Map<String, dynamic> value) {
    final completer = _ensureReady();
    if (!completer.isCompleted) completer.complete(value);
  }

  void _rejectReady(Object error) {
    final completer = _ensureReady();
    if (!completer.isCompleted) completer.completeError(error);
  }
}

class _OwnedHandle implements OwnedSubscription {
  _OwnedHandle(this.registration);

  final _OwnedRegistration registration;

  @override
  String? get subscriptionId => registration.id;

  @override
  Future<Map<String, dynamic>> get ready {
    final future = registration._ensureReady().future;
    // Mirror TS `void ready.catch(() => {})`: an unlistened rejection must
    // not crash zone error handling. Awaiting `future` still surfaces it.
    future.catchError((Object _) => <String, dynamic>{});
    return future;
  }

  @override
  void Function() subscribe(OwnedSubscriptionObserver observer) {
    final reg = registration;
    if (reg.disposed) throw StateError('Subscription released');
    reg.observers.add(observer);
    if (reg.overflow) {
      reg.overflow = false;
      reg.snapshot = null;
      unawaited(
        reg._releaseId().then((_) => reg.start()).catchError((Object e) {
          reg.registry.host.failed(e);
          return null;
        }),
      );
    } else {
      reg.registry._deliver(observer, reg);
      for (final update in reg.buffered) {
        reg.registry._deliver(observer, reg, update);
      }
    }
    return () => reg.observers.remove(observer);
  }

  @override
  Future<void> release() => registration.release();
}

/// The owned-subscriptions registry. Transport routing and lifetime only;
/// query semantics remain with each domain (owned.ts doc comment).
class OwnedSubscriptions {
  OwnedSubscriptions(this.host);

  final OwnedSubscriptionsHost host;

  final Set<_OwnedRegistration> _registrations = <_OwnedRegistration>{};
  final Map<String, _OwnedRegistration> _routes =
      <String, _OwnedRegistration>{};
  int generation = 0;
  bool connected = false;

  /// Number of live registrations (tests/diagnostics).
  int get registrationCount => _registrations.length;

  /// Whether [message]'s payload carries a routed `subscriptionId`
  /// (`owns(msg)` in owned.ts).
  bool owns(Map<String, dynamic> message) {
    return _subscriptionIdOf(message) != null &&
        _routes.containsKey(_subscriptionIdOf(message));
  }

  /// Routes a session [message] to its registration, if any.
  void receive(Map<String, dynamic> message) {
    final subscriptionId = _subscriptionIdOf(message);
    if (subscriptionId != null) {
      _routes[subscriptionId]?.receive(message);
    }
  }

  /// Routes a binary frame addressed to [subscriptionId].
  void receiveBinary(String subscriptionId, Uint8List payload) {
    _routes[subscriptionId]?.receiveBinary(payload);
  }

  /// Whether a binary route exists for [subscriptionId].
  bool hasRoute(String subscriptionId) => _routes.containsKey(subscriptionId);

  /// Marks the connection up and (re)starts every live registration.
  /// Already-registered ones are not re-bootstrapped.
  void restore() {
    connected = true;
    for (final registration in _registrations.toList()) {
      registration.start();
    }
  }

  /// Tears routing down: clears routes, bumps the generation so late
  /// callbacks from the dead connection are discarded, and resets every
  /// registration's snapshot/buffer.
  void disconnected() {
    connected = false;
    generation += 1;
    _routes.clear();
    for (final registration in _registrations) {
      registration.disconnected();
    }
  }

  /// Releases every registration.
  Future<void> close() async {
    await Future.wait<void>(<Future<void>>[
      for (final registration in _registrations.toList())
        registration.release(),
    ]);
  }

  /// Creates a stable handle for one subscription.
  ///
  /// [request] performs the bootstrap RPC: it must invoke `accept` with the
  /// snapshot (a map containing a non-empty string `subscriptionId`) and
  /// complete when the request finishes. [requestFailed] runs after a
  /// bootstrap failure (the handle auto-releases).
  OwnedSubscription observe(
    Future<Map<String, dynamic>> Function(
      void Function(Map<String, dynamic> snapshot) accept,
    )
    request, {
    void Function()? requestFailed,
  }) {
    final registration = _OwnedRegistration(
      registry: this,
      request: request,
      requestFailed: requestFailed,
    );
    _registrations.add(registration);
    registration.start();
    return registration.handle;
  }

  /// Delivers a buffered [update] to [observer]; when [update] is null the
  /// current snapshot of [registration] is delivered instead. Observer
  /// exceptions are reported to the host (owned.ts `deliver`).
  void _deliver(
    OwnedSubscriptionObserver observer,
    _OwnedRegistration registration, [
    _BufferedUpdate? update,
  ]) {
    try {
      if (update is _BufferedBinary) {
        observer.binary?.call(update.payload);
      } else if (update is _BufferedMessage) {
        observer.update(update.message);
      } else {
        final snapshot = registration.snapshot;
        if (snapshot != null) observer.snapshot(snapshot);
      }
    } catch (error) {
      host.failed(error);
    }
  }
}

Object? _payloadOf(Map<String, dynamic> message) {
  final payload = message['payload'];
  return payload ?? message;
}

String? _subscriptionIdOf(Map<String, dynamic> message) {
  final payload = _payloadOf(message);
  if (payload is Map) {
    final subscriptionId = payload['subscriptionId'];
    if (subscriptionId is String) return subscriptionId;
  }
  return null;
}

void _assertSnapshot(Map<String, dynamic> value) {
  final subscriptionId = value['subscriptionId'];
  if (subscriptionId is String && subscriptionId.isNotEmpty) return;
  throw StateError('The host omitted its subscription ID');
}
