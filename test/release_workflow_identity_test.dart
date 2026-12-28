import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the Windows installer keeps our AppId, never Kelivo\'s', () async {
    // Inno reads `AppId` as the product's identity: an installer carrying
    // Kelivo's GUID upgrades and uninstalls a Kelivo installation and leaves an
    // existing Cuplivo one standing beside it. Every release from 4.0 to 5.0.1
    // shipped `B924949D…`; 5.1.0 shipped upstream's by accident, because the
    // identity re-base took the baseline's build workflow and no rename rule
    // covers a hexadecimal string.
    //
    // The value is named in CONTEXT.md ("Branding & Naming Boundary"), in
    // ADR-0001, and in the runbook's CI rule — which is why it is pinned here
    // rather than trusted to a sweep.
    const ours = 'B924949D-FD7C-4688-B812-4ED64BFAACDC';
    const kelivo = 'A7B8C9D0-E1F2-4A5B-8C9D-0E1F2A3B4C5D';

    final workflow = await File('.github/workflows/release.yml').readAsString();

    final ids = RegExp(
      r'AppId=\{\{([^}]+)\}\}',
    ).allMatches(workflow).map((match) => match.group(1)).toList();

    expect(ids, hasLength(1), reason: 'one installer, one identity');
    expect(ids.single, ours);
    expect(workflow, isNot(contains(kelivo)), reason: 'upstream\'s GUID');

    // The rest of the Windows block derives from the same names; a re-derive
    // that keeps the GUID but loses these is the same defect wearing a hat.
    expect(workflow, contains('#define MyAppName "Cuplivo"'));
    expect(workflow, contains('#define MyAppExeName "cuplivo.exe"'));
    expect(workflow, contains('OutputBaseFilename=Cuplivo_windows_'));
  });

  test('the release workflow exercises the Windows updater handoff', () async {
    // The installer waits for a helper that can outlive the app; a release
    // workflow that packages Windows without running this test can ship the
    // handoff broken even while a local `flutter test` stays green.
    final workflow = await File('.github/workflows/release.yml').readAsString();

    expect(
      workflow,
      contains(
        'flutter test --no-pub test/core/services/update/windows_handoff_test.dart',
      ),
    );
  });

  test('the AppImage hook has one name on both sides of the build', () async {
    // The identity sweep renamed the file the launch test sources but not the
    // file the bundler writes, so the Linux build died at `source
    // "$APPDIR/apprun-hooks/cuplivo-gtk-immodules.sh": No such file`.
    // A rename that touches one side of a producer/consumer pair is the same
    // defect class as the installer GUID above — this pins the pair.
    final bundler = await File('tool/bundle_appimage_gtk.sh').readAsString();
    final launcher = await File('tool/test_appimage.sh').readAsString();

    Set<String?> hooksIn(String source) => RegExp(
      r'apprun-hooks/([A-Za-z0-9_-]+-gtk-immodules\.sh)',
    ).allMatches(source).map((match) => match.group(1)).toSet();

    final produced = hooksIn(bundler);
    final sourced = hooksIn(launcher);

    expect(produced, hasLength(1), reason: 'one hook, written once');
    expect(sourced, isNotEmpty, reason: 'the launch test sources it');
    expect(
      sourced.difference(produced),
      isEmpty,
      reason: 'the launch test sources a hook nothing writes',
    );
    expect(produced.single, startsWith('cuplivo-'));
  });

  test('every source file the Xcode project names exists on disk', () async {
    // Twice now an iOS build has died at the very end of a full Xcode build,
    // because the identity sweep renamed a reference in `project.pbxproj` and
    // left the file it names alone:
    //
    //   ios/Runner/CuplivoGenerationActivityAttributes.swift       (5.1.0)
    //   ios/Runner/Workspace/CuplivoISH{Kernel,MountTarget}.m       (6.0.0)
    //
    // The first form of this test only collected `X.swift in Sources`
    // comments, and the iSH sources are `.m`/`.c`, so the second one walked
    // straight past it. This reads the file references instead — the `path =`
    // Xcode resolves — and covers every source extension the Runner target
    // carries, headers included: a reference to a header that is not there is
    // the same half-rename, one build later.
    final project = await File(
      'ios/Runner.xcodeproj/project.pbxproj',
    ).readAsString();

    final named = RegExp(
      r'path = ([A-Za-z0-9_+.\-]+\.(?:swift|mm|cpp|cc|m|c|h));',
    ).allMatches(project).map((match) => match.group(1)!).toSet();
    expect(named, isNotEmpty, reason: 'the project references sources');

    final onDisk = <String>{
      await for (final entity in Directory('ios').list(recursive: true))
        if (entity is File) entity.uri.pathSegments.last,
    };

    // Flutter writes the plugin registrant after `pub get`; it is not tracked.
    final missing =
        named
            .where((name) => !name.startsWith('GeneratedPluginRegistrant.'))
            .where((name) => !onDisk.contains(name))
            .toList()
          ..sort();
    expect(
      missing,
      isEmpty,
      reason: 'the Xcode project names source files that do not exist',
    );
  });
}
