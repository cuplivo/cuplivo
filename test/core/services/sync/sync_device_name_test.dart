import 'package:Cuplivo/core/services/sync/sync_device_name.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// The name a device introduces itself with. The peer keeps its own copy from
/// the moment the two pair, so this is decided once, when the identity is
/// created — and the Android case is the one that matters: its hostname is the
/// literal `localhost`, which is how a phone used to introduce itself.
///
/// The platform shapes are decided by a pure function so all of them can be
/// exercised on one host; the plugin call in front of it is driven through the
/// plugin's own `setMockInitialValues` hook and an overridden
/// [defaultTargetPlatform], and the hostname — the one input the test machine
/// cannot choose — is passed in.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TargetPlatform? previousPlatform;

  setUp(() {
    previousPlatform = debugDefaultTargetPlatformOverride;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = previousPlatform;
  });

  String resolve(
    TargetPlatform platform, {
    Map<String, dynamic>? info,
    String hostname = 'host',
  }) =>
      resolveSyncDeviceName(platform: platform, info: info, hostname: hostname);

  group('resolveSyncDeviceName', () {
    test('Android prefers the name the user gave the device', () {
      expect(
        resolve(
          TargetPlatform.android,
          info: {'name': 'Jason phone', 'model': 'Pixel 9'},
        ),
        'Jason phone',
      );
    });

    test('Android falls back to the model when it has no device name', () {
      expect(
        resolve(TargetPlatform.android, info: {'name': '', 'model': 'Pixel 9'}),
        'Pixel 9',
      );
      expect(
        resolve(TargetPlatform.android, info: {'model': 'Pixel 9'}),
        'Pixel 9',
      );
    });

    test('iOS reads name before model', () {
      expect(
        resolve(
          TargetPlatform.iOS,
          info: {'name': "Jason's iPhone", 'model': 'iPhone'},
        ),
        "Jason's iPhone",
      );
    });

    test('iOS falls back to the model when it has no device name', () {
      expect(
        resolve(TargetPlatform.iOS, info: {'name': '  ', 'model': 'iPad'}),
        'iPad',
      );
    });

    test('macOS takes the computer name, never the model', () {
      expect(
        resolve(
          TargetPlatform.macOS,
          info: {
            'name': 'not the answer',
            'model': 'Mac14,2',
            'computerName': "Jason's MacBook",
          },
        ),
        "Jason's MacBook",
      );
    });

    test('Windows takes the computer name', () {
      expect(
        resolve(
          TargetPlatform.windows,
          info: {'name': 'not the answer', 'computerName': 'DESKTOP-1'},
        ),
        'DESKTOP-1',
      );
    });

    test('Linux stays on the hostname, device info or not', () {
      expect(
        resolve(
          TargetPlatform.linux,
          info: {'name': 'ignored', 'computerName': 'ignored'},
        ),
        'host',
      );
    });

    test('a platform with no derivation stays on the hostname', () {
      expect(
        resolve(TargetPlatform.fuchsia, info: {'name': 'ignored'}),
        'host',
      );
      expect(resolve(TargetPlatform.fuchsia, info: null), 'host');
    });

    test('a plugin answer with no name at all stays on the hostname', () {
      expect(resolve(TargetPlatform.android, info: const {}), 'host');
      expect(resolve(TargetPlatform.android, info: null), 'host');
    });

    test('the derived name is trimmed', () {
      expect(
        resolve(
          TargetPlatform.android,
          info: {'name': '  Jason phone  ', 'model': 'Pixel 9'},
        ),
        'Jason phone',
      );
      expect(resolve(TargetPlatform.linux, hostname: '  host  '), 'host');
    });

    test('with nothing left to name the device, it is Cuplivo', () {
      expect(
        resolve(TargetPlatform.android, info: const {}, hostname: '   '),
        kSyncDeviceFallbackName,
      );
      expect(resolve(TargetPlatform.linux, hostname: ''), 'Cuplivo');
    });

    test('a placeholder hostname is read as no hostname at all', () {
      // The hostname is only a name where it is not the placeholder: Android
      // reports `localhost`, and a machine actually named that must not pin it
      // on every peer. `info: null` is what a throwing plugin leaves behind, so
      // these are the live branches, not a contrived one.
      for (final host in ['localhost', 'LocalHost', ' localhost ']) {
        expect(
          resolve(TargetPlatform.android, info: null, hostname: host),
          kSyncDeviceFallbackName,
          reason: 'host "$host"',
        );
      }
      expect(
        resolve(TargetPlatform.linux, hostname: 'localhost'),
        kSyncDeviceFallbackName,
      );
    });

    test('the web branch has no hostname at all, so it is the brand', () {
      // `suggestSyncDeviceName` passes neither device info nor a hostname on
      // web (`kIsWeb`), which is this shape.
      expect(
        resolve(TargetPlatform.android, info: null, hostname: ''),
        kSyncDeviceFallbackName,
      );
    });
  });

  group('suggestSyncDeviceName', () {
    test('Android asks the plugin for the device name', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final plugin = DeviceInfoPlugin.setMockInitialValues(
        androidDeviceInfo: _androidInfo(name: 'Jason phone', model: 'Pixel 9'),
      );

      expect(await suggestSyncDeviceName(plugin: plugin), 'Jason phone');
    });

    test('iOS asks the plugin for the device name', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final plugin = DeviceInfoPlugin.setMockInitialValues(
        iosDeviceInfo: _iosInfo(name: "Jason's iPhone", model: 'iPhone'),
      );

      expect(await suggestSyncDeviceName(plugin: plugin), "Jason's iPhone");
    });

    test('macOS asks the plugin for the computer name', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final plugin = DeviceInfoPlugin.setMockInitialValues(
        macOsDeviceInfo: _macOsInfo(computerName: "Jason's MacBook"),
      );

      expect(await suggestSyncDeviceName(plugin: plugin), "Jason's MacBook");
    });

    test('Windows asks the plugin for the computer name', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final plugin = DeviceInfoPlugin.setMockInitialValues(
        windowsDeviceInfo: _windowsInfo(computerName: 'DESKTOP-1'),
      );

      expect(await suggestSyncDeviceName(plugin: plugin), 'DESKTOP-1');
    });

    test('Linux keeps the hostname and never asks the plugin', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final plugin = _RefusingDeviceInfoPlugin();

      expect(
        await suggestSyncDeviceName(plugin: plugin, hostname: 'linux-box'),
        'linux-box',
      );
      // The throw above is contained, so the returned name cannot show whether
      // the plugin was asked; this is the assertion that can.
      expect(plugin.asked, isFalse, reason: 'Linux has no plugin branch');
    });

    test(
      'a plugin that throws is contained, and the hostname names the device',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final plugin = _RefusingDeviceInfoPlugin();

        expect(
          await suggestSyncDeviceName(plugin: plugin, hostname: 'dev-box'),
          'dev-box',
        );
        expect(plugin.asked, isTrue, reason: 'the Android branch did ask');
      },
    );

    test(
      'Android with a throwing plugin ends at the brand, never localhost',
      () async {
        // The live shape: the plugin cannot answer and Android reports the literal
        // `localhost` as its hostname. The placeholder must fall through to the
        // brand — a derived `localhost` would be stored as-is, and the heal could
        // never see anything to change.
        debugDefaultTargetPlatformOverride = TargetPlatform.android;

        expect(
          await suggestSyncDeviceName(
            plugin: _RefusingDeviceInfoPlugin(),
            hostname: 'localhost',
          ),
          kSyncDeviceFallbackName,
        );
      },
    );
  });
}

