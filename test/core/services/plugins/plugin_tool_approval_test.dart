import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/services/plugins/plugin_tool_approval.dart';

import '../../../support/business_test_harness.dart';

/// Approval for plugin tools follows MCP: it belongs to the tool, it is off
/// until the user turns it on, and the question is asked once.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a tool asks only after its own switch is on', () async {
    final harness = await createBusinessTestHarness();
    final approval = PluginToolApproval(harness.preferences);

    expect(approval.needsApproval('cpl-othello', 'board'), isFalse);
    await approval.setNeedsApproval('cpl-othello', 'board', true);
    expect(approval.needsApproval('cpl-othello', 'board'), isTrue);
    // The switch is per tool and per plugin, not per plugin alone.
    expect(approval.needsApproval('cpl-othello', 'status'), isFalse);
    expect(approval.needsApproval('cpl-abyss', 'board'), isFalse);

    await approval.setNeedsApproval('cpl-othello', 'board', false);
    expect(approval.needsApproval('cpl-othello', 'board'), isFalse);
    // Off is the absence of an entry, not a stored `false`: the key is gone
    // once nothing asks.
    expect(
      harness.preferences.getString(PluginToolApproval.preferenceKey),
      isNull,
    );
  });

  test(
    'the question is asked once, and twice only when the switch moves',
    () async {
      final harness = await createBusinessTestHarness();
      final approval = PluginToolApproval(harness.preferences);

      Future<List<bool>> ask({bool turnOnMidway = false}) async {
        final asked = <bool>[];
        await approval.authorizeOnce(
          pluginId: 'cpl-othello',
          toolName: 'board',
          arguments: const <String, dynamic>{'move': 'd3'},
          authorize: ({required bool needed, required arguments}) async {
            asked.add(needed);
            if (turnOnMidway && !needed) {
              // The user turns the switch on while the first answer is pending.
              await approval.setNeedsApproval('cpl-othello', 'board', true);
            }
          },
        );
        return asked;
      }

      // Default off: the permission layer is told no card is needed, once.
      expect(await ask(), <bool>[false]);

      await approval.setNeedsApproval('cpl-othello', 'board', true);
      // On: one card — a full-access conversation would answer it itself inside
      // `authorize`, which is why this is one call and not two.
      expect(await ask(), <bool>[true]);

      // Turned on between the two reads: the answer must be re-asked.
      await approval.setNeedsApproval('cpl-othello', 'board', false);
      expect(await ask(turnOnMidway: true), <bool>[false, true]);
    },
  );
}
