import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_runtime.dart';
import 'package:Cuplivo/features/plugins/services/plugin_pages.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// One owner for every plugin page (round A11k).
///
/// The defect this fixes is not one bug but four exits disagreeing: a closed tab
/// stopped its page, a phone route only dropped its frame, and the settings pane
/// kept the document "for next time". The rule is now one sentence — zero
/// references, zero runtime — and these tests hold it to that.
void main() {
  group('the owner', () {
    late List<String> calls;
    late PluginPages pages;
    final key = PluginRuntimeKey(
      pluginId: 'cpl-panel',
      instanceId: 'surface:settings',
    );

    setUp(() {
      calls = <String>[];
      pages = PluginPages(
        cancelWaits: (key, reason) => calls.add('cancel:$reason'),
        unmount: (key) => calls.add('unmount:${key.id}'),
        stop: (key) async => calls.add('stop:${key.id}'),
      );
    });

    test(
      'the same surface does not double-pin, and releasing is idempotent',
      () async {
        await pages.acquire(key, PluginPageOwner.settingsPanel);
        await pages.acquire(key, PluginPageOwner.settingsPanel);
        expect(pages.ownersOf(key), {PluginPageOwner.settingsPanel});

        await pages.release(key, PluginPageOwner.settingsPanel);
        expect(calls, [
          'cancel:the page was released',
          'unmount:plugin:cpl-panel:surface:settings',
          'stop:plugin:cpl-panel:surface:settings',
        ]);
        expect(pages.isPinned(key), isFalse);

        // A dispose that runs twice, or after a collapse, must not stop a page
        // twice (nor one somebody else still holds).
        await pages.release(key, PluginPageOwner.settingsPanel);
        expect(calls, hasLength(3));
      },
    );

    test('two live routes on one key are two references', () async {
      await pages.acquire(key, PluginPageOwner.route, token: 'route-a');
      await pages.acquire(key, PluginPageOwner.route, token: 'route-b');
      expect(pages.ownersOf(key), {PluginPageOwner.route});

      // Popping the top route must not stop the runtime under the one below.
      await pages.release(key, PluginPageOwner.route, token: 'route-a');
      expect(calls, isEmpty, reason: 'the other route still shows the page');
      expect(pages.isPinned(key), isTrue);

      await pages.release(key, PluginPageOwner.route, token: 'route-b');
      expect(calls, hasLength(3));
      expect(pages.isPinned(key), isFalse);
    });

    test('two blocked wait calls on one key are two references', () async {
      await pages.acquire(key, PluginPageOwner.wait, token: 'wait-a');
      await pages.acquire(key, PluginPageOwner.wait, token: 'wait-b');

      await pages.release(key, PluginPageOwner.wait, token: 'wait-a');
      expect(calls, isEmpty, reason: 'the second call is still waiting');
      await pages.release(key, PluginPageOwner.wait, token: 'wait-b');
      expect(calls, hasLength(3));
      expect(pages.isPinned(key), isFalse);
    });

    test('two surfaces: the last one to leave stops the page', () async {
      await pages.acquire(key, PluginPageOwner.sidePanel);
      await pages.acquire(key, PluginPageOwner.wait);

      await pages.release(key, PluginPageOwner.sidePanel);
      expect(calls, isEmpty, reason: 'a blocked call is still using the page');
      expect(pages.isPinned(key), isTrue);

      await pages.release(key, PluginPageOwner.wait);
      expect(calls, hasLength(3));
      expect(pages.isPinned(key), isFalse);
    });

    test('the other order: the call ends first, the page stays', () async {
      await pages.acquire(key, PluginPageOwner.sidePanel);
      await pages.acquire(key, PluginPageOwner.wait);

      await pages.release(key, PluginPageOwner.wait);
      expect(calls, isEmpty, reason: 'the tab is still on screen');
      await pages.release(key, PluginPageOwner.sidePanel);
      expect(calls, hasLength(3));
    });

    test('every surface is a name of its own', () async {
      for (final owner in PluginPageOwner.values) {
        final surface = PluginRuntimeKey(
          pluginId: 'cpl-panel',
          instanceId: 'surface:${owner.id}',
        );
        calls.clear();
        await pages.acquire(surface, owner);
        await pages.release(surface, owner);
        expect(calls, hasLength(3), reason: '${owner.id} stops its own page');
      }
    });

    test('releasing a conversation stops only its pages', () async {
      final one = PluginRuntimeKey.conversation('cpl-panel', 'conv-1');
      final two = PluginRuntimeKey.conversation('cpl-panel', 'conv-2');
      await pages.acquire(one, PluginPageOwner.sidePanel);
      await pages.acquire(two, PluginPageOwner.sidePanel);

      await pages.releaseConversation('conv-1');
      expect(pages.isPinned(one), isFalse);
      expect(pages.isPinned(two), isTrue);
      expect(calls.where((call) => call.startsWith('stop:')), [
        'stop:plugin:cpl-panel:conv:conv-1',
      ]);
      expect(pages.ownersOf(two), {
        PluginPageOwner.sidePanel,
      }, reason: 'another conversation is none of this one\'s business');
    });

    test(
      'a page nothing owns is stopped even if it never held a reference',
      () async {
        // The narrow hole: a prepare that finishes after its surface left.
        await pages.stopIfUnpinned(key);
        expect(calls, hasLength(3));

        calls.clear();
        await pages.acquire(key, PluginPageOwner.sidePanel);
        await pages.stopIfUnpinned(key);
        expect(
          calls,
          isEmpty,
          reason: 'a pinned page is not stopped behind its back',
        );
      },
    );

    test('the settings page and the conversation page are two keys', () async {
      // Round A11l: suspending the side panel releases the *conversation* key.
      // The settings pane's own plugin page (A11k's `surface:settings`) is a
      // different key with a different owner, so one must never stop the other.
      final conversation = PluginRuntimeKey.conversation('cpl-panel', 'conv-1');
      final settings = PluginRuntimeKey(
        pluginId: 'cpl-panel',
        instanceId: PluginRuntimeKey.surfaceInstanceId('settings'),
      );
      await pages.acquire(conversation, PluginPageOwner.sidePanel);
      await pages.acquire(settings, PluginPageOwner.settingsPanel);

      // The main area switched tabs: the side panel drops its reference.
      await pages.release(conversation, PluginPageOwner.sidePanel);

      expect(pages.isPinned(conversation), isFalse);
      expect(
        pages.isPinned(settings),
        isTrue,
        reason: 'the settings page is not the conversation page',
      );
      expect(calls.where((call) => call.startsWith('stop:')), [
        'stop:plugin:cpl-panel:conv:conv-1',
      ]);
      expect(pages.ownersOf(settings), {PluginPageOwner.settingsPanel});
    });

    test('reload tears the page down once and keeps its references', () async {
      final panelToken = Object();
      final waitToken = Object();
      await pages.acquire(
        key,
        PluginPageOwner.settingsPanel,
        token: panelToken,
      );
      await pages.acquire(key, PluginPageOwner.wait, token: waitToken);

      await pages.reload(key, reason: 'the page was refreshed');
      expect(calls, [
        'cancel:the page was refreshed',
        'unmount:plugin:cpl-panel:surface:settings',
        'stop:plugin:cpl-panel:surface:settings',
      ]);
      expect(pages.ownersOf(key), {
        PluginPageOwner.settingsPanel,
        PluginPageOwner.wait,
      }, reason: 'a reload does not drop either reference');

      // The cancelled wait releases its pin late, after the fresh page exists.
      await pages.acquire(
        key,
        PluginPageOwner.settingsPanel,
        token: panelToken,
      );
      await pages.release(key, PluginPageOwner.wait, token: waitToken);
      expect(
        calls,
        hasLength(3),
        reason: 'the panel reference keeps the fresh page alive',
      );
      expect(pages.ownersOf(key), {PluginPageOwner.settingsPanel});
    });
  });

  group('no orphans', () {
    final pages = PluginPages();
    final live = PluginRuntimeKey(
      pluginId: 'cpl-panel',
      instanceId: 'surface:settings',
    );

    test('a live page with no owner is an orphan, and it says so', () {
      expect(
        () => pages.assertNoOrphans([live]),
        throwsA(isA<AssertionError>()),
        reason: 'the assertion is not a no-op',
      );
    });

    test('a pinned page passes, and the slot engine is not a page', () async {
      await pages.acquire(live, PluginPageOwner.settingsPanel);
      expect(() => pages.assertNoOrphans([live]), returnsNormally);
      // `default` is the footer/slot engine: created by a render, owned by the
      // pool's idle window, not by a surface.
      expect(
        () => pages.assertNoOrphans([PluginRuntimeKey.plugin('cpl-panel')]),
        returnsNormally,
      );
    });
  });

  group('against the real client', () {
    late Directory root;
    late PluginWebClient client;
    late _FakeView view;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('plugin_pages_test');
      final catalogRoot = Directory(p.join(root.path, 'plugins'));
      final pluginDir = Directory(p.join(catalogRoot.path, 'cpl-panel'));
      await pluginDir.create(recursive: true);
      await File(p.join(pluginDir.path, 'plugin.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'schema': 1,
          'id': 'cpl-panel',
          'name': 'Panel',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'ui': 'ui/index.html',
          'capabilities': <String>['storage', 'workspace'],
        }),
      );
      await File(
        p.join(pluginDir.path, 'main.js'),
      ).writeAsString('var ok = 1;');
      await Directory(p.join(pluginDir.path, 'ui')).create();
      await File(p.join(pluginDir.path, 'ui', 'index.html')).writeAsString(
        '<!doctype html><html><body><p id="root"></p></body></html>',
      );
      view = _FakeView();
      client = PluginWebClient(
        catalog: PluginCatalog(directory: catalogRoot),
        storeRoot: (_) => p.join(root.path, 'store'),
        mountView: (_) async => view,
      );
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test(
      'releasing the last reference takes the runtime out of the pool',
      () async {
        final pages = PluginPages(stop: client.stopInstance);
        final key = PluginRuntimeKey(
          pluginId: 'cpl-panel',
          instanceId: PluginRuntimeKey.surfaceInstanceId('settings'),
        );

        await client.prepareInstance(key);
        expect(client.isLiveInstance(key), isTrue);
        await pages.acquire(key, PluginPageOwner.settingsPanel);

        await pages.release(key, PluginPageOwner.settingsPanel);
        expect(client.isLiveInstance(key), isFalse, reason: 'zero references');

        // Entering again builds a new runtime, not the old document: the page is
        // rebuilt from the plugin's own store.
        await client.prepareInstance(key);
        expect(view.documents, hasLength(2));
      },
    );

    test(
      'deleting a conversation stops its pages and leaves the others',
      () async {
        final pages = PluginPages(stop: client.stopInstance);
        final one = PluginRuntimeKey.conversation('cpl-panel', 'conv-1');
        final two = PluginRuntimeKey.conversation('cpl-panel', 'conv-2');
        await client.prepareInstance(one);
        await client.prepareInstance(two);
        await pages.acquire(one, PluginPageOwner.sidePanel);
        await pages.acquire(two, PluginPageOwner.sidePanel);

        await pages.releaseConversation('conv-1');
        expect(client.isLiveInstance(one), isFalse);
        expect(client.isLiveInstance(two), isTrue);
        expect(pages.isPinned(two), isTrue);
      },
    );

    test(
      'a cancelled wait releasing late does not stop the refreshed runtime',
      () async {
        final pages = PluginPages(stop: client.stopInstance);
        final key = PluginRuntimeKey(
          pluginId: 'cpl-panel',
          instanceId: PluginRuntimeKey.surfaceInstanceId('settings'),
        );
        final waitToken = Object();
        await client.prepareInstance(key);
        await pages.acquire(key, PluginPageOwner.settingsPanel);
        await pages.acquire(key, PluginPageOwner.wait, token: waitToken);
        expect(view.documents, hasLength(1));

        await pages.reload(key);
        expect(
          client.isLiveInstance(key),
          isFalse,
          reason: 'the reload stopped it',
        );

        await client.prepareInstance(key);
        expect(client.isLiveInstance(key), isTrue);
        expect(
          view.documents,
          hasLength(2),
          reason: 'the refreshed page loaded',
        );

        await pages.release(key, PluginPageOwner.wait, token: waitToken);
        expect(
          client.isLiveInstance(key),
          isTrue,
          reason: 'the late wait release is not the last reference',
        );
        expect(view.documents, hasLength(2));
        expect(pages.ownersOf(key), {PluginPageOwner.settingsPanel});
      },
    );
  });
}

final class _FakeView implements PluginWebView {
  final documents = <String>[];

  @override
  void handleCalls(Future<Object?> Function(Object? message) handler) {}

  @override
  Future<void> loadDocument({
    required String html,
    required String baseUrl,
  }) async {
    documents.add(html);
  }

  @override
  Future<void> get ready async {}

  @override
  Future<void> evaluate(String script) async {}

  @override
  Future<void> dispose() async {}
}
