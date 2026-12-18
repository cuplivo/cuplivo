import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_list.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const summary = PluginSummary(
  id: 'cpl-token-ratio',
  name: '用量统计',
  description: '按供应商与助手看 token 用量',
  installed: true,
  enabled: true,
  availableBuiltin: false,
  modified: true,
);

Widget wrap(Widget child) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  locale: const Locale('zh'),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('an edited row says so and offers a reload button', (
    tester,
  ) async {
    var reloaded = false;
    await tester.pumpWidget(
      wrap(
        PluginCard(
          tile: const PluginTileData(
            summary: summary,
            state: PluginTileState.enabled,
          ),
          onReload: () => reloaded = true,
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('已改过'), findsOneWidget);
    expect(find.text('重新加载'), findsOneWidget);
    await tester.tap(find.text('重新加载'));
    expect(reloaded, isTrue);
  });
}
