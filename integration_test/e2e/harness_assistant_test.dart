import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/harness_tailcat_endpoint.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/harness_connection_provider.dart';
import 'package:Cuplivo/features/assistant/pages/assistant_settings_page.dart';
import 'package:Cuplivo/features/harness/pages/harness_settings_page.dart';
import 'package:Cuplivo/features/harness/pages/harness_web_page.dart';
import 'package:Cuplivo/features/home/pages/home_mobile_layout.dart';
import 'package:Cuplivo/features/home/widgets/message_list_view.dart';
import 'package:Cuplivo/features/home/widgets/side_drawer.dart';
import 'package:Cuplivo/features/settings/pages/settings_page.dart';
import 'package:Cuplivo/icons/lucide_adapter.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import 'acceptance_support.dart';

/// Acceptance scenario for the remote DeepSeek Harness assistant.
///
/// The flow mirrors the product surfaces:
/// 1. create the harness assistant from the "+" menu of the assistants page
///    (create sheet, then its connection page);
/// 2. claim the link in the connection page — the button only turns into
///    "已连接" after this app itself redeems the token for the operator cookie
///    and answers one authenticated Remote API request;
/// 3. the assistants list shows the harness row with the connected dot;
/// 4. the native sidebar lists the harness row, and tapping it opens the
///    embedded DSH WebUI under a return bar that goes back to the chat page;
/// 5. the connection form switches to the ds-hu remote-access plugin (tailcat):
///    the hermetic run only validates the form locally, while the live run
///    seeds the plugin's pairing address through the provider — never typed
///    onto a recorded screen — and proves the WebUI loads through the tunnel.
///
/// Live path (`E2E_DSH_URL` + `E2E_DSH_TOKEN` from `--dart-define-from-file`):
/// additionally proves the operator session is usable for a whole turn —
/// create a session, send one prompt and read the answer back through the same
/// JSON-RPC the embedded WebUI uses. The embedded view is the remote product's
/// own SPA, which a Flutter test cannot drive; the turn therefore runs through
/// the endpoint the app just authenticated, not through DOM scripting.
/// Hermetic path (both defines empty): the stored link is seeded through the
/// public provider API instead of a live probe, and the scenario keeps all the
/// navigation/screenshot steps; only live-server assertions are skipped.
///
/// The launch token is live credential material: it is typed once, never
/// logged, and the connection field is cleared by the success path before any
/// screenshot is taken.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final l10n = lookupAppLocalizations(const Locale('en'));

  testWidgets('harness acceptance scenario', (tester) async {
    // The const matters: fromEnvironment is only folded into the compiled
    // program in a const context. A non-const call returns the default at run
    // time, which silently turns a live run hermetic.
    const baseUrl = String.fromEnvironment('E2E_DSH_URL');
    const token = String.fromEnvironment('E2E_DSH_TOKEN');
    if (baseUrl.isNotEmpty != token.isNotEmpty) {
      fail(
        'E2E_DSH_URL and E2E_DSH_TOKEN must be provided together; exactly one '
        'was set, so the run would silently mix a live and a hermetic path.',
      );
    }
    final live = baseUrl.isNotEmpty;

    await bootSeededApp(tester, binding);

    // --- Settings: create the harness assistant and connect it ---------------
    await _openCreateMenu(tester, binding, l10n);

    expect(find.text(l10n.assistantHarnessWebUiUrlLabel), findsOneWidget);
    expect(find.text(l10n.assistantHarnessWebUiUrlHelper), findsOneWidget);
    expect(
      find.byKey(const Key('harness-connected-status')),
      findsNothing,
      reason: 'a freshly created harness has no saved link yet',
    );

    // Type a link that cannot be a live credential: it exercises local
    // validation, the probe failure path, and "a failed link is never saved"
    // without putting the real launch token on a screen being recorded.
    const rejectedUrl = 'https://dsh-e2e.example.com/?token=not-a-real-token';
    await tester.enterText(
      find.byKey(const Key('harness-url-field')),
      rejectedUrl,
    );
    await pumpFrames(tester);
    await tester.tap(find.byKey(const Key('harness-confirm-button')));
    await pumpUntil(
      tester,
      () => find.text(l10n.assistantHarnessChecking).evaluate().isNotEmpty,
      maxFrames: 10,
    );
    await pumpUntil(
      tester,
      () =>
          find.text(l10n.assistantHarnessChecking).evaluate().isEmpty &&
          find.text(l10n.assistantHarnessConfirm).evaluate().isNotEmpty,
      maxFrames: 450,
    );
    expect(
      find.byKey(const Key('harness-connected-status')),
      findsNothing,
      reason: 'a link that does not answer must not read 已连接',
    );
    final keptLink = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .map((field) => field.controller.text)
        .any((text) => text == rejectedUrl);
    expect(
      keptLink,
      isTrue,
      reason: 'a failed link stays in the field so it can be corrected',
    );

    // Store the link the assistant is supposed to remember. The live token
    // lives in preferences only; the page never renders it back, which is why
    // this is the only way to prove the real connection on screen.
    final settingsContext = tester.element(find.byType(HarnessSettingsPage));
    final assistants = Provider.of<AssistantProvider>(
      settingsContext,
      listen: false,
    );
    final harness = assistants.assistants.firstWhere(
      (assistant) => assistant.isDeepSeekHarness,
    );
    await assistants.updateAssistant(
      harness.copyWith(
        harnessUrl: live
            ? '$baseUrl/?token=$token'
            : 'https://dsh-e2e.example.com',
      ),
    );

    // Re-open the page: its open-time re-probe is what turns a stored link
    // into the 已连接 row.
    await _tapAppBarBack(tester);
    await pumpUntil(
      tester,
      () => find.byType(ChatOwnerSettingsPage).evaluate().isNotEmpty,
      maxFrames: 150,
    );
    await _settleRoute(tester);
    final harnessCard = find.byKey(const Key('harness-assistant-card'));
    expect(harnessCard, findsOneWidget);
    await tester.tap(harnessCard);
    await pumpUntil(
      tester,
      () => find.byType(HarnessSettingsPage).evaluate().isNotEmpty,
      maxFrames: 150,
    );
    await _settleRoute(tester);
    if (live) {
      await pumpUntil(
        tester,
        () => find
            .byKey(const Key('harness-connected-status'))
            .evaluate()
            .isNotEmpty,
        maxFrames: 450,
      );
      expect(find.byKey(const Key('harness-connected-status')), findsOneWidget);
      expect(find.text(l10n.assistantHarnessConnected), findsWidgets);
      // The launch token must not be rendered anywhere on this page.
      final onScreen = tester
          .widgetList<EditableText>(find.byType(EditableText))
          .map((field) => field.controller.text)
          .where((text) => text.contains(token));
      expect(
        onScreen,
        isEmpty,
        reason: 'the launch token must never reach a rendered field',
      );
      await _capture(tester, binding, 'harness_02_settings_connected');
    } else {
      // Hermetic open-time probe fails against the seeded placeholder link.
      // Wait for the provider to settle rather than a fixed number of frames:
      // the failure, and the list row below, are read from that state.
      final connections = Provider.of<HarnessConnectionProvider>(
        tester.element(find.byType(HarnessSettingsPage)),
        listen: false,
      );
      await pumpUntil(
        tester,
        () => connections.phaseOf(harness.id) == HarnessConnectionPhase.failed,
        maxFrames: 450,
      );
      await _waitForNotificationsToClear(tester);
      await _capture(tester, binding, 'harness_02_settings_hermetic');
    }

    // --- Assistants list: the harness row and its connected dot --------------
    await _tapAppBarBack(tester);
    await pumpUntil(
      tester,
      () => find.byType(ChatOwnerSettingsPage).evaluate().isNotEmpty,
      maxFrames: 150,
    );
    await _settleRoute(tester);
    if (live) {
      // A connected row keeps the remote subtitle and gains the dot.
      expect(find.text(l10n.assistantHarnessRemoteSubtitle), findsOneWidget);
      await pumpUntil(
        tester,
        () => find
            .byKey(const Key('harness-connected-dot'))
            .evaluate()
            .isNotEmpty,
        maxFrames: 100,
      );
      expect(find.byKey(const Key('harness-connected-dot')), findsOneWidget);
    } else {
      // The open-time probe failed against the placeholder link, so the row
      // must say so instead of presenting a remote that is not there.
      expect(find.text(l10n.assistantHarnessOffline), findsOneWidget);
      expect(find.byKey(const Key('harness-connected-dot')), findsNothing);
    }
    await _capture(tester, binding, 'harness_03_assistant_list');

    // --- Native sidebar: the harness row next to the assistants --------------
    await _tapAppBarBack(tester);
    await pumpUntil(
      tester,
      () => find.byType(SettingsPage).evaluate().isNotEmpty,
      maxFrames: 150,
    );
    await _settleRoute(tester);
    await _tapAppBarBack(tester);
    await pumpUntil(
      tester,
      () => find.byType(HomeMobileScaffold).evaluate().isNotEmpty,
      maxFrames: 150,
    );
    await _settleRoute(tester);
    final home = tester.widget<HomeMobileScaffold>(
      find.byType(HomeMobileScaffold),
    );
    home.drawerController.jumpTo(1.0);
    await pumpFrames(tester);
    expect(find.byType(SideDrawer), findsOneWidget);
    // The sidebar's assistant section starts collapsed behind the current
    // assistant's header row; the reference frame shows the expanded list.
    await _expandAssistantPicker(tester, l10n);
    final harnessRow = find.descendant(
      of: find.byType(SideDrawer),
      matching: find.text(l10n.assistantHarnessDefaultName),
    );
    expect(harnessRow, findsOneWidget);
    await _capture(tester, binding, 'harness_04_native_sidebar');

    // --- The embedded WebUI and its return bar -------------------------------
    await tester.tap(harnessRow);
    await pumpUntil(
      tester,
      () => find.byType(HarnessWebPage).evaluate().isNotEmpty,
      maxFrames: 200,
    );
    await _settleRoute(tester);
    expect(find.byType(HarnessWebPage), findsOneWidget);
    expect(find.byKey(const Key('harness-return-button')), findsOneWidget);
    expect(find.byKey(const Key('harness-web-view')), findsOneWidget);
    // The load is done when the progress strip disappears (the page finished
    // loading) or when the failure state replaces it. Recording those two
    // facts and leaving the page *before* asserting them keeps a failing
    // assertion from ending the test with a platform view still on screen.
    var failedLoad = false;
    var stillLoading = false;
    if (live) {
      await pumpUntil(
        tester,
        () =>
            find
                .byKey(const Key('harness-web-view-error'))
                .evaluate()
                .isNotEmpty ||
            find
                .byKey(const Key('harness-web-view-loading'))
                .evaluate()
                .isEmpty,
        maxFrames: 300,
      );
      failedLoad = find
          .byKey(const Key('harness-web-view-error'))
          .evaluate()
          .isNotEmpty;
      stillLoading = find
          .byKey(const Key('harness-web-view-loading'))
          .evaluate()
          .isNotEmpty;
      // loadStop reports the document, not the remote SPA's first screen: give
      // the WebUI a beat to paint so the recorded frame is DSH itself and not
      // its own loading splash.
      if (!failedLoad && !stillLoading) {
        await pumpFrames(tester, frames: 30);
      }
    }
    // The embedded WebUI is the remote product's own SPA. Android's
    // integration_test screenshot path cannot be relied on while a platform
    // view is on screen, so this frame is evidenced by the device video
    // instead of a captured image (see docs/e2e-android.md).
    await _waitForNotificationsToClear(tester);
    await tester.tap(find.byKey(const Key('harness-return-button')));
    await pumpUntil(
      tester,
      () => find.byType(HarnessWebPage).evaluate().isEmpty,
      maxFrames: 150,
    );
    expect(find.byType(HarnessWebPage), findsNothing);
    if (live) {
      expect(
        failedLoad,
        isFalse,
        reason: 'the live DSH WebUI must load through the stored link',
      );
      expect(
        stillLoading,
        isFalse,
        reason: 'the live DSH WebUI must finish loading',
      );
      expect(
        find.byKey(const Key('harness-web-view-unsupported')),
        findsNothing,
      );
    }
    final homeAfter = tester.widget<HomeMobileScaffold>(
      find.byType(HomeMobileScaffold),
    );
    // The remote page closes the sidebar before it opens, so by the time it is
    // popped the sidebar is already gone; only the route transition is left.
    await pumpUntil(
      tester,
      () => homeAfter.drawerController.isClosed,
      maxFrames: 100,
    );
    expect(homeAfter.drawerController.isClosed, isTrue);
    expect(find.byType(MessageListView), findsWidgets);
    await _settleRoute(tester);
    await _capture(tester, binding, 'harness_06_back_to_chat');

    // --- Second connection method: the ds-hu remote-access plugin ------------
    if (live) {
      final pairing = await _fetchTailcatPairing(baseUrl, token);
      expect(
        looksLikeHarnessTailcatAddress(pairing.address),
        isTrue,
        reason: 'the remote-access plugin must publish a usable address',
      );
      expect(pairing.port, inInclusiveRange(1, 65535));

      // Seed the tailcat connection the same way the live link was seeded: a
      // pairing address is a capability, so it is never typed onto the screen
      // being recorded.
      final homeContext = tester.element(find.byType(HomeMobileScaffold));
      final appAssistants = Provider.of<AssistantProvider>(
        homeContext,
        listen: false,
      );
      final harnessAssistant = appAssistants.assistants.firstWhere(
        (assistant) => assistant.isDeepSeekHarness,
      );
      await appAssistants.updateAssistant(
        harnessAssistant.copyWith(
          harnessConnectionMode: HarnessConnectionMode.tailcat,
          harnessTailcatAddress: pairing.address,
          harnessTailcatPort: pairing.port,
          clearHarnessUrl: true,
        ),
      );

      await _openHarnessSettingsFromHome(tester, l10n);
      // The page re-proves the saved connection when it opens; for a tailcat
      // connection that proof is a whole tunnel handshake.
      await pumpUntil(
        tester,
        () => find
            .byKey(const Key('harness-connected-status'))
            .evaluate()
            .isNotEmpty,
        maxFrames: 900,
      );
      expect(find.byKey(const Key('harness-method-tailcat')), findsOneWidget);
      expect(find.byKey(const Key('harness-tailcat-field')), findsOneWidget);
      expect(find.byKey(const Key('harness-connected-status')), findsOneWidget);
      expect(find.text(l10n.assistantHarnessConnected), findsWidgets);
      // The plugin note and the scan affordance sit above the address field.
      expect(find.text(l10n.assistantHarnessTailcatPluginNote), findsOneWidget);
      expect(find.byKey(const Key('harness-tailcat-scan')), findsOneWidget);
      // The client public key is the allow-list half of this connection: it is
      // prepared and shown next to the field. The status card pushes it below
      // the fold on a phone, so scroll to it rather than assuming it was built.
      final publicKey = find.byKey(const Key('harness-tailcat-public-key'));
      if (publicKey.evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          publicKey,
          200,
          scrollable: find.byType(Scrollable).first,
        );
      }
      await pumpUntil(
        tester,
        () => publicKey.evaluate().isNotEmpty,
        maxFrames: 300,
      );
      expect(find.byKey(const Key('harness-tailcat-copy-key')), findsOneWidget);
      // The stored tailcat address is a capability: it must not be rendered.
      final renderedCredentials = tester
          .widgetList<EditableText>(find.byType(EditableText))
          .map((field) => field.controller.text)
          .where((text) => text.contains(pairing.address));
      expect(
        renderedCredentials,
        isEmpty,
        reason: 'the tailcat address must never reach a rendered field',
      );
      await _capture(tester, binding, 'harness_07_tailcat_settings');

      // Back to the home surface, then open the same harness from the sidebar:
      // the WebUI now arrives through the tunnel instead of a public link.
      await _tapAppBarBack(tester);
      await pumpUntil(
        tester,
        () => find.byType(ChatOwnerSettingsPage).evaluate().isNotEmpty,
        maxFrames: 150,
      );
      await _settleRoute(tester);
      await _tapAppBarBack(tester);
      await pumpUntil(
        tester,
        () => find.byType(SettingsPage).evaluate().isNotEmpty,
        maxFrames: 150,
      );
      await _settleRoute(tester);
      await _tapAppBarBack(tester);
      await pumpUntil(
        tester,
        () => find.byType(HomeMobileScaffold).evaluate().isNotEmpty,
        maxFrames: 150,
      );
      await _settleRoute(tester);
      final tailcatHome = tester.widget<HomeMobileScaffold>(
        find.byType(HomeMobileScaffold),
      );
      tailcatHome.drawerController.jumpTo(1.0);
      await pumpFrames(tester);
      await _expandAssistantPicker(tester, l10n);
      final tailcatRow = find.descendant(
        of: find.byType(SideDrawer),
        matching: find.text(l10n.assistantHarnessDefaultName),
      );
      expect(tailcatRow, findsOneWidget);
      await tester.tap(tailcatRow);
      await pumpUntil(
        tester,
        () => find.byType(HarnessWebPage).evaluate().isNotEmpty,
        maxFrames: 200,
      );
      await _settleRoute(tester);
      expect(find.byType(HarnessWebPage), findsOneWidget);
      expect(find.byKey(const Key('harness-return-button')), findsOneWidget);
      // The tunnel may still be opening (a fresh handshake) before the WebView
      // exists; the loaded state is the progress strip disappearing or the
      // failure state replacing it.
      await pumpUntil(
        tester,
        () =>
            find.byKey(const Key('harness-web-view')).evaluate().isNotEmpty &&
            (find
                    .byKey(const Key('harness-web-view-error'))
                    .evaluate()
                    .isNotEmpty ||
                find
                    .byKey(const Key('harness-web-view-loading'))
                    .evaluate()
                    .isEmpty),
        maxFrames: 600,
      );
      final tailcatFailed = find
          .byKey(const Key('harness-web-view-error'))
          .evaluate()
          .isNotEmpty;
      final tailcatLoading = find
          .byKey(const Key('harness-web-view-loading'))
          .evaluate()
          .isNotEmpty;
      if (!tailcatFailed && !tailcatLoading) {
        // loadStop reports the document, not the remote SPA's first screen: give
        // the tunneled WebUI a beat to paint so the recording shows DSH itself.
        await pumpFrames(tester, frames: 30);
      }
      // Platform view on screen: the frame is evidenced by the device video,
      // not by a captured image (see docs/e2e-android.md). Leave before
      // asserting so a failure cannot end the test with the view still up.
      await tester.tap(find.byKey(const Key('harness-return-button')));
      await pumpUntil(
        tester,
        () => find.byType(HarnessWebPage).evaluate().isEmpty,
        maxFrames: 150,
      );
      expect(find.byType(HarnessWebPage), findsNothing);
      expect(
        tailcatFailed,
        isFalse,
        reason: 'the live DSH WebUI must load through the tailcat tunnel',
      );
      expect(
        tailcatLoading,
        isFalse,
        reason: 'the tailcat-backed WebUI must finish loading',
      );
    } else {
      // Hermetic: the form itself is the contract. Switching the method must
      // swap the field, and text that cannot be an address is rejected before
      // any tunnel is attempted.
      await _openHarnessSettingsFromHome(tester, l10n);
      await tester.tap(find.byKey(const Key('harness-method-tailcat')));
      await pumpFrames(tester);
      expect(find.byKey(const Key('harness-tailcat-field')), findsOneWidget);
      expect(find.byKey(const Key('harness-url-field')), findsNothing);
      expect(
        find.text(l10n.assistantHarnessTailcatAddressLabel),
        findsOneWidget,
      );
      expect(
        find.text(l10n.assistantHarnessTailcatAddressHelper),
        findsOneWidget,
      );
      expect(find.text(l10n.assistantHarnessTailcatPluginNote), findsOneWidget);
      // The Android build is the one with a camera, so it offers the scan.
      expect(find.byKey(const Key('harness-tailcat-scan')), findsOneWidget);
      // The identity is prepared lazily for the tailcat form; the public key it
      // shows is the one the tunnel would present to a server allow-list.
      await pumpUntil(
        tester,
        () => find
            .byKey(const Key('harness-tailcat-public-key'))
            .evaluate()
            .isNotEmpty,
        maxFrames: 300,
      );
      expect(find.byKey(const Key('harness-tailcat-copy-key')), findsOneWidget);
      await _capture(tester, binding, 'harness_07_tailcat_settings');
      await tester.enterText(
        find.byKey(const Key('harness-tailcat-field')),
        'not-a-tailcat-address',
      );
      await pumpFrames(tester);
      await tester.tap(find.byKey(const Key('harness-confirm-button')));
      await pumpUntil(
        tester,
        () => find
            .text(l10n.assistantHarnessTailcatInvalidAddress)
            .evaluate()
            .isNotEmpty,
        maxFrames: 30,
      );
      expect(
        find.text(l10n.assistantHarnessTailcatInvalidAddress),
        findsOneWidget,
      );
      // Leave without confirming: the invalid text is never stored, and this
      // run keeps the seeded link connection.
      await _waitForNotificationsToClear(tester);
    }

    // --- Live endpoint contract: one whole prompt round trip ------------------
    if (live) {
      final answer = await _promptTheEndpoint(baseUrl: baseUrl, token: token);
      expect(
        answer.trim(),
        isNotEmpty,
        reason: 'the real DSH endpoint must answer the acceptance prompt',
      );
      debugPrint(
        'harness acceptance: the endpoint answered with '
        '${answer.trim().length} characters',
      );
    }

    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(minutes: 8)));
}

