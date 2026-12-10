// The sidebar's sync strip: it exists while a session runs and does not exist
// otherwise, so an idle drawer keeps the height it always had. The two
// directions are asserted together — a "not rendered" check alone passes on a
// widget that never renders at all.

import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_engine.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:Cuplivo/features/sync/widgets/sync_sidebar_status_strip.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import '../../../core/services/sync/sync_test_support.dart';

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

class _StripProvider extends SyncProvider {
  _StripProvider({
    required super.chatService,
    required super.repository,
    required super.businessRepository,
    required super.businessPreferences,
    required super.reloader,
    required super.syncDirectory,
  });

  SyncSessionProgress? progress;
  final List<String> cancelled = [];

  @override
  Set<String> get busyDeviceIds => progress == null ? const {} : {peerId};

  @override
  SyncSessionProgress? progressFor(String deviceId) => progress;

  @override
  Future<bool> cancelSync(String deviceId) async {
    cancelled.add(deviceId);
    return true;
  }

  String get peerId => testDeviceId(31);
}

typedef _Harness = ({
  _StripProvider provider,
  Widget Function(Widget) app,
  AppLocalizations l10n,
});

Future<_Harness> _harness(WidgetTester tester) async {
  late final Directory root;
  late final ChatService chatService;
  late final ChatDatabaseRepository repository;
  late final _StripProvider provider;
  late final AppLocalizations l10n;

  await tester.runAsync(() async {
    root = await Directory.systemTemp.createTemp('sync-strip');
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
    final database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    final businessRepository = BusinessRepository(database);
    final businessPreferences = BusinessPreferences(businessRepository);
    chatService = ChatService(existingRepository: repository);
    await repository.ensureReady();
    await chatService.init();
    await businessPreferences.load();
    provider = _StripProvider(
      chatService: chatService,
      repository: repository,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      reloader: BusinessStateReloader(businessPreferences),
      syncDirectory: () async => root,
    );
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });
  addTearDown(() async {
    provider.dispose();
    await chatService.close();
    await repository.close();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  Widget app(Widget home) => ChangeNotifierProvider<SyncProvider>.value(
    value: provider,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: home,
    ),
  );
  return (provider: provider, app: app, l10n: l10n);
}

Widget _host(Widget strip) => Scaffold(
  body: Column(
    children: [
      const Expanded(child: SizedBox.expand()),
      strip,
    ],
  ),
);

void main() {
  testWidgets('a running session renders the strip; an idle one renders '
      'nothing', (tester) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.peers = [
      SyncPeerRecord(
        deviceId: provider.peerId,
        secret: 's',
        address: testTailcatAddress('p'),
        name: 'Phone',
        platform: 'android',
      ),
    ];
    provider.progress = SyncSessionProgress(
      SyncSessionPhase.sending,
      done: 1,
      total: 3,
      bytes: 2048,
      startedAt: DateTime.now().subtract(const Duration(seconds: 5)),
    );

    await tester.pumpWidget(
      app(_host(SyncSidebarStatusStripSlot(enabled: true, desktop: false))),
    );
    await tester.pump();

    // The trigger: a session is running, so the strip is there and it names the
    // beat with the count from the progress object.
    expect(find.byType(SyncSidebarStatusStrip), findsOneWidget);
    expect(
      find.textContaining(l10n.lanSyncPhaseSendingOf('2.0 KB', 1, 3)),
      findsOneWidget,
    );
    expect(find.byKey(const Key('sync_strip_cancel')), findsOneWidget);

    // The absence: same tree, no session.
    provider.progress = null;
    await tester.pumpWidget(
      app(_host(SyncSidebarStatusStripSlot(enabled: true, desktop: false))),
    );
    await tester.pump();
    expect(
      find.byType(SyncSidebarStatusStrip),
      findsNothing,
      reason: 'an idle drawer must keep exactly the height it had',
    );
  });

  testWidgets('the setting hides the strip even while a session runs', (
    tester,
  ) async {
    final (:provider, :app, :l10n) = await _harness(tester);
    provider.peers = [
      SyncPeerRecord(
        deviceId: provider.peerId,
        secret: 's',
        address: testTailcatAddress('p'),
        name: 'Phone',
        platform: 'android',
      ),
    ];
    provider.progress = const SyncSessionProgress(SyncSessionPhase.preparing);

    await tester.pumpWidget(
      app(_host(SyncSidebarStatusStripSlot(enabled: false, desktop: true))),
    );
    await tester.pump();

    expect(
      find.byType(SyncSidebarStatusStrip),
      findsNothing,
      reason: 'the preference is the screen\'s, and off means off',
    );
    // The trigger is still real: turning it on shows the strip in the same
    // state, so the absence above is the setting and not a broken provider.
    await tester.pumpWidget(
      app(_host(SyncSidebarStatusStripSlot(enabled: true, desktop: true))),
    );
    await tester.pump();
    expect(find.byType(SyncSidebarStatusStrip), findsOneWidget);
    expect(find.text(l10n.lanSyncPhasePreparing), findsOneWidget);
  });

  testWidgets('the strip cancel stops this peer\'s session', (tester) async {
    final (:provider, :app, l10n: _) = await _harness(tester);
    provider.peers = [
      SyncPeerRecord(
        deviceId: provider.peerId,
        secret: 's',
        address: testTailcatAddress('p'),
        name: 'Phone',
        platform: 'android',
      ),
    ];
    provider.progress = const SyncSessionProgress(SyncSessionPhase.receiving);

    await tester.pumpWidget(
      app(_host(SyncSidebarStatusStripSlot(enabled: true, desktop: false))),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('sync_strip_cancel')));
    await tester.pump();

    expect(provider.cancelled, [provider.peerId]);
  });
}