/// A plugin that records being asked and refuses to answer.
///
/// The refusal is contained by `suggestSyncDeviceName`, so the returned name
/// alone cannot tell "asked and threw" from "never asked" — [asked] can, which
/// is what lets the Linux case assert the absence of a plugin call at all.
class _RefusingDeviceInfoPlugin extends DeviceInfoPlugin {
  bool asked = false;

  Never _refuse() {
    asked = true;
    throw StateError('the device_info plugin must not be asked here');
  }

  @override
  Future<AndroidDeviceInfo> get androidInfo async => _refuse();

  @override
  Future<IosDeviceInfo> get iosInfo async => _refuse();

  @override
  Future<LinuxDeviceInfo> get linuxInfo async => _refuse();

  @override
  Future<MacOsDeviceInfo> get macOsInfo async => _refuse();

  @override
  Future<WebBrowserInfo> get webBrowserInfo async => _refuse();

  @override
  Future<WindowsDeviceInfo> get windowsInfo async => _refuse();

  @override
  Future<BaseDeviceInfo> get deviceInfo async => _refuse();
}

AndroidDeviceInfo _androidInfo({required String name, required String model}) {
  return AndroidDeviceInfo.fromMap({
    'version': {
      'baseOS': '',
      'codename': 'REL',
      'incremental': '1',
      'previewSdkInt': 0,
      'release': '15',
      'securityPatch': '',
      'sdkInt': 35,
    },
    'board': 'board',
    'bootloader': 'bootloader',
    'brand': 'brand',
    'device': 'device',
    'display': 'display',
    'fingerprint': 'fingerprint',
    'hardware': 'hardware',
    'host': 'host',
    'id': 'id',
    'manufacturer': 'manufacturer',
    'model': model,
    'product': 'product',
    'name': name,
    'tags': 'tags',
    'type': 'type',
    'isPhysicalDevice': true,
    'freeDiskSize': 1,
    'totalDiskSize': 2,
    'serialNumber': 'serial',
    'isLowRamDevice': false,
    'physicalRamSize': 1,
    'availableRamSize': 1,
  });
}

