import 'package:Cuplivo/core/services/instruction_injection_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/business_preferences_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('deleting the last instruction stays empty after reopen', () async {
    final fixture = await BusinessPreferencesTestHarness.create();
    addTearDown(fixture.dispose);

    final first = await fixture.open();
    final store = InstructionInjectionStore(first.preferences);
    final initiallySeeded = await store.getAll();
    expect(initiallySeeded, hasLength(1));

    await store.delete(initiallySeeded.single.id);
    expect(await store.getAll(), isEmpty);
    await first.close();

    final reopened = await fixture.open();
    final restored = InstructionInjectionStore(reopened.preferences);
    expect(await restored.getAll(), isEmpty);
  });

  test(
    'clearing instructions and active mappings stays empty after reopen',
    () async {
      final fixture = await BusinessPreferencesTestHarness.create();
      addTearDown(fixture.dispose);

      final first = await fixture.open();
      final store = InstructionInjectionStore(first.preferences);
      final initiallySeeded = await store.getAll();
      await store.setActiveIds(<String>[
        initiallySeeded.single.id,
      ], assistantId: 'assistant-a');

      await store.clear();
      expect(await store.getAll(), isEmpty);
      expect(await store.getActiveIds(assistantId: 'assistant-a'), isEmpty);
      await first.close();

      final reopened = await fixture.open();
      final restored = InstructionInjectionStore(reopened.preferences);
      expect(await restored.getAll(), isEmpty);
      expect(await restored.getActiveIds(assistantId: 'assistant-a'), isEmpty);
    },
  );

  test('learning mode seeds an active default in memory, not a map row', () async {
    // #1152: the active-id map is a synced companion. Writing it from this read
    // stamped it `now` on a device whose item list was empty while the peer's
    // map was real, and the fresh device's uuid won last-write-wins. The seeded
    // item is still active by default — that default is computed.
    final fixture = await BusinessPreferencesTestHarness.create();
    addTearDown(fixture.dispose);

    final session = await fixture.open();
    await session.preferences.setBool('learning_mode_enabled_v1', true);
    final store = InstructionInjectionStore(session.preferences);

    final items = await store.getAll();
    expect(items, hasLength(1));
    expect(await store.getActiveIdsByAssistant(), <String, List<String>>{
      '__global__': <String>[items.single.id],
    });
    expect(
      session.preferences.getString(
        'instruction_injections_active_ids_by_assistant_v1',
      ),
      isNull,
      reason: 'a read must not materialise the synced map',
    );

    // The user's own toggle is what persists it.
    await store.setActiveIds(const <String>[], assistantId: null);
    expect(
      session.preferences.getString(
        'instruction_injections_active_ids_by_assistant_v1',
      ),
      isNotNull,
    );
  });
}