/// Captures one review screenshot.
///
/// The Android screenshot channel can stall while a platform view is on
/// screen; a bound here turns that stall into a scenario failure instead of a
/// silent drive timeout, which also loses every capture not yet reported.
Future<void> _capture(
  WidgetTester tester,
  IntegrationTestWidgetsFlutterBinding binding,
  String name,
) async {
  await capture(tester, binding, name).timeout(
    const Duration(seconds: 90),
    onTimeout: () =>
        throw TestFailure('screenshot "$name" did not complete in 90s'),
  );
}

/// Home drawer → Settings → Assistants and groups → "+" → DeepSeek Harness.
///
/// Leaves the harness settings page on screen, after capturing the create menu
/// (the bottom sheet the third entry belongs to).
Future<void> _openCreateMenu(
  WidgetTester tester,
  IntegrationTestWidgetsFlutterBinding binding,
  AppLocalizations l10n,
) async {
  final home = tester.widget<HomeMobileScaffold>(
    find.byType(HomeMobileScaffold),
  );
  home.drawerController.jumpTo(1.0);
  await pumpFrames(tester);

  final settingsButton = find.descendant(
    of: find.byType(SideDrawer),
    matching: find.byIcon(Lucide.Settings),
  );
  expect(settingsButton, findsOneWidget);
  await tester.tap(settingsButton);
  await pumpUntil(
    tester,
    () => find.byType(SettingsPage).evaluate().isNotEmpty,
    maxFrames: 150,
  );
  await _settleRoute(tester);
  expect(find.byType(SettingsPage), findsOneWidget);

  await tester.tap(find.text(l10n.settingsPageChatOwners).first);
  await pumpUntil(
    tester,
    () => find.byType(ChatOwnerSettingsPage).evaluate().isNotEmpty,
    maxFrames: 150,
  );
  await _settleRoute(tester);
  expect(find.byType(ChatOwnerSettingsPage), findsOneWidget);

  final plus = find.descendant(
    of: find.byType(AppBar),
    matching: find.byIcon(Lucide.Plus),
  );
  expect(plus, findsOneWidget);
  await tester.tap(plus);
  await pumpUntil(
    tester,
    () => find.byKey(const Key('harness-create-item')).evaluate().isNotEmpty,
    maxFrames: 100,
  );
  await _settleRoute(tester);
  await _capture(tester, binding, 'harness_01_create_menu');

  await tester.tap(find.byKey(const Key('harness-create-item')));
  await pumpUntil(
    tester,
    () => find.byType(HarnessSettingsPage).evaluate().isNotEmpty,
    maxFrames: 150,
  );
  await _settleRoute(tester);
  expect(find.byType(HarnessSettingsPage), findsOneWidget);
}

