import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/models/assistant_copy_options.dart';
import 'package:Cuplivo/core/services/assistant_copy_service.dart';
import 'package:Cuplivo/core/services/instruction_injection_store.dart';

import '../../support/business_preferences_test_harness.dart';

/// #1152: the injection active-id map is a read-time default now, so a
/// synchronous reader such as the assistant copy must snapshot the *computed*
/// map — the raw row is absent while the source's effective binding exists.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'copying an assistant snapshots the computed active injections',
    () async {
      final fixture = await BusinessPreferencesTestHarness.create();
      addTearDown(fixture.dispose);
      final session = await fixture.open();
      await session.preferences.setBool('learning_mode_enabled_v1', true);
      final store = InstructionInjectionStore(session.preferences);
      final items = await store.getAll();

      final updates = AssistantCopyService(session.preferences).relatedUpdates(
        sourceId: 'a1',
        targetId: 'a2',
        options: const AssistantCopyOptions(
          instructionInjections: true,
          regexRules: false,
          skills: false,
          mcp: false,
          tools: false,
          workspace: false,
        ),
      );

      final raw = updates['instruction_injections_active_ids_by_assistant_v1'];
      expect(raw, isA<String>());
      final map = jsonDecode(raw! as String) as Map<String, dynamic>;
      expect(map['__global__'], <String>[items.single.id]);
      expect(map['a2'], <String>[
        items.single.id,
      ], reason: "the copy snapshots the source device's effective binding");
      expect(
        session.preferences.getString(
          'instruction_injections_active_ids_by_assistant_v1',
        ),
        isNull,
        reason: 'reading for the copy does not write the synced map',
      );
    },
  );
}
