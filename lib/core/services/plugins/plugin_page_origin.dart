import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../utils/app_directories.dart';
import '../app_exit_flush.dart';
import 'plugin_folder_policy.dart';
import 'plugin_renderer.dart';

/// How a plugin page's origin is addressed on this platform.
enum LoopbackHostPolicy {
  /// One address per plugin in `127.0.0.0/8`: 127.0.0.2, 127.0.0.3, …
  ///
  /// Windows and Android route the whole of 127/8 to the loopback interface
  /// (measured on Windows: 127.0.0.2/.3/.4 each bound and answered), so the
  /// host itself is what separates one plugin's origin from another's.
  dedicated,

  /// `127.0.0.1` for every plugin, one ephemeral port each.
  ///
  /// Apple platforms only: stock macOS and iOS have 127.0.0.1 alone on `lo0`
  /// and an app cannot add an alias (`ifconfig lo0 alias` needs root), so the
  /// port is the only separator left. Same host on different ports is still one
  /// cookie jar, which is why Apple plugin pages also ask for
  /// `incognito: true` — see `pluginPageWebViewSettings` in
  /// `plugin_page_engine.dart`.
  shared,
}

/// The policy this platform can honour.
LoopbackHostPolicy loopbackHostPolicyFor(TargetPlatform platform) =>
    switch (platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => LoopbackHostPolicy.shared,
      _ => LoopbackHostPolicy.dedicated,
    };

/// One plugin's own origin: its own listener, its own address, its own document.
///
/// A document injected with `loadData` has an opaque origin — `location.origin`
/// is `"null"`, `isSecureContext` false, no `localStorage`, and Chromium will
/// not open its native `<input type="date">` / `time` pickers. Loopback HTTP is
/// a *potentially trustworthy* origin, so the page behaves like one a browser
/// navigated to. What it must **not** be is one origin for the whole app:
///
/// - a shared origin plus `connect-src *` let a plugin `fetch` its neighbour's
///   files;
/// - a shared origin shared one `localStorage`, one cookie jar and one set of
///   channel objects between every plugin;
/// - and the page-level shim that hid those was one `Object.getPrototypeOf`
///   away from being undone.
///
/// So each plugin gets a listener of its own, its document at the page's own
/// path (`/ui/index.html`), and its files resolved beside it, and the origin
/// boundary is the wall:
///
/// - two plugins are two origins, so a cross-origin `fetch` has no CORS header
///   to read and the browser hands the page an opaque response;
/// - `'self'` in the page's policy now means only this plugin, which is what
///   lets a page load its own styles, fonts and images at all;
/// - only a request whose `Host` is this origin's own `address:port` is
///   answered (403 otherwise), so a name that resolves to 127.0.0.2 from a web
///   page (DNS rebinding) cannot read it;
/// - the listener and the document live exactly as long as the page that holds
///   them: [release] on the last holder closes the server and forgets the
///   document.
///
/// Any process on the machine can still reach a loopback port, and any process
/// could read the plugin folder off disk; the boundary drawn here is the
/// *page's*.
final class PluginPageOrigin {
  PluginPageOrigin._({
    required this.id,
    required this.folder,
    required this.address,
    required this.port,
    required String document,
    required this._page,
    required this._onReleased,
  }) : _document = utf8.encode(document),
       _host = '${address.address}:$port';

  /// The plugin (or creator draft) folder this origin serves.
  final String id;

  /// The canonical folder every request is resolved against.
  final String folder;

  /// The address this origin is bound to. See [LoopbackHostPolicy].
  final InternetAddress address;

  /// The ephemeral port this origin is bound to.
  final int port;

  /// `address:port`, exactly what the `Host` header must say.
  final String _host;

  final void Function(PluginPageOrigin origin) _onReleased;

  List<int> _document;
  List<String> _page;
  HttpServer? _server;
  int _holders = 0;
  bool _closed = false;

  /// The document's URL: the page's own path inside this plugin's origin.
  ///
  /// A page authored at `ui/index.html` is served at `/ui/index.html`, so its
  /// own `<img src="logo.png">` resolves to `/ui/logo.png` — exactly the file
  /// layout the author wrote. A plugin with no page has its shell at `/`.
  Uri get url => _page.isEmpty
      ? Uri(scheme: 'http', host: address.address, port: port, path: '/')
      : Uri(
          scheme: 'http',
          host: address.address,
          port: port,
          pathSegments: _page,
        );

