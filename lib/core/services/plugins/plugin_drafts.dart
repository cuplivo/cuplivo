import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'plugin_manifest.dart';

/// One plugin being written by the creator tools, before it is installed.
///
/// A draft is a real folder under `<appData>/plugins/.drafts`. The catalog's
/// `scan()`, the provider's refresh and the sync plane all start from
/// `<appData>/plugins` but skip dot directories or walk one plugin id at a
/// time, so a draft cannot appear as an installed plugin or as a plugin-dir
/// blob.
class PluginDraft {
  const PluginDraft({
    required this.id,
    required this.directory,
    required this.conversationId,
    required this.template,
    required this.pluginId,
    required this.updatedAt,
  });

  final String id;
  final Directory directory;
  final String conversationId;
  final String template;
  final String pluginId;

  /// When the last write happened. The cleanup rule uses it to decide which
  /// draft is "the oldest thing this conversation forgot".
  final DateTime updatedAt;
}

enum PluginDraftFailure {
  /// No such draft, or it belongs to another conversation.
  notFound,

  /// The path is not one of the four files a plugin may consist of.
  pathNotAllowed,

  /// A file or the whole draft is over its size cap.
  tooLarge,

  /// The draft already has as many files as a plugin may have.
  tooManyFiles,

  /// `plugin.json` on disk does not pass the manifest rules.
  invalidManifest,
}

class PluginDraftException implements Exception {
  const PluginDraftException(this.reason, {this.message});

  final PluginDraftFailure reason;

  /// The validator's own sentence, for [PluginDraftFailure.invalidManifest].
  final String? message;

  @override
  String toString() => message ?? reason.name;
}

class PluginDraftWrite {
  const PluginDraftWrite({
    required this.path,
    required this.bytes,
    required this.lines,
  });

  final String path;
  final int bytes;
  final int lines;
}

/// Where the creator tools keep unfinished plugins.
///
/// Everything here is deliberately small and local: no database row, no sync,
/// no backup. An installed plugin is the only artifact that outlives this
/// folder, and it is created by the ordinary install path.
class PluginDrafts {
  PluginDrafts({required this.root, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final Directory root;
  final DateTime Function() _clock;

  /// The dot directory under `<appData>/plugins` that holds every draft.
  static const String draftsDirName = '.drafts';

  static const String metaName = '.draft.json';

  /// The four files a v1 plugin may have. Anything else is refused rather than
  /// written: the runtime inlines one entry script and one page, so a second JS
  /// file would never run and the author would not know why.
  static const Set<String> allowedPaths = <String>{
    'plugin.json',
    'main.js',
    'ui/index.html',
    'icon.svg',
  };

  static const int maxFileBytes = 64 * 1024;
  static const int maxDraftBytes = 256 * 1024;
  static const int maxFiles = 6;
  static const int maxDraftsPerConversation = 3;
  static const int maxDrafts = 20;
  static const Duration maxAge = Duration(days: 7);

  static final RegExp _draftIdPattern = RegExp(r'^d-[0-9a-f]{8}$');
  static final RegExp _pluginIdPattern = RegExp(
    r'^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?)*$',
  );

  /// Whether [id] is one of this store's draft folder names.
  static bool isDraftId(String id) => _draftIdPattern.hasMatch(id);

  /// Whether [relative] is a file path under `.drafts/<valid draftId>/`.
  ///
  /// Accepts either separator because the host-side caller may hand back a
  /// Windows path; the plugin model vocabulary is always posix.
  static bool isDraftRelativePath(String relative) {
    final normalized = relative.replaceAll('\\', '/');
    final prefix = '$draftsDirName/';
    if (!normalized.startsWith(prefix)) return false;
    final rest = normalized.substring(prefix.length);
    if (rest.isEmpty) return false;
    final segments = rest.split('/');
    if (segments.length < 2 || !isDraftId(segments.first)) return false;
    return segments.every((segment) => segment.isNotEmpty);
  }

  /// Starts a draft from one of the two templates. Returns the folder that was
  /// created, already readable by [open].
  ///
  /// Creating a draft is also the one moment cleanup runs, so an abandoned
  /// conversation cannot leave drafts behind until the next launch: an older
  /// draft for the same plugin id, a fourth draft in the same conversation, or
  /// a draft older than [maxAge] is deleted here.
  Future<PluginDraft> create({
    required String conversationId,
    required String template,
    required String id,
    required String name,
  }) async {
    if (template != 'footer' && template != 'panel') {
      throw const PluginDraftException(
        PluginDraftFailure.notFound,
        message: 'unknown template',
      );
    }
    if (id.length > 64 || !_pluginIdPattern.hasMatch(id)) {
      throw const PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message:
            'id must be lowercase segments separated by dots, at most 64 chars',
      );
    }
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      throw const PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message: 'name is required',
      );
    }

