import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// A GitHub repository location: owner, repo, an optional branch and an
/// optional folder inside it.
///
/// One parser for every GitHub import (skills, plugins), so the accepted link
/// shapes cannot drift between the two forms.
class GitHubRef {
  const GitHubRef({
    required this.owner,
    required this.repo,
    this.ref,
    this.subdir,
  });

  final String owner;
  final String repo;
  final String? ref;
  final String? subdir;

  static GitHubRef parse(String raw) {
    final parsed = tryParse(raw);
    if (parsed == null) {
      throw FormatException('Not a GitHub repository address: $raw');
    }
    return parsed;
  }

  /// Accepts `owner/repo`, `github.com/owner/repo`, full URLs, `tree`/`blob`
  /// links with a branch and folder, and `raw.githubusercontent.com` links.
  /// Returns null for anything else — a GitLab or arbitrary URL is not a
  /// GitHub repository, and guessing would download the wrong thing.
  static GitHubRef? tryParse(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return null;
    if (!text.contains('://')) {
      final segments = text.split('/');
      final shorthand =
          segments.length == 2 &&
          segments.every((segment) => segment.isNotEmpty) &&
          !segments.first.contains('.');
      text = shorthand ? 'https://github.com/$text' : 'https://$text';
    }
    final uri = Uri.tryParse(text);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    final parts = [
      for (final segment in uri.pathSegments)
        if (segment.isNotEmpty) segment,
    ];
    if (host == 'raw.githubusercontent.com') {
      if (parts.length < 3) return null;
      return GitHubRef(
        owner: parts[0],
        repo: _stripGitSuffix(parts[1]),
        ref: parts[2],
        subdir: _subdirFromFilePath(parts.skip(3).join('/')),
      );
    }
    if (host != 'github.com' && host != 'www.github.com') return null;
    if (parts.length < 2) return null;
    final owner = parts[0];
    final repo = _stripGitSuffix(parts[1]);
    if (parts.length == 2) {
      return GitHubRef(owner: owner, repo: repo);
    }
    final kind = parts[2];
    if (kind != 'tree' && kind != 'blob' && kind != 'raw') {
      return GitHubRef(owner: owner, repo: repo);
    }
    if (parts.length < 4) {
      return GitHubRef(owner: owner, repo: repo);
    }
    final ref = parts[3];
    final rest = parts.skip(4).join('/');
    if (kind == 'tree') {
      return GitHubRef(
        owner: owner,
        repo: repo,
        ref: ref,
        subdir: rest.isEmpty ? null : rest,
      );
    }
    return GitHubRef(
      owner: owner,
      repo: repo,
      ref: ref,
      subdir: _subdirFromFilePath(rest),
    );
  }
}

String _stripGitSuffix(String repo) {
  return repo.endsWith('.git') ? repo.substring(0, repo.length - 4) : repo;
}

String? _subdirFromFilePath(String filePath) {
  if (filePath.isEmpty) return null;
  final posix = filePath.replaceAll('\\', '/');
  final dir = p.posix.dirname(posix);
  if (dir == '.' || dir == '/') return null;
  return dir;
}

/// Why a GitHub archive could not be fetched.
enum GitHubSourceFailure {
  /// 401/403/404 — the repository does not exist, is private, or the branch
  /// in the link is gone.
  notFound,

  /// The request did not finish within the caller's deadline.
  timeout,
}

/// A GitHub request failed in a way the user has to be told about.
///
/// Network errors are deliberately **not** wrapped: a `SocketException` or a
/// `ClientException` from the transport keeps propagating, so a caller can tell
/// "the network is down" from "the repository is not there" without this type
/// having to enumerate every transport failure.
class GitHubSourceException implements Exception {
  const GitHubSourceException(this.reason, {this.statusCode});

  final GitHubSourceFailure reason;
  final int? statusCode;

  @override
  String toString() => switch (reason) {
    GitHubSourceFailure.notFound =>
      'GitHub repository or branch not found${statusCode == null ? '' : ' ($statusCode)'}',
    GitHubSourceFailure.timeout => 'GitHub download timed out',
  };
}

/// Bytes received so far, and the total when the server declared one.
class GitHubDownloadProgress {
  const GitHubDownloadProgress(this.receivedBytes, {this.totalBytes});

  final int receivedBytes;
  final int? totalBytes;

  double? get fraction {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    return (receivedBytes / total).clamp(0.0, 1.0);
  }
}

const Map<String, String> _githubHeaders = {
  'User-Agent': 'Cuplivo',
  'Accept': 'application/vnd.github+json',
};

