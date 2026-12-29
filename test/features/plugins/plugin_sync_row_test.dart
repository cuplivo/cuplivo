import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The row a plugin publishes is the agreement a peer's checkpoint holds.
///
/// `PluginProvider` used to rewrite every enabled plugin's row on every
/// `refresh()`, with `installedAt`/`updatedAt` both set to `DateTime.now()`. The
/// manifest digest is computed from that payload, so the digest of a plugin
/// nobody touched moved on every launch: every session planned a send, the
/// peer's copy always looked like an edit, and "edit beats delete" fired on a
/// row nobody edited. This pins the fixed rule — a row is written when the
/// record changed, and the record's own install stamp survives it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory plugins;
  late Map<String, Map<String, Object?>> rows;
  late List<Map<String, Object?>> writes;
  late PluginProvider provider;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_sync_row_');
    plugins = Directory(p.join(root.path, 'plugins'));
    await plugins.create(recursive: true);
    rows = <String, Map<String, Object?>>{};
    writes = <Map<String, Object?>>[];
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
      writeSyncRow: (id, row) async {
        if (row == null) {
          rows.remove(id);
          return;
        }
        writes.add(Map<String, Object?>.of(row));
        rows[id] = row;
      },
      // Production reads the stored row back through the extension-entity
      // store; here the sink's own map is that store.
      readSyncRow: (id) async => rows[id],
    );
  });

  tearDown(() async {
    provider.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> writeSource({String body = 'return {}'}) async {
    final dir = Directory(p.join(root.path, 'source'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-sync',
        'name': 'Sync',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': <String>[],
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString(body);
  }

  test(
    'a refresh that finds the same plugin does not rewrite its row',
    () async {
      await writeSource();
      await provider.installFromDirectory(
        Directory(p.join(root.path, 'source')),
        source: 'folder',
      );

      expect(writes, hasLength(1), reason: 'the install is the one write');
      final published = Map<String, Object?>.of(rows['cpl-sync']!);

      // Two refreshes is a launch plus whatever asked again: the state that used
      // to move both stamps and the digest with them.
      await provider.refresh();
      await provider.refresh();

      expect(
        writes,
        hasLength(1),
        reason:
            'an unchanged record must not be republished: its digest is the '
            'agreement the peer holds',
      );
      expect(rows['cpl-sync']!['installedAt'], published['installedAt']);
      expect(
        rows['cpl-sync']!['updatedAt'],
        published['updatedAt'],
        reason: 'a row that re-stamps itself never settles a checkpoint',
      );
    },
  );

  test(
    'a folder write publishes nothing: the files ride the file plane',
    () async {
      await writeSource();
      await provider.installFromDirectory(
        Directory(p.join(root.path, 'source')),
        source: 'folder',
      );
      writes.clear();

      // What a tool write, the plugin's own ledger append, or a peer's folder
      // does to the plugin. None of it is a row change: a plugin's files are a
      // file root kind of their own (protocol 16), so the row carries nothing
      // about the folder — no `dirHash`, no digest composed with one.
      await File(
        p.join(plugins.path, 'cpl-sync', 'main.js'),
      ).writeAsString('return {} // changed');
      await provider.refresh();

      expect(
        writes,
        isEmpty,
        reason:
            'a folder write is not a record change: the row must not re-stamp '
            'itself for it, or it never agrees with the peer again',
      );
      expect(
        rows['cpl-sync']!.containsKey('dirHash'),
        isFalse,
        reason: 'the row describes the plugin, never the folder behind it',
      );
    },
  );
}
