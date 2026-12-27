import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../core/services/storage/windows_data_directory.dart';
import 'inline_image_file.dart';

/// Whether one path segment may be joined onto the app data root.
///
/// Written against both filesystems at once, because a workspace id travels
/// between platforms: a separator of either flavour, a NUL, an empty or dot
/// segment, a drive/alternate-stream colon, a trailing dot or space (Windows
/// silently strips both, so `evil. ` and `evil` are the same file there) and a
/// DOS device name are all rejected.
bool isSafePathSegment(String segment) {
  if (segment.isEmpty || segment == '.' || segment == '..') return false;
  if (segment.contains('/') || segment.contains('\\')) return false;
  if (segment.contains('\u0000')) return false;
  if (segment.contains(':')) return false;
  if (segment.endsWith('.') || segment.endsWith(' ')) return false;
  return !_isReservedWindowsName(segment);
}

/// Whether [id] may name a directory under `<appData>/workspaces`.
///
/// This device creates workspace ids as UUIDs, but an id also arrives from the
/// wire (sync) and from a backup. It is a single path segment or it is not
/// a workspace id at all: `..` would name a directory *outside* the managed
/// tree, which the file plane would then index, advertise to the peer and — on
/// a delete — remove recursively.
bool isSafeWorkspaceId(String id) => isSafePathSegment(id);

/// The DOS device names Windows refuses (or resolves to a device) even with an
/// extension attached. A peer that names one is asking this device to write
/// somewhere that is not a file in the workspace.
bool _isReservedWindowsName(String segment) {
  final stem = segment.split('.').first.toLowerCase();
  if (stem == 'con' || stem == 'prn' || stem == 'aux' || stem == 'nul') {
    return true;
  }
  if (stem.length == 4 &&
      (stem.startsWith('com') || stem.startsWith('lpt')) &&
      stem[3].codeUnitAt(0) >= 0x31 &&
      stem[3].codeUnitAt(0) <= 0x39) {
    return true;
  }
  return false;
}

/// Platform-specific application data directory utilities.
///
/// - Windows: the selected data directory, defaulting to Application Support.
/// - macOS/Linux: Application Support, provided by `path_provider`.
/// - iOS: database state in Application Support; user files in Documents.
/// - Android: Application Documents directory.
class AppDirectories {
  AppDirectories._();