/// Opens the harness assistant's connection page from the home surface.
///
/// [live] and hermetic runs both need to come back to this page after the
/// embedded WebUI step; only the create flow above reaches it from the "+"
/// menu. This walks the ordinary settings path instead: drawer, Settings,
/// 对话对象, then the harness card.
Future<void> _openHarnessSettingsFromHome(
  WidgetTester tester,
  AppLocalizations l10n,
) async {
  final home = tester.widget<HomeMobileScaffold>(
    find.byType(HomeMobileScaffold),
  );
  home.drawerController.jumpTo(1.0);
  await pumpFrames(tester);
  final settingsButton = find.descendant(
    of: find.byType(SideDrawer),
    matching: find.byIcon(Lucide.Settings),
  );
  expect(settingsButton, findsOneWidget);
  await tester.tap(settingsButton);
  await pumpUntil(
    tester,
    () => find.byType(SettingsPage).evaluate().isNotEmpty,
    maxFrames: 150,
  );
  await _settleRoute(tester);
  await tester.tap(find.text(l10n.settingsPageChatOwners).first);
  await pumpUntil(
    tester,
    () => find.byType(ChatOwnerSettingsPage).evaluate().isNotEmpty,
    maxFrames: 150,
  );
  await _settleRoute(tester);
  final harnessCard = find.byKey(const Key('harness-assistant-card'));
  expect(harnessCard, findsOneWidget);
  await tester.tap(harnessCard);
  await pumpUntil(
    tester,
    () => find.byType(HarnessSettingsPage).evaluate().isNotEmpty,
    maxFrames: 150,
  );
  await _settleRoute(tester);
  expect(find.byType(HarnessSettingsPage), findsOneWidget);
}

