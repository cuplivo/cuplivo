import 'package:Cuplivo/features/home/pages/home_mobile_layout.dart';
import 'package:Cuplivo/features/home/widgets/side_drawer.dart';
import 'package:Cuplivo/features/settings/pages/settings_page.dart';
import 'package:Cuplivo/features/sync/widgets/sync_panel_body.dart';
import 'package:Cuplivo/icons/lucide_adapter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'acceptance_support.dart';

/// Acceptance scenario for the Convenient Sync page after the tailcat
/// takeover: tailcat is the only transport, so the entry opens one panel — no
/// mode switch, no LAN half, no remote half. The panel is the device section,
/// the workspace switches, the pairing entry, the paired-device cards, the key
/// reset and the transport note.
///
/// Deliberately not a pairing walk: the listener needs tailcat's native plugin
/// and a relay, so the scenario asserts what the reviewer is reviewing — the
/// entry and the single panel's sections — rather than a tunnel whose availability
/// would make the run depend on the network.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('convenient sync opens the one tailcat panel', (tester) async {
    await bootSeededApp(tester, binding);

    final home = tester.widget<HomeMobileScaffold>(
      find.byType(HomeMobileScaffold),
    );
    home.drawerController.jumpTo(1.0);
    await pumpFrames(tester);
    expect(find.byType(SideDrawer), findsOneWidget);

    final settingsButton = find.descendant(
      of: find.byType(SideDrawer),
      matching: find.byIcon(Lucide.Settings),
    );
    expect(settingsButton, findsOneWidget);
    await tester.tap(settingsButton);
    await pumpUntil(
      tester,
      () => find.byType(SettingsPage).evaluate().isNotEmpty,
      maxFrames: 100,
    );
    expect(find.byType(SettingsPage), findsOneWidget);

    // The entry itself is part of the change under review. It sits in the Data
    // section, below the first screenful, so the scenario scrolls to it the way
    // a user does instead of assuming a lazy list built it.
    final syncEntry = find.text('Convenient Sync');
    await tester.scrollUntilVisible(
      syncEntry,
      250,
      scrollable: find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(Scrollable),
          )
          .first,
      maxScrolls: 40,
    );
    // Building and being visible are different: the lazy list builds a
    // cache-extent beyond the viewport, and scrolling stops at the first built
    // frame. Bring the row into the viewport before tapping it.
    await tester.ensureVisible(syncEntry);
    await pumpFrames(tester);
    expect(syncEntry, findsOneWidget);
    await tester.tap(syncEntry);
    await pumpUntil(
      tester,
      () => find.byType(SyncPanelBody).evaluate().isNotEmpty,
      maxFrames: 100,
    );
    expect(find.byType(SyncPanelBody), findsOneWidget);

    // The whole surface is one panel: the sections are the page, in the order
    // the user reads them. No LAN/remote segment exists to switch to.
    expect(find.text('This device'), findsOneWidget);
    expect(find.text('Pair a device'), findsOneWidget);
    expect(find.text('Paired devices'), findsOneWidget);
    expect(find.text('Remote key'), findsOneWidget);
    expect(find.text('About remote sync'), findsOneWidget);
    expect(find.text('Show pairing QR'), findsOneWidget);
    expect(find.text('Scan or enter code'), findsOneWidget);
    // The pairing entry now opens the provider-owned tailcat dialogs; the LAN
    // QR page and the mode switch are gone, and a build that reintroduced them
    // would show their titles here.
    expect(find.text('LAN Sync'), findsNothing);
    expect(find.text('Remote Sync (Experimental)'), findsNothing);
    await capture(tester, binding, 'convenient_sync');

    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
