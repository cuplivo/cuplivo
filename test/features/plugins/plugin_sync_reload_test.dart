import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A plugin folder that arrives over the wire is code no page here loaded: the
/// runtime keeps the document it was given.
///
/// The sync engine used to count the folders a session installed
/// (`_BlobPullOutcome.landedPluginIds`) and never consume the count, and
/// `_wireSyncReloaders` listed skills and workspaces but not plugins — so a
/// peer's replacement folder sat on disk while the app kept serving the old
/// document until the next launch (the second half of "同步后 WebView 不会自动刷新").
/// This pins both halves: the session names the folders it installed, and the
/// provider drops exactly those pages.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory plugins;
  late List<String> stopped;
  late PluginProvider provider;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_sync_reload_');
    plugins = Directory(p.join(root.path, 'plugins'));
    await plugins.create(recursive: true);
    stopped = <String>[];
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
      onRuntimeStopped: stopped.add,
    );
  });

  tearDown(() async {
    provider.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> install() async {
    final dir = Directory(p.join(root.path, 'source'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-live',
        'name': 'Live',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>[],
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString('return {}');
    await provider.installFromDirectory(dir, source: 'folder');
    // The install stops the page it replaced; that is not this rule.
    stopped.clear();
  }

  test(
    'a folder that arrived over the wire drops the page running it',
    () async {
      await install();

      // A folder this device's own tools wrote is the "已改过 — 重新加载" case:
      // the list re-reads, and the running page is the user's call.
      await File(
        p.join(plugins.path, 'cpl-live', 'main.js'),
      ).writeAsString('return {} // written here');
      await provider.reloadAfterExternalChange();
      expect(
        stopped,
        isEmpty,
        reason: 'a local edit is not a page to drop behind the user',
      );
      expect(provider.installed.map((summary) => summary.id), ['cpl-live']);

      // A folder a session installed is not: nothing here chose it, and the
      // runtime is still holding the document it loaded.
      await provider.reloadAfterExternalChange({'cpl-live'});
      expect(stopped, ['cpl-live']);
      expect(
        provider.installed.map((summary) => summary.id),
        ['cpl-live'],
        reason: 'the plugin is still installed — the page was dropped, not it',
      );
    },
  );

  test('the folders a session landed are wired to the plugin provider', () {
    // `_wireSyncReloaders` is wired in `main.dart`, where a widget test cannot
    // reach it, and a provider that caches a list is exactly the kind that fails
    // silently when the registration is forgotten: the folder arrives and the
    // app keeps showing the code it loaded at start. This is the source-level
    // half of the test above.
    final source = File('lib/main.dart').readAsStringSync();
    const signature = 'void _wireSyncReloaders(BuildContext ctx) {';
    final start = source.indexOf(signature);
    expect(start, isNonNegative, reason: '_wireSyncReloaders is gone');
    final body = source.substring(
      start,
      source.indexOf('\nvoid ', start + signature.length),
    );
    expect(
      body,
      contains('ctx.read<PluginProvider>().reloadAfterExternalChange(folders)'),
      reason: 'a landed plugin folder would never reach the running page',
    );
  });
}