/// Expands the sidebar's assistant section so the harness row is on screen.
Future<void> _expandAssistantPicker(
  WidgetTester tester,
  AppLocalizations l10n,
) async {
  await _waitForNotificationsToClear(tester);
  final chevron = find.descendant(
    of: find.byType(SideDrawer),
    matching: find.byIcon(Lucide.ChevronDown),
  );
  if (chevron.evaluate().isNotEmpty) {
    await tester.tap(chevron.first);
    await pumpFrames(tester, frames: 20);
  }
  await pumpUntil(
    tester,
    () => find
        .descendant(
          of: find.byType(SideDrawer),
          matching: find.text(l10n.assistantHarnessDefaultName),
        )
        .evaluate()
        .isNotEmpty,
    maxFrames: 100,
  );
}

/// App notifications slide in over the app bar and swallow the taps they
/// overlap; a failed probe raises one that lives three seconds.
Future<void> _waitForNotificationsToClear(WidgetTester tester) async {
  await pumpUntil(
    tester,
    () => find.byType(NotificationWidget).evaluate().isEmpty,
    maxFrames: 80,
  );
}

Future<void> _tapAppBarBack(WidgetTester tester) async {
  // A pop transition keeps the outgoing route mounted, so looking for "the"
  // AppBar can match two pages. Let the previous transition finish first.
  await _waitForSingleAppBar(tester);
  await _waitForNotificationsToClear(tester);
  final back = find.descendant(
    of: find.byType(AppBar),
    matching: find.byIcon(Lucide.ArrowLeft),
  );
  expect(back, findsOneWidget);
  await tester.tap(back);
  await pumpFrames(tester, frames: 25);
}

