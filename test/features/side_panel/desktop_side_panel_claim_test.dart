import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/desktop/desktop_home_page.dart';
import 'package:Cuplivo/desktop/desktop_nav_rail.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_web_host.dart';
import 'package:Cuplivo/features/side_panel/desktop_side_panel_controller.dart';
import 'package:Cuplivo/features/side_panel/desktop_side_panel_scope.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/home_page_test_app.dart';

/// The *screen* half of round A11k, on the app's own shell.
///
/// A side-panel plugin page is not a widget in the panel: it is a native view the
/// host paints at the rect the panel reports (`plugin_web_host.dart`, plus
/// `PluginPanelPage` and `SidePanelPluginPage` measuring themselves). So "this
/// page is not visible" is two facts, not one — the surface drops its reference
/// *and* the host withdraws the claim that says which page is on screen and
/// where. With only the reference gone, the WebView keeps painting where it last
/// was: a Reversi board still drawn beside the translate page. That is the
/// reported defect, and the release half is why the earlier suite was green.
///
/// The shell here is the real `DesktopHomePage`, driven through its rail, because
/// the suspend decision is made by the shell's tab switch
/// (`DesktopSidePanelScope.setChatTab`) rather than by a route.
final class _ReadyProvider extends PluginProvider {
  _ReadyProvider() : super(directoryLoader: () async => Directory.systemTemp);

  @override
  Future<bool> preparePageInstance(
    PluginRuntimeKey key, {
    PluginPageContext? context,
  }) async => true;
}

