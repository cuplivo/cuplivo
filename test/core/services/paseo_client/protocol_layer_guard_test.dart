import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Guard tests for the PASEO protocol layer (plan §9): the layer is pure
/// Dart, and every `isDeepSeekHarness` call site in production code is
/// classified (P2) so a `codingAgentHost` never inherits harness behavior
/// by accident.
void main() {
  final root = Directory.current;

  List<File> dartFilesUnder(String relative) {
    final dir = Directory('${root.path}/$relative');
    if (!dir.existsSync()) return const <File>[];
    return dir
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .toList();
  }

  test('the protocol layer imports no Flutter', () {
    final files = dartFilesUnder('lib/core/services/paseo_client');
    expect(files, isNotEmpty);

    final offenders = <String>[];
    for (final file in files) {
      final source = file.readAsStringSync();
      if (source.contains('package:flutter/') ||
          source.contains("import 'dart:ui'")) {
        offenders.add(file.path);
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'paseo_client must stay pure Dart (plan §9 guard)',
    );
  });

  test('every isDeepSeekHarness call site in lib/ is classified', () {
    // P2 classified every site (docs/design/cupaseo/p2-callsite-table.md):
    // chat-ownership guards unify on isRemoteAgentHost; harness probe,
    // avatar and credential flows stay harness-only; entry routing is
    // kind-dispatched. Any new literal site must land in that table first,
    // so this guard enumerates them and fails on additions.
    final allowed = <String>{
      // Definition: isDeepSeekHarness + the isRemoteAgentHost union.
      'lib/core/models/assistant.dart',
      // Harness-only home (B): the harness connection provider.
      'lib/core/providers/harness_connection_provider.dart',
      // Harness-only home (B): the launch auto-open target reads
      // isDeepSeekHarness + hasHarnessConnection (master's addition).
      'lib/core/providers/assistant_provider.dart',
      // Kind-dispatched routing (C): harness branches beside the
      // coding-agent branches / dual-sourced dots, plus the avatar
      // override that stays harness-only by design (D6 letter avatars
      // for coding hosts).
      'lib/desktop/setting/assistants_pane.dart',
      'lib/features/assistant/pages/assistant_settings_page.dart',
      'lib/features/home/widgets/assistant_avatar.dart',
      'lib/features/home/widgets/assistant_entry_actions.dart',
    };

    final found = <String>{};
    for (final file in dartFilesUnder('lib')) {
      final relative = file.path.substring(root.path.length + 1);
      if (file.readAsStringSync().contains('isDeepSeekHarness')) {
        found.add(relative);
      }
    }

    final unclassified = found.difference(allowed);
    expect(
      unclassified,
      isEmpty,
      reason:
          'New isDeepSeekHarness call site(s): $unclassified. Classify them '
          'in docs/design/cupaseo/p2-callsite-table.md first (unify on '
          'isRemoteAgentHost, keep harness-only, or kind-dispatch).',
    );
  });
}
