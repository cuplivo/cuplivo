import 'dart:io';

import 'package:Cuplivo/core/services/storage/private_file_modes.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/private_modes.dart';

/// The one chokepoint that keeps a sync secret out of every other local
/// account's reach: 0700 directories, 0600 files, POSIX only, verified after
/// the write.
///
/// The secrets it protects are a tailcat private key + pre-shared key, the
/// per-peer bearer secret that authenticates every `/sync/*` request, and the
/// device identity. The defect it closes is not an absent check — no check
/// existed — but `dart:io`'s default mode, which is 0644 for a file and 0755
/// for a directory (0664/0775 under umask 002).
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_private_modes_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  String path(String name) => '${root.path}${Platform.pathSeparator}$name';

  group('directories', () {
    test('a created directory is 0700', () async {
      final directory = Directory(path('sync'));

      expect(
        await PrivateFileModes.tryEnsurePrivateDirectory(directory.path),
        isTrue,
        reason: 'the mode held, so the primitive reports success',
      );

      expect(await directory.exists(), isTrue, reason: 'the trigger');
      await expectPrivateMode(directory, PrivateFileModes.directoryMode);
    });

    test('an existing directory at the default mode is repaired', () async {
      // What a build without this primitive left on disk, at the mode a
      // `Directory.create` under the usual umask produces.
      final directory = Directory(path('sync'));
      await directory.create(recursive: true);
      await enforceMode(directory, '0755');

      expect(
        await PrivateFileModes.tryEnsurePrivateDirectory(directory.path),
        isTrue,
      );

      await expectPrivateMode(directory, PrivateFileModes.directoryMode);
    });

    test('a missing directory is not a directory to restrict', () async {
      await expectLater(
        PrivateFileModes.restrictDirectory(Directory(path('gone'))),
        throwsA(isA<PathNotFoundException>()),
      );
    });
  });

  group('files', () {
    test('a file is 0600', () async {
      final file = File(path('secret.json'));
      await file.writeAsString('{"secret":"value"}');
      await enforceMode(file, '0644');

      await PrivateFileModes.restrictFile(file);

      expect(await file.readAsString(), '{"secret":"value"}');
      await expectPrivateMode(file, PrivateFileModes.fileMode);
    });

    test('the repair primitive reports what it could not do', () async {
      // A missing path is the one case that answers false on every platform,
      // which is what keeps "no mode bits here" and "nothing to restrict there"
      // distinguishable to the caller.
      expect(
        await PrivateFileModes.tryRestrictFile(File(path('gone'))),
        isFalse,
      );
      expect(
        await PrivateFileModes.tryRestrictDirectory(Directory(path('gone'))),
        isFalse,
      );
      final file = File(path('here'));
      await file.writeAsString('x');
      expect(await PrivateFileModes.tryRestrictFile(file), isTrue);
    });
  });

  group('writeAtomic', () {
    test('leaves the target 0600 and no temporary behind', () async {
      final file = File(path('peer.json'));

      await PrivateFileModes.writeAtomic(file, 'contents'.codeUnits);

      expect(await file.exists(), isTrue, reason: 'the trigger');
      expect(await file.readAsString(), 'contents');
      expect(await File('${file.path}.tmp').exists(), isFalse);
      await expectPrivateMode(file, PrivateFileModes.fileMode);
    });

    test('replaces an existing target and keeps it private', () async {
      final file = File(path('peer.json'));
      await file.writeAsString('old');
      await enforceMode(file, '0644');

      await PrivateFileModes.writeAtomic(file, 'new'.codeUnits);

      expect(await file.readAsString(), 'new');
      await expectPrivateMode(file, PrivateFileModes.fileMode);
    });

    test('makes the temporary 0600 before the rename', () async {
      // The ordering is the invariant, not an implementation detail: a chmod
      // after the rename leaves the final name at 0644 for the width of the two
      // calls, and the whole point of `writeAtomic` is that no path holds the
      // secret at a default mode for even that long.
      final file = File(path('peer.json'));
      final probe = _RenameProbe(file);
      await IOOverrides.runWithIOOverrides(
        () => PrivateFileModes.writeAtomic(file, 'contents'.codeUnits),
        _ProbeOverride(probe),
      );

      expect(probe.renamed, isTrue, reason: 'the write reached its rename');
      if (Platform.isWindows) return; // no mode bits to read; see the group doc
      expect(
        probe.modeAtRename,
        PrivateFileModes.fileMode,
        reason: 'the temporary was renamed before it was made 0600',
      );
    });
  });

  /// The split the sync writers rely on: the mode is defence in depth, the data
  /// is the feature. A volume that will not change a mode — a root-owned tree, a
  /// CIFS mount, an exFAT card — must still get its secret written, and a write
  /// that really fails must still reach its caller.
  ///
  /// The refusal is injected because no POSIX fixture can produce one: `chmod`
  /// succeeds for the file's own owner, and the filesystems that refuse it
  /// cannot be built on a test host.
  group('best effort', () {
    test(
      'a refused mode is swallowed by the write, which still lands',
      () async {
        final file = File(path('peer.json'));

        final restricted = await PrivateFileModes.runWithRefusedModes(() async {
          await PrivateFileModes.writeAtomic(file, 'contents'.codeUnits);
          return PrivateFileModes.tryRestrictFile(file);
        });

        expect(
          restricted,
          isFalse,
          reason: 'the refusal is reported, not thrown out of the write',
        );
        expect(
          await file.readAsString(),
          'contents',
          reason: 'the data landed',
        );
        expect(await File('${file.path}.tmp').exists(), isFalse);
      },
    );

    test('the strict primitive still refuses in the same scope', () async {
      // The other half of the split: the restore path's contract is "the mode
      // holds or the operation failed", and it must not inherit sync's
      // best-effort answer.
      final file = File(path('peer.json'));
      await file.writeAsString('contents');

      await PrivateFileModes.runWithRefusedModes(() async {
        await expectLater(
          PrivateFileModes.restrictFile(file),
          throwsA(isA<FileSystemException>()),
        );
      });
    });

    test('a refused mode does not fail directory creation', () async {
      final directory = Directory(path('sync'));

      final restricted = await PrivateFileModes.runWithRefusedModes(
        () => PrivateFileModes.tryEnsurePrivateDirectory(directory.path),
      );

      expect(restricted, isFalse);
      expect(await directory.exists(), isTrue, reason: 'the directory landed');
    });

    test('a real write failure still reaches the caller', () async {
      // The target is a directory: the bytes are written and the rename cannot
      // land. That is a real I/O failure, not a mode refusal, and the caller is
      // the only place that can decide what it means.
      final target = Directory(path('occupied'));
      await target.create();

      await expectLater(
        PrivateFileModes.writeAtomic(File(target.path), 'contents'.codeUnits),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  test('the mode constants are the modes the assertions mean', () {
    // A comparison that passes for any value would make every assertion above
    // vacuous. The values are the rule, so they are asserted where they live.
    expect(PrivateFileModes.directoryMode, 0x1c0); // 0700
    expect(PrivateFileModes.fileMode, 0x180); // 0600
  });

  test('the mode assertion rejects the mode the defect produced', () async {
    // The guard, proven on the platform that has the property: a file at the
    // default 0644 must fail the 0600 assertion. Without this, a helper that
    // compared nothing (or compared the wrong bits) would make every POSIX
    // assertion in the suite pass.
    if (Platform.isWindows) return;
    final file = File(path('default-mode.json'));
    await file.writeAsString('secret');
    await enforceMode(file, '0644');

    await expectLater(
      expectPrivateMode(file, PrivateFileModes.fileMode),
      throwsA(isA<TestFailure>()),
    );
  });
}

/// A `File` whose rename records the temporary's mode at that instant.
final class _RenameProbe extends Fake implements File {
  _RenameProbe(this._real);

  final File _real;
  int? modeAtRename;
  bool renamed = false;

  @override
  String get path => _real.path;

  @override
  File get absolute => _real.absolute;

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => _real.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  Future<FileStat> stat() => _real.stat();

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<File> rename(String newPath) async {
    modeAtRename = Platform.isWindows
        ? null
        : (await _real.stat()).mode & 0x1ff;
    renamed = true;
    return _real.rename(newPath);
  }
}

final class _ProbeOverride extends IOOverrides {
  _ProbeOverride(this.probe);

  final _RenameProbe probe;

  @override
  File createFile(String path) {
    if (!path.endsWith('.tmp')) return super.createFile(path);
    return probe;
  }
}
