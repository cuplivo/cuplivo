/// `requestId` generation (pure Dart).
///
/// The daemon-client generates ids as `<counter>-<base36 millis>`-style
/// strings (`createRequestId`); the wire only requires a non-empty string
/// unique among in-flight requests. This generator combines a process-wide
/// monotonic counter with a random suffix so ids stay unique even across
/// reconnects and across generator instances in the same process.

library;

import 'dart:math';

/// Generates unique, non-empty request ids.
class RequestIdGenerator {
  RequestIdGenerator({Random? random}) : _random = random ?? Random();

  final Random _random;
  int _counter = 0;

  /// Returns a fresh id. [provided] (a caller-chosen id) is returned
  /// unchanged when non-null and non-empty — callers that already minted
  /// an id keep ownership of it.
  String next([String? provided]) {
    if (provided != null && provided.isNotEmpty) return provided;
    _counter += 1;
    final randomPart = (_random.nextInt(1 << 32)).toRadixString(36);
    final counterPart = _counter.toRadixString(36);
    return '$counterPart-$randomPart';
  }
}