  /// One page now depends on this origin. Every holder releases it.
  void hold() {
    if (_closed) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page origin ${url.origin} is closed',
      );
    }
    _holders++;
  }

  /// Gives this holder's page up. The last one closes the listener and forgets
  /// the document, so a rendered draft is not readable for the rest of the
  /// process.
  Future<void> release() async {
    if (_closed) return;
    if (_holders > 0) _holders--;
    if (_holders > 0) return;
    _closed = true;
    await _close();
    _onReleased(this);
  }

  /// The newest composition for this plugin. A second page of the same plugin
  /// shares the origin but must not be handed the composition of the page
  /// before it (a theme switch happens between two page opens).
  void _republish(String document, List<String> page) {
    _document = utf8.encode(document);
    _page = page;
  }

  Future<void> _close() async {
    final server = _server;
    _server = null;
    if (server == null) return;
    try {
      await server.close(force: true);
    } catch (error) {
      // A listener whose socket already went away is not something the page
      // owner can act on; the page is closing regardless.
      debugPrint('plugin page origin ${url.origin}: close failed: $error');
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method != 'GET') {
        await _answer(response, HttpStatus.methodNotAllowed);
        return;
      }
      // DNS rebinding: a page on the web can make a name resolve to this
      // address, but the request it sends carries its own `Host`. Only the page
      // served from here says this origin's own address and port.
      final host = request.headers.value(HttpHeaders.hostHeader) ?? '';
      if (host.toLowerCase() != _host.toLowerCase()) {
        await _answer(response, HttpStatus.forbidden);
        return;
      }
      final segments = _segmentsOf(request.uri);
      if (segments == null) {
        await _answer(response, HttpStatus.notFound);
        return;
      }
      if (listEquals(segments, _page)) {
        await _send(
          response,
          ContentType('text', 'html', charset: 'utf-8'),
          _document,
        );
        return;
      }
      final file = File(p.joinAll(<String>[folder, ...segments]));
      // Every segment was already checked as one safe path segment; this is the
      // same second check `_extract` makes for a peer's zip.
      final path = p.canonicalize(file.path);
      if (!p.isWithin(folder, path)) {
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
    // No CORS header on purpose: one plugin's files are not readable by another
    // plugin or by a web page, and the absence of `Access-Control-Allow-Origin`
    // is what makes a cross-origin read opaque.
    //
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
  /// single safe path segment. Empty segments are dropped: `/` is the document.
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
    final relative = <String>[];
    for (final segment in segments) {
      if (segment.isEmpty) continue;
      if (!isSafePathSegment(segment)) return null;
      relative.add(segment);
    }
    return relative;
  }

  /// The type a browser needs to run a plugin's own files.
  ///
  /// Deliberately a short explicit table: a plugin page ships HTML, scripts,
  /// styles, a few images and a font, and anything else is bytes.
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
}

/// Every plugin page origin in the app: one listener per plugin, for the life of
/// the pages that hold it.
///
/// The instance is the process's: [start] creates it (or reuses the running
/// one), [close] gives every listener back. A plugin id keeps its address while
/// its pages live, and an address is never handed to a *different* id for the
/// life of the data directory: on Windows and Android the cookie jar is keyed by
/// host, and the shim is not a boundary, so a shared host would be a shared jar.
/// Ports may change; hosts are never reused — and the next host is persisted in
/// `<appData>/plugin-page-origin.json`, because the cookie jar outlives the
/// process. A reset of the data directory drops the mark and the cookies with it.
final class PluginPageOrigins {
  PluginPageOrigins({
    required Directory pluginsRoot,
    required Directory draftsRoot,
    LoopbackHostPolicy? policy,
    File? hostFile,
  }) : _pluginsRoot = p.canonicalize(pluginsRoot.path),
       _draftsRoot = p.canonicalize(draftsRoot.path),
       _policy = policy ?? loopbackHostPolicyFor(defaultTargetPlatform),
       _hostFile =
           hostFile ??
           File(
             p.join(p.dirname(p.canonicalize(pluginsRoot.path)), _hostFileName),
           ) {
    // Read once: every launch continues the sequence the previous one left, so a
    // host that a plugin page wrote a cookie on is not offered to the next
    // plugin after a restart. A file this build cannot read is a page error, not
    // a reason to start over from 2 — that would re-open the leak.
    if (_policy == LoopbackHostPolicy.dedicated) {
      _nextHost = _readAllocation();
    }
  }

  final String _pluginsRoot;
  final String _draftsRoot;
  final LoopbackHostPolicy _policy;

