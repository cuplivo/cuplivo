import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_drafts.dart';
import 'package:Cuplivo/core/services/recycle/recycle_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_service.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/utils/platform_utils.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../support/claude_test_api.dart' show FakePathProviderPlatform;

/// Waits for the install card instead of assuming it appeared within a fixed
/// delay: under a full-suite run the three re-asks can take longer than that.
Future<void> waitForPending(
  ToolApprovalService approvals, {
  String toolCallId = 'call-1',
  String conversationId = 'c1',
}) async {
  bool pending() =>
      approvals.isPending(toolCallId, conversationId: conversationId);
  if (pending()) return;
  final completer = Completer<void>();
  void listener() {
    if (pending() && !completer.isCompleted) completer.complete();
  }

  approvals.addListener(listener);
  try {
    if (pending()) return;
    await completer.future.timeout(const Duration(seconds: 5));
  } finally {
    approvals.removeListener(listener);
  }
}

/// The plugin folder an install reads: manifest, entry, and a page.
Future<Directory> writeFixture(Directory dir) async {
  await dir.create(recursive: true);
  await Directory(p.join(dir.path, 'ui')).create(recursive: true);
  await File(p.join(dir.path, 'plugin.json')).writeAsString(
    jsonEncode(<String, Object?>{
      'schema': 1,
      'id': 'daily-tokens',
      'name': 'Daily tokens',
      'description': 'Today in one page',
      'version': '1.2.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      'capabilities': <String>['panel', 'storage'],
      'ui': 'ui/index.html',
    }),
  );
  await File(p.join(dir.path, 'main.js')).writeAsString('// installed\n');
  await File(
    p.join(dir.path, 'ui', 'index.html'),
  ).writeAsString('<!doctype html>');
  return dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The creator kit only exists where a page can run, so a build without an
  // embedded engine answers `plugin_new` with the platform sentence before it
  // looks at the arguments. Both shapes are asserted, each on the platform that
  // can produce it: the redraft flow runs on Windows/macOS, and the gate is
  // what the same call means on Linux.
  final canRunPages = PlatformUtils.hasEmbeddedWebView;

  late Directory appData;
  late Directory plugins;
  late Directory bin;
  late AppDatabase database;
  late RecycleService recycle;
  late PluginProvider provider;
  late ToolApprovalService approvals;
  late PluginCatalog catalog;

  setUpAll(() async {
    final created = await Directory.systemTemp.createTemp('creator_redraft_');
    appData = Directory(await created.resolveSymbolicLinks());
    // `AppDirectories` reaches the app root through path_provider. Pointing it
    // at the same folder the provider is given keeps `<appData>/plugins` — where
    // the draft store lives — next to the installed copies it seeds from.
    PathProviderPlatform.instance = FakePathProviderPlatform(appData.path);
  });

  tearDownAll(() async {
    if (await appData.exists()) await appData.delete(recursive: true);
  });

  setUp(() async {
    plugins = Directory(p.join(appData.path, 'plugins'));
    if (await plugins.exists()) await plugins.delete(recursive: true);
    await plugins.create(recursive: true);
    // A redraft's install replaces a copy the user edited, and since #1179 that
    // needs the bin the app always wires — without one the catalog fails closed
    // and the install is cancelled.
    bin = Directory(p.join(appData.path, 'bin'));
    database = AppDatabase(NativeDatabase.memory());
    recycle = RecycleService(
      database,
      store: RecycleStore(directory: () async => bin),
      pluginsRoot: () async => plugins,
    );
    provider = PluginProvider(
      directoryLoader: () async => plugins,
      assets: (_) async => throw StateError('no bundled samples in this test'),
      recycle: recycle,
    );
    approvals = ToolApprovalService();
    catalog = PluginCatalog(directory: plugins, recycle: recycle);
  });

  tearDown(() async {
    provider.dispose();
    approvals.dispose();
    await database.close();
  });

  PluginCreatorService creatorService() => PluginCreatorService(
    provider: provider,
    approvals: approvals,
    assistantId: 'a1',
    conversationId: 'c1',
    toolCallId: 'call-1',
    locale: 'en',
    pluginsModelRoot: '/plugins',
  );

  test('an unknown or unsafe from id stays a sentence', () async {
    for (final id in <String>['missing', '../escape', 'daily-tokens.new']) {
      await expectLater(
        provider.installedDirectory(id),
        throwsA(
          isA<PluginDraftException>().having(
            (error) => error.reason,
            'reason',
            PluginDraftFailure.notInstalled,
          ),
        ),
      );
    }

    final service = creatorService();
    for (final id in <String>['missing', '../escape']) {
      final answer = (await service.handle('plugin_new', {'from': id}))!;
      if (!canRunPages) {
        expect(answer, contains('no embedded browser'));
        continue;
      }
      expect(answer, startsWith('error · '));
      expect(answer, contains('no installed plugin named "$id"'));
      expect(
        answer,
        isNot(contains('FormatException')),
        reason: 'the miss is a sentence, not an exception repr',
      );
    }
    expect(await Directory(p.join(plugins.path, '.drafts')).exists(), isFalse);
  });

  test(
    'a broken installed manifest answers with the validator sentence',
    () async {
      final fixture = await writeFixture(
        Directory(p.join(plugins.path, '.fixture')),
      );
      await catalog.install(fixture, source: 'folder');
      final installed = Directory(p.join(plugins.path, 'daily-tokens'));
      // The edit an in-place write_file can leave: valid JSON, invalid manifest.
      await File(p.join(installed.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{'schema': 1, 'id': 'daily-tokens'}),
      );

      // The list the user sees still shows the plugin, with this sentence.
      final listed = await catalog.scan();
      expect(listed.single.manifest, isNull);
      expect(listed.single.error, contains('version is required'));

      // The folder is there, so the classification is "invalid", not "absent".
      await expectLater(
        provider.installedDirectory('daily-tokens'),
        throwsA(
          isA<PluginDraftException>()
              .having(
                (error) => error.reason,
                'reason',
                PluginDraftFailure.invalidManifest,
              )
              .having(
                (error) => error.message,
                'message',
                contains('version is required'),
              ),
        ),
      );

      final answer = (await creatorService().handle('plugin_new', {
        'from': 'daily-tokens',
      }))!;
      if (!canRunPages) {
        expect(answer, contains('no embedded browser'));
        return;
      }
      expect(answer, startsWith('error · '));
      expect(answer, contains('version is required'));
      expect(
        answer,
        isNot(contains('no installed plugin named')),
        reason: 'a broken manifest is not an absent plugin',
      );
      expect(
        await Directory(p.join(plugins.path, '.drafts')).exists(),
        isFalse,
        reason: 'a refused seed creates nothing',
      );
    },
  );

  test('from seeds the draft and install replaces code, keeping data', () async {
    final fixture = await writeFixture(
      Directory(p.join(plugins.path, '.fixture')),
    );
    await catalog.install(fixture, source: 'folder');
    final installed = Directory(p.join(plugins.path, 'daily-tokens'));
    await File(
      p.join(installed.path, 'data', 'ledger.json'),
    ).create(recursive: true);
    await File(
      p.join(installed.path, 'data', 'ledger.json'),
    ).writeAsString('kept');
    // The user edited the installed copy: that is the state a redraft repairs.
    await File(p.join(installed.path, 'main.js')).writeAsString('// edited\n');

    final service = creatorService();
    final answer = (await service.handle('plugin_new', {
      'from': 'daily-tokens',
    }))!;
    if (!canRunPages) {
      expect(answer, contains('no embedded browser'));
      return;
    }

    final created = jsonDecode(answer) as Map<String, dynamic>;
    expect(created['id'], 'daily-tokens');
    expect(created['from'], 'daily-tokens');
    expect(created['next'], 'read_file');
    expect(created['path'], '/plugins/.drafts/${created['draftId']}');
    expect(created['files'], contains('plugin.json'));

    final draft = Directory(
      p.join(plugins.path, '.drafts', created['draftId'] as String),
    );
    expect(
      await File(p.join(draft.path, 'main.js')).readAsString(),
      '// edited\n',
    );
    expect(
      await File(p.join(draft.path, 'data', 'ledger.json')).exists(),
      isFalse,
      reason: 'data/ stays with the installed copy',
    );
    await File(p.join(draft.path, 'main.js')).writeAsString('// fixed\n');

    final install = service.handle('plugin_install', {
      'draftId': created['draftId'],
    });
    await waitForPending(approvals);
    approvals.approve('call-1', conversationId: 'c1');
    final result = await install;
    expect(result, startsWith('installed · '));

    expect(
      await File(p.join(installed.path, 'main.js')).readAsString(),
      '// fixed\n',
    );
    expect(
      await File(p.join(installed.path, 'data', 'ledger.json')).readAsString(),
      'kept',
    );
    expect(await catalog.isModified('daily-tokens'), isFalse);
    final record = await catalog.installRecord('daily-tokens');
    expect(record?.source, 'creator');
    expect(record?.version, '1.2.0');
    expect(await draft.exists(), isFalse, reason: 'the install consumes it');
    expect(
      await File(p.join(installed.path, PluginDrafts.metaName)).exists(),
      isFalse,
    );
  });
}
