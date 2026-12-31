import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'plugin_install_record.dart';
import 'plugin_manifest.dart';

/// One plugin being written by the creator tools, before it is installed.
///
/// A draft is a real folder under `<appData>/plugins/.drafts`. The catalog's
/// `scan()`, the provider's refresh and the sync plane all start from
/// `<appData>/plugins` but skip dot directories or walk one plugin id at a
/// time, so a draft cannot appear as an installed plugin or as a synced
/// plugin folder (a root exists only for a plugin *row*, protocol 16).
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

  /// The template the draft started from, or [PluginDrafts.installedTemplate]
  /// when it was seeded from an installed plugin's code.
  final String template;
  final String pluginId;

  /// When the last write happened. The cleanup rule uses it to decide which
  /// draft is "the oldest thing this conversation forgot".
  final DateTime updatedAt;
}

enum PluginDraftFailure {
  /// No such draft, or it belongs to another conversation.
  notFound,

  /// `plugin.json` on disk does not pass the manifest rules.
  invalidManifest,

  /// The folder a draft was seeded from is not a readable plugin.
  notInstalled,
}

class PluginDraftException implements Exception {
  const PluginDraftException(this.reason, {this.message});

  final PluginDraftFailure reason;

  /// The validator's own sentence, for [PluginDraftFailure.invalidManifest].
  final String? message;

  @override
  String toString() => message ?? reason.name;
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

  static const int maxDraftsPerConversation = 3;
  static const int maxDrafts = 20;
  static const Duration maxAge = Duration(days: 7);

  /// The `template` a draft records when its files came from an installed copy
  /// instead of one of the two templates.
  static const String installedTemplate = 'installed';

  static final RegExp _draftIdPattern = RegExp(r'^d-[0-9a-f]{8}$');
  static final RegExp _pluginIdPattern = RegExp(
    r'^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?)*$',
  );

  /// Whether [id] is one of this store's draft folder names.
  static bool isDraftId(String id) => _draftIdPattern.hasMatch(id);

  /// Whether [id] is a plugin id the manifest rules accept.
  static bool isPluginId(String id) =>
      id.length <= 64 && _pluginIdPattern.hasMatch(id);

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
    if (!isPluginId(id)) {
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

  /// Creates a draft from an installed plugin's code, so an installed plugin
  /// can be edited where writes need no approval: the draft is not under
  /// `<plugins>/<id>/`, and the install at the end is the one approval.
  ///
  /// [source] is the installed folder (`<plugins>/<id>`). It is validated with
  /// the same rules an install uses — a readable `plugin.json`, a manifest that
  /// passes [PluginManifest.fromJson], and the entry file beside it — and its
  /// id and version become the draft's. Code files only: the plugin's own
  /// `data/` and everything the host keeps beside the code (`.install.json`,
  /// `.trash`, `.superseded`, any dot-entry) stay with the installed copy.
  ///
  /// Everything else matches [create]: the draft belongs to [conversationId],
  /// the sweep runs before it is made, and a draft for the same plugin id in
  /// the same conversation is replaced. Returns the draft and the code files
  /// copied into it, so the caller can tell the model what it now has.
  Future<({PluginDraft draft, List<String> files})> seedFromInstalled(
    Directory source, {
    required String conversationId,
  }) async {
    final manifest = await _readInstalledManifest(source);
    await root.create(recursive: true);
    await _sweep(conversationId: conversationId, pluginId: manifest.id);

    String draftId;
    Directory directory;
    do {
      draftId = 'd-${_randomHex(8)}';
      directory = Directory(p.join(root.path, draftId));
    } while (await directory.exists());
    await directory.create(recursive: true);

    final copied = <String>[];
    try {
      await for (final entity in source.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = p.relative(entity.path, from: source.path);
        final posix = p.posix.joinAll(p.split(relative));
        if (!PluginInstallRecord.isCodeFile(posix)) continue;
        final destination = File(p.join(directory.path, relative));
        await destination.parent.create(recursive: true);
        await entity.copy(destination.path);
        copied.add(posix);
      }
    } catch (error) {
      // A half-copied draft would look editable and install a partial plugin.
      try {
        await directory.delete(recursive: true);
      } catch (_) {}
      throw PluginDraftException(
        PluginDraftFailure.notInstalled,
        message: 'could not read ${source.path}: $error',
      );
    }
    copied.sort();
    final at = _clock().toUtc();
    await _writeMeta(
      directory,
      _draftMeta(
        conversationId: conversationId,
        template: installedTemplate,
        pluginId: manifest.id,
        createdAt: at,
        updatedAt: at,
      ),
    );
    return (
      draft: PluginDraft(
        id: draftId,
        directory: directory,
        conversationId: conversationId,
        template: installedTemplate,
        pluginId: manifest.id,
        updatedAt: at,
      ),
      files: copied,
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

  /// Reads one file of a draft, for the try run. Null when the path escapes the
  /// draft or the draft has no such file, which the runtime reports as a broken
  /// entry.
  Future<String?> readFile(PluginDraft draft, String relative) async {
    if (relative.contains('\u0000') || p.isAbsolute(relative)) return null;
    if (relative.split(RegExp(r'[/\\]')).contains('..')) return null;
    final root = p.canonicalize(draft.directory.path);
    final file = File(p.join(root, relative));
    if (!p.isWithin(root, p.canonicalize(file.path))) return null;
    if (!await file.exists()) return null;
    return file.readAsString();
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

  /// [source]'s manifest, read and validated the way an install reads it.
  ///
  /// The messages are the installer's own so the model reads the same reason a
  /// hand-imported folder would get.
  static Future<PluginManifest> _readInstalledManifest(Directory source) async {
    if (!await source.exists()) {
      throw PluginDraftException(
        PluginDraftFailure.notInstalled,
        message: 'no installed plugin folder at ${source.path}',
      );
    }
    final manifestFile = File(p.join(source.path, 'plugin.json'));
    if (!await manifestFile.exists()) {
      throw const PluginDraftException(
        PluginDraftFailure.notInstalled,
        message: 'the folder has no plugin.json',
      );
    }
    final PluginManifest manifest;
    try {
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map) {
        throw const FormatException('plugin.json must be an object');
      }
      manifest = PluginManifest.fromJson(decoded.cast<String, dynamic>());
    } on FormatException catch (error) {
      throw PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message: error.message,
      );
    } on FileSystemException catch (error) {
      throw PluginDraftException(
        PluginDraftFailure.notInstalled,
        message: 'could not read plugin.json: ${error.message}',
      );
    }
    if (!await File(p.join(source.path, manifest.entry)).exists()) {
      throw PluginDraftException(
        PluginDraftFailure.invalidManifest,
        message: 'the folder has no ${manifest.entry}',
      );
    }
    return manifest;
  }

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
              'slot': PluginSlotNames.sidebarFooter,
              // The starter shows a clock, so it is independent of the chat;
              // delete this line or set "conversation" to receive the session
              // inputs and redraw on a switch.
              'scope': 'global',
              'refresh': {'visibleEverySec': 60},
            },
          ],
        },
      }),
      'main.js': _footerEntry,
    };
  }

  static const String _footerEntry = r'''
// One line at the bottom of the sidebar. Replace the text with what the plugin
// shows. The manifest declares this slot with "scope": "global": render() gets
// no conversationId/conversationTitle and this surface survives conversation
// switches. Switch the manifest slot to "conversation" if you need the current
// conversation's id and title.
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
