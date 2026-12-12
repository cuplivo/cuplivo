import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:Cuplivo/core/services/paseo_client/transport/paseo_transport.dart';

/// In-memory [PaseoTransport] for connection/rpc unit tests.
///
/// Records every outbound text frame (decoded JSON kept alongside the raw
/// string) and lets the test inject inbound frames / closes on demand.
class FakePaseoTransport implements PaseoTransport {
  // sync delivery: tests inject a frame and immediately assert on its
  // effects after pump(); an async broadcast controller schedules
  // delivery on a later microtask than the zero-delay timers pump()
  // awaits, which made four frame-routing/api cases time out under
  // CI load (run 48836568448) while passing locally.
  final StreamController<PaseoFrame> _controller =
      StreamController<PaseoFrame>.broadcast(sync: true);

  final List<String> sentTextFrames = <String>[];
  final List<Map<String, dynamic>> sentJson = <Map<String, dynamic>>[];
  final List<Uint8List> sentBinaryFrames = <Uint8List>[];

  bool _closed = false;
  int? _closeCode;
  String? _closeReason;

  @override
  Stream<PaseoFrame> get messages => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  @override
  Future<void> sendText(String text) async {
    if (_closed) throw StateError('transport closed');
    sentTextFrames.add(text);
    final decoded = jsonDecode(text);
    if (decoded is Map) sentJson.add(Map<String, dynamic>.from(decoded));
  }

  @override
  Future<void> sendBinary(Uint8List data) async {
    if (_closed) throw StateError('transport closed');
    sentBinaryFrames.add(data);
  }

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    if (_closed) return;
    _closed = true;
    _closeCode ??= code;
    _closeReason ??= reason;
    // Fire-and-forget (same contract as the real transports): awaiting a
    // StreamController close future deadlocks when the consumer only
    // pumps its subscription after close() returns.
    //
    // The isClosed check alone is not enough with a sync controller:
    // close() called re-entrantly from inside a listener (the
    // connection closes the transport from within its own frame
    // handler, e.g. on hello gate failure) hits "already firing an
    // event". try/catch covers that window; the controller is already
    // closing and the done event is on its way.
    if (!_controller.isClosed) {
      try {
        _controller.close().catchError((_) {});
      } on StateError {
        // Already firing an event (re-entrant close from a listener).
      }
    }
  }

  /// Injects a raw text frame as if it arrived from the peer.
  void injectText(String text) {
    if (_closed) return;
    try {
      _controller.add(PaseoFrame.text(text));
    } on StateError {
      // Listener closed us mid-delivery; the frame is moot.
    }
  }

  /// Injects a JSON-encoded frame.
  void injectJson(Map<String, dynamic> frame) => injectText(jsonEncode(frame));

  /// Injects a session-wrapped frame: `{"type":"session","message":{...}}`.
  void injectSession(Map<String, dynamic> message) {
    injectJson(<String, dynamic>{'type': 'session', 'message': message});
  }

  /// Injects a binary frame.
  void injectBinary(Uint8List data) {
    if (_closed) return;
    try {
      _controller.add(PaseoFrame.binary(data));
    } on StateError {
      // Listener closed us mid-delivery; the frame is moot.
    }
  }

  /// Simulates the peer closing the channel with [code].
  Future<void> peerClose(int code, [String? reason]) async {
    _closeCode = code;
    _closeReason = reason;
    await close(code, reason);
  }

  /// All sent session envelopes' inner messages, in send order.
  List<Map<String, dynamic>> get sentSessionMessages => <Map<String, dynamic>>[
    for (final frame in sentJson)
      if (frame['type'] == 'session' && frame['message'] is Map)
        Map<String, dynamic>.from(frame['message'] as Map),
  ];

  /// Finds sent inner session messages of [type].
  List<Map<String, dynamic>> sentOfType(String type) =>
      sentSessionMessages.where((m) => m['type'] == type).toList();

  /// Answers the [index]-th (0-based) sent inner message of
  /// [requestType] with a session-wrapped [responseType] frame whose
  /// payload carries that request's `requestId` merged with
  /// [payloadFor]. Indexing by position (not "last") matters for
  /// polling loops: each poll issues a fresh requestId, and answering
  /// the same one twice leaves the later polls hanging until the
  /// test timeout.
  void respondToRequestAt(
    int index,
    String requestType,
    String responseType,
    Map<String, dynamic> Function(String requestId) payloadFor,
  ) {
    final request = sentOfType(requestType)[index];
    final requestId = request['requestId'] as String;
    injectSession(<String, dynamic>{
      'type': responseType,
      'payload': <String, dynamic>{
        'requestId': requestId,
        ...payloadFor(requestId),
      },
    });
  }

  /// Answers every `subscription.release.request` sent so far with
  /// its correlated `subscription.release.response`.
  /// `PaseoConnection.release` awaits that response, so tests that
  /// release a subscription on a live connection must answer it or
  /// hang until the test timeout.
  void answerReleaseRequests() {
    for (final request in sentOfType('subscription.release.request')) {
      injectSession(<String, dynamic>{
        'type': 'subscription.release.response',
        'payload': <String, dynamic>{
          'requestId': request['requestId'],
          'subscriptionId': request['subscriptionId'],
        },
      });
    }
  }
}

/// Deterministic timer factory + clock for liveness/backoff tests.
///
/// Timers fire only when the test advances [now]. [Timer.periodic] is not
/// supported (the production code uses one-shot `Timer`s).
class FakeTimers {
  FakeTimers([DateTime? start]) : _now = start ?? DateTime.utc(2026, 1, 1);

  DateTime _now;
  final List<_FakeTimer> _timers = <_FakeTimer>[];
  int _nextId = 0;

  DateTime now() => _now;

  Timer call(Duration duration, void Function() callback) {
    final timer = _FakeTimer(
      id: _nextId++,
      deadline: _now.add(duration),
      callback: callback,
      onCancel: () {},
      onFire: () {},
    );
    timer._onCancel = () => _timers.remove(timer);
    timer._onFire = () => _timers.remove(timer);
    _timers.add(timer);
    return timer;
  }

  /// Advances the clock by [duration], firing due timers in deadline
  /// order (timers armed by callbacks inside the window also fire).
  void advance(Duration duration) {
    final target = _now.add(duration);
    while (true) {
      _timers.sort((a, b) {
        final byDeadline = a.deadline.compareTo(b.deadline);
        return byDeadline != 0 ? byDeadline : a.id.compareTo(b.id);
      });
      final due = _timers.where((t) => !t.deadline.isAfter(target)).toList();
      if (due.isEmpty) break;
      final timer = due.first;
      _now = timer.deadline;
      timer._fire();
    }
    _now = target;
  }

  int get pendingCount => _timers.length;
}

class _FakeTimer implements Timer {
  _FakeTimer({
    required this.id,
    required this.deadline,
    required this._callback,
    required this._onCancel,
    required this._onFire,
  });

  final int id;
  final DateTime deadline;
  final void Function() _callback;
  void Function() _onCancel;
  void Function() _onFire;
  bool _cancelled = false;
  bool _fired = false;

  void _fire() {
    if (_cancelled || _fired) return;
    _fired = true;
    _onFire();
    _callback();
  }

  @override
  void cancel() {
    if (_fired || _cancelled) return;
    _cancelled = true;
    _onCancel();
  }

  @override
  bool get isActive => !_fired && !_cancelled;

  @override
  int get tick => id;
}

/// Lets pending microtasks/stream deliveries settle.
Future<void> pump([int rounds = 8]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
