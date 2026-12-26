// The peer card after the tailcat takeover: no address anywhere, a path chip
// measured by the presence tick, and a menu with exactly the two actions a
// pairing has (rename, unpair). The things these cases pin are the ones the
// LAN removal changed — and the two that a careless rewrite could quietly
// undo: the peer's name never loses its line to a progress beat, and a grey dot
// never claims the last sync connected.

import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/features/sync/sync_messages.dart';
import 'package:Cuplivo/features/sync/widgets/sync_peer_card.dart';
import 'package:Cuplivo/icons/lucide_adapter.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/widgets/ios_form_text_field.dart';
import 'package:Cuplivo/shared/widgets/ios_tactile.dart';
import 'package:Cuplivo/shared/widgets/ios_text_button.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../../../core/services/sync/sync_test_support.dart';
import '../../../support/business_test_harness.dart';

/// `ChatService.init` asks the platform for the app documents directory, and the
/// test host has no plugin to answer with.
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

/// The card reads four provider questions and two actions. No engine, listener
/// or store is involved — the card's own state comes from the record it is
/// given and the maps this provider answers with.
class _CardProvider extends SyncProvider {
  _CardProvider({
    required super.chatService,
    required super.repository,
    required super.businessRepository,
    required super.businessPreferences,
    required super.reloader,
    required super.syncDirectory,
  });

  SyncSessionProgress? progress;
  bool checking = false;
  bool? paired;

  @override
  bool? pairingConfirmed(String deviceId) => paired;

  @override
  bool checkingPresence(String deviceId) => checking;

  final Map<String, SyncPeerPath> paths = {};
  PresenceSource presence = PresenceSource.unknown;
  final List<String> syncNowRequests = [];
  final List<String> cancelled = [];
  String? renamedTo;
  String? unpairedId;

  /// The base class derives this from the engine's progress map; this fake has
  /// no engine, so it derives it from [progress] instead — the same one fact,
  /// which is what keeps the card's spinner and the provider's busy state from
  /// disagreeing.
  @override
  Set<String> get busyDeviceIds =>
      progress == null ? const <String>{} : {testDeviceId(21)};

  @override
  SyncSessionProgress? progressFor(String deviceId) => progress;

  @override
  Future<bool> cancelSync(String deviceId) async {
    cancelled.add(deviceId);
    return true;
  }

  @override
  SyncPeerPath? peerPath(String deviceId) => paths[deviceId];

  @override
  PresenceSource peerPresenceSource(String deviceId) => presence;

  @override
  Future<SyncSessionReport?> syncNow(
    String deviceId, {
    bool automatic = false,
    bool retryAttempt = false,
  }) async {
    syncNowRequests.add(deviceId);
    return null;
  }

  @override
  Future<void> renamePeer(String deviceId, String name) async {
    renamedTo = name;
  }

  @override
  Future<void> unpair(String deviceId) async {
    unpairedId = deviceId;
  }
}

typedef _Harness = ({
  _CardProvider provider,
  Widget Function(Widget home) app,
  AppLocalizations l10n,
});

