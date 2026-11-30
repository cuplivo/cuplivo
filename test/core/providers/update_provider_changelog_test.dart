import 'dart:ui' show Locale;

import 'package:Cuplivo/core/providers/update_provider.dart';
import 'package:flutter_test/flutter_test.dart';

const _body = '''
## [1.0.0] - 2026-11-30

### 新增

- 中文内容

---

## [1.0.0] - 2026-11-30

### Added

- English content
''';

UpdateInfo _info(String notes) =>
    UpdateInfo(app: 'cuplivo', version: '1.0.0', notes: notes);

void main() {
  group('UpdateInfo.notesFor', () {
    test('Chinese reads above the rule, every other language below it', () {
      final info = _info(_body);

      for (final chinese in [
        const Locale('zh'),
        const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
        const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
      ]) {
        final notes = info.notesFor(chinese);
        expect(notes, contains('中文内容'));
        expect(notes, isNot(contains('English content')));
        expect(notes, isNot(contains('---')));
      }

      for (final other in [
        const Locale('en'),
        const Locale('ru'),
        const Locale('ko'),
        const Locale('tr'),
      ]) {
        final notes = info.notesFor(other);
        expect(notes, contains('English content'));
        expect(notes, isNot(contains('中文内容')));
        expect(notes, isNot(contains('---')));
      }
    });

    test('a body without the rule is shown whole', () {
      const notes = '## English only\n\nNo Chinese block here.';

      for (final locale in [const Locale('zh'), const Locale('en')]) {
        expect(_info(notes).notesFor(locale), notes);
      }
    });

    test('an empty side falls back to the other language', () {
      expect(_info('## 中文\n\n---\n').notesFor(const Locale('en')), '## 中文');
      expect(
        _info('---\n\n## English\n').notesFor(const Locale('zh')),
        '## English',
      );
    });

    test('an empty or rule-only body has no notes', () {
      for (final notes in ['', '   ', '---', '\r\n---\r\n']) {
        expect(_info(notes).notesFor(const Locale('zh')), isNull);
        expect(_info(notes).notesFor(const Locale('en')), isNull);
      }
    });

    test('CRLF line endings and trailing spaces still separate', () {
      final info = _info('## 中文\r\n\r\n---  \r\n\r\n## English\r\n');

      expect(info.notesFor(const Locale('zh')), '## 中文');
      expect(info.notesFor(const Locale('en')), '## English');
    });

    test('a table alignment row is not a separator', () {
      const notes = '| Name | Value |\n| --- | --- |\n| Alpha | 1 |';

      expect(_info(notes).notesFor(const Locale('en')), notes);
    });

    test('only the first rule separates the two blocks', () {
      final info = _info('## 中文\n\n---\n\n## English\n\n---\n\nTail');

      expect(info.notesFor(const Locale('zh')), '## 中文');
      expect(info.notesFor(const Locale('en')), '## English\n\n---\n\nTail');
    });
  });
}
