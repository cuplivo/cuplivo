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
  // The one place plugins are announced as experimental: the top of the list
  // body, not a row and not the detail page. One notice covers the mobile page
  // and the desktop settings pane, because both mount this list.
  const notice =
      '插件是实验性功能：它依赖的宿主接口会随 Cuplivo 版本变化，更新 Cuplivo 后插件可能需要一并更新才能继续使用。';

  testWidgets('the plugin list says plugins are experimental, once', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        const PluginsList(
          installed: [
            PluginTileData(summary: summary, state: PluginTileState.enabled),
          ],
          available: [],
        ),
      ),
    );

    expect(find.text(notice), findsOneWidget);
    // Above the first group label: the notice is the list's opening, not a
    // footnote after the rows.
    expect(
      tester.getTopLeft(find.text(notice)).dy,
      lessThan(tester.getTopLeft(find.text('已安装')).dy),
    );
  });

  testWidgets('the notice is still there with no plugins at all', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(const PluginsList(installed: [], available: [])),
    );

    expect(find.text(notice), findsOneWidget);
    expect(find.text('还没有插件。'), findsOneWidget);
  });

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