Future<void> _waitForSingleAppBar(WidgetTester tester) async {
  await pumpUntil(
    tester,
    () => find.byType(AppBar).evaluate().length <= 1,
    maxFrames: 60,
  );
}

/// Lets a push/pop transition finish (MaterialPageRoute takes 300 ms) so the
/// next tap lands on a settled page and captures are not mid-slide.
Future<void> _settleRoute(WidgetTester tester) =>
    pumpFrames(tester, frames: 25);

/// Runs the real-endpoint half of the contract: redeem the launch token for the
/// operator session, create a session, send one prompt and read the answer back.
Future<String> _promptTheEndpoint({
  required String baseUrl,
  required String token,
}) async {
  final endpoint = await _DshOperator.connect(baseUrl: baseUrl, token: token);
  try {
    final sessionId = await endpoint.createSession();
    await endpoint.prompt(
      sessionId: sessionId,
      text: 'Reply with the single word OK.',
    );
    return await endpoint.waitForAnswer(sessionId);
  } finally {
    endpoint.close();
  }
}

/// Fetches the ds-hu remote-access plugin's pairing once, through the operator
/// session the rest of the live path already proved.
Future<_TailcatPairing> _fetchTailcatPairing(
  String baseUrl,
  String token,
) async {
  final endpoint = await _DshOperator.connect(baseUrl: baseUrl, token: token);
  try {
    return await endpoint.tailcatPairing();
  } finally {
    endpoint.close();
  }
}

