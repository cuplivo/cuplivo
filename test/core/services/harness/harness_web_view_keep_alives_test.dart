import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/services/harness/harness_web_view_keep_alives.dart';

void main() {
  group('harnessWebViewPageKey', () {
    test('ignores the launch token', () {
      final one = harnessWebViewPageKey(
        assistantId: 'harness',
        url: Uri.parse('https://dsh.example.com/ui/?token=one'),
      );
      final two = harnessWebViewPageKey(
        assistantId: 'harness',
        url: Uri.parse('https://dsh.example.com/ui/?token=two'),
      );

      expect(one, two);
      expect(one, isNot(contains('one')));
      expect(one, isNot(contains('token')));
    });

    test('separates servers, paths and assistants', () {
      final base = Uri.parse('https://dsh.example.com/ui/');
      final key = harnessWebViewPageKey(assistantId: 'a', url: base);

      expect(key, isNot(harnessWebViewPageKey(assistantId: 'b', url: base)));
      expect(
        key,
        isNot(
          harnessWebViewPageKey(
            assistantId: 'a',
            url: Uri.parse('https://dsh.example.com/other/'),
          ),
        ),
      );
      expect(
        key,
        isNot(
          harnessWebViewPageKey(
            assistantId: 'a',
            url: Uri.parse('https://dsh.example.com:8443/ui/'),
          ),
        ),
      );
      expect(
        key,
        isNot(
          harnessWebViewPageKey(
            assistantId: 'a',
            url: Uri.parse('https://other.example.com/ui/'),
          ),
        ),
      );
    });

    test('treats an empty path as the root', () {
      expect(
        harnessWebViewPageKey(
          assistantId: 'a',
          url: Uri.parse('http://127.0.0.1:41234'),
        ),
        harnessWebViewPageKey(
          assistantId: 'a',
          url: Uri.parse('http://127.0.0.1:41234/'),
        ),
      );
    });
  });

  group('HarnessWebViewKeepAlives', () {
    late List<InAppWebViewKeepAlive> disposed;
    late HarnessWebViewKeepAlives cache;

    setUp(() {
      disposed = <InAppWebViewKeepAlive>[];
      cache = HarnessWebViewKeepAlives(
        dispose: (keepAlive) async => disposed.add(keepAlive),
      );
    });

    tearDown(() => cache.dispose());

    test('reuses the page for the same key and origin', () {
      final first = cache.acquire(assistantId: 'a', key: 'a|https://one/ui/');
      final again = cache.acquire(assistantId: 'a', key: 'a|https://one/ui/');

      expect(identical(first, again), isTrue);
      expect(cache.liveCount, 1);
      expect(disposed, isEmpty);
    });

    test('a new origin for the same assistant replaces the old page', () {
      final first = cache.acquire(assistantId: 'a', key: 'a|https://one/ui/');
      final second = cache.acquire(
        assistantId: 'a',
        key: 'a|http://127.0.0.1:2/',
      );

      expect(identical(first, second), isFalse);
      expect(cache.liveCount, 1);
      expect(cache.isLive('a|https://one/ui/'), isFalse);
      expect(disposed, <InAppWebViewKeepAlive>[first]);
    });

    test('releasing one assistant keeps the others', () {
      final a = cache.acquire(assistantId: 'a', key: 'a|https://one/ui/');
      cache.acquire(assistantId: 'b', key: 'b|https://two/ui/');

      cache.releaseAssistant('a');

      expect(cache.isLive('a|https://one/ui/'), isFalse);
      expect(cache.isLive('b|https://two/ui/'), isTrue);
      expect(disposed, <InAppWebViewKeepAlive>[a]);
      expect(cache.liveCount, 1);
    });

    test('retainOnly releases pages whose assistant is gone', () {
      cache.acquire(assistantId: 'a', key: 'a|https://one/ui/');
      final b = cache.acquire(assistantId: 'b', key: 'b|https://two/ui/');

      cache.retainOnly(<String>{'a'});

      expect(cache.isLive('a|https://one/ui/'), isTrue);
      expect(cache.isLive('b|https://two/ui/'), isFalse);
      expect(disposed, <InAppWebViewKeepAlive>[b]);
    });

    test('dispose releases everything and is idempotent', () {
      final a = cache.acquire(assistantId: 'a', key: 'a|https://one/ui/');
      final b = cache.acquire(assistantId: 'b', key: 'b|https://two/ui/');

      cache.dispose();
      cache.dispose();

      expect(cache.liveCount, 0);
      expect(disposed, containsAll(<InAppWebViewKeepAlive>[a, b]));
      expect(disposed, hasLength(2));
    });
  });
}
