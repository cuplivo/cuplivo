import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../utils/app_directories.dart';
import '../app_exit_flush.dart';
import 'plugin_folder_policy.dart';
import 'plugin_renderer.dart';

/// The one loopback origin every plugin document is served from.
///
/// A document injected with `loadData` has an opaque origin: `location.origin`
/// reads `"null"`, `window.isSecureContext` is false, `localStorage` does not
/// exist, and Chromium refuses to open its native `<input type="date">` /
/// `time` pickers from it (measured on a phone, 2026-12-22). Loopback HTTP is a
/// *potentially trustworthy* origin by the HTML spec, so a page served from
/// `http://127.0.0.1:<port>/` behaves like one a browser navigated to.
///
/// ## One server, one port, process lifetime
///
/// [start] builds the app's single instance and [publish] binds it lazily, on
/// the first document. The listener is kept for the process: a document's
/// origin has to stay valid for as long as its page lives, and a pooled page
/// outlives the panel that showed it. A second page of the same plugin reuses
/// the same origin instead of binding another port, so one plugin is one
/// storage partition and one `location.origin` string.
///
/// ## What it answers
///
/// `GET /plugins/<id>/<relpath>`, and nothing else:
///
/// - `<id>` is resolved by [pluginFolderIn] against the installed plugin root
///   or the drafts root, so a request cannot name a folder outside them.
/// - the resolved path is canonicalized and compared against that folder, so
///   `..`, an absolute path, a drive letter or a Windows alternate data stream
///   all miss the folder and get a 404.
/// - only a plain file is served: a directory is not a listing, and a symlink
///   is not followed out of the folder.
/// - only `GET` is answered; everything else is a 405.
/// - `/plugins/<id>/__page__.html` is the composed document (CSP, shim, page and
///   entry), so relative URLs in the page's markup resolve under the plugin's
///   own path.
///
/// Any process on the machine can reach 127.0.0.1, and any process on the
/// machine could read the plugin folder off disk anyway — the boundary this
/// class draws is the *page's*, not the OS user's. A page is confined by two
/// things: what this server is willing to answer, and the Content-Security-
/// Policy composed into its document (`PluginSandbox.policy`), which is what
/// keeps one plugin's page out of another plugin's files on this shared origin.
final class PluginPageOrigin {
  PluginPageOrigin({
    required Directory pluginsRoot,
    required Directory draftsRoot,
  }) : _pluginsRoot = p.canonicalize(pluginsRoot.path),
       _draftsRoot = p.canonicalize(draftsRoot.path);

  /// The composed document's file name under a plugin's path.
  static const String documentName = '__page__.html';

  /// The first path segment of everything this origin answers.
  static const String _prefix = 'plugins';

  /// `/plugins/<id>/<relpath>` has an id and at least one path segment.
  static const int _minimumSegments = 3;

  final String _pluginsRoot;
  final String _draftsRoot;

  final Map<String, _Published> _documents = <String, _Published>{};

  HttpServer? _server;
  Future<HttpServer>? _binding;

  /// The one origin this process serves plugin documents from.
  static PluginPageOrigin? _current;

  /// The app's origin, or null before the plugin layer starts it.
  static PluginPageOrigin? get current => _current;

  /// Starts — or reuses — the app's one origin.
  ///
  /// Reuse is the point: every page of every plugin shares one origin, so a
  /// second start must not bind a second port and invalidate the documents
  /// already loaded. Port binding itself happens on the first [publish].
  static PluginPageOrigin start({
    required Directory pluginsRoot,
    required Directory draftsRoot,
  }) {
    final existing = _current;
    if (existing != null) return existing;
    final origin = PluginPageOrigin(
      pluginsRoot: pluginsRoot,
      draftsRoot: draftsRoot,
    );
    _current = origin;
    // The listener belongs to the process, not to one provider: an exit request
    // that really exits gives it back instead of leaving it to the isolate.
    AppShutdown.register(origin._shutdown);
    return origin;
  }

  /// Closes the app's origin and forgets it. Idempotent; the next [start] binds
  /// a fresh port.
  static Future<void> close() async {
    final origin = _current;
    _current = null;
    if (origin == null) return;
    AppShutdown.unregister(origin._shutdown);
    await origin.dispose();
  }

