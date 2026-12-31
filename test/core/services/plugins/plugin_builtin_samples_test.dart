import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The bundled samples are the only plugins a user can try without writing one,
/// and they are what the docs point at. Their manifests, entry files and pages
/// are checked here so a sample cannot rot into an install that fails.
void main() {
  final root = Directory('assets/plugins/builtin');
  late Map<String, List<String>> index;

  setUpAll(() {
    index = <String, List<String>>{};
    final decoded =
        jsonDecode(File(p.join(root.path, 'index.json')).readAsStringSync())
            as Map;
    for (final entry in (decoded['plugins'] as List)) {
      final map = entry as Map;
      index[map['id'] as String] = <String>[
        for (final file in (map['files'] as List)) file as String,
      ];
    }
  });

  for (final id in <String>[
    'cpl-abyss',
    'cpl-hello',
    'cpl-mini-phone',
    'cpl-new-words',
    'cpl-othello',
    'cpl-token-ratio',
  ]) {
    group(id, () {
      late PluginManifest manifest;

      setUpAll(() {
        final raw = jsonDecode(
          File(p.join(root.path, id, 'plugin.json')).readAsStringSync(),
        );
        manifest = PluginManifest.fromJson(
          (raw as Map).cast<String, Object?>(),
        );
      });

      test('is listed in the bundled index with every file it ships', () {
        expect(index.containsKey(id), isTrue);
        final files = index[id]!;
        expect(files, contains('plugin.json'));
        expect(files, contains(manifest.entry));
        for (final file in files) {
          expect(
            File(p.join(root.path, id, file)).existsSync(),
            isTrue,
            reason: '$file is listed but missing',
          );
        }
      });

      test('is a js plugin whose entry ends in .js', () {
        expect(manifest.id, id);
        expect(manifest.entry.endsWith('.js'), isTrue);
        expect(
          File(p.join(root.path, id, manifest.entry)).existsSync(),
          isTrue,
        );
      });

      test('contributes something: slots, a page, or a theme', () {
        // Three honest shapes: slots on the host's surfaces, a page of its own
        // (panel or workspace), or a theme. A sample with none of them would
        // install and do nothing.
        final contributes =
            manifest.slots.isNotEmpty ||
            manifest.ui.isNotEmpty ||
            manifest.has(PluginCapabilities.theme);
        expect(contributes, isTrue);
        for (final slot in manifest.slots) {
          expect(slot.slot, isNotEmpty);
        }
      });

      test('its page, if it has one, is a document the host can load', () {
        final page = File(p.join(root.path, id, 'ui', 'index.html'));
        if (!page.existsSync()) {
          // No page: the runtime builds a shell and the panel is absent. That is
          // a complete plugin, not an unfinished one.
          expect(manifest.ui, isEmpty);
          return;
        }
        expect(manifest.ui, isNotEmpty);
        final html = page.readAsStringSync();
        expect(html.toLowerCase(), contains('<html'));
        // The page may not inline the entry twice: the host injects it when the
        // page does not, and two copies would evaluate the plugin twice.
        expect(
          RegExp(RegExp.escape(manifest.entry)).allMatches(html).length,
          lessThanOrEqualTo(1),
        );
      });
    });
  }

  test(
    'the Othello page reads its score and line from context, not constants',
    () {
      final page = File(
        p.join(root.path, 'cpl-othello', 'ui', 'index.html'),
      ).readAsStringSync();
      expect(page, contains('cuplivo.context()'));
      // The bridge unwraps a host call's `result` and throws on a refusal, so
      // there is no `{ok:…}` envelope to read from `cuplivo.reply`. A page that
      // checked one reported every answered move as a failure while the host had
      // already accepted it (round A11g's third device run); the real proof is
      // `tool/plugins/othello_page_test.mjs`, this is the cheap tripwire.
      expect(page, isNot(contains('answer.ok')));
      // The mock's 34/30 and line are tool-result data, not page literals.
      expect(page, isNot(contains('"black":34')));
      expect(page, isNot(contains('"white":30')));
      expect(page, isNot(contains('这步我压住了你的右翼')));
    },
  );

  test('the token-ratio page asks the host instead of being fed globals', () {
    // The Lua-era panel was handed `__CUPLIVO_LEDGER__` in the HTML. Under the
    // web runtime the page reads through the bridge, which is the whole point of
    // the pivot — a page that still expects injected globals would show zeroes.
    final page = File(
      p.join(root.path, 'cpl-token-ratio', 'ui', 'index.html'),
    ).readAsStringSync();
    expect(page, contains('cuplivo.store'));
    expect(page, isNot(contains('__CUPLIVO_LEDGER__')));
    // The panel is loaded once and lives for the session, so the host has to
    // tell it when it becomes visible — otherwise a panel opened after a reply
    // keeps showing the numbers from the moment it first loaded (zero).
    expect(page, contains('cuplivo:panel-open'));
  });

  test('the footer samples target the sidebar footer', () {
    for (final entry in <String, String>{
      'cpl-hello': '0.1.2',
      'cpl-token-ratio': '0.2.9',
    }.entries) {
      final manifest = PluginManifest.fromJson(
        (jsonDecode(
                  File(
                    p.join(root.path, entry.key, 'plugin.json'),
                  ).readAsStringSync(),
                )
                as Map)
            .cast<String, Object?>(),
      );
      expect(manifest.version, entry.value);
      expect(manifest.slots.single.slot, 'sidebar.footer');
      expect(manifest.slots.single.scope, PluginSlotScope.global);
    }
  });

  test(
    'every sample composes a document that loads its entry exactly once',
    () async {
      for (final id in index.keys) {
        final manifest = PluginManifest.fromJson(
          (jsonDecode(
                    File(
                      p.join(root.path, id, 'plugin.json'),
                    ).readAsStringSync(),
                  )
                  as Map)
              .cast<String, Object?>(),
        );
        final html = await PluginWebClient.documentFor(
          id,
          manifest: manifest,
          readFile: (relative) async {
            final file = File(p.join(root.path, id, relative));
            return await file.exists() ? file.readAsString() : null;
          },
        );
        final entrySource = File(
          p.join(root.path, id, manifest.entry),
        ).readAsStringSync();
        expect(
          entrySource.allMatches(html).length,
          1,
          reason: '$id must run its entry exactly once',
        );
        expect(
          html.contains('src="${manifest.entry}"'),
          isFalse,
          reason: '$id must inline its entry, not fetch it',
        );
      }
    },
  );

  /// Two lists decide whether a sample's files reach a user's disk, and both
  /// are hand-maintained: `pubspec.yaml` (Flutter lists asset *directories*, it
  /// does not recurse, so a new `ui/` ships nothing without its own line) and
  /// `builtin/index.json` (the asset bundle cannot be enumerated, so install
  /// copies exactly the files named there). A page missing from either is a
  /// manifest pointing at a file that is not there — the failure is silent on
  /// the first run and looks like a broken plugin.
  test('every sample file ships and every sample folder is declared', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final declared = <String>{
      for (final line in pubspec.split('\n'))
        if (line.trimLeft().startsWith('- '))
          line.trimLeft().substring(2).trim().replaceAll(RegExp('["\']'), ''),
    };

    final missingAssets = <String>[];
    final missingFiles = <String>[];
    for (final id in index.keys) {
      final folder = Directory(p.join(root.path, id));
      for (final entity in folder.listSync(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = p.posix.joinAll(
          p.split(p.relative(entity.path, from: folder.path)),
        );
        if (!index[id]!.contains(relative)) missingFiles.add('$id/$relative');
      }
      for (final child in folder.listSync().whereType<Directory>()) {
        final asset = 'assets/plugins/builtin/$id/${p.basename(child.path)}/';
        if (!declared.contains(asset)) missingAssets.add(asset);
      }
    }

    expect(
      missingAssets,
      isEmpty,
      reason:
          'add these to pubspec.yaml under assets: — Flutter does not '
          'recurse into a directory',
    );
    expect(
      missingFiles,
      isEmpty,
      reason:
          'add these to builtin/index.json — install copies only the files '
          'named there',
    );
  });
}