IosDeviceInfo _iosInfo({required String name, required String model}) {
  return IosDeviceInfo.fromMap({
    'name': name,
    'systemName': 'iOS',
    'systemVersion': '18.1',
    'model': model,
    'modelName': 'iPhone 16 Pro',
    'localizedModel': 'iPhone',
    'freeDiskSize': 1,
    'totalDiskSize': 2,
    'isPhysicalDevice': true,
    'physicalRamSize': 1,
    'availableRamSize': 1,
    'isiOSAppOnMac': false,
    'utsname': {
      'sysname': 'Darwin',
      'nodename': 'nodename',
      'release': 'release',
      'version': 'version',
      'machine': 'machine',
    },
  });
}

MacOsDeviceInfo _macOsInfo({required String computerName}) {
  return MacOsDeviceInfo.fromMap({
    'computerName': computerName,
    'hostName': 'host',
    'arch': 'arm64',
    'model': 'Mac14,2',
    'modelName': 'MacBook Air',
    'kernelVersion': '24.0.0',
    'osRelease': '15.0',
    'majorVersion': 15,
    'minorVersion': 0,
    'patchVersion': 0,
    'activeCPUs': 8,
    'memorySize': 16,
    'cpuFrequency': 3200,
    'systemGUID': 'guid',
  });
}

WindowsDeviceInfo _windowsInfo({required String computerName}) {
  return WindowsDeviceInfo(
    computerName: computerName,
    numberOfCores: 8,
    systemMemoryInMegabytes: 16384,
    userName: 'jason',
    majorVersion: 10,
    minorVersion: 0,
    buildNumber: 26100,
    platformId: 2,
    csdVersion: '',
    servicePackMajor: 0,
    servicePackMinor: 0,
    suitMask: 0,
    productType: 1,
    reserved: 0,
    buildLab: '',
    buildLabEx: '',
    digitalProductId: Uint8List(0),
    displayVersion: '24H2',
    editionId: 'Professional',
    installDate: DateTime(2024),
    productId: 'product-id',
    productName: 'Windows 11 Pro',
    registeredOwner: 'Jason',
    releaseId: '24H2',
    deviceId: 'windows-device-id',
  );
}
