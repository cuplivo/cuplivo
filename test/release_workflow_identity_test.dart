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
}
