import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_drafts.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_service.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';

/// A provider whose only job is to answer the two questions plugin_try asks
/// before it opens the draft: whether plugins can run here, and where drafts
/// live. Without the override `supported` is false on a CI host that has no
/// embedded browser, and every slot would be refused for the wrong reason.
final class _TryProvider extends PluginProvider {
  _TryProvider(this._store)
    : super(directoryLoader: () async => Directory.systemTemp);

  final PluginDrafts _store;

  @override
  bool get supported => true;

  @override
  Future<PluginDrafts> drafts() async => _store;
}

void main() {
  late Directory root;
  late _TryProvider provider;
  late PluginCreatorService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('creator_try_slots_test');
    provider = _TryProvider(PluginDrafts(root: root));
    service = PluginCreatorService(
      provider: provider,
      approvals: null,
      assistantId: 'a1',
      conversationId: 'c1',
      toolCallId: 'call-1',
      locale: 'en',
    );
  });

  tearDown(() async {
    provider.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'the three session slots pass the whitelist; chat.footer does not',
    () async {
      for (final slot in PluginSlotNames.sessionSlots) {
        final answer = await service.handle('plugin_try', <String, dynamic>{
          'draftId': 'd-deadbeef',
          'slot': slot,
        });
        expect(
          answer,
          contains('no such draft'),
          reason: '$slot must reach the draft lookup, not the slot gate',
        );
      }

      // Omitting the slot takes the default, which is a session slot too.
      final byDefault = await service.handle('plugin_try', <String, dynamic>{
        'draftId': 'd-deadbeef',
      });
      expect(byDefault, contains('no such draft'));

      final refused = await service.handle('plugin_try', <String, dynamic>{
        'draftId': 'd-deadbeef',
        'slot': 'chat.footer',
      });
      expect(refused, contains('slot must be sidebar.footer'));
    },
  );
}