  /// Where the next host number is reserved. Deliberately outside every synced
  /// root: it describes this device's loopback bookkeeping, not plugin data.
  final File _hostFile;

  static const String _hostFileName = 'plugin-page-origin.json';

  final Map<String, PluginPageOrigin> _origins = <String, PluginPageOrigin>{};

  /// The next loopback host as a number in 127.0.0.0/8: `2` is 127.0.0.2 and
  /// `0x010203` is 127.1.2.3.
  ///
  /// Rising forever, across launches: a host a plugin page gave back is *not*
  /// reused, because a different plugin id on the same host would share that
  /// host's cookie jar. The range is 16.7M addresses, so the counter never
  /// meaningfully runs out — a creator draft that previews a new random id each
  /// time included.
  int _nextHost = 2;

  /// The app's registry, or null before the plugin layer starts it.
  static PluginPageOrigins? _current;

  static PluginPageOrigins? get current => _current;

  /// Starts — or reuses — the app's registry.
  static PluginPageOrigins start({
    required Directory pluginsRoot,
    required Directory draftsRoot,
    LoopbackHostPolicy? policy,
  }) {
    final existing = _current;
    if (existing != null) return existing;
    final origins = PluginPageOrigins(
      pluginsRoot: pluginsRoot,
      draftsRoot: draftsRoot,
      policy: policy,
    );
    _current = origins;
    // Listeners belong to the process: an exit request that really exits gives
    // them back instead of leaving them to the isolate.
    AppShutdown.register(origins._shutdown);
    return origins;
  }

  /// Closes every origin and forgets the registry. Idempotent.
  static Future<void> close() async {
    final origins = _current;
    _current = null;
    if (origins == null) return;
    AppShutdown.unregister(origins._shutdown);
    await origins.dispose();
  }