Future<_Harness> _harness(WidgetTester tester) async {
  late final Directory root;
  late final ChatService chatService;
  late final ChatDatabaseRepository repository;
  late final _CardProvider provider;
  late final SettingsProvider settings;
  late final AppLocalizations l10n;

  await tester.runAsync(() async {
    root = await Directory.systemTemp.createTemp('sync-peer-card');
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
    final database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    final businessRepository = BusinessRepository(database);
    final businessPreferences = BusinessPreferences(businessRepository);
    chatService = ChatService(existingRepository: repository);
    await repository.ensureReady();
    await chatService.init();
    await businessPreferences.load();
    provider = _CardProvider(
      chatService: chatService,
      repository: repository,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      reloader: BusinessStateReloader(businessPreferences),
      syncDirectory: () async => root,
    );
    // The action sheet's tiles use the app press feedback, which reads the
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
    await root.delete(recursive: true);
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

SyncPeerRecord _peer({DateTime? lastSyncedAt, SyncPeerReport? lastReport}) =>
    SyncPeerRecord(
      deviceId: testDeviceId(21),
      secret: 'peer-secret',
      address: testTailcatAddress('peer'),
      name: 'Studio desktop',
      platform: 'android',
      lastSyncedAt: lastSyncedAt,
      lastReport: lastReport,
    );

void main() {
  testWidgets('the dial beat leaves the peer name its line on a narrow card', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    provider.onlineDeviceIds.add(testDeviceId(21));
    provider.progress = const SyncSessionProgress(SyncSessionPhase.connecting);
    final label = syncPhaseLabel(l10n, provider.progress!);
    final peer = _peer();

    // 328dp is a small phone's card (a 360dp screen minus the page's 16dp a
    // side), 412dp is a large one. The surface width is the only knob that
    // constrains a route's child, so it is set on the test view — and every
    // width builds a fresh tree, because an overflow is reported from paint and
    // a reused element tree is exactly what would suppress the report.
    for (final widthDp in const [328.0, 360.0, 412.0]) {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.physicalSize = Size(widthDp * 3, 2400);
      tester.view.devicePixelRatio = 3.0;
      await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
      await tester.pump();

      expect(
        tester.takeException(),
        isNull,
        reason: 'the card overflowed at $widthDp dp',
      );
      expect(find.text(label), findsOneWidget);
      expect(
        tester.getSize(find.text('Studio desktop')).width,
        greaterThan(0),
        reason:
            'at $widthDp dp the beat took the whole line and squeezed the peer '
            'name to nothing; the name is the only identifier the row has',
      );
    }
  });

  testWidgets('first ping and dial do not announce offline', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.checking = true;
    final peer = _peer(
      lastReport: const SyncPeerReport(
        success: false,
        failure: SyncFailureReason.timeout,
      ),
    );
    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    expect(find.byTooltip(l10n.lanSyncEntryConnecting), findsOneWidget);
    expect(
      find.textContaining(l10n.lanSyncTemporarilyUnreachable),
      findsNothing,
    );
    expect(find.text(l10n.lanSyncReportTimeout), findsOneWidget);

    provider.checking = false;
    provider.progress = const SyncSessionProgress(SyncSessionPhase.connecting);
    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    expect(find.byTooltip(l10n.lanSyncOffline), findsNothing);
    expect(
      find.textContaining(l10n.lanSyncTemporarilyUnreachable),
      findsNothing,
    );
    expect(find.text(l10n.lanSyncReportTimeout), findsNothing);
    expect(find.text(l10n.remoteSyncPhaseConnecting), findsOneWidget);
  });

  testWidgets('reachable peer can still need pairing', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.onlineDeviceIds.add(testDeviceId(21));
    provider.paired = false;
    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    expect(find.byTooltip(l10n.lanSyncOnline), findsOneWidget);
    expect(find.text(l10n.lanSyncPairAgain), findsOneWidget);
    expect(find.text(l10n.lanSyncRefusedNotPaired), findsOneWidget);

    provider.paired = true;
    final peer = _peer(
      lastReport: const SyncPeerReport(
        success: false,
        refusal: SyncRefusalReason.notPaired,
      ),
    );
    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    expect(find.text(l10n.lanSyncPairAgain), findsNothing);
  });

  testWidgets('a grey dot never says the last sync connected', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final semantics = tester.ensureSemantics();
    // A session was the last thing to talk to this peer, and it found silence:
    // the dot is grey and the tooltip has to be the offline half of the pair.
    provider.presence = PresenceSource.session;
    provider.onlineDeviceIds.remove(testDeviceId(21));

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    expect(find.byTooltip(l10n.lanSyncOfflineFromSession), findsOneWidget);
    expect(find.byTooltip(l10n.lanSyncOnlineFromSession), findsNothing);
    expect(
      find.bySemanticsLabel(l10n.lanSyncOfflineFromSession),
      findsWidgets,
      reason: 'the semantics carry the same statement the tooltip makes',
    );
    semantics.dispose();
  });

  testWidgets('a measured direct path is a chip beside the name', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.paths[testDeviceId(21)] = SyncPeerPath(
      isDirect: true,
      latencyMs: 12,
      measuredAt: DateTime(2026, 3, 4, 12),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    expect(find.text(l10n.remoteSyncPathDirect(12)), findsOneWidget);
    expect(find.byIcon(Lucide.Zap), findsOneWidget);
  });

  testWidgets('a relayed path names the relay', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.paths[testDeviceId(21)] = SyncPeerPath(
      isDirect: false,
      relayRegion: 'nyc',
      latencyMs: 48,
      measuredAt: DateTime(2026, 3, 4, 12),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    expect(find.text(l10n.remoteSyncPathRelay('nyc', 48)), findsOneWidget);
    expect(find.byIcon(Lucide.Globe), findsOneWidget);
  });

  testWidgets('no measured path draws no chip at all', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    expect(find.byIcon(Lucide.Zap), findsNothing);
    expect(find.byIcon(Lucide.Globe), findsNothing);
    // A stale figure is worse than none: the chip appears only with a current
    // measurement, so there is no "Direct · ?" placeholder either.
    expect(find.textContaining(l10n.remoteSyncPathDirect(0)), findsNothing);
  });

  testWidgets('the address is never resident on the card', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final address = testTailcatAddress('peer');
    final peer = _peer();
    expect(peer.address, address);

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    await tester.pump();

    expect(find.textContaining(address), findsNothing);
    // The LAN-era card offered to add and edit addresses; a tailcat pairing has
    // exactly one, and it is a secret shown only in the pairing dialog.
    expect(find.byIcon(Lucide.Plus), findsNothing);
    expect(find.byIcon(Lucide.Pencil), findsNothing);
  });

  testWidgets('the menu is rename and unpair, and both act on this peer', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer();

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    await tester.pump();

    await tester.tap(find.byTooltip(l10n.lanSyncMoreActions));
    await tester.pumpAndSettle();

    expect(find.text(l10n.lanSyncRename), findsOneWidget);
    expect(find.text(l10n.lanSyncUnpair), findsOneWidget);
    // The menu is the app's own — a context menu on desktop, an action sheet on
    // mobile — never a Material popup menu with a ripple on its rows.
    expect(find.byType(PopupMenuItem), findsNothing);
    expect(
      find.ancestor(
        of: find.text(l10n.lanSyncRename),
        matching: find.byType(IosCardPress),
      ),
      findsOneWidget,
      reason: 'the menu rows answer with the app press feedback',
    );

    await tester.tap(find.text(l10n.lanSyncRename));
    await tester.pumpAndSettle();
    // The header is the only label: the field beside it used to carry a second
    // copy of "Device name", which is the duplicate the dialog no longer draws.
    expect(find.text(l10n.lanSyncRenameTitle), findsOneWidget);
    // And the field is one line tall. A field that fills the dialog's height is
    // the defect this prompt was rebuilt for.
    expect(
      tester.getSize(find.byType(IosFormTextField)).height,
      lessThan(80),
      reason: 'the rename field is a single line, not the dialog fill',
    );
    await tester.enterText(find.byType(TextField), 'Desk');
    await tester.tap(find.widgetWithText(IosTextButton, l10n.lanSyncRename));
    await tester.pumpAndSettle();

    expect(provider.renamedTo, 'Desk');

    // Unpair confirms, then removes the peer this card belongs to.
    await tester.tap(find.byTooltip(l10n.lanSyncMoreActions));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.lanSyncUnpair));
    await tester.pumpAndSettle();
    expect(
      find.text(l10n.lanSyncUnpairConfirmTitle(peer.displayName)),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(FilledButton, l10n.lanSyncUnpair));
    await tester.pumpAndSettle();

    expect(provider.unpairedId, peer.deviceId);
  });

  testWidgets('on desktop the ⋯ anchors a context menu to its own button', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    // The suite defaults to the mobile target; this case is the desktop host.
    // Reset inside the body: the binding checks its debug variables before any
    // `addTearDown` callback runs.
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
      await tester.pump();

      await tester.tap(find.byTooltip(l10n.lanSyncMoreActions));
      await tester.pumpAndSettle();

      // Both rows are present, and the menu is a desktop context menu rather
      // than a bottom sheet. Its existence is the anchor check: an unresolved
      // `anchorKey` makes showDesktopAnchoredMenu return without drawing
      // anything.
      expect(find.text(l10n.lanSyncRename), findsOneWidget);
      expect(find.text(l10n.lanSyncUnpair), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);

      await tester.tap(find.text(l10n.lanSyncUnpair));
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.lanSyncUnpairConfirmTitle('Studio desktop')),
        findsOneWidget,
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a grey dot does not hide a fresh path chip', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.paths[testDeviceId(21)] = SyncPeerPath(
      isDirect: true,
      latencyMs: 9,
      measuredAt: DateTime(2026, 3, 4, 12),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    // The chip is the last measurement, not an online claim: a probe can fill
    // the path while the ping has not answered yet.
    expect(find.text(l10n.remoteSyncPathDirect(9)), findsOneWidget);
    expect(find.byTooltip(l10n.lanSyncOffline), findsOneWidget);
  });

  testWidgets('a successful report draws its counters', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(
      lastSyncedAt: DateTime.now(),
      lastReport: const SyncPeerReport(
        success: true,
        sent: 4,
        received: 2,
        upsertedMessages: 3,
      ),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    await tester.pump();

    expect(find.text(l10n.lanSyncReportReceived(2)), findsOneWidget);
    expect(find.text(l10n.lanSyncReportMessagesUpserted(3)), findsOneWidget);
  });

  testWidgets('a routine "unreachable" report draws no row', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(
      lastReport: const SyncPeerReport(
        success: false,
        failure: SyncFailureReason.unreachable,
      ),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    await tester.pump();

    // A peer that did not answer is the common case; the subtitle already says
    // so, and a row would make a routine absence look like an incident.
    expect(find.text(l10n.lanSyncReportUnreachable), findsNothing);
    expect(
      find.textContaining(l10n.lanSyncTemporarilyUnreachable),
      findsOneWidget,
    );
  });

  testWidgets('a timeout report is worth a row', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    final peer = _peer(
      lastReport: const SyncPeerReport(
        success: false,
        failure: SyncFailureReason.timeout,
      ),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: peer))));
    await tester.pump();

    expect(find.text(l10n.lanSyncReportTimeout), findsOneWidget);
  });

  testWidgets('the first-sync hint shows only before the first success', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.progress = const SyncSessionProgress(SyncSessionPhase.connecting);

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();
    expect(find.text(l10n.lanSyncFirstSyncHint), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      app(
        Scaffold(
          body: SyncPeerCard(peer: _peer(lastSyncedAt: DateTime.now())),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.text(l10n.lanSyncFirstSyncHint),
      findsNothing,
      reason: 'once a round has landed the warning is no longer true',
    );
  });

  testWidgets('the sync-now button names this peer', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();
    await tester.tap(find.text(l10n.lanSyncSyncNow));
    await tester.pump();

    expect(provider.syncNowRequests, [testDeviceId(21)]);
  });

  testWidgets('a running session offers cancel, and it names this peer', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.progress = SyncSessionProgress(
      SyncSessionPhase.sending,
      done: 2,
      total: 5,
      bytes: 2048,
      startedAt: DateTime.now().subtract(const Duration(seconds: 12)),
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    // The line reads the measured bytes and the session's own elapsed time: a
    // count with no clock is what left a stuck session looking alive.
    expect(
      find.textContaining(syncPhaseLabel(l10n, provider.progress!)),
      findsOneWidget,
    );
    expect(find.textContaining('0:12'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sync_peer_card_cancel')));
    await tester.pump();
    expect(provider.cancelled, [testDeviceId(21)]);
  });

  testWidgets('a cancelling session says so and drops the control', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.progress = const SyncSessionProgress(
      SyncSessionPhase.sending,
      cancelling: true,
    );

    await tester.pumpWidget(app(Scaffold(body: SyncPeerCard(peer: _peer()))));
    await tester.pump();

    expect(find.text(l10n.lanSyncCancelling), findsOneWidget);
    expect(
      find.byKey(const Key('sync_peer_card_cancel')),
      findsNothing,
      reason:
          'the engine is already stopping it; a second press is meaningless',
    );
  });

  testWidgets('a cancelled report is a banner, not a failure', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    await tester.pumpWidget(
      app(
        Scaffold(
          body: SyncPeerCard(
            peer: _peer(
              lastReport: const SyncPeerReport(success: false, cancelled: true),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.lanSyncReportCancelled), findsOneWidget);
    expect(find.text(l10n.lanSyncReportInternal), findsNothing);
  });
}
