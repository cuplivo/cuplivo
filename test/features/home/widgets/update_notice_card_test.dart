import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/update_provider.dart';
import 'package:Cuplivo/features/home/widgets/update_notice_card.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/markdown/markdown_with_code_highlight.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

const _notes = '''
## [9.9.9] - 2026-11-30

### 新增

- 中文内容

---

## [9.9.9] - 2026-11-30

### Added

- English content
''';

UpdateInfo _info({String notes = _notes}) => UpdateInfo(
  app: 'cuplivo',
  version: '9.9.9',
  notes: notes,
  downloads: const {'universal': 'https://example.com/cuplivo-universal'},
);

class _FakeUpdateProvider extends UpdateProvider {
  _FakeUpdateProvider(this.info);

  final UpdateInfo? info;

  @override
  UpdateInfo? get available => info;
}

Future<void> _pumpCard(
  WidgetTester tester, {
  required UpdateInfo? info,
  Locale locale = const Locale('en'),
}) async {
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => SettingsProvider(createBusinessTestPreferences()),
        ),
        ChangeNotifierProvider<UpdateProvider>.value(
          value: _FakeUpdateProvider(info),
        ),
      ],
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: UpdateNoticeCard()),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

String _renderedNotes(WidgetTester tester) {
  final markdown = tester.widget<MarkdownWithCodeHighlight>(
    find.byType(MarkdownWithCodeHighlight),
  );
  return markdown.text;
}

void main() {
  testWidgets('renders the Chinese changelog for a Chinese locale', (
    tester,
  ) async {
    await _pumpCard(tester, info: _info(), locale: const Locale('zh'));

    final notes = _renderedNotes(tester);
    expect(notes, contains('中文内容'));
    expect(notes, isNot(contains('English content')));
    expect(notes, isNot(contains('---')));
  });

  testWidgets('renders the Chinese changelog for a traditional locale', (
    tester,
  ) async {
    await _pumpCard(
      tester,
      info: _info(),
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    );

    expect(_renderedNotes(tester), contains('中文内容'));
  });

  testWidgets('renders the English changelog for every other locale', (
    tester,
  ) async {
    await _pumpCard(tester, info: _info(), locale: const Locale('ru'));

    final notes = _renderedNotes(tester);
    expect(notes, contains('English content'));
    expect(notes, isNot(contains('中文内容')));
    expect(notes, isNot(contains('---')));
  });

  testWidgets('shows nothing while no update is available', (tester) async {
    await _pumpCard(tester, info: null);

    expect(find.byType(MarkdownWithCodeHighlight), findsNothing);
    expect(find.textContaining('New version'), findsNothing);
  });

  testWidgets('tapping the notice launches the platform download', (
    tester,
  ) async {
    const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
    String? launchedUrl;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, (call) async {
          if (call.method == 'launch') {
            launchedUrl = (call.arguments as Map)['url'] as String?;
            return true;
          }
          return false;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(launcherChannel, null);
    });

    await _pumpCard(tester, info: _info());
    await tester.tap(find.text('New version: 9.9.9'));
    await tester.pumpAndSettle();

    expect(launchedUrl, 'https://example.com/cuplivo-universal');
  });
}
