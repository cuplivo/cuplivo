import 'package:Cuplivo/core/models/sidebar_layout.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/business_test_harness.dart';

void main() {
  test(
    'the default and all four presets round-trip by visible block order',
    () {
      expect(
        SidebarLayout.fromPreferences(null, null).preset,
        SidebarPreset.current,
      );
      for (final preset in SidebarPreset.values) {
        final layout = preset.layout;
        final restored = SidebarLayout.fromPreferences(
          layout.style.name,
          layout.order.map((block) => block.id).toList(),
        );
        expect(restored.preset, preset);
      }
      final icons = SidebarLayout.fromPreferences('icons', [
        'entries',
        'search',
        'assistant',
        'convs',
        'user',
      ]);
      expect(icons.preset, SidebarPreset.current);
      expect(icons.visibleOrder, isNot(contains(SidebarBlock.entries)));
    },
  );

  test('fixed blocks move across the non-draggable conversation list', () {
    final layout = SidebarPreset.navigation.layout;
    final moved = layout.moveBlock(SidebarBlock.assistant, 3);
    expect(moved.preset, SidebarPreset.assistantAtBottom);
    expect(moved.isBelowConversations(SidebarBlock.assistant), isTrue);
    expect(moved.moveBlock(SidebarBlock.conversations, 0), same(moved));
    expect(moved.moveBlock(SidebarBlock.user, 0).preset, isNull);
  });

  test('entry order and all three visibility states are restored', () {
    const entries = {
      SidebarEntry.storage: SidebarVisibility.more,
      SidebarEntry.media: SidebarVisibility.show,
      SidebarEntry.history: SidebarVisibility.hidden,
      SidebarEntry.translate: SidebarVisibility.show,
      SidebarEntry.search: SidebarVisibility.more,
      SidebarEntry.markdownImage: SidebarVisibility.show,
    };
    final restored = decodeSidebarEntries(
      encodeSidebarEntries(entries),
      defaultDesktopSidebarEntries,
    );
    expect(restored.keys, orderedEquals(entries.keys));
    expect(sidebarEntriesWithVisibility(restored, SidebarVisibility.more), [
      SidebarEntry.storage,
      SidebarEntry.search,
    ]);
    expect(sidebarEntriesWithVisibility(restored, SidebarVisibility.hidden), [
      SidebarEntry.history,
    ]);
    expect(sidebarEntriesWithVisibility(restored, SidebarVisibility.show), [
      SidebarEntry.media,
      SidebarEntry.translate,
      SidebarEntry.markdownImage,
    ]);
  });

  test('a desktop profile from before an entry existed gains it in place', () {
    // A profile written when the rail had five entries, one of them moved and
    // one hidden. The entry that arrived later must land at its default
    // position — before `storage` — and the user's own two choices must survive
    // the insertion.
    final stored = encodeSidebarEntries(const {
      SidebarEntry.search: SidebarVisibility.show,
      SidebarEntry.media: SidebarVisibility.more,
      SidebarEntry.translate: SidebarVisibility.show,
      SidebarEntry.storage: SidebarVisibility.show,
      SidebarEntry.history: SidebarVisibility.hidden,
    });
    final restored = decodeSidebarEntries(stored, defaultDesktopSidebarEntries);
    expect(
      restored.keys,
      orderedEquals(const [
        SidebarEntry.search,
        SidebarEntry.media,
        SidebarEntry.translate,
        SidebarEntry.markdownImage,
        SidebarEntry.storage,
        SidebarEntry.history,
      ]),
    );
    expect(restored[SidebarEntry.markdownImage], SidebarVisibility.show);
    expect(restored[SidebarEntry.media], SidebarVisibility.more);
    expect(restored[SidebarEntry.history], SidebarVisibility.hidden);
  });

  test('a mobile profile gains the same entry at the end of its own list', () {
    // The phone's list is shorter and has no `storage`, so the new entry has no
    // default sibling after it to sit before: it is appended.
    final stored = encodeSidebarEntries(const {
      SidebarEntry.media: SidebarVisibility.show,
      SidebarEntry.history: SidebarVisibility.show,
      SidebarEntry.translate: SidebarVisibility.more,
    });
    final restored = decodeSidebarEntries(stored, defaultMobileSidebarEntries);
    expect(
      restored.keys,
      orderedEquals(const [
        SidebarEntry.media,
        SidebarEntry.history,
        SidebarEntry.translate,
        SidebarEntry.markdownImage,
      ]),
    );
    expect(restored[SidebarEntry.markdownImage], SidebarVisibility.show);
    expect(restored[SidebarEntry.translate], SidebarVisibility.more);
  });

  test('an entry the platform defaults do not carry is dropped', () {
    // The defaults table is the gate, which is how a retired entry leaves a
    // stored profile: it is in the payload, not in the table, and the decoder
    // would otherwise have no value to give it.
    final restored = decodeSidebarEntries(
      encodeSidebarEntries(const {
        SidebarEntry.storage: SidebarVisibility.show,
        SidebarEntry.media: SidebarVisibility.hidden,
      }),
      const {
        SidebarEntry.media: SidebarVisibility.show,
        SidebarEntry.translate: SidebarVisibility.show,
      },
    );
    expect(
      restored.keys,
      orderedEquals(const [SidebarEntry.media, SidebarEntry.translate]),
    );
    expect(restored[SidebarEntry.media], SidebarVisibility.hidden);
    expect(restored[SidebarEntry.translate], SidebarVisibility.show);
  });

  test('a payload that cannot be read becomes the whole default list', () {
    for (final broken in ['{not json', '[]', '[1, 2]', '{"a": 1}']) {
      final restored = decodeSidebarEntries(
        broken,
        defaultDesktopSidebarEntries,
      );
      expect(
        restored.keys,
        orderedEquals(defaultDesktopSidebarEntries.keys),
        reason: broken,
      );
      expect(
        restored,
        equals(
          Map<SidebarEntry, SidebarVisibility>.of(defaultDesktopSidebarEntries),
        ),
        reason: broken,
      );
    }
  });

  test('the two default tables decide what each platform offers', () {
    // The table's order is the rail's order, not the enum's declaration order:
    // `history` sits last and `markdownImage` before `storage`. Every entry is
    // on the desktop rail; the phone's shorter list is a decision, not an
    // accident — its entry handler has no route for `search` or `storage`.
    expect(
      defaultDesktopSidebarEntries.keys,
      orderedEquals(const [
        SidebarEntry.search,
        SidebarEntry.media,
        SidebarEntry.translate,
        SidebarEntry.markdownImage,
        SidebarEntry.storage,
        SidebarEntry.history,
      ]),
    );
    expect(
      defaultDesktopSidebarEntries.keys.toSet(),
      equals(SidebarEntry.values.toSet()),
    );
    expect(
      defaultMobileSidebarEntries.keys,
      orderedEquals(const [
        SidebarEntry.media,
        SidebarEntry.history,
        SidebarEntry.translate,
        SidebarEntry.markdownImage,
      ]),
    );
  });

  test('preset changes retain visibility and preferences reload', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    expect(settings.mobileSidebarLayout.preset, SidebarPreset.current);
    expect(settings.hideSidebarSingleAssistant, isFalse);
    expect(settings.showSidebarCustomizeInMore, isTrue);

    const entries = {
      SidebarEntry.translate: SidebarVisibility.more,
      SidebarEntry.media: SidebarVisibility.show,
      SidebarEntry.history: SidebarVisibility.hidden,
      SidebarEntry.markdownImage: SidebarVisibility.show,
    };
    await settings.setMobileSidebarEntries(entries);
    await settings.setMobileSidebarLayout(SidebarPreset.allAtTop.layout);
    await settings.setHideSidebarSingleAssistant(true);
    await settings.setShowSidebarCustomizeInMore(false);
    settings.dispose();

    final reopened = SettingsProvider(harness.preferences);
    addTearDown(reopened.dispose);
    await reopened.loaded;
    expect(reopened.mobileSidebarLayout.preset, SidebarPreset.allAtTop);
    expect(reopened.mobileSidebarEntries, entries);
    expect(reopened.mobileSidebarEntries.keys, orderedEquals(entries.keys));
    expect(reopened.hideSidebarSingleAssistant, isTrue);
    expect(reopened.showSidebarCustomizeInMore, isFalse);
  });
}