/// The tailcat side of the plugin's status: where the tunneled WebUI lives.
///
/// The address is a capability, so a failed assertion must not print it; only
/// the port is safe in [toString].
class _TailcatPairing {
  const _TailcatPairing({required this.address, required this.port});

  final String address;
  final int port;

  @override
  String toString() => 'TailcatPairing(port: $port, address: <redacted>)';
}

/// A minimal Remote API client for the acceptance scenario.
///
/// This is deliberately test-side: it is how the scenario proves the endpoint
/// the app just connected to is usable for a turn, without scripting the remote
/// SPA inside the WebView.
class _DshOperator {
  _DshOperator._(this._client, this._base, this._cookies);

  static const Duration _requestTimeout = Duration(seconds: 30);

  final HttpClient _client;
  final Uri _base;
  final Map<String, String> _cookies;

  static Future<_DshOperator> connect({
    required String baseUrl,
    required String token,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final base = _baseUri(baseUrl);
      final cookies = <String, String>{};

      final launchUri = base.replace(
        queryParameters: <String, String>{'token': token},
      );
      final launch = await _get(client, launchUri).timeout(_requestTimeout);
      final launchStatus = launch.statusCode;
      cookies.addAll(_cookiesOf(launch));
      await launch.drain<void>();
      if (!_isRedirectOrOk(launchStatus)) {
        throw StateError('the launch link answered HTTP $launchStatus');
      }

      final connectUri = base.replace(
        path: _joinPath(base.path, 'connect'),
        queryParameters: <String, String>{
          'token': token,
          'interactions': 'answer',
        },
      );
      final connect = await _get(client, connectUri).timeout(_requestTimeout);
      final connectStatus = connect.statusCode;
      cookies.addAll(_cookiesOf(connect));
      await connect.drain<void>();
      if (!_isRedirectOrOk(connectStatus)) {
        throw StateError('the token exchange answered HTTP $connectStatus');
      }
      if (cookies.isEmpty) {
        throw StateError('the token exchange returned no cookie');
      }
      return _DshOperator._(client, base, cookies);
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
  }

  /// Reads the ds-hu remote-access plugin's pairing from its HTTP route.
  ///
  /// The route is not JSON-RPC; it shares the operator cookie this client
  /// redeemed. The plugin answers 404 when it is not installed, which is a
  /// configuration failure of the E2E instance, not of the app.
  Future<_TailcatPairing> tailcatPairing() async {
    final uri = _base.replace(
      path: _joinPath(_base.path, 'api/tailcat-remote'),
    );
    final request = await _client.getUrl(uri).timeout(_requestTimeout);
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.cookieHeader,
      _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
    );
    final response = await request.close().timeout(_requestTimeout);
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(_requestTimeout);
    if (response.statusCode == HttpStatus.notFound) {
      throw StateError(
        'the E2E DeepSeek Harness has no ds-hu remote-access plugin installed',
      );
    }
    if (response.statusCode != HttpStatus.ok) {
      throw StateError(
        'the remote-access status answered HTTP ${response.statusCode}',
      );
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      throw StateError('the remote-access status is not an object');
    }
    final pairing = decoded['pairing'];
    if (pairing is! Map) {
      throw StateError('the remote-access status has no pairing');
    }
    final address = pairing['address'];
    final port = pairing['port'];
    if (address is! String || address.isEmpty) {
      throw StateError('the remote-access pairing carries no address');
    }
    if (port is! int) {
      throw StateError('the remote-access pairing carries no port');
    }
    return _TailcatPairing(address: address, port: port);
  }

