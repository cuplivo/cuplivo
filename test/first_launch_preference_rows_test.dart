import 'dart:io' show Platform;

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/providers/instruction_injection_provider.dart';
import 'package:Cuplivo/core/providers/mcp_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/world_book_provider.dart';

/// The #1152 class guard: **the startup loads materialise no travelling default
/// in the two places this test asserts**.
///
/// Two kinds of default were materialised at load time and both were a defect:
///
/// * a `synced` default (`compression_defaults_v1`, `provider_group_map_v1`,
///   `asr_selected_service_id_v1`, the instruction-injection active-id map) is
///   stamped `now` on a fresh device, so its first sync wins last-write-wins
///   over the configured peer's real value — the reported overwrite;
/// * a `backupOnly` default (`display_enter_to_send_on_mobile_v1`,
///   `display_use_pure_background_v1`, `display_desktop_show_tray_v1`,
///   `display_desktop_minimize_to_tray_on_close_v1`, `global_proxy_bypass_v1`)
///   rides the next archive as though the user had chosen it, so a restore on
///   another platform inherits this platform's default.
///
/// The MCP built-in is the row-level analogue, not a `backupOnly` case:
/// `mcp_servers_v1` is a **synced** kind, so a row written by the load would win
/// last-write-wins over the peer's real server list.
///
/// The rule is "absent → compute it", not "absent → write it"; a migration
/// ("present but malformed/legacy → repair") may still write, and must not fire
/// on a fresh database.
///
/// What is asserted, and what is not:
///
/// * asserted: after these loads `preference_rows` is empty and
///   `mcp_server_rows` holds no built-in row, while the getters serve the
///   platform defaults by value.
/// * not asserted, though the same loads also materialise them: the provider
///   bundle (`provider_rows`: four default configs plus the order-only
///   placeholders — withheld by the written-key ledger and covered by the
///   ledger and inheritance tests) and the instruction-injection seed (one
///   entity row; the kind is not enrolled in the written-key ledger, the
///   deliberately deferred half of this class).
/// * not in scope: `main()` writes two `backupOnly` preference rows after these
///   loads — `app_launch_count_v1` (`incrementAppLaunchCount`) and
///   `current_assistant_id_v1` (`AssistantProvider.ensureDefaults`) — which are
///   launch bookkeeping, not defaults.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;

  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
    database = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() => database.close());

  test('the startup loads materialise no travelling default', () async {
    final preferences = BusinessPreferences(BusinessRepository(database));
    final settings = SettingsProvider(preferences);
    addTearDown(settings.dispose);
    await settings.loaded;
    final instructions = InstructionInjectionProvider(preferences: preferences);
    await instructions.initialize();
    final worldBooks = WorldBookProvider(preferences: preferences);
    await worldBooks.initialize();
    final mcp = McpProvider(preferences: preferences);
    addTearDown(mcp.dispose);
    await mcp.loaded;

    final rows = await database
        .customSelect('SELECT key FROM preference_rows;')
        .get();
    expect(
      [for (final row in rows) row.read<String>('key')]..sort(),
      isEmpty,
      reason:
          'these loads must not write a preference row: a synced default would '
          'beat the configured peer in last-write-wins, and a backupOnly '
          'default would ride the next archive as a user choice. `main()` '
          'writes app_launch_count_v1 and current_assistant_id_v1 after the '
          'loads; those are bookkeeping and not this assertion\'s scope',
    );

    // The MCP built-in is a *row*, not a preference: the same load-time seed
    // lives in `mcp_server_rows`, so the guard has to look there too.
    final mcpRows = await database
        .customSelect('SELECT id FROM mcp_server_rows;')
        .get();
    expect(
      [for (final row in mcpRows) row.read<String>('id')],
      isEmpty,
      reason:
          'the built-in @kelivo/fetch is served from memory; `mcp_servers_v1` '
          'is a synced kind, so a row written by the load would win '
          'last-write-wins over the peer\'s real server list',
    );

    // The defaults themselves are still served, by value.
    final isDesktop =
        Platform.isMacOS || Platform.isWindows || Platform.isLinux;
    expect(settings.compressionDefaults.templateId, 'general');
    expect(settings.compressionDefaults.keepRecentUserTurns, 6);
    expect(settings.compressionDefaults.providerId, isNull);
    expect(settings.compressionDefaults.modelId, isNull);
    expect(settings.enterToSendOnMobile, Platform.isIOS);
    expect(settings.usePureBackground, isDesktop);
    expect(settings.desktopShowTray, isDesktop);
    expect(settings.desktopMinimizeToTrayOnClose, isDesktop);
    expect(
      settings.globalProxyBypass,
      'localhost,127.0.0.1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,::1',
    );
    expect(settings.selectedAsrServiceId, isNull);
    expect(settings.providerGroupingActive, isFalse);
    expect(settings.isGroupCollapsed('ungrouped'), isFalse);
    // The other startup loads keep their in-memory defaults too.
    expect(instructions.activeIds, isEmpty);
    expect(mcp.servers.map((server) => server.id), contains('kelivo_fetch'));
  });
}