  /// Gets the root directory for application data storage.
  ///
  /// - Windows: selected data directory; macOS/Linux: Application Support
  /// - iOS: private Application Support storage
  /// - Android: Application Documents directory
  static Future<Directory> getAppDataDirectory() async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
        return (await WindowsDataDirectory.instance).directory;
      case TargetPlatform.macOS:
      case TargetPlatform.linux:
        return await getApplicationSupportDirectory();
      case TargetPlatform.iOS:
        return Directory(
          p.join(
            (await getApplicationSupportDirectory()).path,
            privateDataDirectoryName,
          ),
        );
      case TargetPlatform.android:
      case TargetPlatform.fuchsia:
        return await getApplicationDocumentsDirectory();
    }
  }

  static const privateDataDirectoryName = 'kelivo-data';

  /// Public iOS files, including the retained original database family.
  static Future<Directory?> documentsDirectoryFor(Directory active) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    final support = await getApplicationSupportDirectory();
    if (!p.equals(
      active.path,
      p.join(support.path, privateDataDirectoryName),
    )) {
      return null;
    }
    return getApplicationDocumentsDirectory();
  }

  /// Files users may access in Files: snapshots, attachments and other assets.
  static Future<Directory> getContentDirectory() async =>
      defaultTargetPlatform == TargetPlatform.iOS
      ? getApplicationDocumentsDirectory()
      : getAppDataDirectory();

  /// Resolve live assets for a database root without redirecting temporary
  /// restore candidates or test directories to the real app container.
  static Future<Directory> contentDirectoryFor(Directory databaseRoot) async =>
      await documentsDirectoryFor(databaseRoot) ?? databaseRoot;

  /// Gets the directory for uploaded files.
  static Future<Directory> getUploadDirectory() async {
    final root = await getContentDirectory();
    return Directory('${root.path}/upload');
  }

  /// Gets the directory for image files.
  static Future<Directory> getImagesDirectory() async {
    final root = await getContentDirectory();
    return Directory('${root.path}/images');
  }

  /// Gets the directory for avatar files.
  static Future<Directory> getAvatarsDirectory() async {
    final root = await getContentDirectory();
    return Directory('${root.path}/avatars');
  }

  /// Gets the directory for user-imported font files.
  static Future<Directory> getFontsDirectory() async {
    final root = await getContentDirectory();
    return Directory('${root.path}/fonts');
  }

  /// Gets the directory for cache files.
  static Future<Directory> getCacheDirectory() async {
    final root = await getContentDirectory();
    return Directory('${root.path}/cache');
  }

  /// Managed creation outputs and their saved reference images.
  static Future<Directory> getGenerationsDirectory() =>
      _ensureSubdir('generations');

  /// Managed workspace roots: `<appData>/workspaces`.
  static Future<Directory> getWorkspacesDirectory() =>
      _ensureSubdir('workspaces');

  /// Per-conversation session roots: `<appData>/sessions`.
  static Future<Directory> getSessionsDirectory() => _ensureSubdir('sessions');

  /// Installed skill bodies: `<appData>/skills`.
  static Future<Directory> getSkillsDirectory() => _ensureSubdir('skills');

  /// Installed plugins: `<appData>/plugins`.
  ///
  /// Like skills, this is a face the backup archive does not carry — a plugin's
  /// code and data never appear in a Kelivo-compatible export (bottom line 1).
  /// Creator drafts are `<plugins>/.drafts`, a dot directory every plugin
  /// scanner already skips.
  static Future<Directory> getPluginsDirectory() => _ensureSubdir('plugins');

  /// Sandbox environment install root: `<appData>/environment`.
  static Future<Directory> getEnvironmentDirectory() =>
      _ensureSubdir('environment');

  /// The recycle bin: `<appData>/recycle`.
  ///
  /// Holds what a deletion removed and what a losing last-write-wins comparison
  /// replaced, so either can be undone. Deliberately outside the backup face and
  /// outside every sync manifest: this is one device's own safety net, not
  /// shared state.
  static Future<Directory> getRecycleDirectory() =>
      _ensureSubdir(recycleDirName);

  /// The recycle directory's name under the app data root. Exported because the
  /// storage-space report measures it by name while walking that root.
  static const recycleDirName = 'recycle';

  /// sync device state: `<appData>/sync` (identity, peers, checkpoints).
  /// Deliberately outside the backup face — the device private key and the
  /// per-peer checkpoints are device-local by definition (ADR-0003).
  static Future<Directory> getSyncDirectory() => _ensureSubdir(syncDirName);

  /// The sync directory's name under the app data root. Exported because the
  /// restore cutover resets sync state before any provider exists and so
  /// builds the path itself (see `SyncStore.resetForBulkReplacement`).
  static const syncDirName = 'sync';

  /// Files root for a managed workspace: `<appData>/workspaces/<id>/files`.
  ///
  /// Throws for an id that is not a single safe path segment. The id arrives
  /// from the wire and from a backup, and this is the last place before it
  /// becomes a filesystem path — see [isSafeWorkspaceId].
  static Future<Directory> workspaceFilesDir(String workspaceId) async {
    if (!isSafeWorkspaceId(workspaceId)) {
      throw ArgumentError.value(
        workspaceId,
        'workspaceId',
        'not a single safe path segment',
      );
    }
    return _ensurePath('workspaces/$workspaceId/files');
  }

  /// Session root for a conversation, with `attachments/` and `outputs/`.
  ///
  /// Throws for an id that is not a single safe path segment. The id names a
  /// conversation here, but it also arrives from the wire (sync) and from a
  /// backup, and `..` would name a directory *outside* the sessions tree — which
  /// the file plane would then index, advertise to the peer and write into.
  /// Every caller that resolves one from a peer's id goes through the local
  /// conversation that owns it first; this is the last gate before the path.
  static Future<Directory> sessionDir(String conversationId) async {
    if (!isSafePathSegment(conversationId)) {
      throw ArgumentError.value(
        conversationId,
        'conversationId',
        'not a single safe path segment',
      );
    }
    final dir = await _ensurePath('sessions/$conversationId');
    await Directory('${dir.path}/attachments').create(recursive: true);
    await Directory('${dir.path}/outputs').create(recursive: true);
    return dir;
  }

  /// The files one conversation's tools produced:
  /// `<appData>/sessions/<fileSessionId>/outputs`.
  ///
  /// The directory a `kelivo://chat/outputs/<rel>` link resolves to, and the
  /// root the sync file plane moves. Same segment gate as [sessionDir].
  static Future<Directory> sessionOutputsDir(String fileSessionId) async {
    final session = await sessionDir(fileSessionId);
    return Directory(p.join(session.path, 'outputs'));
  }

  /// Skill body directory: `<appData>/skills/<id>`.
  static Future<Directory> skillDir(String skillId) {
    return _ensurePath('skills/$skillId');
  }

  /// One installed plugin's folder: `<appData>/plugins/<id>`.
  ///
  /// Created on demand, which is what a *received* plugin needs: its row can
  /// arrive one session before any of its files, and the file plane can only
  /// land into a directory that resolves. Empty is not installed — the catalog
  /// reads `plugin.json` for that — so a folder made here for a row that never
  /// got its code scans as nothing.
  ///
  /// Throws for an id that is not a single safe path segment: the id arrives
  /// from the wire and from a bin entry, and this is the last place before it
  /// becomes a filesystem path.
  static Future<Directory> pluginDir(String pluginId) async {
    if (!isSafePathSegment(pluginId)) {
      throw ArgumentError.value(
        pluginId,
        'pluginId',
        'not a single safe path segment',
      );
    }
    return _ensurePath('plugins/$pluginId');
  }

  static Future<Directory> _ensureSubdir(String name) => _ensurePath(name);

  static Future<Directory> _ensurePath(String relativePath) async {
    final root = await getContentDirectory();
    final dir = Directory('${root.path}/$relativePath');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Gets the platform-provided application cache directory.
  ///
  /// - Android: /data/user/0/`<package>`/cache
  /// - iOS/macOS: Caches directory
  /// - Windows/Linux: platform cache directory (app-specific on Linux via XDG)
  static Future<Directory> getSystemCacheDirectory() async {
    return await getApplicationCacheDirectory();
  }

  /// Gets the directory for avatar cache files.
  static Future<Directory> getAvatarCacheDirectory() async {
    final root = await getContentDirectory();
    return Directory('${root.path}/cache/avatars');
  }

  /// Get file extension from MIME type
  static String extFromMime(String mime) {
    switch (mime.toLowerCase()) {
      case 'image/jpeg':
      case 'image/jpg':
        return 'jpg';
      case 'image/gif':
        return 'gif';
      case 'image/svg+xml':
        return 'svg';
      case 'image/webp':
        return 'webp';
      default:
        return 'png';
    }
  }

  static Future<InlineImageFile> storeInlineImage(
    Stream<String> encoded,
    String mime, {
    String prefix = 'img',
  }) async => writeInlineImage(
    encoded,
    await getImagesDirectory(),
    extFromMime(mime),
    prefix: prefix,
  );

  /// Historical messages still own the original data URI in the database.
  /// The file used by the thumbnail and viewer is a disposable cache entry.
  static Future<String?> cacheChatImageUri(String source) async {
    final comma = source.indexOf(',');
    if (!source.startsWith('data:') ||
        comma < 7 ||
        !source.startsWith(';base64,', comma - 7)) {
      return null;
    }
    final mime = source.substring(5, source.indexOf(';'));
    final cache = Directory(
      p.join((await getSystemCacheDirectory()).path, 'chat-images'),
    );
    final image = await writeInlineImage(
      Stream.fromIterable(inlineImageBlocks(source, start: comma + 1)),
      cache,
      extFromMime(mime),
      stagingDirectory: cache,
    );
    return image.file.path;
  }

  /// Save base64 image data to images directory.
  /// [prefix] is used for filename (e.g. 'img', 'mcp_img').
  /// Returns the saved file path, or null if failed.
  static Future<String?> saveBase64Image(
    String mime,
    String base64Data, {
    String prefix = 'img',
    int start = 0,
    int? end,
  }) async {
    try {
      final image = await storeInlineImage(
        Stream.fromIterable(
          inlineImageBlocks(base64Data, start: start, end: end),
        ),
        mime,
        prefix: prefix,
      );
      return image.file.path;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }
}
