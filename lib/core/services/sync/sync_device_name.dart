import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';

/// The name a device is left with when nothing else can name it.
const String kSyncDeviceFallbackName = 'Cuplivo';

/// Whether [name] is a placeholder rather than a device name.
///
/// Two values mean "nobody asked": the brand fallback above, and `localhost` —
/// the hostname Android reports, which is what the identity used to be seeded
/// with. A stored one is read as never set, so the identity can replace it with
/// a name this build can derive.
bool isSyncDeviceNamePlaceholder(String name) {
  final normalized = name.trim().toLowerCase();
  return normalized == 'localhost' ||
      normalized == kSyncDeviceFallbackName.toLowerCase();
}

/// The name to show or store for this device when [name] may be missing or a
/// placeholder.
///
/// The sync panel paints before setup has finished, so there is a moment with
/// no identity at all; a file written by an earlier build can also still carry
/// a placeholder. Neither may reach the user as the hostname — on Android that
/// is the literal `localhost` — and showing nothing is worse. The brand is the
/// answer every fallback chain in this file ends at.
String syncDeviceNameOrFallback(String? name) {
  final trimmed = name?.trim() ?? '';
  if (trimmed.isEmpty || isSyncDeviceNamePlaceholder(trimmed)) {
    return kSyncDeviceFallbackName;
  }
  return trimmed;
}

/// The human-readable name this device introduces itself with.
///
/// The peer keeps its own copy of the name from the moment the two pair
/// (`sync_engine.dart`) and refreshes it from the hello on the next session, so
/// getting it right when the identity is created repairs both the file and the
/// existing pairings. The hostname was that moment's answer until now, and on
/// Android it is the literal `localhost` — which is how a phone announced
/// itself to the device it had paired with.
///
/// Ask the platform instead. Android exposes the name the user gave the device
/// (`Settings.Global.DEVICE_NAME`), and the desktop systems know the computer
/// name. iOS exposes `UIDevice.name` too, but on iOS 16+ that is the generic
/// `iPhone`/`iPad` unless the app carries the
/// `com.apple.developer.device-information.user-assigned-device-name`
/// entitlement — an Apple-granted capability this build does not have — so
/// there `name` and `model` are the same generic value and two iOS devices may
/// announce themselves identically. The hostname is no improvement on that:
/// Linux has nothing better, and neither has a platform where the plugin cannot
/// answer. The fallback chain ends at [kSyncDeviceFallbackName].
///
/// [plugin] and [hostname] exist for tests: the plugin's own
/// `setMockInitialValues` fixes its answers, [defaultTargetPlatform] — which a
/// test overrides — chooses the branch, and the hostname is the one input the
/// test machine cannot choose.
Future<String> suggestSyncDeviceName({
  DeviceInfoPlugin? plugin,
  String? hostname,
}) async {
  final platform = defaultTargetPlatform;
  Map<String, dynamic>? info;
  if (!kIsWeb) {
    try {
      info = await _deviceInfo(plugin ?? DeviceInfoPlugin(), platform);
    } catch (_) {
      // The identity has to be creatable everywhere, including on a platform
      // where the plugin is not registered: a name that could not be read
      // degrades to the hostname, it never fails identity creation.
      info = null;
    }
  }
  return resolveSyncDeviceName(
    platform: platform,
    info: info,
    hostname: kIsWeb ? '' : (hostname ?? _localHostname()),
  );
}

Future<Map<String, dynamic>?> _deviceInfo(
  DeviceInfoPlugin plugin,
  TargetPlatform platform,
) async => switch (platform) {
  TargetPlatform.android => (await plugin.androidInfo).data,
  TargetPlatform.iOS => (await plugin.iosInfo).data,
  TargetPlatform.macOS => (await plugin.macOsInfo).data,
  TargetPlatform.windows => (await plugin.windowsInfo).data,
  _ => null,
};

/// The decision alone, with the plugin's answer already read: which field of
/// the platform's device info names this device, then the hostname, then the
/// brand. Pure so every platform's shape is exercised on one host.
@visibleForTesting
String resolveSyncDeviceName({
  required TargetPlatform platform,
  required Map<String, dynamic>? info,
  required String hostname,
}) {
  final name = switch (platform) {
    TargetPlatform.android ||
    TargetPlatform.iOS => _firstFilled([info?['name'], info?['model']]),
    TargetPlatform.macOS ||
    TargetPlatform.windows => _firstFilled([info?['computerName']]),
    _ => '',
  };
  if (name.isNotEmpty) return name;
  // A hostname is a name only where it is not the placeholder this chain exists
  // to remove: Android reports `localhost`, and a machine actually named
  // `localhost` would otherwise pin that on every peer. Read as no hostname at
  // all, so the chain ends at the brand.
  return syncDeviceNameOrFallback(hostname);
}

/// The first candidate that is a non-blank string, trimmed; `''` when there is
/// none.
String _firstFilled(List<Object?> candidates) {
  for (final candidate in candidates) {
    if (candidate is String) {
      final trimmed = candidate.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
  }
  return '';
}

String _localHostname() {
  try {
    return Platform.localHostname;
  } catch (_) {
    // A platform without an OS hostname still needs a name; the brand closes
    // the chain in [resolveSyncDeviceName].
    return '';
  }
}