/// Downloads the archive of [ref]'s repository and returns its bytes.
///
/// One implementation for every GitHub import: the default branch is looked up
/// when the link names none, `main` falls back to `master`, a cancellation
/// signal aborts the request, and the size cap is enforced before and while the
/// body is read. Only the "fetch bytes" part is shared — what to do with a
/// skill or a plugin archive stays in the caller (a plugin has its own manifest
/// rules and a 64 MB cap, a skill insists on SKILL.md and allows 200 MB).
///
/// Throws [GitHubSourceException] for not-found and timeout, rethrows
/// [http.RequestAbortedException] when [cancelSignal] fires, and lets transport
/// errors (`SocketException`, `http.ClientException`) through unchanged.
/// A body over [maxBytes] throws [FormatException].
Future<List<int>> downloadGitHubZip(
  GitHubRef ref, {
  required int maxBytes,
  http.Client? client,
  Future<void>? cancelSignal,
  void Function(GitHubDownloadProgress progress)? onProgress,
  Duration timeout = const Duration(minutes: 5),
}) async {
  final abort = Completer<void>();
  var timedOut = false;
  void abortNow() {
    if (!abort.isCompleted) abort.complete();
  }

  if (cancelSignal != null) {
    unawaited(cancelSignal.then((_) => abortNow()));
  }
  final deadline = Timer(timeout, () {
    timedOut = true;
    abortNow();
  });

  final ownsClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    final bytes =
        await _download(
          httpClient,
          ref,
          maxBytes: maxBytes,
          abortTrigger: abort.future,
          onProgress: onProgress,
        ).timeout(
          timeout,
          onTimeout: () {
            timedOut = true;
            abortNow();
            throw const GitHubSourceException(GitHubSourceFailure.timeout);
          },
        );
    return bytes;
  } on http.RequestAbortedException {
    if (timedOut) {
      throw const GitHubSourceException(GitHubSourceFailure.timeout);
    }
    rethrow;
  } finally {
    deadline.cancel();
    if (ownsClient) httpClient.close();
  }
}

Future<List<int>> _download(
  http.Client client,
  GitHubRef ref, {
  required int maxBytes,
  required Future<void> abortTrigger,
  void Function(GitHubDownloadProgress progress)? onProgress,
}) async {
  final branch = await _resolveBranch(client, ref, abortTrigger);
  Future<http.StreamedResponse> getZip(String resolved) {
    final request = http.AbortableRequest(
      'GET',
      Uri.https(
        'codeload.github.com',
        '/${ref.owner}/${ref.repo}/zip/$resolved',
      ),
      abortTrigger: abortTrigger,
    )..headers.addAll(_githubHeaders);
    return client.send(request);
  }

  var response = await getZip(branch);
  if (response.statusCode == 404 && ref.ref == null && branch == 'main') {
    await response.stream.listen(null).cancel();
    response = await getZip('master');
  }
  if (response.statusCode == 401 ||
      response.statusCode == 403 ||
      response.statusCode == 404) {
    await response.stream.listen(null).cancel();
    throw GitHubSourceException(
      GitHubSourceFailure.notFound,
      statusCode: response.statusCode,
    );
  }
  if (response.statusCode < 200 || response.statusCode >= 300) {
    await response.stream.listen(null).cancel();
    throw HttpException(
      'GitHub zip download failed (${response.statusCode})',
      uri: response.request?.url,
    );
  }

  final total = response.contentLength;
  final capMessage = 'zip exceeds ${maxBytes ~/ (1024 * 1024)} MB';
  if (total != null && total > maxBytes) {
    await response.stream.listen(null).cancel();
    throw FormatException(capMessage);
  }

  var received = 0;
  final builder = BytesBuilder(copy: false);
  final clock = Stopwatch()..start();
  void report() {
    onProgress?.call(GitHubDownloadProgress(received, totalBytes: total));
    clock.reset();
  }

  report();
  await for (final chunk in response.stream) {
    received += chunk.length;
    if (received > maxBytes) {
      throw FormatException(capMessage);
    }
    builder.add(chunk);
    if (clock.elapsedMilliseconds >= 100) report();
  }
  report();
  return builder.takeBytes();
}

/// The branch to download: the one in the link, else the repository's default,
/// else `main`.
///
/// A failed lookup is not fatal: the archive request still works with the
/// fallback, so a rate-limited API does not block an import.
Future<String> _resolveBranch(
  http.Client client,
  GitHubRef ref,
  Future<void> abortTrigger,
) async {
  final named = ref.ref;
  if (named != null && named.isNotEmpty) return named;
  try {
    final request = http.AbortableRequest(
      'GET',
      Uri.https('api.github.com', '/repos/${ref.owner}/${ref.repo}'),
      abortTrigger: abortTrigger,
    )..headers.addAll(_githubHeaders);
    final response = await http.Response.fromStream(await client.send(request));
    if (response.statusCode >= 200 && response.statusCode < 300) {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['default_branch'] != null) {
        final branch = decoded['default_branch'].toString().trim();
        if (branch.isNotEmpty) return branch;
      }
    }
  } on http.RequestAbortedException {
    rethrow;
  } catch (error) {
    debugPrint('GitHub default_branch lookup failed: $error');
  }
  return 'main';
}
