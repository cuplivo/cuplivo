import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/release_notes.dart';

void main() {
  test('the release body is Chinese, one rule, English', () {
    final body = releaseNotes('v6.0.0');

    // Exactly one rule: `UpdateManifest.fromGithubRelease` splits on the first
    // one, so a second rule would land in the English block.
    expect(
      body.split('\n').where((line) => line.trimRight() == '---'),
      hasLength(1),
    );
    expect(
      body.indexOf('### 新增'),
      lessThan(body.indexOf('### Added')),
      reason: 'Chinese first, English below the rule',
    );
    expect(body, contains('## [6.0.0] - 2026-12-12'));
  });

  test('a tag may be written with or without its v', () {
    expect(releaseNotes('6.0.0'), releaseNotes('v6.0.0'));
  });

  test('a version the changelogs do not carry is an error', () {
    expect(
      () => releaseNotes('v9.9.9'),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('no "## [9.9.9]" section'),
        ),
      ),
    );
  });

  test('a rule inside a section is refused', () {
    // The failure this guards: a rule written inside one language's section
    // moves the split, and the app hands the tail of that section to readers of
    // the other language.
    final root = Directory.systemTemp.createTempSync('release_notes_');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/CHANGELOG_CN.md').writeAsStringSync(
      '# 更新日志\n\n## [1.0.0] - 2026-01-01\n\n- 一条\n\n---\n\n- 又一条\n',
    );
    File(
      '${root.path}/CHANGELOG.md',
    ).writeAsStringSync('# Changelog\n\n## [1.0.0] - 2026-01-01\n\n- one\n');

    expect(
      () => releaseNotes('v1.0.0', root: root.path),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('carries a horizontal rule'),
        ),
      ),
    );
  });

  test('a section that stops at the next heading', () {
    final root = Directory.systemTemp.createTempSync('release_notes_');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/CHANGELOG_CN.md').writeAsStringSync(
      '# 更新日志\n\n## [1.0.0] - 2026-01-01\n\n- 一条\n\n## [0.9.0] - 2025-01-01\n\n- 旧\n',
    );
    File('${root.path}/CHANGELOG.md').writeAsStringSync(
      '# Changelog\n\n## [1.0.0] - 2026-01-01\n\n- one\n\n## [0.9.0] - 2025-01-01\n\n- old\n',
    );

    final body = releaseNotes('v1.0.0', root: root.path);
    expect(body, contains('- 一条'));
    expect(body, isNot(contains('- 旧')));
    expect(body, isNot(contains('- old')));
  });
}
