// The sync panel body is now the *only* panel: one device row (no address), the
// workspaces whose files ride, the pairing section, the paired-device cards,
// the key reset and an about section. These cases pin the panel's structure and
// the viewer accounting the app-level arrival announcer depends on.

import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_device_name.dart';
import 'package:Cuplivo/core/services/sync/workspace_content_index.dart';
import 'package:Cuplivo/features/sync/widgets/sync_panel_body.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:Cuplivo/shared/utils/format_bytes.dart';
import 'package:Cuplivo/shared/widgets/ios_switch.dart';
import 'package:Cuplivo/shared/widgets/tip_icon.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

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

/// The panel body needs no engine to mount; what these tests observe is which
/// viewer calls reached the provider, so they are recorded rather than counted.
class _PanelCountingProvider extends SyncProvider {
  _PanelCountingProvider({
    required super.chatService,
    required super.repository,
    required super.businessRepository,
    required super.businessPreferences,
    required super.reloader,
    required super.syncDirectory,
  });

  int openedPanels = 0;
  int closedPanels = 0;

  /// What the identity says this device is called. Null is the state before
  /// setup finishes; a placeholder is what an earlier build's file held.
  String? displayName;

  @override
  String? get deviceName => displayName;

  /// The workspace switch's wiring: which workspace was toggled, and to what.
  /// The persistence behind it is `WorkspaceContentSync.setEnabled`, covered in
  /// `workspace_content_sync_test.dart` — a tap-driven file write never
  /// completes inside the fake-async zone these widget tests run in.
  final List<(String, bool)> workspaceToggles = [];

  int resetCalls = 0;

  @override
  void panelOpened() => openedPanels++;

  @override
  void panelClosed() => closedPanels++;

  @override
  Future<void> setWorkspaceContentEnabled(String id, bool enabled) async {
    workspaceToggles.add((id, enabled));
  }

  @override
  Future<void> resetKeys() async {
    resetCalls++;
  }
}

/// One test's world: the panel's provider and the services that outlive it.
typedef _Harness = ({
  _PanelCountingProvider provider,
  Widget Function(Widget home) app,
});

/// Builds the harness. Everything that touches the real world happens inside
/// [WidgetTester.runAsync]: `testWidgets` runs its body in a fake-async zone,
/// where an I/O future never completes.
Future<_Harness> _harness(WidgetTester tester) async {
  late final Directory root;
  late final ChatService chatService;
  late final ChatDatabaseRepository repository;
  late final _PanelCountingProvider provider;

  await tester.runAsync(() async {
    root = await Directory.systemTemp.createTemp('sync-panel-body');
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
    final database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    final businessRepository = BusinessRepository(database);
    final businessPreferences = BusinessPreferences(businessRepository);
    chatService = ChatService(existingRepository: repository);
    await repository.ensureReady();
    await chatService.init();
    await businessPreferences.load();
    provider = _PanelCountingProvider(
      chatService: chatService,
      repository: repository,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      reloader: BusinessStateReloader(businessPreferences),
      syncDirectory: () async => root,
    );
  });
  addTearDown(() async {
    provider.dispose();
    await chatService.close();
    await repository.close();
    await root.delete(recursive: true);
  });

  Widget app(Widget home) => ChangeNotifierProvider<SyncProvider>.value(
    value: provider,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: home,
    ),
  );
  return (provider: provider, app: app);
}

