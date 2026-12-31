import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_selection_action.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

final class _FixedRenderer implements PluginRenderer {
  @override
  Future<String> render(
    String pluginId, {
    String op = 'panel_state',
    String? slot,
    Map<String, Object?> inputs = const <String, Object?>{},
  }) async =>
      'ui 1 catalog "kelivo.native/1"\n'
      'root = Text(text="action ok")';
}

/// A provider whose renderer needs no browser, so the widget test can stop at
/// the selection-action surface itself.
final class _SelectionProvider extends PluginProvider {
  _SelectionProvider()
    : super(directoryLoader: () async => Directory.systemTemp);

  bool? openPanelWasNullAtRenderer;

  @override
  Future<PluginRenderer> renderer() async {
    openPanelWasNullAtRenderer = openPanel == null;
    return _FixedRenderer();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'the selection action installs its opener only for its own life',
    (tester) async {
      final provider = _SelectionProvider();
      addTearDown(provider.dispose);
      late BuildContext host;
      await tester.pumpWidget(
        ChangeNotifierProvider<PluginProvider>.value(
          value: provider,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: Builder(
              builder: (context) {
                host = context;
                return const Scaffold(body: Text('host'));
              },
            ),
          ),
        ),
      );
      expect(provider.openPanel, isNull);

      final showing = showPluginSelectionAction(
        host,
        pluginId: 'cpl-selection',
        actionId: 'remember',
        text: 'ephemeral',
      );
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      expect(
        provider.openPanel,
        isNotNull,
        reason: 'the selection surface owns an opener while it is on screen',
      );
      expect(
        provider.openPanelWasNullAtRenderer,
        isTrue,
        reason: 'the opener is installed only once the surface is ready',
      );
      expect(
        provider.openPanel!('another-plugin'),
        isFalse,
        reason: 'another plugin must not consume this surface opener',
      );

      Navigator.of(tester.element(find.byType(Dialog))).pop();
      await tester.pumpAndSettle();
      await showing;
      expect(
        provider.openPanel,
        isNull,
        reason:
            'a footer plugin must not inherit the selection sheet opener after '
            'the sheet is gone',
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
