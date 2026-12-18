import 'dart:io';

/// One release body: the Chinese changelog section, the horizontal rule
/// `UpdateManifest.fromGithubRelease` splits on, and the English one.
///
/// The app reads a GitHub release body as two blocks separated by the first
/// line that is exactly `---` — Chinese above, English below — and falls back to
/// the other side when one is empty. A body without the rule is shown whole to
/// every reader, in both languages; a section that carries a rule of its own
/// would cut the English block off the English side. Both mistakes are silent
/// in the app, so this refuses to produce either.
String releaseNotes(String tag, {String root = '.'}) {
  final version = tag.startsWith('v') ? tag.substring(1) : tag;
  if (version.isEmpty || version.contains(RegExp(r'[\[\]]'))) {
    throw FormatException('Not a release tag: "$tag"');
  }
  final chinese = _section(File('$root/CHANGELOG_CN.md'), version);
  final english = _section(File('$root/CHANGELOG.md'), version);
  return '${chinese.trim()}\n\n---\n\n${english.trim()}\n';
}

String _section(File file, String version) {
  final text = file.readAsStringSync().replaceAll('\r\n', '\n');
  final head = '## [$version]';
  final start = text.indexOf(head);
  if (start < 0) {
    throw FormatException('${file.path} has no "$head" section');
  }
  if (start > 0 && !text.startsWith('\n', start - 1)) {
    throw FormatException(
      '${file.path}: "$head" is not a heading on its own line',
    );
  }
  final next = text.indexOf('\n## [', start + head.length);
  final body = (next < 0 ? text.substring(start) : text.substring(start, next))
      .trim();
  if (body.isEmpty) {
    throw FormatException('${file.path}: "$head" is empty');
  }
  final rule = body.split('\n').indexWhere((line) => line.trimRight() == '---');
  if (rule >= 0) {
    throw FormatException(
      '${file.path}: "$head" carries a horizontal rule at line ${rule + 1}, '
      'which would split the release notes',
    );
  }
  return body;
}

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: dart run tool/release_notes.dart <tag>');
    exit(64);
  }
  try {
    stdout.write(releaseNotes(args.single));
  } on FormatException catch (error) {
    stderr.writeln('release notes: ${error.message}');
    exit(1);
  }
}
