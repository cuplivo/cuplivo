import 'dart:async';

import 'package:Cuplivo/core/services/github/github_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('GitHubRef', () {
    test('accepts the shapes the form promises', () {
      final shorthand = GitHubRef.parse('acme/demo');
      expect(shorthand.owner, 'acme');
      expect(shorthand.repo, 'demo');
      expect(shorthand.ref, isNull);
      expect(shorthand.subdir, isNull);

      final bare = GitHubRef.parse('github.com/acme/demo');
      expect(bare.owner, 'acme');
      expect(bare.repo, 'demo');

      final full = GitHubRef.parse('https://github.com/acme/demo.git');
      expect(full.owner, 'acme');
      expect(full.repo, 'demo');

      final tree = GitHubRef.parse(
        'https://github.com/acme/demo/tree/v1/plugins/flashcards',
      );
      expect(tree.ref, 'v1');
      expect(tree.subdir, 'plugins/flashcards');

      final blob = GitHubRef.parse(
        'https://github.com/acme/demo/blob/v1/plugins/flashcards/plugin.json',
      );
      expect(blob.ref, 'v1');
      expect(blob.subdir, 'plugins/flashcards');

      final raw = GitHubRef.parse(
        'https://raw.githubusercontent.com/acme/demo/v1/plugins/flashcards/plugin.json',
      );
      expect(raw.ref, 'v1');
      expect(raw.subdir, 'plugins/flashcards');
    });

    test('refuses addresses that are not GitHub repositories', () {
      for (final raw in <String>[
        '',
        'not a url',
        'https://gitlab.com/acme/demo',
        'https://github.com/acme',
        'acme',
      ]) {
        expect(GitHubRef.tryParse(raw), isNull, reason: raw);
      }
    });
  });

  group('downloadGitHubZip', () {
    test('follows the default branch and returns the bytes', () async {
      final zip = [0x50, 0x4b, 3, 4, 5];
      var zipPath = '';
      final client = MockClient((request) async {
        if (request.url.host == 'api.github.com') {
          return http.Response('{"default_branch":"trunk"}', 200);
        }
        if (request.url.host == 'codeload.github.com') {
          zipPath = request.url.path;
          return http.Response.bytes(zip, 200);
        }
        return http.Response('missing', 404);
      });

      final bytes = await downloadGitHubZip(
        GitHubRef.parse('acme/demo'),
        maxBytes: 1024,
        client: client,
      );

      expect(bytes, zip);
      expect(zipPath, '/acme/demo/zip/trunk');
    });

    test('falls back from main to master once', () async {
      final zip = [0x50, 0x4b, 1];
      final paths = <String>[];
      final client = MockClient((request) async {
        if (request.url.host != 'codeload.github.com') {
          return http.Response('{}', 200);
        }
        paths.add(request.url.path);
        if (request.url.path.endsWith('/main')) {
          return http.Response('nope', 404);
        }
        return http.Response.bytes(zip, 200);
      });

      final bytes = await downloadGitHubZip(
        GitHubRef.parse('acme/demo'),
        maxBytes: 1024,
        client: client,
      );

      expect(bytes, zip);
      expect(paths, ['/acme/demo/zip/main', '/acme/demo/zip/master']);
    });

    test('a missing repository is not reported as a network failure', () async {
      final client = MockClient((_) async => http.Response('missing', 404));

      await expectLater(
        downloadGitHubZip(
          GitHubRef.parse('acme/demo'),
          maxBytes: 1024,
          client: client,
        ),
        throwsA(
          isA<GitHubSourceException>().having(
            (failure) => failure.reason,
            'reason',
            GitHubSourceFailure.notFound,
          ),
        ),
      );
    });

    test('a stalled download times out', () async {
      final never = Completer<http.StreamedResponse>();
      final client = MockClient.streaming((_, _) => never.future);

      await expectLater(
        downloadGitHubZip(
          GitHubRef.parse('github.com/acme/demo/tree/main'),
          maxBytes: 1024,
          client: client,
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(
          isA<GitHubSourceException>().having(
            (failure) => failure.reason,
            'reason',
            GitHubSourceFailure.timeout,
          ),
        ),
      );
    });

    test('a body over the cap is refused before it is read', () async {
      const cap = 2 * 1024 * 1024;
      final client = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream<List<int>>.empty(),
          200,
          contentLength: cap + 1,
        ),
      );

      await expectLater(
        downloadGitHubZip(
          GitHubRef.parse('github.com/acme/demo/tree/main'),
          maxBytes: cap,
          client: client,
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('cancelling aborts the request instead of finishing it', () async {
      final cancel = Completer<void>();
      final started = Completer<void>();
      final body = StreamController<List<int>>();
      final client = MockClient.streaming((request, _) async {
        final abortable = request as http.AbortableRequest;
        unawaited(
          abortable.abortTrigger!.then((_) {
            body.addError(http.RequestAbortedException());
            unawaited(body.close());
          }),
        );
        started.complete();
        return http.StreamedResponse(body.stream, 200);
      });

      final result = downloadGitHubZip(
        GitHubRef.parse('github.com/acme/demo/tree/main'),
        maxBytes: 1024,
        client: client,
        cancelSignal: cancel.future,
      );
      final assertion = expectLater(
        result,
        throwsA(isA<http.RequestAbortedException>()),
      );
      await started.future;
      body.add([1, 2, 3]);
      cancel.complete();
      await assertion;
    });
  });
}
