import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;

enum UpdateTarget {
  macos,
  windowsSetup,
  windowsPortable,
  linuxAppImage,
  linuxDeb,
  linuxRpm,
  linuxTarGz,
  android,
  releasePage;

  bool get isLinuxManualPackage =>
      this == linuxDeb || this == linuxRpm || this == linuxTarGz;

  bool get external => this == releasePage;
}

class UpdatePlatform {
  const UpdatePlatform(
    this.target, {
    this.arch = '',
    this.noImpeller = false,
    this.appImagePath,
  });

  final UpdateTarget target;
  final String arch;
  final bool noImpeller;
  final String? appImagePath;

  static Future<UpdatePlatform> detect() async {
    const skia = bool.fromEnvironment('KELIVO_NO_IMPELLER');
    if (Platform.isIOS) return const UpdatePlatform(UpdateTarget.releasePage);
    if (Platform.isMacOS) {
      return const UpdatePlatform(UpdateTarget.macos, noImpeller: skia);
    }
    if (Platform.isWindows) {
      final dir = p.dirname(Platform.resolvedExecutable);
      final installed = await File(p.join(dir, 'unins000.exe')).exists();
      return UpdatePlatform(
        installed ? UpdateTarget.windowsSetup : UpdateTarget.windowsPortable,
        noImpeller: skia,
      );
    }
    final abi = Abi.current();
    if (Platform.isAndroid) {
      final arch = {
        Abi.androidArm: 'armeabi-v7a',
        Abi.androidArm64: 'arm64-v8a',
        Abi.androidX64: 'x86_64',
      }[abi];
      if (arch != null) return UpdatePlatform(UpdateTarget.android, arch: arch);
    }
    if (Platform.isLinux) {
      return detectLinux(
        Platform.environment,
        Platform.resolvedExecutable,
        abi,
        noImpeller: skia,
      );
    }
    return const UpdatePlatform(UpdateTarget.releasePage);
  }

  static Future<UpdatePlatform> detectLinux(
    Map<String, String> environment,
    String executable,
    Abi abi, {
    required bool noImpeller,
  }) async {
    const external = UpdatePlatform(UpdateTarget.releasePage);
    final arch = {Abi.linuxX64: 'x86_64', Abi.linuxArm64: 'aarch64'}[abi];
    final mount = environment['APPDIR'];
    final image = environment['APPIMAGE'];
    if (arch == null) return external;
    try {
      final runner = await File(executable).resolveSymbolicLinks();
      if (mount != null &&
          image != null &&
          p.isAbsolute(mount) &&
          p.isAbsolute(image)) {
        // Only our own mounted runner can replace the outer AppImage.
        final mountedDir = Directory(mount);
        if (await mountedDir.exists() &&
            runner ==
                p.join(
                  await mountedDir.resolveSymbolicLinks(),
                  'usr',
                  'bin',
                  'cuplivo',
                )) {
          final path = await File(image).resolveSymbolicLinks();
          if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
            return external;
          }
          return UpdatePlatform(
            UpdateTarget.linuxAppImage,
            arch: arch,
            noImpeller: noImpeller,
            appImagePath: path,
          );
        }
      }
      // DEB and RPM share an install path. CI records the package format
      // beside the runner, including in portable tarballs.
      final marker = File(p.join(p.dirname(runner), 'cuplivo-package-format'));
      if (!await marker.exists()) return external;
      final format = (await marker.readAsString()).trim();
      final target = switch (format) {
        'deb' => UpdateTarget.linuxDeb,
        'rpm' when abi == Abi.linuxX64 => UpdateTarget.linuxRpm,
        'tar.gz' when abi == Abi.linuxX64 => UpdateTarget.linuxTarGz,
        _ => UpdateTarget.releasePage,
      };
      return UpdatePlatform(
        target,
        arch: abi == Abi.linuxArm64 ? 'arm64' : 'amd64',
        noImpeller: noImpeller,
      );
    } on FileSystemException {
      return external;
    }
  }
}

class UpdateNoteSection {
  const UpdateNoteSection(this.title, this.items);
  final String? title;
  final List<String> items;

  factory UpdateNoteSection.fromJson(Map<String, dynamic> json) =>
      UpdateNoteSection(
        json['title'] as String?,
        (json['items'] as List).cast<String>().toList(growable: false),
      );
  Map<String, Object?> toJson() => {
    if (title != null) 'title': title,
    'items': items,
  };
}

class UpdateManifest {
  const UpdateManifest({
    required this.version,
    required this.build,
    required this.date,
    required this.notes,
    this.notesAreMarkdown = false,
  });

  final String version;
  final int build;
  final DateTime date;
  final Map<String, List<UpdateNoteSection>> notes;

  /// Whether [notes] carry the release body as Markdown rather than the
  /// structured sections a published manifest provides.
  ///
  /// A GitHub release body has headings, lists and inline emphasis that the
  /// section renderer would show as syntax, so the details panel hands it to
  /// the app's Markdown renderer instead.
  final bool notesAreMarkdown;

  /// A horizontal rule alone on a line is the release body's separator between
  /// the Chinese and English changelog blocks.
  static final _releaseNotesSeparator = RegExp(
    r'^---[ \t]*\r?$',
    multiLine: true,
  );

  /// The notes for [languageCode]'s language.
  ///
  /// The release body carries both changelogs — Chinese above a horizontal
  /// rule, English below it — so Chinese (either script) reads the block above
  /// the rule and every other language the block below it. A selected side
  /// that is empty falls back to the other one, so a release that carried only
  /// one language still shows its notes.
  List<UpdateNoteSection> notesFor(String languageCode) {
    final zh = notes['zh'] ?? const <UpdateNoteSection>[];
    final en = notes['en'] ?? const <UpdateNoteSection>[];
    final chinese = languageCode == 'zh';
    final selected = chinese ? zh : en;
    final other = chinese ? en : zh;
    return selected.isNotEmpty ? selected : other;
  }

