import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:Cuplivo/core/services/update/update_manifest.dart';
import 'package:Cuplivo/core/services/update/update_downloader.dart';
import 'package:Cuplivo/core/services/update/update_source.dart';

void main() {
  test('only the packaged Linux runner can claim the outer AppImage', () async {
    final root = await Directory.systemTemp.createTemp('kelivo-image-identity');
    addTearDown(() => root.delete(recursive: true));
    final mount = await Directory(
      '${root.path}/mount/usr/bin',
    ).create(recursive: true);
    final runner = await File('${mount.path}/cuplivo').create();
    final external = await File('${root.path}/other-cuplivo').create();
    final image = await File('${root.path}/My AppImage').create();
    final environment = {
      'APPDIR': mount.parent.parent.path,
      'APPIMAGE': image.path,
    };
    final packaged = await UpdatePlatform.detectLinux(
      environment,
      runner.path,
      Abi.linuxX64,
      noImpeller: true,
    );
    expect(packaged.target, UpdateTarget.linuxAppImage);
    expect(packaged.appImagePath, await image.resolveSymbolicLinks());
    expect(packaged.arch, 'x86_64');
    expect(packaged.noImpeller, true);
    final inherited = await UpdatePlatform.detectLinux(
      environment,
      external.path,
      Abi.linuxX64,
      noImpeller: false,
    );
    expect(inherited.target, UpdateTarget.releasePage);
    expect(inherited.appImagePath, isNull);
    await image.delete();
    expect(
      (await UpdatePlatform.detectLinux(
        environment,
        runner.path,
        Abi.linuxX64,
        noImpeller: false,
      )).target,
      UpdateTarget.releasePage,
    );
  });
  test('CI 47 Linux bundles select the matching official package', () async {
    final root = await Directory.systemTemp.createTemp('kelivo-linux-bundle');
    addTearDown(() => root.delete(recursive: true));
    final runner = await File('${root.path}/cuplivo').create();
    final executable = Platform.isWindows
        ? runner.path
        : (await Link('${root.path}/launcher').create(runner.path)).path;
    final marker = File('${root.path}/cuplivo-package-format');
    final release = UpdateManifest(
      version: '1.3.8',
      build: 90,
      date: DateTime(2026),
      notes: {},
    );
    for (final skia in [false, true]) {
      final stem = 'Cuplivo_linux_1.3.8+90${skia ? '-NoImpeller' : ''}';
      for (final (format, abi, expected) in [
        ('deb', Abi.linuxArm64, '${stem}_arm64.deb'),
        ('deb', Abi.linuxX64, '${stem}_amd64.deb'),
        ('rpm', Abi.linuxX64, '$stem.rpm'),
        ('tar.gz', Abi.linuxX64, '$stem.tar.gz'),
        ('rpm', Abi.linuxArm64, null),
        ('tar.gz', Abi.linuxArm64, null),
      ]) {
        await marker.writeAsString('$format\n');
        final platform = await UpdatePlatform.detectLinux(
          {
            'APPIMAGE': '/unrelated/terminal.AppImage',
            'APPDIR': '/unrelated/mount',
          },
          executable,
          abi,
          noImpeller: skia,
        );
        expect(release.filename(platform), expected);
        if (expected != null) {
          final url = release.packageUrls(platform).single;
          expect(url.host, 'github.com');
          expect(url.pathSegments, [
            'cuplivo',
            'cuplivo',
            'releases',
            'download',
            'v1.3.8',
            expected,
          ]);
        }
      }
    }
  });
  test(
    'upgrade cleanup preserves an AppImage launched from the download cache',
    () async {
      final root = await Directory.systemTemp.createTemp('kelivo-image-cache');
      addTearDown(() => root.delete(recursive: true));
      final downloader = UpdateDownloader(
        UpdateHttp(),
        cacheRoot: () async => root,
      );
      final running = await (await downloader.package(
        'Cuplivo-1.3.7+89-x86_64.AppImage',
      )).create();
      final obsolete = await (await downloader.package(
        'Cuplivo-1.3.6+88-x86_64.AppImage',
      )).create();
      await downloader.cleanObsolete(
        null,
        runningImage: await running.resolveSymbolicLinks(),
      );
      expect(await running.exists(), true);
      expect(await obsolete.exists(), false);
    },
  );
}
