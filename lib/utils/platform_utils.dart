import 'dart:io' show Platform, exit;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform, kIsWeb;
import 'package:restart_app/restart_app.dart';

abstract final class PlatformUtils {
  PlatformUtils._();

  static bool get isDesktop =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  static bool get isMobile => Platform.isAndroid || Platform.isIOS;

  static bool get isDesktopTarget =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  static bool get isMobileTarget =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  static bool get isMacOS => Platform.isMacOS;

  static bool get isWindows => Platform.isWindows;

  static bool get isLinux => Platform.isLinux;

  static bool get isAndroid => Platform.isAndroid;

  static bool get isIOS => Platform.isIOS;

  /// Whether this build has an embedded WebView to put a page in.
  ///
  /// One answer for the two features that need it — the in-app browser and
  /// the plugin runtime — because a second copy of this list is how Linux
  /// ends up "supported" in one place and not the other.
  static bool get hasEmbeddedWebView =>
      !kIsWeb &&
      (Platform.isAndroid ||
          Platform.isIOS ||
          Platform.isMacOS ||
          Platform.isWindows);

  static Future<void> restartApp() async {
    if (defaultTargetPlatform == TargetPlatform.android || isDesktopTarget) {
      final result = await Restart.restartApp(mode: RestartMode.process);
      if (!result.success) {
        throw StateError('restart_app:${result.code ?? 'unknown'}');
      }
    } else {
      exit(0);
    }
  }
}