    await root.create(recursive: true);
    await _sweep(conversationId: conversationId, pluginId: id);

    String draftId;
    Directory directory;
    do {
      draftId = 'd-${_randomHex(8)}';
      directory = Directory(p.join(root.path, draftId));
    } while (await directory.exists());
    await directory.create(recursive: true);

    final files = _templates(template: template, id: id, name: trimmedName);
    for (final entry in files.entries) {
      final file = File(p.join(directory.path, entry.key));
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value);
    }
    final at = _clock().toUtc();
    await _writeMeta(
      directory,
      _draftMeta(
        conversationId: conversationId,
        template: template,
        pluginId: id,
        createdAt: at,
        updatedAt: at,
      ),
    );
    return PluginDraft(
      id: draftId,
      directory: directory,
      conversationId: conversationId,
      template: template,
      pluginId: id,
      updatedAt: at,
    );
  }

  /// Opens a draft this conversation owns. A draft owned by another
  /// conversation reads as missing, so one chat cannot inspect or install
  /// another's half-written plugin.
  Future<PluginDraft> open(String id, {required String conversationId}) async {
    if (!_draftIdPattern.hasMatch(id)) {
      throw const PluginDraftException(PluginDraftFailure.notFound);
    }
    final directory = Directory(p.join(root.path, id));
    final meta = await _readMeta(directory);
    if (meta == null ||
        meta['conversationId'] != conversationId ||
        !await directory.exists()) {
      throw const PluginDraftException(PluginDraftFailure.notFound);
    }
    return PluginDraft(
      id: id,
      directory: directory,
      conversationId: conversationId,
      template: '${meta['template'] ?? ''}',
      pluginId: '${meta['pluginId'] ?? ''}',
      updatedAt:
          DateTime.tryParse('${meta['updatedAt'] ?? ''}') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }

  /// The manifest a draft currently has, validated by the same rules an
  /// installed plugin goes through.
  Future<PluginManifest> manifest(PluginDraft draft) async {
    final file = File(p.join(draft.directory.path, 'plugin.json'));
    if (!await file.exists()) {
      throw const PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message: 'the draft has no plugin.json',
      );
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) {
        throw const FormatException('plugin.json must be an object');
      }
      return PluginManifest.fromJson(decoded.cast<String, dynamic>());
    } on FormatException catch (error) {
      throw PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message: error.message,
      );
    }
  }

  /// Reads one file of a draft, for the try run. Null when the draft has no
  /// such file, which the runtime reports as a broken entry.
  Future<String?> readFile(PluginDraft draft, String relative) async {
    if (!allowedPaths.contains(relative)) return null;
    final file = File(p.join(draft.directory.path, relative));
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  /// Replaces one file of a draft.
  ///
  /// `plugin.json` is validated before it is written, so a draft on disk always
  /// has a manifest the installer would accept; a bad one is refused here with
  /// the validator's own sentence rather than stored to fail later.
  Future<PluginDraftWrite> write(
    PluginDraft draft,
    String path,
    String content,
  ) async {
    if (!allowedPaths.contains(path)) {
      throw PluginDraftException(
        PluginDraftFailure.pathNotAllowed,
        message: 'path must be one of ${allowedPaths.join(', ')}',
      );
    }
    final bytes = utf8.encode(content);
    if (bytes.length > maxFileBytes) {
      throw PluginDraftException(
        PluginDraftFailure.tooLarge,
        message: 'a file may be at most ${maxFileBytes ~/ 1024} KB',
      );
    }

    if (path == 'plugin.json') {
      try {
        final decoded = jsonDecode(content);
        if (decoded is! Map) {
          throw const FormatException('plugin.json must be an object');
        }
        PluginManifest.fromJson(decoded.cast<String, dynamic>());
      } on FormatException catch (error) {
        throw PluginDraftException(
          PluginDraftFailure.invalidManifest,
          message: error.message,
        );
      }
    }

    final existing = <String, int>{};
    var total = 0;
    await for (final entity in draft.directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (name == metaName) continue;
      final length = await entity.length();
      existing[name] = length;
      total += length;
    }
    if (!existing.keys.contains(path) && existing.length >= maxFiles) {
      throw PluginDraftException(
        PluginDraftFailure.tooManyFiles,
        message: 'a plugin may have at most $maxFiles files',
      );
    }
    final nextTotal = total - (existing[path] ?? 0) + bytes.length;
    if (nextTotal > maxDraftBytes) {
      throw PluginDraftException(
        PluginDraftFailure.tooLarge,
        message: 'a draft may be at most ${maxDraftBytes ~/ 1024} KB',
      );
    }

    final file = File(p.join(draft.directory.path, path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    final meta = await _readMeta(draft.directory) ?? <String, dynamic>{};
    meta['updatedAt'] = _clock().toUtc().toIso8601String();
    if (path == 'plugin.json') {
      try {
        final decoded = jsonDecode(content);
        if (decoded is Map && decoded['id'] is String) {
          meta['pluginId'] = '${decoded['id']}';
        }
      } on FormatException {
        // write() validated it above; a second parse cannot fail here.
      }
    }
    await _writeMeta(draft.directory, meta);
    return PluginDraftWrite(
      path: path,
      bytes: bytes.length,
      lines: content.isEmpty ? 0 : '\n'.allMatches(content).length + 1,
    );
  }

  /// Removes a draft after a successful install. A hand edit that leaves the
  /// folder half-deleted is not fatal: the next cleanup retries.
  Future<void> delete(PluginDraft draft) async {
    if (await draft.directory.exists()) {
      await draft.directory.delete(recursive: true);
    }
  }

  /// Deletes what no living conversation can still want, then makes room for a
  /// new draft.
  Future<void> _sweep({
    required String conversationId,
    required String pluginId,
  }) async {
    if (!await root.exists()) return;
    final now = _clock();
    final drafts = <({Directory dir, Map<String, dynamic> meta})>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final meta = await _readMeta(entity);
      if (meta == null) {
        // A folder without metadata is not a draft this app wrote; it cannot be
        // opened by anything, so it is a leak rather than a draft.
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
        continue;
      }
      final updated =
          DateTime.tryParse('${meta['updatedAt'] ?? ''}') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      if (now.difference(updated) > maxAge) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
        continue;
      }
      drafts.add((dir: entity, meta: meta));
    }

    // A new draft for the same plugin id replaces the old one: two copies of
    // "the plugin I am making" is how a model edits the one the user will not
    // get.
    final removed = <Directory>{};
    for (final draft in drafts) {
      if (draft.meta['conversationId'] != conversationId) continue;
      if (draft.meta['pluginId'] != pluginId) continue;
      try {
        await draft.dir.delete(recursive: true);
        removed.add(draft.dir);
      } catch (_) {}
    }
    drafts.removeWhere((draft) => removed.contains(draft.dir));

    final mine =
        drafts
            .where((draft) => draft.meta['conversationId'] == conversationId)
            .toList()
          ..sort((a, b) => _updated(a.meta).compareTo(_updated(b.meta)));
    while (mine.length >= maxDraftsPerConversation) {
      final oldest = mine.removeAt(0);
      try {
        await oldest.dir.delete(recursive: true);
      } catch (_) {}
    }
    final all = drafts.toList()
      ..sort((a, b) => _updated(a.meta).compareTo(_updated(b.meta)));
    while (all.length >= maxDrafts) {
      final oldest = all.removeAt(0);
      try {
        await oldest.dir.delete(recursive: true);
      } catch (_) {}
    }
  }

  DateTime _updated(Map<String, dynamic> meta) =>
      DateTime.tryParse('${meta['updatedAt'] ?? ''}') ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  static Map<String, dynamic> _draftMeta({
    required String conversationId,
    required String template,
    required String pluginId,
    required DateTime createdAt,
    required DateTime updatedAt,
  }) => <String, dynamic>{
    'conversationId': conversationId,
    'template': template,
    'pluginId': pluginId,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
  };

  static Future<void> _writeMeta(
    Directory directory,
    Map<String, dynamic> meta,
  ) => File(p.join(directory.path, metaName)).writeAsString(jsonEncode(meta));

  static Future<Map<String, dynamic>?> _readMeta(Directory directory) async {
    final file = File(p.join(directory.path, metaName));
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? decoded.cast<String, dynamic>() : null;
    } on FormatException {
      return null;
    }
  }

  static String _randomHex(int length) {
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < length; i++) {
      buffer.write(random.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }

  static Map<String, String> _templates({
    required String template,
    required String id,
    required String name,
  }) {
    if (template == 'panel') {
      return <String, String>{
        'plugin.json': const JsonEncoder.withIndent('  ').convert({
          'schema': 1,
          'id': id,
          'name': name,
          'description': 'One line describing what this page shows',
          'version': '0.1.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': ['panel', 'storage'],
          'ui': 'ui/index.html',
        }),
        'main.js': _panelEntry,
        'ui/index.html': _panelPage,
      };
    }
    return <String, String>{
      'plugin.json': const JsonEncoder.withIndent('  ').convert({
        'schema': 1,
        'id': id,
        'name': name,
        'description': 'One line describing what this plugin shows',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': ['footer', 'storage'],
        'contributes': {
          'slots': [
            {
              'slot': 'chat.footer',
              'refresh': {'visibleEverySec': 60},
            },
          ],
        },
      }),
      'main.js': _footerEntry,
    };
  }

  static const String _footerEntry = r'''
// One line in the chat footer. Replace the text with what the plugin shows.
async function render(slot, inputs) {
  var now = await cuplivo.clock();
  return [
    'root = Text(text="It works · ' + now.localDate + '", ',
    '  variant="caption", tone="success")'
  ].join('');
}
''';

  static const String _panelEntry = r'''
// The page draws this plugin; the entry runs inside that page.
async function render(slot, inputs) {
  return 'root = Text(text="Open the panel to see this plugin")';
}
''';

  static const String _panelPage = r'''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  body { margin: 0; padding: 20px; background: var(--cpl-bg); color: var(--cpl-fg);
         font-family: system-ui, sans-serif; }
  .card { background: var(--cpl-card); border: 1px solid var(--cpl-line);
          border-radius: 14px; padding: 18px 16px; }
  h1 { font-size: 17px; margin: 0 0 6px; }
  p { color: var(--cpl-sec); font-size: 13px; margin: 0; }
</style>
</head>
<body>
  <div class="card">
    <h1>Hello from the plugin</h1>
    <p id="line">The host injected the app colours; this card uses them.</p>
  </div>
  <script>
    async function refresh() {
      var now = await cuplivo.clock();
      document.getElementById('line').textContent =
        'Today is ' + now.localDate + '.';
    }
    window.addEventListener('cuplivo:panel-open', refresh);
    refresh();
  </script>
</body>
</html>
''';
}