void main() {
  testWidgets('leaving the page releases the viewer, not an ancestor lookup', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();
    expect(provider.openedPanels, 1, reason: 'a mounted panel is a viewer');

    // Navigating away unmounts the body in the same frame's finalizeTree —
    // exactly where a dispose-time ancestor lookup (even a `read`) throws
    // "Looking up a deactivated widget's ancestor is unsafe". The release
    // must use a reference kept while the element was alive.
    await tester.pumpWidget(app(const Scaffold(body: Text('elsewhere'))));
    await tester.pumpAndSettle();

    expect(provider.closedPanels, 1, reason: 'the viewer is released');
  });

  testWidgets('a panel left mounted but offstage releases its viewer', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);

    // The desktop home page's own shape: the settings page — and, inside it,
    // the sync pane the user selected — is a permanent `IndexedStack` child,
    // because the tabs are kept alive. Switching tabs stops painting the panel
    // without unmounting it, so a viewer mark tied to mount state would mute
    // every arrival for the rest of the launch.
    Widget shell(int tab) => app(
      Scaffold(
        body: IndexedStack(
          index: tab,
          children: const [
            Center(child: Text('chat tab')),
            SingleChildScrollView(child: SyncPanelBody()),
          ],
        ),
      ),
    );

    await tester.pumpWidget(shell(1));
    await tester.pumpAndSettle();
    expect(provider.openedPanels, 1, reason: 'the sync pane is on screen');
    expect(provider.closedPanels, 0);

    // Back to the chat tab: the panel is offstage but still in the element
    // tree, so `dispose` never runs.
    await tester.pumpWidget(shell(0));
    await tester.pumpAndSettle();
    expect(
      find.byType(SyncPanelBody, skipOffstage: false),
      findsOneWidget,
      reason: 'IndexedStack keeps the non-selected children mounted',
    );
    expect(
      provider.closedPanels,
      1,
      reason: 'the cards are not on screen, so arrivals must be announced',
    );

    // And it counts again once the pane is back in front of the user.
    await tester.pumpWidget(shell(1));
    await tester.pumpAndSettle();
    expect(provider.openedPanels, 2);
    expect(provider.closedPanels, 1);
  });

  testWidgets('the this-device row shows no address and no hostname', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    // A running listener is the state the row is *for*.
    provider.started = true;

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    expect(find.text(l10n.remoteSyncThisDevice), findsOneWidget);
    // Before setup finishes there is no identity name; the row says the brand
    // rather than the hostname, which on Android is the literal `localhost`.
    expect(find.text(kSyncDeviceFallbackName), findsOneWidget);
    expect(find.text(Platform.localHostname), findsNothing);
    expect(find.text('localhost'), findsNothing);
    expect(find.text(l10n.remoteSyncStatusRunning), findsOneWidget);
    // The tailcat address is a capability: it lives only in the pairing dialog.
    // The row's job is "am I reachable", not "what is my address".
    expect(find.textContaining('tcat'), findsNothing);
    expect(find.textContaining('9527'), findsNothing);
    expect(
      find.textContaining(Platform.operatingSystem),
      findsNothing,
      reason: 'the platform is an icon here, not a line',
    );
  });

  testWidgets('a placeholder identity name never reaches the row', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    provider.started = true;
    provider.displayName = 'localhost';

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    expect(find.text(kSyncDeviceFallbackName), findsOneWidget);
    expect(find.text('localhost'), findsNothing);
  });

  testWidgets('a real identity name is the row title', (tester) async {
    final (:provider, :app) = await _harness(tester);
    provider.started = true;
    provider.displayName = 'Jason phone';

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    expect(find.text('Jason phone'), findsOneWidget);
    expect(find.text(kSyncDeviceFallbackName), findsNothing);
  });

  testWidgets('every section that needs rules keeps them behind an ⓘ', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    // The workspace section only exists once there is a workspace to show, and
    // its ⓘ is part of it.
    provider.workspaceSummaries = const [
      SyncWorkspaceSummary(
        id: 'workspace-1',
        name: 'cuplivo',
        fileCount: 1,
        totalBytes: 1,
        truncated: false,
        enabled: true,
      ),
    ];

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    for (final tip in [l10n.lanSyncWorkspaceTip, l10n.remoteSyncPairIntro]) {
      expect(
        find.byWidgetPredicate(
          (widget) => widget is TipIcon && widget.message == tip,
        ),
        findsOneWidget,
        reason: 'the rule is one tap away instead of a footnote nobody reads',
      );
    }
    // The paragraphs that used to be on the face of the panel are gone with
    // them: the pairing section is two buttons.
    expect(find.text(l10n.lanSyncShowCode), findsOneWidget);
    expect(find.text(l10n.lanSyncEnterCode), findsOneWidget);
    expect(find.text(l10n.remoteSyncPairIntro), findsNothing);
  });

  testWidgets('pairing buttons are disabled while a start is in flight', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    provider.starting = true;

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    for (final label in [l10n.lanSyncShowCode, l10n.lanSyncEnterCode]) {
      final button = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        ),
      );
      expect(button.onPressed, isNull, reason: label);
    }
  });

  testWidgets('the key section offers reset, and the confirm is the gate', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    await tester.pumpWidget(
      app(Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    expect(find.text(l10n.remoteSyncKeySection), findsOneWidget);
    await tester.tap(find.text(l10n.remoteSyncResetKey));
    await tester.pumpAndSettle();
    expect(find.text(l10n.remoteSyncResetTitle), findsOneWidget);
    expect(find.text(l10n.remoteSyncResetBody), findsOneWidget);
    expect(provider.resetCalls, 0, reason: 'the dialog is the gate');

    await tester.tap(
      find.widgetWithText(FilledButton, l10n.remoteSyncResetKey),
    );
    await tester.pumpAndSettle();
    expect(provider.resetCalls, 1);

    // The success snackbar's own dismiss timer: let it fire so no timer
    // outlives the test (the toast has already shown what it had to say).
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('the workspace section says what is syncing and what is not', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    const offId = 'workspace-off';
    provider.workspaceSummaries = const [
      SyncWorkspaceSummary(
        id: 'workspace-1',
        name: 'cuplivo',
        fileCount: 1842,
        totalBytes: 90596966,
        truncated: false,
        enabled: true,
      ),
      SyncWorkspaceSummary(
        id: 'workspace-2',
        name: 'lab-notes',
        fileCount: 2001,
        totalBytes: 3254779904,
        truncated: true,
        enabled: true,
      ),
      SyncWorkspaceSummary(
        id: offId,
        name: 'screenshots',
        fileCount: 1102,
        totalBytes: 222298112,
        truncated: false,
        enabled: false,
      ),
      SyncWorkspaceSummary(
        id: 'workspace-4',
        name: 'locked-notes',
        fileCount: 12,
        totalBytes: 4096,
        truncated: false,
        unreadable: true,
        enabled: true,
      ),
    ];

    await tester.pumpWidget(
      // Both hosts put the panel in a scroll view (the mobile page and the
      // desktop pane own the scrolling), so a panel taller than the test
      // surface is a test artifact, not a layout fault.
      app(Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    expect(find.text(l10n.lanSyncWorkspaces), findsOneWidget);
    expect(
      find.text(l10n.lanSyncWorkspaceSyncing(1)),
      findsOneWidget,
      reason: 'only the workspace that is both on and inside the caps counts',
    );
    for (final name in ['cuplivo', 'lab-notes', 'screenshots']) {
      expect(find.text(name), findsOneWidget);
    }
    expect(
      find.text(
        '${l10n.lanSyncWorkspaceFiles(1842)} · ${formatBytes(90596966)}',
      ),
      findsOneWidget,
    );
    // An over-cap workspace is never walked to the end, so both of its figures
    // are lower bounds and both are written as such.
    expect(
      find.text(
        '${l10n.lanSyncWorkspaceFilesAtLeast(2001)} · '
        '${l10n.lanSyncWorkspaceSizeAtLeast(formatBytes(3254779904))}',
      ),
      findsOneWidget,
    );
    expect(find.text(l10n.lanSyncWorkspaceStatusSyncing), findsOneWidget);
    expect(find.text(l10n.lanSyncWorkspaceStatusTooLarge), findsOneWidget);
    expect(find.text(l10n.lanSyncWorkspaceStatusOff), findsOneWidget);
    expect(
      find.text(l10n.lanSyncWorkspaceStatusUnreadable),
      findsOneWidget,
      reason:
          'a folder this device could not read is not syncing, and the row '
          'must not look like it is',
    );

    // The switch is wired to the workspace it belongs to, not to the row's
    // position: the off row is not the only one, and turning it on must name
    // *it*.
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is IosSwitch && widget.semanticLabel == 'screenshots',
      ),
    );
    await tester.pump();
    expect(provider.workspaceToggles, [(offId, true)]);
  });

  testWidgets(
    'workspace case conflict and unreadable rows open detailed dialogs with copy',
    (tester) async {
      final (:provider, :app) = await _harness(tester);
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      provider.workspaceSummaries = const [
        SyncWorkspaceSummary(
          id: 'ws-sync',
          name: 'healthy',
          fileCount: 3,
          totalBytes: 1024,
          truncated: false,
          enabled: true,
        ),
        SyncWorkspaceSummary(
          id: 'ws-case',
          name: 'Default',
          fileCount: 604,
          totalBytes: 143455518,
          truncated: false,
          enabled: true,
          caseCollisionCount: 3,
          issues: [
            WorkspaceContentIssue(
              kind: WorkspaceContentIssueKind.caseCollision,
              path: 'bank/c001.md',
              otherPath: 'Bank/C001.md',
            ),
          ],
        ),
        SyncWorkspaceSummary(
          id: 'ws-locked',
          name: 'locked',
          fileCount: 12,
          totalBytes: 4096,
          truncated: false,
          unreadable: true,
          readErrorCount: 1,
          enabled: true,
          issues: [
            WorkspaceContentIssue(
              kind: WorkspaceContentIssueKind.directoryUnreadable,
              path: 'private',
              detail: 'Directory listing failed: Permission denied (13)',
            ),
          ],
        ),
        SyncWorkspaceSummary(
          id: 'ws-mixed',
          name: 'mixed',
          fileCount: 5,
          totalBytes: 2048,
          truncated: false,
          unreadable: true,
          readErrorCount: 1,
          caseCollisionCount: 1,
          enabled: true,
          issues: [
            WorkspaceContentIssue(
              kind: WorkspaceContentIssueKind.caseCollision,
              path: 'a.md',
              otherPath: 'A.md',
            ),
            WorkspaceContentIssue(
              kind: WorkspaceContentIssueKind.fileUnreadable,
              path: 'sub/b.md',
              detail: 'stat failed',
            ),
          ],
        ),
      ];

      await tester.pumpWidget(
        app(Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
      );
      await tester.pumpAndSettle();

      expect(find.text(l10n.lanSyncWorkspaceSyncing(1)), findsOneWidget);
      expect(
        find.text(l10n.lanSyncWorkspaceStatusCaseConflict),
        findsOneWidget,
      );
      // Both locked and mixed carry read errors.
      expect(
        find.text(l10n.lanSyncWorkspaceStatusUnreadable),
        findsNWidgets(2),
      );

      // Tapping a healthy row does not open a dialog.
      await tester.tap(find.text('healthy'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      // Tapping the case-conflict row explains the collision and copies details.
      await tester.tap(find.text('Default'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        find.text(l10n.lanSyncWorkspaceIssueCaseConflictBody),
        findsOneWidget,
      );
      expect(
        find.textContaining('"Bank/C001.md" ↔ "bank/c001.md"'),
        findsOneWidget,
      );
      expect(
        find.textContaining(l10n.lanSyncWorkspaceIssueMore(2)),
        findsOneWidget,
      );
      await tester.tap(find.text(l10n.lanSyncWorkspaceIssueCopyDetails));
      await tester.pumpAndSettle();
      expect(copied, contains('"Bank/C001.md" ↔ "bank/c001.md"'));
      expect(copied, contains(l10n.lanSyncWorkspaceIssueMore(2)));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      // Tapping the unreadable row shows the unreadable explanation and OS detail.
      await tester.tap(find.text('locked'));
      await tester.pumpAndSettle();
      expect(
        find.text(l10n.lanSyncWorkspaceIssueUnreadableBody),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'private (Directory listing failed: Permission denied (13))',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      // Tapping the mixed row shows the mixed explanation and both entries.
      await tester.tap(find.text('mixed'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.lanSyncWorkspaceIssueMixedBody), findsOneWidget);
      expect(find.textContaining('"A.md" ↔ "a.md"'), findsOneWidget);
      expect(find.textContaining('sub/b.md (stat failed)'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a device with no managed workspace shows no section at all', (
    tester,
  ) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(l10n.lanSyncWorkspaces),
      findsNothing,
      reason: 'nothing has been counted yet, so the section says nothing',
    );

    provider.workspaceSummaries = const [];
    await tester.pumpAndSettle();
    expect(
      find.text(l10n.lanSyncWorkspaces),
      findsNothing,
      reason: 'and "no workspaces" is still nothing to say',
    );
  });

  testWidgets('no devices is said in words, not an empty card', (tester) async {
    final (:provider, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    await tester.pumpWidget(
      app(const Scaffold(body: SingleChildScrollView(child: SyncPanelBody()))),
    );
    await tester.pumpAndSettle();

    expect(find.text(l10n.lanSyncPairedDevices), findsOneWidget);
    expect(find.text(l10n.lanSyncNoDevices), findsOneWidget);
  });

  testWidgets('the this-device block carries the sidebar entry switch, title '
      'only, on by default', (tester) async {
    final (provider: _, :app) = await _harness(tester);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    late final SettingsProvider settings;
    await tester.runAsync(() async {
      settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
    });
    addTearDown(settings.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: app(
          const Scaffold(body: SingleChildScrollView(child: SyncPanelBody())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Title, and only a title: the row is one line of text plus the switch.
    expect(find.text(l10n.lanSyncSidebarEntryToggle), findsOneWidget);
    expect(settings.showSidebarSyncEntry, isTrue);
    final toggle = find.byWidgetPredicate(
      (widget) =>
          widget is IosSwitch &&
          widget.semanticLabel == l10n.lanSyncSidebarEntryToggle,
    );
    expect(toggle, findsOneWidget);

    await tester.tap(toggle);
    await tester.pump();
    expect(
      settings.showSidebarSyncEntry,
      isFalse,
      reason: 'the switch is wired to the preference the strip reads',
    );
    expect(
      find.text(l10n.lanSyncSidebarEntryToggle),
      findsOneWidget,
      reason: 'turning it off must not remove the row that turns it back on',
    );
  });
}
