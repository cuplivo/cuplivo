// The resident sidebar sync entry: one row at the conversation list's lower
// seam. It exists at rest and while a session runs — and it does not exist at
// all when the user switched it off or nothing is paired. Those two absences are
// asserted against a visible entry, never on their own: a "not rendered" check
// passes just as well on a widget that never renders.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/features/sync/widgets/sync_sidebar_entry.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/ios_tactile.dart';
import 'package:Cuplivo/shared/widgets/ios_text_button.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../../../core/services/sync/sync_test_support.dart';
import '../../../support/business_test_harness.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';
}

class _EntryProvider extends SyncProvider {
  _EntryProvider({
    required super.chatService,
    required super.repository,
    required super.businessRepository,
    required super.businessPreferences,
    required super.reloader,
    required super.syncDirectory,
  });

  SyncSessionProgress? progress;
  final Map<String, SyncPeerPath> paths = {};
  final List<String> cancelled = [];
  int syncAllCalls = 0;

  String get peerId => testDeviceId(31);

  @override
  Set<String> get busyDeviceIds => progress == null ? const {} : {peerId};

  @override
  SyncSessionProgress? progressFor(String deviceId) => progress;

  @override
  SyncPeerPath? peerPath(String deviceId) => paths[deviceId];

  @override
  Future<bool> cancelSync(String deviceId) async {
    cancelled.add(deviceId);
    return true;
  }

  @override
  Future<List<SyncSessionReport>> syncAllNow() async {
    syncAllCalls++;
    return const [];
  }
}

typedef _Harness = ({
  _EntryProvider provider,
  Widget Function(Widget) app,
  AppLocalizations l10n,
});

