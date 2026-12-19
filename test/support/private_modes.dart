import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Mode helpers for the tests that cover [PrivateFileModes].
///
/// The mode is a POSIX property: `stat().mode` carries the file type in its
/// high bits, and the nine permission bits are the answer. Windows has no
/// equivalent — `PrivateFileModes` is a documented no-op there, because the
/// Application Support directory inherits the user's ACL — so every assertion
/// below is skipped rather than weakened on that platform. The caller asserts
/// its *trigger* (the file exists and parses) on every platform first, so a
/// missing writer cannot pass quietly behind the skip.

/// The permission bits of [entity], or null on Windows.
Future<int?> posixMode(FileSystemEntity entity) async =>
    Platform.isWindows ? null : (await entity.stat()).mode & 0x1ff;

/// Asserts [entity] carries exactly [expected] (0700 or 0600) on POSIX.
Future<void> expectPrivateMode(FileSystemEntity entity, int expected) async {
  final mode = await posixMode(entity);
  if (mode == null) return;
  expect(
    mode,
    expected,
    reason:
        '${entity.path} must be '
        '${expected.toRadixString(8).padLeft(4, '0')}, '
        'not ${mode.toRadixString(8).padLeft(4, '0')}',
  );
}

/// Forces [entity] to exactly [octal] (`'0644'`, `'0755'`).
///
/// A fixture has to be the mode it says it is: `dart:io` writes inherit the
/// runner's umask, and a test host under a 077 umask would create an already
/// private file — which would make a repair assertion pass without the repair.
/// On Windows there is no mode to set, so the fixture keeps whatever it has and
/// the assertions that read it are skipped.
Future<void> enforceMode(FileSystemEntity entity, String octal) async {
  if (Platform.isWindows) return;
  final result = await Process.run('chmod', [octal, entity.path]);
  expect(result.exitCode, 0, reason: 'chmod $octal ${entity.path}');
  expect(
    await posixMode(entity),
    int.parse(octal, radix: 8),
    reason: 'the fixture is ${entity.path} at $octal, not the umask default',
  );
}
