import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_directory_sync.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:archive/archive.dart';

/// The ledger rule the shipped sample declares.
const ledgerRule = PluginMergeRule(
  path: 'data/ledger/**',
  mode: PluginMergeMode.union,
  recordKey: ['at', 'provider', 'model', 'conversation'],
);

Future<void> write(
  Directory root,
  String pluginId,
  String rel,
  String text,
) async {
  final file = File(p.join(root.path, pluginId, rel));
  await file.parent.create(recursive: true);
  await file.writeAsString(text);
}

/// Gives a file a clock the test chose, so "which is newer" is not a race
/// between two writes a millisecond apart.
Future<void> stamp(Directory root, String pluginId, String rel, int ms) => File(
  p.join(root.path, pluginId, rel),
).setLastModified(DateTime.fromMillisecondsSinceEpoch(ms));

String? readSync(Directory root, String pluginId, String rel) {
  final file = File(p.join(root.path, pluginId, rel));
  return file.existsSync() ? file.readAsStringSync() : null;
}

void main() {
  late Directory deviceA;
  late Directory deviceB;

  setUp(() async {
    deviceA = await Directory.systemTemp.createTemp('sync_a');
    deviceB = await Directory.systemTemp.createTemp('sync_b');
  });

  tearDown(() async {
    for (final dir in [deviceA, deviceB]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  test('a plugin plus its data travels whole', () async {
    await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x"}');
    await write(deviceA, 'cpl-x', 'data/words.json', '["a"]');

    final syncA = PluginDirectorySync(deviceA);
    final syncB = PluginDirectorySync(deviceB);
    final zip = await syncA.exportZip('cpl-x');
    await syncB.applyZip('cpl-x', zip.bytes, remoteIsNewer: true);

    expect(readSync(deviceB, 'cpl-x', 'plugin.json'), '{"id":"cpl-x"}');
    expect(readSync(deviceB, 'cpl-x', 'data/words.json'), '["a"]');
  });

  test('two devices writing the same day keep both sets of records', () async {
    const path = 'data/ledger/2026-11-29.json';
    await write(deviceA, 'cpl-x', 'plugin.json', '{}');
    await write(
      deviceA,
      'cpl-x',
      path,
      jsonEncode([
        {'at': 1, 'conversation': 'a', 'input': 10},
        {'at': 2, 'conversation': 'a', 'input': 20},
      ]),
    );
    await write(deviceB, 'cpl-x', 'plugin.json', '{}');
    await write(
      deviceB,
      'cpl-x',
      path,
      jsonEncode([
        {'at': 3, 'conversation': 'b', 'input': 30},
      ]),
    );

    final syncA = PluginDirectorySync(deviceA);
    final syncB = PluginDirectorySync(deviceB);
    final zip = await syncA.exportZip('cpl-x');
    final merged = await syncB.applyZip(
      'cpl-x',
      zip.bytes,
      remoteIsNewer: true,
      rules: const [ledgerRule],
    );

    expect(merged, contains(path));
    final records =
        jsonDecode(readSync(deviceB, 'cpl-x', path)!) as List<Object?>;
    expect(records, hasLength(3));
    expect(records.map((record) => (record! as Map)['at']).toSet(), {1, 2, 3});
  });

  test('an undeclared path is replaced, not merged', () async {
    // "Replaced, not merged" is the claim; which side wins is the file's mtime,
    // so the newer copy is stated rather than assumed from write order.
    await write(deviceA, 'cpl-x', 'data/config.json', '{"theme":"dark"}');
    await write(deviceB, 'cpl-x', 'data/config.json', '{"theme":"light"}');
    await stamp(deviceA, 'cpl-x', 'data/config.json', 2000);
    await stamp(deviceB, 'cpl-x', 'data/config.json', 1000);

    final zip = await PluginDirectorySync(deviceA).exportZip('cpl-x');
    await PluginDirectorySync(deviceB).applyZip(
      'cpl-x',
      zip.bytes,
      remoteIsNewer: true,
      rules: const [ledgerRule],
    );

    expect(readSync(deviceB, 'cpl-x', 'data/config.json'), '{"theme":"dark"}');
  });

  test(
    'the enclosing device keeps its newer copy when the peer is older',
    () async {
      await write(deviceA, 'cpl-x', 'data/config.json', '{"v":"old"}');
      await write(deviceB, 'cpl-x', 'data/config.json', '{"v":"new"}');
      await stamp(deviceA, 'cpl-x', 'data/config.json', 1000);
      await stamp(deviceB, 'cpl-x', 'data/config.json', 2000);

      final zip = await PluginDirectorySync(deviceA).exportZip('cpl-x');
      await PluginDirectorySync(
        deviceB,
      ).applyZip('cpl-x', zip.bytes, remoteIsNewer: false);

      expect(readSync(deviceB, 'cpl-x', 'data/config.json'), '{"v":"new"}');
    },
  );

  test('identical trees hash equal; a changed byte changes the hash', () async {
    for (final root in [deviceA, deviceB]) {
      await write(root, 'cpl-x', 'plugin.json', '{"id":"cpl-x"}');
      await write(root, 'cpl-x', 'data/a.json', '{"a":2,"b":1}');
    }
    final a = await PluginDirectorySync(deviceA).exportZip('cpl-x');
    final b = await PluginDirectorySync(deviceB).exportZip('cpl-x');
    expect(a.hash, b.hash);

    await write(deviceB, 'cpl-x', 'data/a.json', '{"a":3}');
    final c = await PluginDirectorySync(deviceB).exportZip('cpl-x');
    expect(c.hash, isNot(a.hash));
  });

  test('scratch never travels and is swept', () async {
    await write(deviceA, 'cpl-x', 'plugin.json', '{}');
    await write(deviceA, 'cpl-x', '.sync-new-leftover/file.txt', 'junk');

    final syncA = PluginDirectorySync(deviceA);
    final zip = await syncA.exportZip('cpl-x');
    expect(zip.bytes, isNotEmpty);

    final target = Directory(p.join(deviceB.path, 'cpl-x'));
    await target.create(recursive: true);
    final junk = File(p.join(deviceB.path, '.sync-new-cpl-x', 'x'));
    await junk.parent.create(recursive: true);
    await junk.writeAsString('junk');

    await PluginDirectorySync(deviceB).sweep();
    expect(await junk.parent.exists(), isFalse);
  });

  test('the hash the engine advertises ignores scratch and cache', () async {
    final device = PluginDirectorySync(deviceA);
    await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x"}');
    await write(deviceA, 'cpl-x', 'main.js', 'ui = 1');
    final clean = await device.hashOf('cpl-x');
    expect(clean, isNotNull);

    // Scratch and the zip cache live inside the root; neither is content, so
    // neither may move the hash the peer compares against.
    await write(deviceA, 'cpl-x', '.sync-incoming/leftover.txt', 'junk');
    await write(deviceA, 'cpl-x', '.sync-cache/cpl-x-abc.zip', 'junk');
    expect(await device.hashOf('cpl-x'), clean);

    // A real edit does move it, and `hashesOf` reports the same value.
    await write(deviceA, 'cpl-x', 'main.js', 'ui = 2');
    final edited = await device.hashOf('cpl-x');
    expect(edited, isNot(clean));
    expect(await device.hashesOf({'cpl-x'}), {'cpl-x': edited!});
    expect(await device.hashOf('never-installed'), isNull);
  });

  test('a cached zip is served only while the folder still matches', () async {
    final device = PluginDirectorySync(deviceA);
    await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x"}');
    final hash = (await device.hashOf('cpl-x'))!;

    final served = await device.zipToCache(pluginId: 'cpl-x', dirHash: hash);
    expect(served, isNotNull);
    expect(served!.existsSync(), isTrue);
    // The same request twice does not rebuild it.
    expect(
      (await device.zipToCache(pluginId: 'cpl-x', dirHash: hash))!.path,
      served.path,
    );

    // The folder moved on: the hash the peer was told about is no longer this
    // folder, so the old zip must not be handed out as if it were.
    await write(deviceA, 'cpl-x', 'main.js', 'ui = 3');
    expect(await device.zipToCache(pluginId: 'cpl-x', dirHash: hash), isNull);
  });

  test('a zip-slip entry is refused', () async {
    // Build the archive the sanitizer exists for: one entry that resolves
    // outside the staging folder.
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('../escape.txt', const [1, 2, 3]))
      ..addFile(ArchiveFile.bytes('C:/escape.txt', const [1, 2, 3]))
      ..addFile(ArchiveFile.bytes('plugin.json', const [123, 125]));
    final bytes = ZipEncoder().encodeBytes(archive);

    await expectLater(
      PluginDirectorySync(
        deviceB,
      ).applyZip('cpl-x', bytes, remoteIsNewer: true),
      throwsA(isA<FormatException>()),
    );
    expect(
      File(p.join(deviceB.parent.path, 'escape.txt')).existsSync(),
      isFalse,
    );
  });

  test(
    'a replaced file is kept beside the plugin, not as a skill body',
    () async {
      // The bug this pins: the plane used to hand the displaced folder to
      // `RecycleService.stageSkillBody`, whose restore writes into the *skills*
      // root — where the next rescan adopted it as a new skill. It is kept
      // beside the plugin instead, and only the files a peer actually replaced:
      // a whole-folder copy per landing is a leak, not a recovery path.
      await write(
        deviceB,
        'cpl-x',
        'plugin.json',
        '{"id":"cpl-x","version":"1"}',
      );
      await stamp(deviceB, 'cpl-x', 'plugin.json', 1000);

      await write(
        deviceA,
        'cpl-x',
        'plugin.json',
        '{"id":"cpl-x","version":"2"}',
      );
      await stamp(deviceA, 'cpl-x', 'plugin.json', 2000);

      final zip = await PluginDirectorySync(deviceA).exportZip('cpl-x');
      await PluginDirectorySync(
        deviceB,
      ).applyZip('cpl-x', zip.bytes, remoteIsNewer: true);

      expect(
        readSync(deviceB, 'cpl-x', 'plugin.json'),
        contains('"version":"2"'),
      );

      final kept = (await Directory(
        p.join(deviceB.path, 'cpl-x', '.superseded'),
      ).list(recursive: true).toList()).whereType<File>();
      expect(kept, hasLength(1));
      expect(await kept.single.readAsString(), contains('"version":"1"'));
      expect(
        await Directory(p.join(deviceB.path, '.trash')).exists(),
        isFalse,
        reason: 'a per-session copy of the whole folder is a leak',
      );
      expect(
        await Directory(p.join(deviceB.path, 'skills')).exists(),
        isFalse,
        reason: 'a plugin folder must never be restored into the skills root',
      );
    },
  );

  test('a peer zip cannot make the stamp manifest expensive', () async {
    // The size discipline sums the *declared* sizes of ordinary entries; the
    // stamp manifest is read before that sum, so it needs its own bound. A zip
    // of zeros expands ~1000x: this one is small on the wire and large in RAM.
    final archive = Archive();
    archive.addFile(
      ArchiveFile.bytes('plugin.json', utf8.encode('{"id":"cpl-x"}')),
    );
    archive.addFile(
      ArchiveFile.bytes(
        PluginDirectorySync.stampsName,
        Uint8List(2 * 1024 * 1024),
      ),
    );
    final bytes = ZipEncoder().encodeBytes(archive);

    expect(
      () => PluginDirectorySync(
        deviceB,
      ).applyZip('cpl-x', bytes, remoteIsNewer: true),
      throwsA(isA<FormatException>()),
    );
  });

  test('the stash only holds files a peer actually replaced', () async {
    await write(deviceB, 'cpl-x', 'plugin.json', '{"id":"cpl-x","v":"local"}');
    await write(deviceB, 'cpl-x', 'data/ledger/2026-11-30.json', '[]');
    await stamp(deviceB, 'cpl-x', 'plugin.json', 2000);

    // The peer's plugin.json is older, so nothing should be replaced.
    await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x","v":"peer"}');
    await stamp(deviceA, 'cpl-x', 'plugin.json', 1000);
    final older = await PluginDirectorySync(deviceA).exportZip('cpl-x');
    await PluginDirectorySync(
      deviceB,
    ).applyZip('cpl-x', older.bytes, remoteIsNewer: true);

    expect(readSync(deviceB, 'cpl-x', 'plugin.json'), contains('"local"'));
    final stash = Directory(p.join(deviceB.path, 'cpl-x', '.superseded'));
    expect(
      await stash.exists(),
      isFalse,
      reason: 'a landing that replaces nothing must not copy anything',
    );

    // Now the peer is newer: exactly the replaced file is kept, not `data/`.
    await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x","v":"newer"}');
    await stamp(deviceA, 'cpl-x', 'plugin.json', 3000);
    final newer = await PluginDirectorySync(deviceA).exportZip('cpl-x');
    await PluginDirectorySync(
      deviceB,
    ).applyZip('cpl-x', newer.bytes, remoteIsNewer: true);

    expect(readSync(deviceB, 'cpl-x', 'plugin.json'), contains('"newer"'));
    final kept = (await stash.list(recursive: true).toList())
        .whereType<File>()
        .map((f) => p.relative(f.path, from: stash.path))
        .toList();
    expect(kept, hasLength(1));
    expect(kept.single, endsWith('plugin.json'));
  });

  test('the stash keeps a bounded number of runs', () async {
    await write(deviceB, 'cpl-x', 'plugin.json', '{"id":"cpl-x","v":"0"}');
    await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x"}');
    for (var i = 1; i <= PluginDirectorySync.maxSupersededRuns + 4; i++) {
      await stamp(deviceB, 'cpl-x', 'plugin.json', 1000 * i);
      await write(deviceA, 'cpl-x', 'plugin.json', '{"id":"cpl-x","v":"$i"}');
      await stamp(deviceA, 'cpl-x', 'plugin.json', 1000 * i + 500);
      final zip = await PluginDirectorySync(deviceA).exportZip('cpl-x');
      await PluginDirectorySync(
        deviceB,
      ).applyZip('cpl-x', zip.bytes, remoteIsNewer: true);
    }
    final stash = Directory(p.join(deviceB.path, 'cpl-x', '.superseded'));
    final runs = (await stash.list(followLinks: false).toList())
        .whereType<Directory>()
        .toList();
    expect(
      runs.length,
      lessThanOrEqualTo(PluginDirectorySync.maxSupersededRuns),
    );
  });
}
