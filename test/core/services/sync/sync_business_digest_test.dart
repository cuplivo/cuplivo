import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_directory_sync.dart';
import 'package:Cuplivo/core/services/skills/skill_directory_sync.dart';
import 'package:Cuplivo/core/services/sync/sync_data_plane.dart';
import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

/// The plan compares three digests, and they are the same value read three ways:
/// what this device's manifest says it holds, what it records as the agreement
/// (`checkpointBusinessFromLocal`), and what it records for a row it sent
/// (`checkpointBusinessFromSent`). For a kind whose digest covers a folder, all
/// three must combine the same folder hash — and the folder hash is the one
/// thing the local re-read cannot reproduce for the peer.
///
/// This asks every `BusinessEntityKind`, so the day a site is added, a kind is
/// missed, or a kind that carries a folder is not named by
/// `SyncDataPlane.digestCoversDirectory`, this fails here instead of at the next
/// deletion — where the symptom is silent: "unchanged since the agreement" is
/// never true, so the deletion branch reads the peer's copy as an edit.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late AppDatabase database;
  late BusinessRepository businessRepository;
  late BusinessPreferences businessPreferences;
  late ChatDatabaseRepository repository;
  late ChatService chatService;
  late SkillDirectorySync skillDirectories;
  late PluginDirectorySync pluginDirectories;
  late SyncDataPlane plane;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('sync_digest_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
    database = AppDatabase(NativeDatabase.memory());
    businessRepository = BusinessRepository(database);
    businessPreferences = BusinessPreferences(businessRepository);
    await businessPreferences.load();
    repository = ChatDatabaseRepository(database);
    await repository.ensureReady();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    skillDirectories = SkillDirectorySync(
      Directory(p.join(root.path, 'skills')),
    );
    pluginDirectories = PluginDirectorySync(
      Directory(p.join(root.path, 'plugins')),
    );
    plane = SyncDataPlane(
      repository: repository,
      chatService: chatService,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      skillDirectories: skillDirectories,
      pluginDirectories: pluginDirectories,
    );
  });

  tearDown(() async {
    await chatService.close();
    await database.close();
    PathProviderPlatform.instance = previousPathProvider;
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('every kind records the digest its manifest advertises', () async {
    // One row per kind. A bare id is readable for most of them; the kinds whose
    // table wants a required column, or whose payload the router's decoder
    // refuses, are the ones the loop below cannot seed.
    final ids = <String, String>{};
    final seeded = <String>{};
    var clock = 1000;
    for (final kind in BusinessEntityKind.values) {
      final id = 'row-${kind.wireName}';
      ids[kind.wireName] = id;
      clock += 1;
      final payload = jsonEncode(<String, Object?>{'id': id});
      // A folder for every kind: for a kind whose digest covers one this is what
      // the digest is made of, and for the rest it is a directory nobody reads.
      final skillBody = File(p.join(root.path, 'skills', id, 'SKILL.md'));
      await skillBody.parent.create(recursive: true);
      await skillBody.writeAsString('# $id', flush: true);
      final pluginCode = File(p.join(root.path, 'plugins', id, 'plugin.json'));
      await pluginCode.parent.create(recursive: true);
      await pluginCode.writeAsString(jsonEncode({'id': id}), flush: true);
      try {
        await businessRepository.syncApplyBusinessRows(
          entities: {
            kind.wireName: [
              {
                if (kind.extensionKind != null) 'kind': kind.extensionKind,
                'id': id,
                'sort_order': 0,
                'owner_id': null,
                'payload': payload,
                'updated_at': clock,
              },
            ],
          },
          preferences: const [],
          myDeviceId: 'seed',
          peerDeviceId: 'seed',
        );
      } on Object {
        continue;
      }
      seeded.add(kind.wireName);
    }

    final manifest = await plane.buildManifest();
    final folderKinds = <String>{};
    for (final kind in BusinessEntityKind.values) {
      final wire = kind.wireName;
      final id = ids[wire]!;
      final advertised = manifest.entities[wire]?[id];
      final carriesFolder = SyncDataPlane.digestCoversDirectory(wire);
      if (advertised == null || !seeded.contains(wire)) {
        // A row this test could not seed (a table with a required column, a
        // payload the router's decoder refuses). It may not be a kind that
        // carries a folder: a folder kind left out of the comparison would be
        // the same silent divergence one release later.
        expect(
          carriesFolder,
          isFalse,
          reason:
              '$wire carries a folder but this test could not seed it — '
              'give it a readable payload instead of skipping it',
        );
        continue;
      }
      if (carriesFolder) folderKinds.add(wire);

      final local = await plane.checkpointBusinessFromLocal(wire, id);
      expect(
        local?.digest,
        advertised.digest,
        reason:
            '$wire: the entry this device would record for the peer must be '
            'the digest its manifest advertises',
      );

      // The third site: the entry for a row this device sends, composed from the
      // payload that crossed and the folder hash the peer was told about.
      final folderHash = (await plane.readDirectoryHashesByKey({
        wire: {id},
      }))[syncBusinessKey(wire, id)];
      final sent = plane.checkpointBusinessFromSent(
        sent: SyncBusinessPayload(
          entities: {
            wire: await businessRepository.syncReadEntityRows(wire, {id}),
          },
          preferences: const [],
        ),
        kindWire: wire,
        id: id,
        directoryHash: folderHash,
      );
      expect(
        sent?.digest,
        advertised.digest,
        reason: '$wire: the sent entry must compose the same digest',
      );

      if (!carriesFolder) continue;

      // Agreement alone is not enough: all three sites could be consistently
      // *blind* to the folder, which is exactly how the plugin face went a
      // release without ever planning a deletion. A folder that moved must move
      // the digest on both faces.
      final moved = File(p.join(root.path, 'skills', id, 'moved.txt'));
      await moved.writeAsString('moved', flush: true);
      final movedPlugin = File(p.join(root.path, 'plugins', id, 'moved.txt'));
      await movedPlugin.writeAsString('moved', flush: true);
      final movedManifest = (await plane.buildManifest()).entities[wire]![id]!;
      expect(
        movedManifest.digest,
        isNot(advertised.digest),
        reason: '$wire: the folder is part of the digest',
      );
      final movedLocal = await plane.checkpointBusinessFromLocal(wire, id);
      expect(
        movedLocal?.digest,
        movedManifest.digest,
        reason: '$wire: the two local faces moved together',
      );
    }

    expect(folderKinds, {
      SyncDataPlane.skillWire,
      SyncDataPlane.pluginWire,
    }, reason: 'both kinds that carry a folder were compared above');
  });
}
