// A page's callbacks outlive the page: a generation error, an OCR failure or a
// stream tick can arrive after the element has left the tree. `BuildContext`
// stops being usable at `deactivate()` — `mounted` stays true until `unmount()`
// — so the controller must learn the element's liveness from its owner. These
// cases fire each callback from a descendant's `deactivate()`, i.e. after the
// page element is deactivated but while `mounted` is still true, and assert the
// callback costs nothing instead of throwing "Looking up a deactivated widget's
// ancestor is unsafe".

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/message_part.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/features/home/controllers/home_page_controller.dart';
import 'package:Cuplivo/features/home/controllers/home_view_model.dart'
    show BackgroundTaskKind;
import 'package:Cuplivo/features/home/controllers/scroll_controller.dart';
import 'package:Cuplivo/features/home/widgets/chat_input_bar.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/snackbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../../support/business_test_harness.dart';

/// What the tree looked like at the instant a detached callback ran.
class _DetachSnapshot {
  bool fired = false;
  bool pageMounted = false;
  bool pageActive = false;
}

void main() {
  final callbacks = <String, void Function(HomePageController)>{
    'onError': (controller) =>
        controller.debugViewModel.onError?.call('stream_failed'),
    'onWarning': (controller) =>
        controller.debugViewModel.onWarning?.call('no_model'),
    'onBackgroundTaskError': (controller) => controller
        .debugViewModel
        .onBackgroundTaskError
        ?.call(BackgroundTaskKind.ocr, StateError('ocr failed')),
    'onContextOverflow': (controller) =>
        controller.debugViewModel.onContextOverflow?.call(
          ChatMessage(role: 'assistant', conversationId: 'conversation'),
          'context_overflow',
          const <MessagePart>[],
        ),
  };

  for (final callback in callbacks.entries) {
    testWidgets('${callback.key} skips ancestors after the page deactivates', (
      tester,
    ) async {
      late HomePageController controller;
      late Element pageElement;
      final snapshot = _DetachSnapshot();

      await tester.pumpWidget(
        _wrap(
          _HomeHarness(
            onCreated: (value) => controller = value,
            onPageDeactivated: () {
              snapshot
                ..fired = true
                ..pageMounted = pageElement.mounted
                ..pageActive = pageElement.debugIsActive;
              callback.value(controller);
            },
          ),
        ),
      );
      pageElement = tester.element(find.byType(_HomeHarness));
      expect(tester.takeException(), isNull);

      // Replace the whole app: the harness reports `deactivate` first, then its
      // descendants — including the probe that fires the callback — are
      // visited. The callback therefore runs on a deactivated page element.
      await tester.pumpWidget(const SizedBox.shrink());

      expect(
        snapshot.fired,
        isTrue,
        reason: 'the probe must have fired the callback',
      );
      expect(
        snapshot.pageMounted,
        isTrue,
        reason: 'mounted is true while deactivated: the check that misses',
      );
      expect(
        snapshot.pageActive,
        isFalse,
        reason: 'the callback must run on a deactivated element',
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a live page still shows the error toast', (tester) async {
    late HomePageController controller;
    await tester.pumpWidget(
      _wrap(
        _HomeHarness(
          onCreated: (value) => controller = value,
          onPageDeactivated: () {},
        ),
      ),
    );
    expect(tester.takeException(), isNull);

    final before = AppSnackBarManager().activeToasts.length;
    controller.debugViewModel.onError?.call('stream_failed');
    await tester.pump();

    expect(
      AppSnackBarManager().activeToasts.length,
      before + 1,
      reason: 'the guard must not mute a page that is still attached',
    );
    expect(tester.takeException(), isNull);

    // Let the toast's auto-dismiss timer and exit animation drain in-test.
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });
}

Widget _wrap(Widget home) => MultiProvider(
  providers: [
    ChangeNotifierProvider(
      create: (_) => SettingsProvider(createBusinessTestPreferences()),
    ),
    ChangeNotifierProvider(create: (_) => ChatService()),
  ],
  child: MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ),
);

class _HomeHarness extends StatefulWidget {
  const _HomeHarness({
    required this.onCreated,
    required this.onPageDeactivated,
  });

  final ValueChanged<HomePageController> onCreated;
  final VoidCallback onPageDeactivated;

  @override
  State<_HomeHarness> createState() => _HomeHarnessState();
}

class _HomeHarnessState extends State<_HomeHarness>
    with TickerProviderStateMixin {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _inputBarKey = GlobalKey();
  final _inputFocus = FocusNode();
  final _inputController = TextEditingController();
  final _mediaController = ChatInputBarController();
  final _scrollController = ChatAutoFollowScrollController();
  late final HomePageController _controller;

  @override
  void initState() {
    super.initState();
    _controller = HomePageController(
      context: context,
      vsync: this,
      scaffoldKey: _scaffoldKey,
      inputBarKey: _inputBarKey,
      inputFocus: _inputFocus,
      inputController: _inputController,
      mediaController: _mediaController,
      scrollController: _scrollController,
    );
    widget.onCreated(_controller);
  }

  // Mirrors HomePage: the controller cannot read the element's liveness from
  // the context, so the owning State reports these two transitions.
  @override
  void activate() {
    _controller.attachToTree();
    super.activate();
  }

  @override
  void deactivate() {
    _controller.detachFromTree();
    super.deactivate();
  }

  @override
  void dispose() {
    _controller.dispose();
    _inputFocus.dispose();
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    key: _scaffoldKey,
    body: _DeactivationProbe(onDeactivate: widget.onPageDeactivated),
  );
}

class _DeactivationProbe extends StatefulWidget {
  const _DeactivationProbe({required this.onDeactivate});

  final VoidCallback onDeactivate;

  @override
  State<_DeactivationProbe> createState() => _DeactivationProbeState();
}

class _DeactivationProbeState extends State<_DeactivationProbe> {
  @override
  void deactivate() {
    widget.onDeactivate();
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