Future<_Harness> _harness(WidgetTester tester) async {
  late final Directory root;
  late final ChatService chatService;
  late final ChatDatabaseRepository repository;
  late final _EntryProvider provider;
  late final SettingsProvider settings;
  late final AppLocalizations l10n;

  await tester.runAsync(() async {
    root = await Directory.systemTemp.createTemp('sync-entry');
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
    final database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    final businessRepository = BusinessRepository(database);
    final businessPreferences = BusinessPreferences(businessRepository);
    chatService = ChatService(existingRepository: repository);
    await repository.ensureReady();
    await chatService.init();
    await businessPreferences.load();
    provider = _EntryProvider(
      chatService: chatService,
      repository: repository,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      reloader: BusinessStateReloader(businessPreferences),
      syncDirectory: () async => root,
    );
    // The row now answers with the app's press feedback, which reads the
    // haptic preference; the real app always has this provider above it.
    settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });
  addTearDown(() async {
    settings.dispose();
    provider.dispose();
    await chatService.close();
    await repository.close();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  Widget app(Widget home) => ChangeNotifierProvider<SyncProvider>.value(
    value: provider,
    child: ChangeNotifierProvider<SettingsProvider>.value(
      value: settings,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: home,
      ),
    ),
  );
  return (provider: provider, app: app, l10n: l10n);
}

SyncPeerRecord _peer(
  String id, {
  String name = 'Living room Mac',
  DateTime? at,
}) => SyncPeerRecord(
  deviceId: id,
  secret: 's',
  address: testTailcatAddress('p'),
  name: name,
  platform: 'macos',
  lastSyncedAt: at,
);

Widget _host(Widget entry) => Scaffold(
  body: Column(
    children: [
      const Expanded(child: SizedBox.expand()),
      entry,
    ],
  ),
);

void main() {
  testWidgets('rest: the device, its path and one action; the entry vanishes '
      'when the switch is off or nothing is paired', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(provider.peerId);
    provider.peers = [peer];
    provider.paths[peer.deviceId] = SyncPeerPath(
      isDirect: true,
      latencyMs: 12,
      measuredAt: DateTime.now(),
    );

    Widget slot({bool enabled = true}) => _host(
      SyncSidebarEntrySlot(enabled: enabled, desktop: false, onOpen: () {}),
    );

    await tester.pumpWidget(app(slot()));
    await tester.pump();

    // The trigger: with a device paired the entry is there, names it, shows the
    // measured latency and offers exactly one action.
    expect(find.byType(SyncSidebarEntry), findsOneWidget);
    expect(find.text('Living room Mac'), findsOneWidget);
    expect(find.text('12 ms'), findsOneWidget);
    expect(find.text(l10n.lanSyncEntrySync), findsOneWidget);

    // The switch: same provider state, entry off.
    await tester.pumpWidget(app(slot(enabled: false)));
    await tester.pump();
    expect(find.byType(SyncSidebarEntry), findsNothing);
    expect(find.text('Living room Mac'), findsNothing);

    // No paired devices: even with the switch on, there is nothing to name.
    await tester.pumpWidget(app(slot()));
    await tester.pump();
    expect(find.byType(SyncSidebarEntry), findsOneWidget);
    provider.peers = const [];
    await tester.pumpWidget(app(slot()));
    await tester.pump();
    expect(
      find.byType(SyncSidebarEntry),
      findsNothing,
      reason:
          'no paired device means no entry, not an entry with nothing in it',
    );
  });

  testWidgets('the path colour has a spoken channel too', (tester) async {
    final semantics = tester.ensureSemantics();
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(provider.peerId);
    provider.peers = [peer];

    await tester.pumpWidget(
      app(
        _host(
          SyncSidebarEntrySlot(enabled: true, desktop: false, onOpen: () {}),
        ),
      ),
    );
    await tester.pump();

    // No measurement: the grey dash is explained, not left as punctuation.
    expect(
      find.bySemanticsLabel(l10n.lanSyncEntryPathUnknownSemantics),
      findsOneWidget,
    );

    provider.paths[peer.deviceId] = SyncPeerPath(
      isDirect: true,
      latencyMs: 12,
      measuredAt: DateTime.now(),
    );
    await tester.pumpWidget(
      app(
        _host(
          SyncSidebarEntrySlot(enabled: true, desktop: false, onOpen: () {}),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.bySemanticsLabel('Direct connection · 12 milliseconds'),
      findsOneWidget,
      reason:
          'direct vs. relayed is a colour visually; the label says it in words',
    );
    semantics.dispose();
  });

  testWidgets('the action button never opens the panel; the row does', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(provider.peerId);
    provider.peers = [peer];
    var opened = 0;

    await tester.pumpWidget(
      app(
        _host(
          SyncSidebarEntrySlot(
            enabled: true,
            desktop: false,
            onOpen: () => opened++,
          ),
        ),
      ),
    );
    await tester.pump();

    // The rule this case exists for: the resident entry uses the app's own
    // widgets. A Material ripple here is the defect, not a style preference.
    expect(
      find.descendant(
        of: find.byType(SyncSidebarEntry),
        matching: find.byType(IosCardPress),
      ),
      findsOneWidget,
      reason: 'the row answers with the app press feedback',
    );
    expect(
      find.descendant(
        of: find.byType(SyncSidebarEntry),
        matching: find.byType(IosTextButton),
      ),
      findsOneWidget,
      reason: 'the action is a color-only button, not a Material TextButton',
    );
    expect(
      find.descendant(
        of: find.byType(SyncSidebarEntry),
        matching: find.byType(InkWell),
      ),
      findsNothing,
      reason: 'no Material ink anywhere in the resident entry',
    );

    await tester.tap(find.byKey(const Key('sync_entry_action')));
    await tester.pump();
    expect(provider.syncAllCalls, 1);
    expect(opened, 0, reason: 'the action is not a navigation gesture');

    await tester.tap(find.text('Living room Mac'));
    await tester.pump();
    expect(opened, 1);

    expect(find.text(l10n.lanSyncEntrySync), findsOneWidget);
  });

  testWidgets('a running session shows the compact phase, elapsed and cancel', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(provider.peerId);
    provider.peers = [peer];
    provider.progress = SyncSessionProgress(
      SyncSessionPhase.sending,
      done: 4,
      total: 12,
      bytes: 4096,
      startedAt: DateTime.now().subtract(const Duration(seconds: 41)),
    );

    await tester.pumpWidget(
      app(
        _host(
          SyncSidebarEntrySlot(enabled: true, desktop: false, onOpen: () {}),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.textContaining('${l10n.lanSyncEntrySending} · 4/12 · 0:41'),
      findsOneWidget,
      reason: 'phase, count and a clock that moves — the card keeps the bytes',
    );
    expect(find.text(l10n.lanSyncCancel), findsOneWidget);
    expect(find.text('Living room Mac'), findsNothing);

    await tester.tap(find.byKey(const Key('sync_entry_action')));
    await tester.pump();
    expect(provider.cancelled, [provider.peerId]);
  });

  testWidgets('cancelling is the engine state: the line says so and the '
      'action stops responding', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(provider.peerId);
    provider.peers = [peer];
    provider.progress = const SyncSessionProgress(
      SyncSessionPhase.receiving,
      cancelling: true,
    );

    await tester.pumpWidget(
      app(
        _host(
          SyncSidebarEntrySlot(enabled: true, desktop: false, onOpen: () {}),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.lanSyncCancelling), findsOneWidget);
    final button = tester.widget<IosTextButton>(
      find.byKey(const Key('sync_entry_action')),
    );
    expect(
      button.onPressed,
      isNull,
      reason: 'a second press has nothing left to cancel',
    );
  });

  testWidgets('rest: the action slot and the row paint the same tint', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.peers = [_peer(provider.peerId)];

    // A phone-width row, sampled at one pixel ratio so one sample is one pixel.
    tester.view.physicalSize = const Size(360, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      app(
        _host(
          RepaintBoundary(
            key: boundaryKey,
            // The drawer's own surface. The row's tint is translucent, so the
            // defect is a *composited* difference: painting it over transparency
            // would let the two regions differ in alpha rather than in colour.
            child: ColoredBox(
              color: const Color(0xFFFEFBFF),
              child: SyncSidebarEntrySlot(
                enabled: true,
                desktop: false,
                onOpen: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final boundary =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    expect(boundary.debugNeedsPaint, isFalse);
    final image = await tester.runAsync(() => boundary.toImage());
    final bytes = await tester.runAsync(
      () => image!.toByteData(format: ui.ImageByteFormat.rawRgba),
    );
    final width = image!.width;
    final height = image.height;

    Color sample(int x, int y) {
      final offset = (y * width + x) * 4;
      return Color.fromARGB(
        bytes!.getUint8(offset + 3),
        bytes.getUint8(offset),
        bytes.getUint8(offset + 1),
        bytes.getUint8(offset + 2),
      );
    }

    // One row, two regions: the tappable row and the action slot. y=6 is below
    // the top hairline (y≈0–0.5) and above the label's text, so what is sampled
    // is surface only.
    expect(height, greaterThan(10));
    final row = sample(24, 6);
    final action = sample(width - 24, 6);
    expect(
      action,
      row,
      reason:
          'the entry is one surface: the action slot must not sit on a second '
          'wash of the row tint — that seam is the reported colour break',
    );
  });
}