  static final _versionPattern = RegExp(r'^\d{1,8}(?:\.\d{1,8}){0,2}$');
  static int compareVersions(String first, String second) {
    List<int> parts(String version) {
      if (!_versionPattern.hasMatch(version)) {
        throw FormatException('Invalid release version', version);
      }
      return [...version.split('.').map(int.parse), 0, 0];
    }

    final a = parts(first);
    final b = parts(second);
    for (var i = 0; i < 3; i++) {
      if (a[i] != b[i]) return a[i].compareTo(b[i]);
    }
    return 0;
  }

  factory UpdateManifest.fromJson(Map<String, dynamic> json) {
    final version = json['version'];
    final build = json['build'];
    if (version is! String ||
        !_versionPattern.hasMatch(version) ||
        build is! int ||
        build < 0) {
      throw const FormatException('Invalid release identity');
    }
    final notes = json['notes'] as Map<String, dynamic>;
    return UpdateManifest(
      version: version,
      build: build,
      date: DateTime.parse(json['date'] as String),
      notes: {
        for (final lang in ['zh', 'en'])
          lang: (notes[lang] as List)
              .map((s) => UpdateNoteSection.fromJson(s as Map<String, dynamic>))
              .toList(growable: false),
      },
      notesAreMarkdown: json['notesAreMarkdown'] as bool? ?? false,
    );
  }
  Map<String, Object?> toJson() => {
    'version': version,
    'build': build,
    'date': date.toIso8601String(),
    'notes': {
      for (final entry in notes.entries)
        entry.key: entry.value.map((s) => s.toJson()).toList(),
    },
    if (notesAreMarkdown) 'notesAreMarkdown': notesAreMarkdown,
  };

  /// The release identity from a GitHub Releases API payload.
  ///
  /// The fork publishes `vX.Y.Z` tags and its assets carry the build number, so
  /// the build is read from the first asset that names one; a release whose
  /// assets name none is still a valid identity, and the filename pattern then
  /// drops the build instead of inventing it.
  ///
  /// The release body carries both changelogs — Chinese above a horizontal
  /// rule, English below it — so the body is split on the first rule and each
  /// side is kept as one Markdown section. A body without the rule is kept
  /// whole for both languages.
  factory UpdateManifest.fromGithubRelease(Map<String, dynamic> json) {
    final tag = (json['tag_name'] ?? '').toString();
    final version = tag.startsWith('v') ? tag.substring(1) : tag;
    if (!_versionPattern.hasMatch(version)) {
      throw const FormatException('Invalid release identity');
    }
    final assets = (json['assets'] as List?) ?? const [];
    var build = 0;
    for (final asset in assets) {
      if (asset is! Map) continue;
      final match = RegExp(
        r'\+(\d+)',
      ).firstMatch((asset['name'] ?? '').toString());
      if (match != null) {
        build = int.parse(match.group(1)!);
        break;
      }
    }
    final body = (json['body'] ?? '').toString().trim();
    final separator = _releaseNotesSeparator.firstMatch(body);
    final chinese = separator == null
        ? body
        : body.substring(0, separator.start).trim();
    final english = separator == null
        ? body
        : body.substring(separator.end).trim();
    List<UpdateNoteSection> sections(String markdown) => markdown.isEmpty
        ? const <UpdateNoteSection>[]
        : [
            UpdateNoteSection(null, [markdown]),
          ];
    return UpdateManifest(
      version: version,
      build: build,
      date:
          DateTime.tryParse((json['published_at'] ?? '').toString())?.toUtc() ??
          DateTime.now().toUtc(),
      notes: {'zh': sections(chinese), 'en': sections(english)},
      notesAreMarkdown: true,
    );
  }

  String? filename(UpdatePlatform platform) {
    final id = build > 0 ? '$version+$build' : version;
    final suffix = platform.noImpeller ? '-NoImpeller' : '';
    return switch (platform.target) {
      UpdateTarget.macos => 'Cuplivo_macos_$id$suffix.dmg',
      UpdateTarget.windowsSetup => 'Cuplivo_windows_$id${suffix}_setup.exe',
      UpdateTarget.windowsPortable => 'Cuplivo_windows_$id$suffix.zip',
      UpdateTarget.linuxAppImage =>
        'Cuplivo-$id$suffix-${platform.arch}.AppImage',
      UpdateTarget.linuxDeb =>
        'Cuplivo_linux_$id${suffix}_${platform.arch}.deb',
      UpdateTarget.linuxRpm => 'Cuplivo_linux_$id$suffix.rpm',
      UpdateTarget.linuxTarGz => 'Cuplivo_linux_$id$suffix.tar.gz',
      UpdateTarget.android => 'Cuplivo_android_${id}_${platform.arch}.apk',
      UpdateTarget.releasePage => null,
    };
  }

  Uri get releasePage =>
      Uri.https('github.com', '/cuplivo/cuplivo/releases/tag/v$version');

  /// The tag page for a known version, used for installed-release notes.
  static Uri releasePageForVersion(String version) =>
      Uri.https('github.com', '/cuplivo/cuplivo/releases/tag/v$version');

  /// Where a build this app cannot install itself is downloaded from.
  static final releases = Uri.https('github.com', '/cuplivo/cuplivo/releases');

  List<Uri> packageUrls(UpdatePlatform platform) {
    final name = filename(platform);
    if (name == null) return const [];
    return [
      Uri.https(
        'github.com',
        '/cuplivo/cuplivo/releases/download/v$version/$name',
      ),
    ];
  }
}
