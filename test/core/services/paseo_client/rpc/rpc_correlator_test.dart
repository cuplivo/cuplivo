import 'package:Cuplivo/core/services/paseo_client/rpc/request_id.dart';
import 'package:Cuplivo/core/services/paseo_client/rpc/rpc_correlator.dart';
import 'package:Cuplivo/core/services/paseo_client/rpc/rpc_errors.dart';
import 'package:flutter_test/flutter_test.dart';

import '../connection/fake_transport.dart';

Map<String, dynamic> _response(
  String requestId,
  Map<String, dynamic> payload, {
  String type = 'test.response',
}) {
  return <String, dynamic>{
    'type': type,
    'payload': <String, dynamic>{'requestId': requestId, ...payload},
  };
}

void main() {
  group('RpcCorrelator.send', () {
    test('resolves with payload on matching type+requestId', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      Map<String, dynamic>? sentWire;
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-1',
        send: (wire) async => sentWire = wire,
      );
      await pump();
      expect(sentWire!['requestId'], 'req-1');
      expect(sentWire!['type'], 'test.request');

      final consumed = correlator.handleMessage(
        _response('req-1', const <String, dynamic>{'value': 42}),
      );
      expect(consumed, isTrue);
      final payload = await future;
      expect(payload['value'], 42);
      expect(payload['requestId'], 'req-1');
    });

    test('ignores responses with a different requestId', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-2',
        send: (_) async {},
      );
      await pump();
      expect(
        correlator.handleMessage(
          _response('other-id', const <String, dynamic>{'value': 1}),
        ),
        isFalse,
      );
      expect(correlator.pendingCount, 1);
      correlator.handleMessage(
        _response('req-2', const <String, dynamic>{'value': 2}),
      );
      expect((await future)['value'], 2);
    });

    test('ignores responses with a different type', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-3',
        send: (_) async {},
      );
      await pump();
      expect(
        correlator.handleMessage(<String, dynamic>{
          'type': 'other.response',
          'payload': <String, dynamic>{'requestId': 'req-3', 'value': 9},
        }),
        isFalse,
      );
      correlator.handleMessage(
        _response('req-3', const <String, dynamic>{'value': 3}),
      );
      expect((await future)['value'], 3);
    });

    test('maps rpc_error to typed PaseoRpcError', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        serverId: () => 'srv-1',
        timerFactory: timers.call,
      );
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-err',
        send: (_) async {},
      );
      await pump();
      final consumed = correlator.handleMessage(<String, dynamic>{
        'type': 'rpc_error',
        'payload': <String, dynamic>{
          'requestId': 'req-err',
          'requestType': 'test.request',
          'error': 'agent not found',
          'code': 'NOT_FOUND',
        },
      });
      expect(consumed, isTrue);
      await expectLater(
        future,
        throwsA(
          isA<PaseoRpcError>()
              .having((e) => e.requestId, 'requestId', 'req-err')
              .having((e) => e.requestType, 'requestType', 'test.request')
              .having((e) => e.error, 'error', 'agent not found')
              .having((e) => e.code, 'code', 'NOT_FOUND')
              .having((e) => e.serverId, 'serverId', 'srv-1'),
        ),
      );
    });

    test('rpc_error for an unknown requestId is not consumed', () async {
      final correlator = RpcCorrelator(timerFactory: FakeTimers().call);
      expect(
        correlator.handleMessage(<String, dynamic>{
          'type': 'rpc_error',
          'payload': <String, dynamic>{'requestId': 'nope', 'error': 'x'},
        }),
        isFalse,
      );
    });

    test('times out with PaseoRpcTimeoutError', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'slow.request'},
        responseType: 'slow.response',
        requestId: 'req-slow',
        timeout: const Duration(seconds: 5),
        send: (_) async {},
      );
      await pump();
      timers.advance(const Duration(seconds: 4));
      expect(correlator.pendingCount, 1);
      timers.advance(const Duration(seconds: 1));
      await expectLater(
        future,
        throwsA(
          isA<PaseoRpcTimeoutError>()
              .having((e) => e.requestId, 'requestId', 'req-slow')
              .having((e) => e.timeout, 'timeout', const Duration(seconds: 5)),
        ),
      );
      expect(correlator.pendingCount, 0);
    });

    test('rejectAllPending rejects with connection-lost error', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-pending',
        send: (_) async {},
      );
      await pump();
      correlator.rejectAllPending();
      await expectLater(future, throwsA(isA<PaseoConnectionLostError>()));
      expect(correlator.pendingCount, 0);
    });

    test('send failure settles the waiter with the send error', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<Map<String, dynamic>>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-sendfail',
        send: (_) async => throw StateError('socket gone'),
      );
      await expectLater(
        future,
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'socket gone'),
        ),
      );
      expect(correlator.pendingCount, 0);
    });
  });

  group('RpcCorrelator generic conversion', () {
    test('custom selector extracts a non-payload type', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<String>(
        message: const <String, dynamic>{'type': 'count.request'},
        responseType: 'count.response',
        requestId: 'req-count',
        select: (message) {
          if (message['type'] != 'count.response') return null;
          final payload = message['payload'];
          if (payload is! Map || payload['requestId'] != 'req-count') {
            return null;
          }
          return 'count:${payload['n']}';
        },
        send: (_) async {},
      );
      await pump();
      correlator.handleMessage(
        _response('req-count', const <String, dynamic>{
          'n': 7,
        }, type: 'count.response'),
      );
      expect(await future, 'count:7');
    });

    test(
      'default selector returns null (no crash) when payload type mismatches T',
      () async {
        final timers = FakeTimers();
        final correlator = RpcCorrelator(
          requestIdGenerator: RequestIdGenerator(),
          timerFactory: timers.call,
        );
        // T = String but the default selector yields a Map payload: the
        // waiter must stay pending instead of throwing a cast error.
        final future = correlator.send<String>(
          message: const <String, dynamic>{'type': 'test.request'},
          responseType: 'test.response',
          requestId: 'req-type',
          send: (_) async {},
        );
        await pump();
        final consumed = correlator.handleMessage(
          _response('req-type', const <String, dynamic>{'value': 1}),
        );
        expect(consumed, isFalse);
        expect(correlator.pendingCount, 1);
        correlator.rejectAllPending();
        await expectLater(future, throwsA(isA<PaseoConnectionLostError>()));
      },
    );

    test('throwing selector does not crash handleMessage', () async {
      final timers = FakeTimers();
      final correlator = RpcCorrelator(
        requestIdGenerator: RequestIdGenerator(),
        timerFactory: timers.call,
      );
      final future = correlator.send<String>(
        message: const <String, dynamic>{'type': 'test.request'},
        responseType: 'test.response',
        requestId: 'req-throw',
        select: (_) => throw StateError('bad selector'),
        send: (_) async {},
      );
      await pump();
      expect(
        correlator.handleMessage(
          _response('req-throw', const <String, dynamic>{'v': 1}),
        ),
        isFalse,
      );
      correlator.rejectAllPending();
      await expectLater(future, throwsA(isA<PaseoConnectionLostError>()));
    });
  });

  group('RequestIdGenerator', () {
    test('generates unique non-empty ids', () {
      final generator = RequestIdGenerator();
      final ids = <String>{for (var i = 0; i < 200; i++) generator.next()};
      expect(ids.length, 200);
      expect(ids.every((id) => id.isNotEmpty), isTrue);
    });

    test('keeps a caller-provided id', () {
      final generator = RequestIdGenerator();
      expect(generator.next('mine'), 'mine');
      expect(generator.next(''), isNot(''));
    });
  });

  group('PaseoRpcError.tryParse', () {
    test('parses a full rpc_error frame', () {
      final error = PaseoRpcError.tryParse(<String, dynamic>{
        'type': 'rpc_error',
        'payload': <String, dynamic>{
          'requestId': 'r1',
          'requestType': 'x.request',
          'error': 'broken',
          'code': 'ERR_X',
        },
      }, serverId: 'srv');
      expect(error, isNotNull);
      expect(error!.requestId, 'r1');
      expect(error.requestType, 'x.request');
      expect(error.error, 'broken');
      expect(error.code, 'ERR_X');
      expect(error.serverId, 'srv');
    });

    test('rejects malformed frames', () {
      expect(
        PaseoRpcError.tryParse(const <String, dynamic>{'type': 'x'}),
        isNull,
      );
      expect(
        PaseoRpcError.tryParse(const <String, dynamic>{
          'type': 'rpc_error',
          'payload': <String, dynamic>{},
        }),
        isNull,
      );
    });
  });
}
