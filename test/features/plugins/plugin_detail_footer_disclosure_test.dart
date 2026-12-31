import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/features/plugins/pages/plugin_detail_page.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/l10n/app_localizations_en.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PluginProvider provider;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_detail_footer');
    final plugins = Directory(p.join(root.path, 'plugins'));
    final dir = Directory(p.join(plugins.path, 'cpl-detail'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-detail',
        'name': 'Detail',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': ['footer', 'storage'],
        'contributes': {
          'slots': [
            {'slot': 'sidebar.footer'},
          ],
        },
      }),
    );
    await File(
      p.join(dir.path, 'main.js'),
    ).writeAsString('function render() {}');
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
    );
  });

  tearDown(() async {
    provider.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets(
    'the plugin detail page discloses what the footer capability sees',
    (tester) async {
      final l10n = AppLocalizationsEn();
      await tester.pumpWidget(
        ChangeNotifierProvider<PluginProvider>.value(
          value: provider,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: const PluginDetailPage(pluginId: 'cpl-detail'),
          ),
        ),
      );
      // The page loads the manifest and data usage off disk in a post-frame
      // callback. Real I/O only advances outside fake async, so give the event
      // loop real turns between frames, then rebuild with the loaded state.
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        if (find.text(l10n.pluginConsentFooter).evaluate().isNotEmpty) break;
      }
      expect(find.text(l10n.pluginConsentFooter), findsOneWidget);
      expect(find.text(l10n.pluginCapFooter), findsOneWidget);
    },
  );
}
