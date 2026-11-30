import 'dart:convert';
import 'dart:io' show Platform;
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

// Longest-first so `x86_64` is not partially matched as `x86`.
// Also used as static fallback order when device ABIs are unknown/unmatched.
const List<String> kAndroidApkArchTags = [
  'arm64-v8a',
  'armeabi-v7a',
  'x86_64',
  'x86',
];

String? parseAndroidApkArch(String assetName) {
  final lower = assetName.toLowerCase();
  for (final arch in kAndroidApkArchTags) {
    if (lower.contains(arch)) return arch;
  }
  return null;
}

String? selectAndroidDownloadUrl({
  required Map<String, String> apkByArch,
  String? unarchUrl,
  List<String> supportedAbis = const [],
}) {
  for (final abi in supportedAbis) {
    final url = apkByArch[abi];
    if (url != null && url.isNotEmpty) return url;
  }
  for (final arch in kAndroidApkArchTags) {
    final url = apkByArch[arch];
    if (url != null && url.isNotEmpty) return url;
  }
  if (unarchUrl != null && unarchUrl.isNotEmpty) return unarchUrl;
  if (apkByArch.isNotEmpty) return apkByArch.values.first;
  return null;
}

class UpdateInfo {
  final String app;
  final String version;
  final int? build;
  final DateTime? releasedAt;
  final String? notes;
  final bool mandatory;
  final Map<String, String> downloads;

  const UpdateInfo({
    required this.app,
    required this.version,
    this.build,
    this.releasedAt,
    this.notes,
    this.mandatory = false,
    this.downloads = const {},
  });

  String? bestDownloadUrl() {
    if (Platform.isIOS) {
      return downloads['ios'] ??
          downloads['iosAppStore'] ??
          downloads['universal'];
    }
    if (Platform.isAndroid) {
      return downloads['android'] ?? downloads['universal'];
    }
    if (Platform.isMacOS) {
      return downloads['macos'] ??
          downloads['mac'] ??
          downloads['darwin'] ??
          downloads['universal'];
    }
    if (Platform.isWindows) {
      return downloads['windows'] ?? downloads['win'] ?? downloads['universal'];
    }
    if (Platform.isLinux) {
      return downloads['linux'] ?? downloads['universal'];
    }
    return downloads['universal'] ?? downloads['android'] ?? downloads['ios'];
  }

  /// A horizontal rule alone on a line is the release workflow's separator
  /// between the Chinese and English changelog blocks.
  static final RegExp _releaseNotesSeparator = RegExp(
    r'^---[ \t]*\r?$',
    multiLine: true,
  );