  /// Serves [document] as the page of the plugin whose folder is [folder], and
  /// returns its URL.
  ///
  /// [folder] must be the folder an id names — a direct child of the plugin
  /// root or of the drafts root — because the id is what a request carries and
  /// what this server resolves again on every file. Publishing the same plugin
  /// twice keeps one URL and takes the newer document: a page opened after a
  /// theme switch must not be handed the composition of the page before it.
  ///
  /// A refused folder or a port that cannot be bound is a
  /// [PluginHostException] — the same failure the page's own load reports, so
  /// the panel shows an error instead of an empty document.
  Future<Uri> publish({
    required Directory folder,
    required String document,
  }) async {
    final path = p.canonicalize(folder.path);
    final id = p.basename(path);
    final resolved = await _folderFor(id);
    if (resolved == null || !p.equals(p.canonicalize(resolved.path), path)) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page folder is not a plugin folder: $path',
      );
    }
    final server = await _bind();
    _documents[id] = _Published(folder: path, body: utf8.encode(document));
    return Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      pathSegments: <String>[_prefix, id, documentName],
    );
  }

  /// The folder [id] names, or null when it names none that exists.
  ///
  /// Installed plugins are direct children of the plugin root; a creator draft
  /// is a direct child of the drafts root and is served under its own folder
  /// name. Both go through [pluginFolderIn], so an id from the wire, from a URL
  /// or from a draft is the same single safe path segment here as everywhere
  /// else in the plugin layer.
  Future<Directory?> _folderFor(String id) async {
    for (final root in <String>[_pluginsRoot, _draftsRoot]) {
      final folder = pluginFolderIn(Directory(root), id);
      if (folder == null) continue;
      if (await folder.exists()) return folder;
      // A draft folder can be gone while a page still asks; do not let it
      // shadow an installed plugin folder that does exist.
    }
    return null;
  }

  /// Binds the listener once, however many pages ask at the same time.
  Future<HttpServer> _bind() {
    final server = _server;
    if (server != null) return Future<HttpServer>.value(server);
    return _binding ??= _start().whenComplete(() => _binding = null);
  }

  Future<HttpServer> _start() async {
    final HttpServer server;
    try {
      // Loopback only, and an ephemeral port: the origin is for this process's
      // own pages, never for the network the device is on.
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } catch (error) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page origin could not start: $error',
      );
    }
    // Nothing here is worth compressing: a plugin folder holds small files, and
    // a stream that changes shape under `Content-Length` is a broken answer.
    server.autoCompress = false;
    server.listen(_handle, onError: (Object _) {});
    _server = server;
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method != 'GET') {
        await _answer(response, HttpStatus.methodNotAllowed);
        return;
      }
      final segments = _segmentsOf(request.uri);
      if (segments == null || segments.length < _minimumSegments) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      if (segments.first != _prefix) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      final id = segments[1];
      final published = _documents[id];
      if (published == null) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      // Resolved again on every request, not read from the publication: the id
      // is what the request carries, and it must still name the folder this
      // origin published under it.
      final folder = await _folderFor(id);
      if (folder == null) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      final folderPath = p.canonicalize(folder.path);
      if (!p.equals(folderPath, published.folder)) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      final relative = segments.sublist(2);
      if (relative.length == 1 && relative.single == documentName) {
        await _send(
          response,
          ContentType('text', 'html', charset: 'utf-8'),
          published.body,
        );
        return;
      }
      final file = File(p.joinAll(<String>[folderPath, ...relative]));
      // `_segmentsOf` already refused `..`, a separator inside a segment and an
      // absolute path; canonicalizing and comparing is the same second check
      // `_extract` makes for a peer's zip.
      final path = p.canonicalize(file.path);
      if (!p.isWithin(folderPath, path)) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      // A directory is not a listing, and a link is not followed: a plugin
      // folder is installed code, not a way out of itself.
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      await _send(
        response,
        _contentTypeOf(path),
        await File(path).readAsBytes(),
      );
    } catch (error) {
      // The page went away mid-answer, or the disk did. Nothing is left to
      // report to a document that is gone.
      try {
        await _answer(response, HttpStatus.internalServerError);
      } catch (_) {}
    }
  }

  static Future<void> _send(
    HttpResponse response,
    ContentType type,
    List<int> body,
  ) async {
    response.headers.contentType = type;
    // A plugin's folder changes under a live page — an update, a draft being
    // edited — so a cached answer would be the file from before the change.
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.contentLength = body.length;
    response.add(body);
    await response.close();
  }

  static Future<void> _answer(HttpResponse response, int status) async {
    response.statusCode = status;
    await response.close();
  }

  /// The decoded path segments of [uri], or null when any one of them is not a
  /// single safe path segment.
  ///
  /// `pathSegments` decodes before we see it, so `%2F` arrives as a separator
  /// inside one segment — [isSafePathSegment] then refuses it, and with it the
  /// NUL, the colon (an alternate data stream on Windows), the trailing dot or
  /// space and the device names.
  static List<String>? _segmentsOf(Uri uri) {
    final List<String> segments;
    try {
      segments = uri.pathSegments;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
    for (final segment in segments) {
      if (!isSafePathSegment(segment)) return null;
    }
    return segments;
  }

  /// The type a browser needs to run a plugin's own files.
  ///
  /// Deliberately a short explicit table: a plugin page ships HTML, scripts,
  /// styles, a few images and a font, and anything else is bytes. Guessing at
  /// more extensions is how a page ends up executing a file as something it is
  /// not.
  static ContentType _contentTypeOf(String path) {
    switch (p.extension(path).toLowerCase()) {
      case '.html':
        return ContentType('text', 'html', charset: 'utf-8');
      case '.js':
        return ContentType('text', 'javascript', charset: 'utf-8');
      case '.css':
        return ContentType('text', 'css', charset: 'utf-8');
      case '.json':
        return ContentType('application', 'json', charset: 'utf-8');
      case '.svg':
        return ContentType('image', 'svg+xml', charset: 'utf-8');
      case '.png':
        return ContentType('image', 'png');
      case '.jpg':
        return ContentType('image', 'jpeg');
      case '.webp':
        return ContentType('image', 'webp');
      case '.woff2':
        return ContentType('font', 'woff2');
      case '.txt':
        return ContentType('text', 'plain', charset: 'utf-8');
      case '.csv':
        return ContentType('text', 'csv', charset: 'utf-8');
      default:
        return ContentType('application', 'octet-stream');
    }
  }

  /// Stops answering. Documents already loaded keep what they have.
  Future<void> dispose() async {
    final server = _server;
    _server = null;
    _binding = null;
    _documents.clear();
    if (server == null) return;
    try {
      await server.close(force: true);
    } catch (error) {
      // A listener whose socket already went away is not something the page
      // owner can act on; the process is closing regardless.
      debugPrint('plugin page origin: close failed: $error');
    }
  }

  late final Future<void> Function() _shutdown = dispose;
}

/// One document this origin answers for.
final class _Published {
  _Published({required this.folder, required this.body});

  /// The canonical folder the document was published from.
  final String folder;

  /// The composed document, exactly as the host built it.
  final List<int> body;
}