void main() {
  final panel = DesktopSidePanelController.instance;
  late PluginWebHostState host;
  late _ReadyProvider provider;
  PluginTab? open;
  late String conversationId;

  setUp(() {
    provider = _ReadyProvider();
    addTearDown(provider.dispose);
  });

  tearDown(() async {
    // Both halves of "a conversation is on screen" are process-wide (the scope
    // and the app's one panel controller), so nothing may leak into the next
    // case. Releasing is a no-op when the surface already did.
    DesktopSidePanelScope.instance.setChatTab(true);
    panel.setSuspended(false);
    panel.close();
    final tab = open;
    if (tab != null) {
      await PluginPages.instance.release(
        tab.runtimeKey,
        PluginPageOwner.sidePanel,
      );
      await PluginPages.instance.release(tab.runtimeKey, PluginPageOwner.wait);
    }
    await panel.flush();
  });

  Future<bool> pumpFrames(WidgetTester tester, bool Function() done) async {
    for (var frame = 0; frame < 20; frame++) {
      if (done()) return true;
      await tester.pump();
    }
    return done();
  }

  /// Starts the app's own shell with one plugin page open in the side panel.
  Future<void> pumpShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1126, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // `window_manager` 0.5.2 probes the window while the title bar builds, and
    // an unanswered channel hands a typed `Future<bool>` a null.
    const windowChannel = MethodChannel('window_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowChannel,
      (call) async =>
          call.method == 'isFullScreen' || call.method == 'isMaximized'
          ? false
          : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowChannel,
        null,
      ),
    );

    await pumpHomePage(
      tester,
      home: const DesktopHomePage(),
      plugins: provider,
      navigatorObservers: [DesktopSidePanelScope.instance],
      onPluginHost: (state) => host = state,
      withCreation: true,
      seed: (chat, assistantId) async {
        final conversation = await chat.createConversation(
          title: 'Panel claim',
          assistantId: assistantId,
        );
        conversationId = conversation.id;
        await chat.addMessage(
          conversationId: conversation.id,
          role: 'user',
          content: 'opening move',
        );
      },
    );

    final tab = PluginTab(
      pluginId: 'cpl-panel',
      instanceId: 'conv:$conversationId',
      pluginName: 'Reversi',
      anchorLabel: 'opening move',
      page: 'ui/index.html',
    );
    open = tab;
    panel.setContext(conversationId: conversationId, topicsOnRight: false);
    panel.openPluginTab(tab);
    final claimed = await pumpFrames(
      tester,
      () => host.panelKey == tab.runtimeKey && host.panelFrame != null,
    );
    expect(claimed, isTrue, reason: 'the panel page claims the screen');
    expect(host.panelFrame, isNotNull, reason: 'and reports its box');
  }

  Future<void> tapRail(WidgetTester tester, String tooltip) async {
    final rail = find.byType(DesktopNavRail);
    expect(rail, findsOneWidget);
    final button = find.descendant(of: rail, matching: find.byTooltip(tooltip));
    expect(
      button,
      findsOneWidget,
      reason: 'no rail button labelled "$tooltip"',
    );
    await tester.tap(button);
  }

  AppLocalizations l10nOf(WidgetTester tester) =>
      AppLocalizations.of(tester.element(find.byType(DesktopNavRail)))!;

  /// The platform this defect was reported on, for one test body.
  ///
  /// A widget test platform is Android, and the desktop layout (rail, side
  /// panel, `IndexedStack` of tabs) only exists on macOS/Windows/Linux. The
  /// restore belongs in a `finally`: the binding checks its debug variables
  /// before `tearDown` runs.
  Future<void> onWindows(
    WidgetTester tester,
    Future<void> Function() body,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  testWidgets('leaving the conversation withdraws the host panel claim', (
    tester,
  ) async {
    await onWindows(tester, () async {
      await pumpShell(tester);
      final key = open!.runtimeKey;
      final l10n = l10nOf(tester);
      expect(panel.isSuspended, isFalse);

      await tapRail(tester, l10n.desktopNavTranslateTooltip);
      // One frame for the shell's new tab, one for the panel's posted
      // `setSuspended`: a covering change cannot run inside a build.
      await tester.pump();
      await tester.pump();

      expect(panel.isSuspended, isTrue);
      expect(PluginPages.instance.ownersOf(key), isEmpty);
      expect(
        host.panelKey,
        isNull,
        reason: 'the claim is what draws the board',
      );
      expect(host.panelFrame, isNull);

      // Back on the conversation: the same tab, the same page, and — the part
      // the page's own ordering owns — never a frame with a key and no box,
      // which the host would draw full-window under its bar.
      await tapRail(tester, l10n.desktopNavChatTooltip);
      final claimed = await pumpFrames(tester, () {
        if (host.panelKey != null) {
          expect(host.panelKey, key);
          expect(
            host.panelFrame,
            isNotNull,
            reason: 'a claim without a frame is a window-sized flash',
          );
        }
        return host.panelKey == key && host.panelFrame != null;
      });
      expect(claimed, isTrue, reason: 'the page claims the screen again');
      expect(panel.isSuspended, isFalse);
    });
  });

  testWidgets('a blocked call keeps the page alive, not the screen', (
    tester,
  ) async {
    await onWindows(tester, () async {
      await pumpShell(tester);
      final key = open!.runtimeKey;
      final l10n = l10nOf(tester);

      // Round A11k: a tool call blocked on this page holds its own reference, so
      // the user leaving the conversation must not throw the game away. What it
      // does not hold is the screen.
      await PluginPages.instance.acquire(key, PluginPageOwner.wait);
      expect(PluginPages.instance.ownersOf(key), {
        PluginPageOwner.sidePanel,
        PluginPageOwner.wait,
      });

      await tapRail(tester, l10n.desktopNavTranslateTooltip);
      await tester.pump();
      await tester.pump();

      expect(panel.isSuspended, isTrue);
      expect(PluginPages.instance.ownersOf(key), {
        PluginPageOwner.wait,
      }, reason: 'the call is still waiting, so the page lives on');
      expect(host.panelKey, isNull, reason: 'nobody is looking at it any more');
      expect(host.panelFrame, isNull);
    });
  });

  testWidgets('every rail entry that is not the chat withdraws the claim', (
    tester,
  ) async {
    await onWindows(tester, () async {
      await pumpShell(tester);
      final key = open!.runtimeKey;
      final l10n = l10nOf(tester);
      // Walked by label, so a rail entry added later has to answer for itself.
      final entries = <String, String>{
        'media': l10n.creationTitle,
        'translate': l10n.desktopNavTranslateTooltip,
        'storage': l10n.desktopNavStorageTooltip,
        'markdown image': l10n.markdownExportTitle,
        'settings': l10n.desktopNavSettingsTooltip,
        'plugins gear': l10n.settingsPlugins,
      };

      for (final entry in entries.entries) {
        expect(host.panelKey, key, reason: 'on the chat before ${entry.key}');
        await tapRail(tester, entry.value);
        await tester.pump();
        await tester.pump();

        expect(panel.isSuspended, isTrue, reason: entry.key);
        expect(PluginPages.instance.ownersOf(key), isEmpty, reason: entry.key);
        expect(
          host.panelKey,
          isNull,
          reason: '${entry.key}: the claim is the screen',
        );
        expect(host.panelFrame, isNull, reason: entry.key);

        await tapRail(tester, l10n.desktopNavChatTooltip);
        final back = await pumpFrames(tester, () => host.panelKey == key);
        expect(back, isTrue, reason: 'back on the chat after ${entry.key}');
        expect(host.panelFrame, isNotNull, reason: entry.key);
        expect(panel.isSuspended, isFalse, reason: entry.key);
      }
    });
  });
}
