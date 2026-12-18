import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/storage/private_file_modes.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/private_modes.dart';
import 'sync_test_support.dart';

/// One paired device after the tailcat takeover: `{deviceId, secret, name,
/// platform, address, customName?, lastSyncedAt, lastReport}`.
///
/// The address is required. A record written by the LAN era has none — it
/// described an endpoint set this build cannot dial — so the store treats it as
/// absent rather than as a peer: the pairing must be made again, and a record
/// that cannot be reached must not sit on the panel looking paired.
void main() {
  late Directory root;
  late SyncStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cuplivo_peer_record_');
    store = SyncStore(root);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  final deviceId = testDeviceId(1);
  final address = testTailcatAddress('a');

  Map<String, dynamic> rawRecord({
    Object? id,
    Object? secret = 'peer-secret',
    Object? addressValue,
    String name = 'laptop',
  }) => {
    'deviceId': id ?? deviceId,
    'secret': secret,
    'address': addressValue ?? address,
    'name': name,
    'platform': 'windows',
  };

  group('SyncPeerRecord.tryFromJson', () {
    test('reads a current record', () {
      final record = SyncPeerRecord.tryFromJson({
        ...rawRecord(),
        'customName': '  study laptop  ',
        'lastSyncedAtMs': 1700000000000,
        'lastReport': {'success': true, 'sent': 2, 'received': 3},
      });

      expect(record, isNotNull);
      expect(record!.deviceId, deviceId);
      expect(record.secret, 'peer-secret');
      expect(record.address, address);
      expect(record.name, 'laptop');
      expect(record.customName, 'study laptop');
      expect(record.displayName, 'study laptop');
      expect(record.platform, 'windows');
      expect(
        record.lastSyncedAt,
        DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      expect(record.lastReport?.success, isTrue);
      expect(record.lastReport?.sent, 2);
      expect(record.lastReport?.received, 3);
    });

    test('a record without an address is a LAN pairing, not a peer', () {
      // Exactly what the old build wrote: a certificate, an endpoint set, no
      // tailcat address. It parses to null, so the store skips it and asks the
      // user to pair again rather than reporting unreachable.
      expect(
        SyncPeerRecord.tryFromJson({
          'deviceId': deviceId,
          'secret': 'peer-secret',
          'name': 'laptop',
          'platform': 'windows',
          'certPem': 'pem',
          'keyPem': 'key',
          'endpoints': [
            {'host': '192.168.1.7', 'port': 41000},
          ],
        }),
        isNull,
      );
    });

    test('the stored address must be the exact normalised form', () {
      expect(
        SyncPeerRecord.tryFromJson(rawRecord(addressValue: ' $address ')),
        isNull,
        reason: 'two spellings of one address would be two dials',
      );
      expect(
        SyncPeerRecord.tryFromJson(
          rawRecord(addressValue: address.replaceFirst('t', 'T\n')),
        ),
        isNull,
      );
      // And it has to look like an address at all.
      for (final bad in ['', 'short', '$address/any', 'tcat:$address']) {
        expect(
          SyncPeerRecord.tryFromJson(rawRecord(addressValue: bad)),
          isNull,
          reason: bad,
        );
      }
      expect(SyncPeerRecord.tryFromJson(rawRecord(addressValue: 42)), isNull);
    });

    test('the deviceId must be 64 lowercase hex', () {
      for (final bad in [
        'a' * 63,
        'a' * 65,
        'A' * 64,
        'g' * 64,
        'peer-1',
        '',
        42,
      ]) {
        expect(
          SyncPeerRecord.tryFromJson(rawRecord(id: bad)),
          isNull,
          reason: '$bad',
        );
      }
    });

    test('the secret is required and must not be empty', () {
      for (final bad in [null, '', 42]) {
        expect(
          SyncPeerRecord.tryFromJson(rawRecord(secret: bad)),
          isNull,
          reason: 'the secret is what proves the pairing on every request',
        );
      }
    });

    test('a missing name falls back to the head of the deviceId', () {
      final record = SyncPeerRecord.tryFromJson({
        'deviceId': deviceId,
        'secret': 'peer-secret',
        'address': address,
      });
      expect(record, isNotNull);
      expect(record!.name, deviceId.substring(0, 8));
      expect(record.platform, '');
      expect(record.customName, isNull);
      expect(record.displayName, record.name);
    });

    test('a blank customName is not a name', () {
      for (final blank in ['', '   ']) {
        final record = SyncPeerRecord.tryFromJson({
          ...rawRecord(),
          'customName': blank,
        });
        expect(record!.customName, isNull);
      }
    });
  });

  group('SyncPeerRecord JSON', () {
    test('round-trips through toJson/tryFromJson', () {
      final record =
          testPeerRecord(
              deviceId: deviceId,
              secret: 'peer-secret',
              address: address,
              customName: 'named',
            )
            ..lastSyncedAt = DateTime.fromMillisecondsSinceEpoch(1700000000000)
            ..lastReport = const SyncPeerReport(
              success: false,
              failure: SyncFailureReason.unreachable,
            );

      final json = record.toJson();
      final decoded = SyncPeerRecord.tryFromJson(json);

      expect(decoded, isNotNull);
      expect(decoded!.deviceId, record.deviceId);
      expect(decoded.secret, record.secret);
      expect(decoded.address, record.address);
      expect(decoded.name, record.name);
      expect(decoded.customName, record.customName);
      expect(decoded.platform, record.platform);
      expect(decoded.lastSyncedAt, record.lastSyncedAt);
      expect(decoded.lastReport?.failure, SyncFailureReason.unreachable);
      expect(decoded.toJson(), json);
    });

    test('an empty optional field stays out of the JSON', () {
      final json = testPeerRecord().toJson();
      expect(json.keys.toSet(), {
        'deviceId',
        'secret',
        'address',
        'name',
        'platform',
      });
    });

    test(
      'displayName prefers the user name and hasAddress compares exactly',
      () {
        final record = testPeerRecord(customName: 'named');
        expect(record.displayName, 'named');
        expect(record.hasAddress(record.address), isTrue);
        expect(record.hasAddress(' ${record.address}'), isFalse);
        expect(record.hasAddress('other'), isFalse);
      },
    );
  });

  group('SyncStore peer files', () {
    test('save, read, find and delete work', () async {
      final record = testPeerRecord();
      await store.savePeer(record);

      final read = await store.readPeer(record.deviceId);
      expect(read?.deviceId, record.deviceId);
      expect(read?.secret, record.secret);
      expect((await store.findPeer(record.deviceId))?.address, record.address);
      expect(await store.listPeers(), hasLength(1));

      await store.deletePeer(record.deviceId);
      expect(await store.readPeer(record.deviceId), isNull);
      expect(await store.listPeers(), isEmpty);
    });

    test('a deviceId that is not the id shape cannot name a file', () async {
      // The client validates the pairing answer first; this is the store's
      // own guard, so a future caller cannot turn a remote id into `../`.
      await expectLater(
        store.savePeer(testPeerRecord(deviceId: '../identity')),
        throwsArgumentError,
      );
      expect(
        await File(
          '${root.path}${Platform.pathSeparator}identity.json',
        ).exists(),
        isFalse,
        reason: 'the traversal target must not be written',
      );
      // A lookup is also how the server asks whether a caller is paired: an
      // unknown id answers null, and `../` cannot become a read either.
      expect(await store.readPeer('../identity'), isNull);
      expect(await store.readPeer('nobody-in-the-peer-store'), isNull);
    });

    test(
      'listPeers is empty before this device has a peers directory',
      () async {
        // A store that has never been set up (or whose data directory was
        // cleared): there is nothing to list, and the listing says so through a
        // FileSystemException rather than an empty stream. The store owns that
        // translation — see the next test for why it must not escape.
        expect(await store.listPeers(), isEmpty);
      },
    );

    test(
      'a peers directory that disappeared is not a failed refresh',
      () async {
        // The CI failure this covers: the engine's state callback refreshes the
        // panel's peers while the directory goes away under it (a test's
        // teardown, a user clearing the data directory, a cleanup job). The
        // records read before that are still records; the listing that finds
        // nothing must answer the empty list, not throw — the refresh that
        // called it is fire-and-forget, and a throw there becomes an unhandled
        // async error against whatever test happens to be running.
        final first = testPeerRecord(deviceId: testDeviceId(8), name: 'first');
        final second = testPeerRecord(
          deviceId: testDeviceId(9),
          name: 'second',
        );
        await store.savePeer(first);
        await store.savePeer(second);
        expect(
          (await store.listPeers()).map((peer) => peer.deviceId),
          containsAll([first.deviceId, second.deviceId]),
        );

        await Directory(
          '${root.path}${Platform.pathSeparator}peers',
        ).delete(recursive: true);

        expect(await store.listPeers(), isEmpty);
      },
    );

    test('listPeers skips a legacy record instead of listing it', () async {
      // A LAN-era file on disk plus one current pairing: the panel shows one
      // peer, and the old one needs pairing again.
      final legacyId = testDeviceId(3);
      final peersDir = Directory('${root.path}${Platform.pathSeparator}peers');
      await peersDir.create(recursive: true);
      await File(
        '${peersDir.path}${Platform.pathSeparator}$legacyId.json',
      ).writeAsString(
        jsonEncode({
          'deviceId': legacyId,
          'secret': 'legacy-secret',
          'name': 'old phone',
          'platform': 'android',
          'certPem': 'pem',
        }),
      );
      await store.savePeer(testPeerRecord());

      final peers = await store.listPeers();
      expect(peers, hasLength(1));
      expect(peers.single.deviceId, isNot(legacyId));
      expect(await store.readPeer(legacyId), isNull);
      expect(await store.findPeer(legacyId), isNull);
    });

    test('listPeers orders the panel by display name', () async {
      await store.savePeer(
        testPeerRecord(deviceId: testDeviceId(4), name: 'zebra'),
      );
      await store.savePeer(
        testPeerRecord(
          deviceId: testDeviceId(5),
          name: 'alpha-device',
          customName: 'alpha',
        ),
      );

      expect((await store.listPeers()).map((peer) => peer.displayName), [
        'alpha',
        'zebra',
      ]);
    });

    test('an unreadable peer file reads as absent', () async {
      final peersDir = Directory('${root.path}${Platform.pathSeparator}peers');
      await peersDir.create(recursive: true);
      await File(
        '${peersDir.path}${Platform.pathSeparator}${testDeviceId(6)}.json',
      ).writeAsString('{not json');
      expect(await store.readPeer(testDeviceId(6)), isNull);
      expect(await store.listPeers(), isEmpty);
    });

    test('a peer file with an unnormalised address is not a peer', () async {
      // The store never repairs a spelling it cannot prove: two spellings of
      // one address would mean two dials, so the record is skipped like a
      // legacy one instead of being normalised on read.
      final id = testDeviceId(7);
      final peersDir = Directory('${root.path}${Platform.pathSeparator}peers');
      await peersDir.create(recursive: true);
      await File(
        '${peersDir.path}${Platform.pathSeparator}$id.json',
      ).writeAsString(
        jsonEncode({
          'deviceId': id,
          'secret': 'peer-secret',
          'address': ' ${testTailcatAddress('c')} ',
          'name': 'padded',
          'platform': 'test',
        }),
      );

      expect(await store.readPeer(id), isNull);
      expect(await store.listPeers(), isEmpty);
    });

    test(
      'a peer write whose temporary file vanished is dropped, not thrown',
      () async {
        // The CI failure this covers: a cancelled session's report is written
        // from a fire-and-forget tail (`SyncEngine._endBeat`), the test's
        // teardown deletes its temporary store while that write is in flight,
        // and the rename answers PathNotFoundException. Nothing awaits the
        // chain, so a throw becomes an unhandled async error against whatever
        // test happens to run next. `_writeAtomic` is the store's one write
        // primitive; every writer inherits this rule from it.
        await store.savePeer(testPeerRecord(deviceId: deviceId));

        // The temporary file is really written and the tree really goes away
        // between that write and the rename, so this is the window the CI run
        // found, not a fabricated exception.
        final override = _VanishingTempFileOverride(root);
        final landed = await IOOverrides.runWithIOOverrides(
          () => store.mutatePeer(deviceId, (peer) {
            peer.lastSyncedAt = DateTime.now();
            return true;
          }),
          override,
        );

        expect(landed, isNotNull, reason: 'the mutation reached its write');
        expect(
          override.tempWrites,
          1,
          reason: 'the temporary file was written',
        );
        expect(
          await store.listPeers(),
          isEmpty,
          reason:
              'the write had nowhere to land, and said so instead of throwing',
        );
      },
    );

    test(
      'a peer write into a directory that is already gone is dropped',
      () async {
        // `Directory.create` can lose the race with whatever removed the tree
        // and return without recreating it; the write then finds no directory
        // for its temporary file. The store answers "dropped", the same way the
        // listing answers "empty" for a directory that disappeared.
        await store.savePeer(testPeerRecord(deviceId: deviceId));
        final peersDir = Directory(
          '${root.path}${Platform.pathSeparator}peers',
        );
        await peersDir.delete(recursive: true);

        final override = _NoRecreateDirectoryOverride(peersDir.path);
        await IOOverrides.runWithIOOverrides(
          () => store.savePeer(testPeerRecord(deviceId: testDeviceId(2))),
          override,
        );

        expect(override.createCalls, greaterThan(0), reason: 'the write ran');
        expect(
          await peersDir.exists(),
          isFalse,
          reason: 'nothing recreated a directory the store no longer has',
        );
      },
    );
  });

  /// The store is where the per-peer bearer secret lands (`peers/<id>.json`),
  /// and the checkpoints hold which conversations this device has shown a peer:
  /// 0700 directories and 0600 files are the boundary against another local
  /// account, and `ensureDirectories` is the one place that applies and
  /// repairs them.
  group('sync store private modes', () {
    Directory peersDir() =>
        Directory('${root.path}${Platform.pathSeparator}peers');
    Directory checkpointsDir() =>
        Directory('${root.path}${Platform.pathSeparator}checkpoints');
    File peerFile(String id) =>
        File('${peersDir().path}${Platform.pathSeparator}$id.json');

    test('the tree is 0700 and a saved peer record is 0600', () async {
      await store.ensureDirectories();
      await store.savePeer(testPeerRecord(deviceId: deviceId));

      // The trigger first: the record is on disk and reads back as the peer it
      // is, so an absent writer cannot pass the mode assertions below.
      final file = peerFile(deviceId);
      expect(await file.exists(), isTrue);
      expect((await store.readPeer(deviceId))?.secret, 'peer-secret');

      await expectPrivateMode(
        Directory(root.path),
        PrivateFileModes.directoryMode,
      );
      await expectPrivateMode(peersDir(), PrivateFileModes.directoryMode);
      await expectPrivateMode(checkpointsDir(), PrivateFileModes.directoryMode);
      await expectPrivateMode(
        Directory('${root.path}${Platform.pathSeparator}blob-cache'),
        PrivateFileModes.directoryMode,
      );
      await expectPrivateMode(file, PrivateFileModes.fileMode);
    });

    test('ensureDirectories repairs a record an earlier build wrote', () async {
      // The state the exposure shipped in: a 0755 peers directory holding a
      // 0644 record with a live bearer secret in it.
      final id = testDeviceId(6);
      await peersDir().create(recursive: true);
      final file = peerFile(id);
      await file.writeAsString(jsonEncode(rawRecord(id: id)));
      await enforceMode(file, '0644');
      await enforceMode(peersDir(), '0755');

      // The trigger: this is a real, readable peer record before the repair.
      expect((await store.readPeer(id))?.secret, 'peer-secret');

      await store.ensureDirectories();

      await expectPrivateMode(peersDir(), PrivateFileModes.directoryMode);
      await expectPrivateMode(file, PrivateFileModes.fileMode);
    });

    test('a checkpoint is written 0600', () async {
      await store.ensureDirectories();
      final id = testDeviceId(7);

      await store.saveCheckpoint(id, SyncCheckpoint.empty);

      final file = File(
        '${checkpointsDir().path}${Platform.pathSeparator}$id.json.gz',
      );
      expect(await file.exists(), isTrue, reason: 'the trigger');
      expect(
        (await store.loadCheckpoint(id)).conversations,
        isEmpty,
        reason: 'the gzip checkpoint parses back',
      );
      await expectPrivateMode(file, PrivateFileModes.fileMode);
    });
  });

  /// A sync directory can be writable and still refuse `chmod`: a root-owned
  /// tree, a CIFS mount, an exFAT card. The mode is defence in depth there; the
  /// peer records and checkpoints are the feature, so a refusal must narrow the
  /// exposure and never stop sync from keeping state.
  group('a filesystem that refuses chmod', () {
    test('still starts and still saves records and checkpoints', () async {
      final peer = testPeerRecord(deviceId: deviceId);
      final checkpointId = testDeviceId(8);

      await PrivateFileModes.runWithRefusedModes(() async {
        await store.ensureDirectories();
        await store.savePeer(peer);
        await store.saveCheckpoint(checkpointId, SyncCheckpoint.empty);
      });

      // The trigger: the state really is on disk and reads back, so these are
      // not passing on writes that never happened.
      expect((await store.readPeer(peer.deviceId))?.secret, peer.secret);
      expect(
        await File(
          '${root.path}${Platform.pathSeparator}checkpoints'
          '${Platform.pathSeparator}$checkpointId.json.gz',
        ).exists(),
        isTrue,
      );
      expect((await store.loadCheckpoint(checkpointId)).conversations, isEmpty);
    });

    test('a write that really fails still reaches the caller', () async {
      await store.ensureDirectories();
      final peer = testPeerRecord(deviceId: testDeviceId(9));
      // The record's own path is a directory: the temporary is written and the
      // rename cannot land. A real failure, unlike a path that is simply gone.
      await Directory(
        '${root.path}${Platform.pathSeparator}peers'
        '${Platform.pathSeparator}${peer.deviceId}.json',
      ).create(recursive: true);

      await expectLater(
        store.savePeer(peer),
        throwsA(isA<FileSystemException>()),
      );
    });
  });
}

/// Makes the write's temporary file delete the store's tree at the moment the
/// bytes are written, so the rename that follows has no path left.
final class _VanishingTempFileOverride extends IOOverrides {
  _VanishingTempFileOverride(this.root);

  final Directory root;
  int tempWrites = 0;

  @override
  File createFile(String path) {
    if (!path.endsWith('.tmp')) return super.createFile(path);
    return _VanishingTempFile(this, super.createFile(path));
  }
}

final class _VanishingTempFile extends Fake implements File {
  _VanishingTempFile(this._override, this._real);

  final _VanishingTempFileOverride _override;
  final File _real;

  @override
  String get path => _real.path;

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    _override.tempWrites++;
    if (await _override.root.exists()) {
      await _override.root.delete(recursive: true);
    }
    return this;
  }

  @override
  Future<File> rename(String newPath) => _real.rename(newPath);

  @override
  Future<bool> exists() => _real.exists();
}

/// Keeps one directory absent even though `create` was called on it: the state
/// a create that loses the race with a delete leaves behind.
final class _NoRecreateDirectoryOverride extends IOOverrides {
  _NoRecreateDirectoryOverride(this.goneDirectory);

  final String goneDirectory;
  int createCalls = 0;

  @override
  Directory createDirectory(String path) {
    if (path != goneDirectory) return super.createDirectory(path);
    return _AbsentDirectory(this, super.createDirectory(path));
  }
}

final class _AbsentDirectory extends Fake implements Directory {
  _AbsentDirectory(this._override, this._real);

  final _NoRecreateDirectoryOverride _override;
  final Directory _real;

  @override
  String get path => _real.path;

  @override
  Future<Directory> create({bool recursive = false}) async {
    _override.createCalls++;
    return this;
  }
}