  /// Serves [document] as the page of the plugin whose folder is [folder], and
  /// returns the origin that holds it. The caller must [PluginPageOrigin.release]
  /// it — one call per page.
  ///
  /// [folder] must be the folder an id names — a direct child of the plugin root
  /// or of the drafts root — because the id is what a page's origin is keyed by.
  /// Publishing an already-served plugin keeps its listener and takes the newer
  /// document.
  ///
  /// A refused folder or a loopback address that cannot be bound is a
  /// [PluginHostException] — the same failure the page's own load reports, so
  /// the panel shows an error instead of an empty document. There is no fallback
  /// to a shared origin: one origin for every plugin is the defect this exists
  /// to remove.
  Future<PluginPageOrigin> publish({
    required Directory folder,
    required String document,
    required String page,
  }) async {
    final folderPath = p.canonicalize(folder.path);
    final id = p.basename(folderPath);
    final resolved = await _folderFor(id);
    if (resolved == null ||
        !p.equals(p.canonicalize(resolved.path), folderPath)) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page folder is not a plugin folder: $folderPath',
      );
    }
    final pagePath = _pageSegmentsOf(page);
    final existing = _origins[id];
    if (existing != null) {
      existing._republish(document, pagePath);
      existing.hold();
      return existing;
    }
    final origin = await _open(
      id: id,
      folder: folderPath,
      document: document,
      page: pagePath,
    );
    origin.hold();
    _origins[id] = origin;
    return origin;
  }

  /// [page] as path segments, refusing anything that is not one safe relative
  /// path inside the plugin folder.
  ///
  /// The manifest already validates `ui` (`_isSafeRelativeFile`), but the
  /// origin is what turns it into a URL, so it re-checks rather than trusting
  /// its caller. It normalizes the two spellings the manifest accepts but a URL
  /// should not carry — `./ui/index.html` and `ui//x.html` — while `..`, an
  /// absolute path, a colon and a backslash stay refused.
  static List<String> _pageSegmentsOf(String page) {
    if (page.startsWith('/') || page.contains('\\')) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page path is not a safe path: $page',
      );
    }
    final segments = <String>[];
    for (final segment in page.split('/')) {
      // `./ui/index.html` is a relative file the manifest validator accepts; the
      // origin drops the `.` instead of refusing a page that installs fine.
      if (segment.isEmpty || segment == '.') continue;
      if (!isSafePathSegment(segment)) {
        throw PluginHostException(
          PluginHostErrorCode.failed,
          'the plugin page path is not a safe path: $page',
        );
      }
      segments.add(segment);
    }
    return segments;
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

  Future<PluginPageOrigin> _open({
    required String id,
    required String folder,
    required String document,
    required List<String> page,
  }) async {
    final address = _addressFor();
    final HttpServer server;
    try {
      // Loopback only, ephemeral port. On Windows and Android the address is
      // this plugin's own; on Apple it is 127.0.0.1 and the port separates it.
      server = await HttpServer.bind(address, 0);
    } catch (error) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page origin $address could not start: $error',
      );
    }
    server.autoCompress = false;
    final origin = PluginPageOrigin._(
      id: id,
      folder: folder,
      address: address,
      port: server.port,
      document: document,
      page: page,
      onReleased: _forget,
    );
    origin._server = server;
    server.listen(origin._handle, onError: (Object _) {});
    return origin;
  }

  /// The address the next origin binds to.
  ///
  /// `shared` is Apple (one host, a port per plugin). `dedicated` takes a fresh
  /// host every time: an origin that closes never gives its host back, because a
  /// later plugin id on the same host would read that host's cookies.
  InternetAddress _addressFor() {
    switch (_policy) {
      case LoopbackHostPolicy.shared:
        return InternetAddress.loopbackIPv4;
      case LoopbackHostPolicy.dedicated:
        return _takeHost();
    }
  }

  /// The next never-used loopback host, as `127.<(n>>16) & 0xff>…`.
  ///
  /// 127.0.0.1 is left to everything else that uses loopback, so the range
  /// starts at 127.0.0.2 and walks the whole `127.0.0.0/8` — 16.7M pages — into
  /// 127.255.255.254. Only a process that served more plugin pages than that in
  /// one run can see this fail, and then the page says so instead of reusing a
  /// host some other plugin still has cookies on.
  ///
  /// The host is reserved in [_hostFile] *before* it is returned: the cookie jar
  /// it may write to survives a restart, so a host is only safe to hand out once
  /// the next launch can see it is taken.
  InternetAddress _takeHost() {
    const last = 0xFFFFFE;
    if (_nextHost > last) {
      throw const PluginHostException(
        PluginHostErrorCode.failed,
        'no free address left in 127.0.0.0/8 for plugin pages',
      );
    }
    final host = _nextHost;
    _writeAllocation(host + 1);
    _nextHost = host + 1;
    return InternetAddress(
      '127.${(host >> 16) & 0xFF}.${(host >> 8) & 0xFF}.${host & 0xFF}',
    );
  }

  /// The next host the previous launch reserved, or 2 when there is no file yet.
  ///
  /// A file that exists but cannot be read is a page error: falling back to 2
  /// would hand a fresh plugin the host whose cookies the last run's plugin left
  /// behind, which is the whole thing the file exists to prevent.
  int _readAllocation() {
    final file = _hostFile;
    if (!file.existsSync()) return 2;
    try {
      final parsed = jsonDecode(file.readAsStringSync());
      final next = parsed is Map<String, Object?> ? parsed['next'] : null;
      if (next is! int || next < 2) {
        throw FormatException('unexpected contents', file.path);
      }
      return next;
    } catch (error) {
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page origin allocation file ${file.path} is unreadable: '
        '$error',
      );
    }
  }

  /// Reserves [next] on disk. Temp file then rename, so a half-written file is
  /// never what the next launch reads.
  void _writeAllocation(int next) {
    final file = _hostFile;
    final temporary = File('${file.path}.tmp');
    try {
      file.parent.createSync(recursive: true);
      temporary.writeAsStringSync(
        jsonEncode(<String, Object?>{'version': 1, 'next': next}),
        flush: true,
      );
      temporary.renameSync(file.path);
    } catch (error) {
      // The host was not reserved, so it must not be handed out: a page that
      // cannot record its host would collide with the next launch.
      throw PluginHostException(
        PluginHostErrorCode.failed,
        'the plugin page origin allocation file ${file.path} could not be '
        'written: $error',
      );
    }
  }

  void _forget(PluginPageOrigin origin) {
    // Only this publication can stop answering for the id: a stale callback for
    // an id that already has a newer origin must not remove that newer one.
    // Its host is not offered again either — see [_takeHost].
    if (!identical(_origins[origin.id], origin)) return;
    _origins.remove(origin.id);
  }

  /// Stops answering everywhere. Documents already loaded keep what they have.
  Future<void> dispose() async {
    final origins = _origins.values.toList(growable: false);
    _origins.clear();
    for (final origin in origins) {
      await origin._close();
    }
  }

  late final Future<void> Function() _shutdown = dispose;
}