  Future<Map<String, dynamic>> _call(
    String method,
    Map<String, Object?> args,
  ) async {
    final rpcId = const Uuid().v4();
    final uri = _base.replace(path: _joinPath(_base.path, 'api/$method'));
    final request = await _client.postUrl(uri).timeout(_requestTimeout);
    request.headers.contentType = ContentType.json;
    request.headers.set(
      HttpHeaders.cookieHeader,
      _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
    );
    request.write(
      jsonEncode(<String, Object?>{
        'type': 'client-request',
        'rpcId': rpcId,
        'method': method,
        'payload': <String, Object?>{'args': args},
      }),
    );
    final response = await request.close().timeout(_requestTimeout);
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(_requestTimeout);
    if (response.statusCode != HttpStatus.ok) {
      throw StateError('$method answered HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      throw StateError('$method returned a non-object response');
    }
    if (decoded['rpcId'] != rpcId) {
      throw StateError('$method answered a different request id');
    }
    final result = decoded['result'];
    if (result is! Map || result['ok'] != true) {
      throw StateError('$method failed: $body');
    }
    final value = result['value'];
    return value is Map ? value.cast<String, dynamic>() : <String, dynamic>{};
  }

  Future<String> createSession() async {
    final value = await _call('session/create', <String, Object?>{
      'request': <String, Object?>{},
    });
    final sessionId = value['sessionId'];
    if (sessionId is! String || sessionId.isEmpty) {
      throw StateError('session/create returned no session id');
    }
    return sessionId;
  }

  Future<void> prompt({required String sessionId, required String text}) async {
    final value = await _call('session/prompt', <String, Object?>{
      'request': <String, Object?>{
        'requestId': const Uuid().v4(),
        'sessionId': sessionId,
        'mode': 'queue',
        'content': <Object?>[
          <String, Object?>{'type': 'text', 'text': text},
        ],
      },
    });
    if (value['accepted'] != true) {
      throw StateError('session/prompt was not accepted');
    }
  }

  /// Polls the cold-safe history page — the same records the WebUI's view is
  /// built from — until an assistant message with text has landed.
  Future<String> waitForAnswer(String sessionId) async {
    final deadline = DateTime.now().add(const Duration(seconds: 150));
    while (DateTime.now().isBefore(deadline)) {
      final value = await _call('session/events', <String, Object?>{
        'request': <String, Object?>{
          'address': <String, Object?>{
            'kind': 'session',
            'sessionId': sessionId,
          },
          'maxMessages': 200,
        },
      });
      final records = value['records'];
      final answer = _lastAssistantText(records);
      if (answer != null && answer.trim().isNotEmpty) return answer;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw StateError('the DSH session produced no answer within 150 seconds');
  }

  void close() => _client.close(force: true);

  static String? _lastAssistantText(Object? records) {
    if (records is! List) return null;
    String? answer;
    for (final record in records) {
      if (record is! Map) continue;
      final event = record['event'];
      if (event is! Map || event['type'] != 'assistant/message') continue;
      final data = event['data'];
      final message = data is Map ? data['message'] : null;
      final content = message is Map ? message['content'] : null;
      if (content is! List) continue;
      final text = StringBuffer();
      for (final part in content) {
        if (part is Map && part['type'] == 'text' && part['text'] is String) {
          text.write(part['text']);
        }
      }
      if (text.isNotEmpty) answer = text.toString();
    }
    return answer;
  }

  static Future<HttpClientResponse> _get(HttpClient client, Uri uri) async {
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'text/html,application/json');
    return request.close();
  }

  static bool _isRedirectOrOk(int status) =>
      status == HttpStatus.ok ||
      status == HttpStatus.found ||
      status == HttpStatus.seeOther;

  static Uri _baseUri(String baseUrl) {
    final uri = Uri.parse(baseUrl.trim());
    if (uri.host.isEmpty) {
      throw StateError('E2E_DSH_URL is not an absolute URL');
    }
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    );
  }

  static String _joinPath(String basePath, String tail) {
    if (basePath.isEmpty || basePath == '/') return '/$tail';
    return basePath.endsWith('/') ? '$basePath$tail' : '$basePath/$tail';
  }

  static Map<String, String> _cookiesOf(HttpClientResponse response) {
    final cookies = <String, String>{};
    final values = response.headers[HttpHeaders.setCookieHeader];
    if (values == null) return cookies;
    for (final raw in values) {
      final pair = raw.split(';').first.trim();
      final equals = pair.indexOf('=');
      if (equals <= 0) continue;
      cookies[pair.substring(0, equals).trim()] = pair
          .substring(equals + 1)
          .trim();
    }
    return cookies;
  }
}