  /// The release notes for [locale]'s language.
  ///
  /// The release workflow assembles a GitHub release body as the Chinese
  /// changelog, a horizontal rule, then the English one (`.github/workflows/
  /// release.yml`, the `release` job's body step, `组装正文`). Chinese — either
  /// script — reads the block above the rule; every other language reads the
  /// block below it. A body without the rule is returned whole, and a side
  /// that is empty falls back to the other one, so a release that carried only
  /// one language still shows its notes.
  String? notesFor(Locale locale) {
    final source = (notes ?? '').trim();
    if (source.isEmpty) return null;
    final separator = _releaseNotesSeparator.firstMatch(source);
    if (separator == null) return source;
    final above = source.substring(0, separator.start).trim();
    final below = source.substring(separator.end).trim();
    final chinese = locale.languageCode == 'zh';
    final selected = chinese ? above : below;
    final other = chinese ? below : above;
    if (selected.isNotEmpty) return selected;
    if (other.isNotEmpty) return other;
    return null;
  }

  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    final latest = (json['latest'] as Map?) ?? const {};
    final downloads =
        (latest['downloads'] as Map?)?.map(
          (k, v) => MapEntry(k.toString(), v.toString()),
        ) ??
        const {};
    DateTime? released;
    final releasedRaw = latest['releasedAt']?.toString();
    if (releasedRaw != null && releasedRaw.isNotEmpty) {
      try {
        released = DateTime.parse(releasedRaw);
      } catch (_) {}
    }
    return UpdateInfo(
      app: (json['app'] ?? '').toString(),
      version: (latest['version'] ?? '').toString(),
      build: int.tryParse((latest['build'] ?? '').toString()),
      releasedAt: released,
      notes: (latest['notes'] ?? '').toString(),
      mandatory: (latest['mandatory'] as bool?) ?? false,
      downloads: downloads,
    );
  }

  /// Parses a GitHub Releases API response into [UpdateInfo].
  factory UpdateInfo.fromGithubRelease(
    Map<String, dynamic> json, {
    List<String> androidAbis = const [],
  }) {
    final tag = (json['tag_name'] ?? '').toString();
    // Strip leading 'v' prefix if present (e.g. "v1.2.3" -> "1.2.3")
    final version = tag.startsWith('v') ? tag.substring(1) : tag;

    DateTime? released;
    final publishedAt = json['published_at']?.toString();
    if (publishedAt != null && publishedAt.isNotEmpty) {
      try {
        released = DateTime.parse(publishedAt);
      } catch (_) {}
    }

    // Map release assets to platform download keys
    final downloads = <String, String>{};
    final apkByArch = <String, String>{};
    String? unarchApkUrl;
    final assets = (json['assets'] as List?) ?? const [];
    for (final asset in assets) {
      if (asset is! Map) continue;
      final name = (asset['name'] ?? '').toString().toLowerCase();
      final url = (asset['browser_download_url'] ?? '').toString();
      if (url.isEmpty) continue;
      if (name.endsWith('.apk')) {
        final arch = parseAndroidApkArch(name);
        if (arch != null) {
          apkByArch[arch] = url;
        } else {
          unarchApkUrl = url;
        }
      } else if (name.endsWith('.ipa')) {
        downloads['ios'] = url;
      } else if (name.endsWith('.dmg') || name.endsWith('.pkg')) {
        downloads['macos'] = url;
      } else if (name.endsWith('.exe') || name.endsWith('.msix')) {
        downloads['windows'] = url;
      } else if (name.endsWith('.appimage') ||
          name.endsWith('.deb') ||
          name.endsWith('.rpm')) {
        downloads['linux'] = url;
      }
    }

    final androidUrl = selectAndroidDownloadUrl(
      apkByArch: apkByArch,
      unarchUrl: unarchApkUrl,
      supportedAbis: androidAbis,
    );
    if (androidUrl != null) {
      downloads['android'] = androidUrl;
    }

    return UpdateInfo(
      app: 'cuplivo',
      version: version,
      releasedAt: released,
      notes: (json['body'] ?? '').toString(),
      downloads: downloads,
    );
  }
}

class UpdateProvider extends ChangeNotifier {
  UpdateInfo? _available;
  UpdateInfo? get available => _available;
  bool _checking = false;
  bool get checking => _checking;
  String? _error;
  String? get error => _error;

  Future<void> checkForUpdates() async {
    if (_checking) return;
    _checking = true;
    _error = null;
    notifyListeners();
    try {
      final url = Uri.parse(
        'https://api.github.com/repos/cuplivo/cuplivo/releases/latest',
      );
      final resp = await http.get(
        url,
        headers: {'Accept': 'application/vnd.github+json'},
      );
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      final data =
          jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      final androidAbis = await _androidSupportedAbis();
      final info = UpdateInfo.fromGithubRelease(data, androidAbis: androidAbis);

      final pkg = await PackageInfo.fromPlatform();
      final currentVer = pkg.version; // e.g., 1.0.0

      // Compare by version only; ignore build numbers
      final hasNew = _isRemoteNewer(
        remoteVersion: info.version,
        currentVersion: currentVer,
      );
      _available = hasNew ? info : null;
    } catch (e) {
      _error = e.toString();
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  Future<List<String>> _androidSupportedAbis() async {
    if (!Platform.isAndroid) return const [];
    try {
      final info = await DeviceInfoPlugin().androidInfo;
      return List<String>.from(info.supportedAbis);
    } catch (e) {
      debugPrint('UpdateProvider: failed to read Android ABIs: $e');
      return const [];
    }
  }

  bool _isRemoteNewer({
    required String remoteVersion,
    required String currentVersion,
  }) {
    // Compare semantic versions only (ignore internal build numbers)
    List<int> parseVer(String v) {
      final parts = v.split('.');
      final nums = <int>[];
      for (int i = 0; i < 3; i++) {
        nums.add(i < parts.length ? int.tryParse(parts[i]) ?? 0 : 0);
      }
      return nums;
    }

    final a = parseVer(remoteVersion);
    final b = parseVer(currentVersion);
    if (a[0] != b[0]) return a[0] > b[0];
    if (a[1] != b[1]) return a[1] > b[1];
    if (a[2] != b[2]) return a[2] > b[2];
    return false;
  }
}
