import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_directory_sync.dart';
import 'package:archive/archive.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// End-to-end convergence: two devices, both directions, one plugin.
///
/// This is the acceptance harness for plugin sync. It drives the real component
/// (zip export, hardened unpack, per-file LWW, record union) and asserts the two
/// trees end identical — which is what "synced" has to mean before any transport
/// is wired underneath.

const ledgerRule = PluginMergeRule(
  path: 'data/ledger/**',
  mode: PluginMergeMode.union,
  recordKey: ['at', 'provider', 'model', 'conversation'],
);

class Device {
  Device(this.root);

  final Directory root;
  late final PluginDirectorySync sync = PluginDirectorySync(root);

  Future<void> write(String rel, String text) async {
    final file = File(p.join(root.path, 'cpl-x', rel));
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
  }

  String? read(String rel) {
    final file = File(p.join(root.path, 'cpl-x', rel));
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  Future<Map<String, String>> tree() async {
    final folder = Directory(p.join(root.path, 'cpl-x'));
    final out = <String, String>{};
    if (!await folder.exists()) return out;
    await for (final entity in folder.list(recursive: true)) {
      if (entity is! File) continue;
      final rel = p.posix.joinAll(
        p.split(p.relative(entity.path, from: folder.path)),
      );
      // The stash a merge leaves behind is not part of the tree two devices
      // are supposed to agree on.
      if (rel.startsWith('.superseded/') || rel.contains('/.superseded/')) {
        continue;
      }
      out[rel] = await entity.readAsString();
    }
    return out;
  }
}

/// A full sync round between two peers: publish from [publisher], apply on
/// [receiver], then publish back. `remoteIsNewer: true` on both legs is what the
/// engine does once it has agreed the sender's copy is the newer one.
Future<void> round(Device publisher, Device receiver) async {
  final out = await publisher.sync.exportZip('cpl-x');
  await receiver.sync.applyZip(
    'cpl-x',
    out.bytes,
    remoteIsNewer: true,
    rules: const [ledgerRule],
  );
  final back = await receiver.sync.exportZip('cpl-x');
  await publisher.sync.applyZip(
    'cpl-x',
    back.bytes,
    remoteIsNewer: true,
    rules: const [ledgerRule],
  );
}

void main() {
  late Device a;
  late Device b;

  setUp(() async {
    a = Device(await Directory.systemTemp.createTemp('conv_a'));
    b = Device(await Directory.systemTemp.createTemp('conv_b'));
  });

  tearDown(() async {
    for (final device in [a, b]) {
      if (await device.root.exists()) await device.root.delete(recursive: true);
    }
  });

  test(
    'two devices both writing the same day converge without losing records',
    () async {
      await a.write('plugin.json', '{"id":"cpl-x","version":"1"}');
      await a.write(
        'data/ledger/2026-11-29.json',
        jsonEncode([
          {'at': 1, 'conversation': 'a', 'input': 10},
        ]),
      );
      await b.write('plugin.json', '{"id":"cpl-x","version":"1"}');
      await b.write(
        'data/ledger/2026-11-29.json',
        jsonEncode([
          {'at': 2, 'conversation': 'b', 'input': 20},
        ]),
      );

      await round(a, b);

      final treeA = await a.tree();
      final treeB = await b.tree();
      expect(treeB.keys.toSet(), treeA.keys.toSet());

      final records =
          jsonDecode(treeA['data/ledger/2026-11-29.json']!) as List<Object?>;
      expect(records, hasLength(2));
      // Both devices hold the same merged file, not each their own.
      expect(
        treeB['data/ledger/2026-11-29.json'],
        treeA['data/ledger/2026-11-29.json'],
      );
    },
  );

  test(
    'a second round changes nothing: convergence is a fixed point',
    () async {
      await a.write('plugin.json', '{"id":"cpl-x"}');
      await a.write('data/words.json', '["alpha"]');
      await b.write('plugin.json', '{"id":"cpl-x"}');

      await round(a, b);
      final firstA = await a.sync.exportZip('cpl-x');
      final firstB = await b.sync.exportZip('cpl-x');

      await round(a, b);
      final secondA = await a.sync.exportZip('cpl-x');
      final secondB = await b.sync.exportZip('cpl-x');

      expect(secondA.hash, firstA.hash);
      expect(secondB.hash, firstB.hash);
      expect(secondA.hash, secondB.hash);
    },
  );

  test('an edit on one device reaches the other', () async {
    await a.write('plugin.json', '{"id":"cpl-x"}');
    await a.write('data/config.json', '{"theme":"dark"}');
    await round(a, b);
    expect(b.read('data/config.json'), '{"theme":"dark"}');

    await b.write('data/config.json', '{"theme":"light"}');
    await round(b, a);
    expect(a.read('data/config.json'), '{"theme":"light"}');
  });

  test(
    'the plugin code travels too, so a device that never installed it gets it',
    () async {
      await a.write('plugin.json', '{"id":"cpl-x","version":"2"}');
      await a.write('main.js', 'function panel_state() end');

      final zip = await a.sync.exportZip('cpl-x');
      await b.sync.applyZip('cpl-x', zip.bytes, remoteIsNewer: true);

      expect(b.read('plugin.json'), contains('"version":"2"'));
      expect(b.read('main.js'), isNotNull);
    },
  );

  test(
    'two devices editing different files keep both edits (per-file LWW)',
    () async {
      // The bug this pins: `applyZip` used to receive one whole-folder verdict,
      // so a device that had edited anything was overwritten file by file by a
      // peer whose folder merely looked newer. Here each side edited a
      // different file; after one round both edits must survive.
      const base = 1795200000000; // fixed: the zip's date field is seconds
      Future<void> writeAt(Device d, String rel, String text, int ms) async {
        await d.write(rel, text);
        await File(
          p.join(d.root.path, 'cpl-x', rel),
        ).setLastModified(DateTime.fromMillisecondsSinceEpoch(ms));
      }

      await writeAt(a, 'plugin.json', '{"id":"cpl-x","version":"1"}', base);
      await writeAt(a, 'main.js', 'a-main', base + 10000);
      await writeAt(a, 'icon.svg', 'a-icon', base);

      await writeAt(b, 'plugin.json', '{"id":"cpl-x","version":"1"}', base);
      await writeAt(b, 'main.js', 'b-main', base);
      await writeAt(b, 'icon.svg', 'b-icon', base + 10000);

      await round(a, b);

      // A's newer file reached B; B's newer file reached A; neither lost.
      expect(a.read('main.js'), 'a-main');
      expect(b.read('main.js'), 'a-main');
      expect(a.read('icon.svg'), 'b-icon');
      expect(b.read('icon.svg'), 'b-icon');

      // What was replaced is still findable, and it never travels.
      final stagedOnB = Directory(p.join(b.root.path, 'cpl-x', '.superseded'));
      expect(await stagedOnB.exists(), isTrue);
      final stagedOnA = Directory(p.join(a.root.path, 'cpl-x', '.superseded'));
      expect(await stagedOnA.exists(), isTrue);

      // The two devices now hold the same travelling content with *different*
      // stashes, so equal hashes here is a real assertion: an export that
      // counted `.superseded/` (or `.install.json`) would disagree. Two exports
      // of one folder would agree whatever the exclusion did — that version of
      // this check could not fail.
      expect(
        await a.sync.hashOf('cpl-x'),
        await b.sync.hashOf('cpl-x'),
        reason: 'the stash and the install record must not travel',
      );

      final zip = await a.sync.exportZip('cpl-x');
      final archive = ZipDecoder().decodeBytes(zip.bytes);
      final names = archive.files.map((f) => f.name).toList();
      expect(
        names.where((n) => n.contains('.superseded/') || n == '.install.json'),
        isEmpty,
        reason: 'neither may appear in the archive',
      );
      expect(names, contains('.sync-stamps.json'));
    },
  );
}
