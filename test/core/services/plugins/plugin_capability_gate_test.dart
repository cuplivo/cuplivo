import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_capability_gate.dart';
import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:Cuplivo/core/services/plugins/plugin_display_metrics.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_prompt.dart';
import 'package:flutter_test/flutter_test.dart';

PluginManifest manifestWith(
  List<String> capabilities, {
  Map<String, Object?>? contributes,
}) {
  // A page opens in exactly one of `panel` / `workspace`, so a list holding
  // both (the frozen set) drops the panel one: this helper is about the gate,
  // not about the page rule, which has its own test.
  final caps =
      capabilities.contains(PluginCapabilities.workspace) &&
          capabilities.contains(PluginCapabilities.panel)
      ? <String>[
          for (final c in capabilities)
            if (c != PluginCapabilities.panel) c,
        ]
      : capabilities;
  final json = <String, dynamic>{
    'schema': 1,
    'id': 'dev.test.gate',
    'name': 'Gate',
    'description': '测试门',
    'version': '0.1.0',
    'api': 1,
    'runtime': 'js',
    'entry': 'main.js',
    'capabilities': caps,
    if (caps.contains(PluginCapabilities.workspace)) 'ui': 'ui/index.html',
    if (caps.contains(PluginCapabilities.background))
      'backgroundIntervalSeconds': 60,
    if (contributes != null) 'contributes': contributes,
  };
  return PluginManifest.fromJson(json);
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('gate_test');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  PluginCapabilityGate gateFor(List<String> capabilities) {
    return PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(capabilities),
      store: PluginDataStore(root: root.path),
      log: (_) {},
    );
  }

  test('the creator prompt matches the gate served and frozen kinds', () {
    // The prompt must not tell a model that an implemented capability is
    // missing, nor promise a frozen kind. Both sides come from the gate itself,
    // so adding a kind without touching the prompt turns this red.
    final gate = gateFor(PluginCapabilities.all.toList());
    final prompt = defaultPluginCreatorPrompt;
    final neverStart = prompt.indexOf('Never use:');
    expect(neverStart, greaterThan(0));
    final neverEnd = prompt.indexOf('\n- ', neverStart + 1);
    final beforeNever = prompt.substring(0, neverStart);
    final neverSection = prompt.substring(neverStart, neverEnd);

    for (final kind in gate.implementedKinds) {
      expect(
        prompt.contains(kind),
        isTrue,
        reason: 'default prompt does not mention implemented kind $kind',
      );
    }
    for (final kind in gate.todoKinds) {
      expect(
        beforeNever.contains(kind),
        isFalse,
        reason: 'default prompt promises frozen kind $kind',
      );
      expect(
        neverSection.contains(kind),
        isTrue,
        reason: 'default prompt does not warn about frozen kind $kind',
      );
    }
  });

  test('log needs no grant', () async {
    final result = await gateFor(
      const [],
    ).call('log', {'level': 'info', 'message': 'hi'});
    expect(result['ok'], isTrue);
  });

  test('tool.reply answers the call this page was opened for, once', () async {
    final replies = PluginToolReplies.instance..cancelAll(reason: 'test reset');
    addTearDown(() => replies.cancelAll(reason: 'test reset'));
    PluginCapabilityGate gateForContext(PluginPageContext? context) =>
        PluginCapabilityGate(
          pluginId: 'dev.test.gate',
          // No capability at all: answering a call is not a new door.
          manifest: manifestWith(const <String>[]),
          store: PluginDataStore(root: root.path),
          log: (_) {},
          pageContext: () => context,
        );
    const context = PluginPageContext(
      conversationId: 'c1',
      conversationTitle: '周末下棋',
      callId: 'call-9',
      messageIndex: 3,
      params: <String, Object?>{},
      locale: 'zh-Hans',
    );
    final waiting = replies.wait(
      conversationId: 'c1',
      callId: 'call-9',
      pluginId: 'dev.test.gate',
    );

    final first = await gateForContext(context).call('tool.reply', {
      'payload': {'move': 'd3'},
    });
    expect(first['ok'], isTrue);
    expect(await waiting, {'move': 'd3'});

    final second = await gateForContext(context).call('tool.reply', {
      'payload': {'move': 'f6'},
    });
    expect(second['ok'], isFalse);
    expect(second['error'], 'already answered');

    // A page with no call in its context cannot answer anything.
    final unanchored = await gateForContext(null).call('tool.reply', {
      'payload': {'move': 'a1'},
    });
    expect(unanchored['ok'], isFalse);
    expect(unanchored['error'], contains('not answering a tool call'));

    // Neither can a page send something that is not an object.
    expect(
      (await gateForContext(
        context,
      ).call('tool.reply', {'payload': 'd3'}))['ok'],
      isFalse,
    );
  });

  test(
    'context returns only the read-only page anchor and raw params',
    () async {
      final gate = PluginCapabilityGate(
        pluginId: 'dev.test.gate',
        manifest: manifestWith(const []),
        store: PluginDataStore(root: root.path),
        log: (_) {},
        pageContext: () => const PluginPageContext(
          conversationId: 'c1',
          conversationTitle: '周末下棋',
          callId: 'call-42',
          messageIndex: 12,
          params: {'black': 34, 'white': 30, 'line': 'hi'},
          locale: 'zh-Hans',
        ),
      );
      final result = await gate.call('context', const {});
      final value = result['result']! as Map;
      expect(value['conversationId'], 'c1');
      expect(value['conversationTitle'], '周末下棋');
      // The address is top level (the host resolves the waiting call from it),
      // and the anchor keeps the display index.
      expect(value['callId'], 'call-42');
      expect(value['waiting'], isFalse);
      expect(value['anchor'], {'messageIndex': 12});
      expect(value['params'], {'black': 34, 'white': 30, 'line': 'hi'});
      expect(value['locale'], 'zh-Hans');
      expect(value.containsKey('content'), isFalse);
    },
  );

  test('the clock says which language the app is showing', () async {
    // A plugin page writes its own copy; only the host knows the language, and
    // the user can switch it while a page stays loaded.
    var locale = 'zh-Hans';
    final gate = PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(const []),
      store: PluginDataStore(root: root.path),
      log: (_) {},
      locale: () => locale,
    );
    final first = await gate.call('clock', const {});
    expect((first['result']! as Map)['locale'], 'zh-Hans');
    locale = 'ru';
    final second = await gate.call('clock', const {});
    expect((second['result']! as Map)['locale'], 'ru');

    PluginDisplayMetrics.textScale = 1.3;
    addTearDown(() => PluginDisplayMetrics.textScale = 1.0);
    final scaled = await gate.call('clock', const {});
    expect((scaled['result']! as Map)['textScale'], 1.3);
  });

  test(
    'a call without its capability is denied with a readable error',
    () async {
      final result = await gateFor(
        const [],
      ).call('store', {'op': 'get', 'key': 'words.json'});
      expect(result['ok'], isFalse);
      expect(result['error'], contains('requires the "storage" capability'));
    },
  );

  test('storage round-trips through the gate', () async {
    final gate = gateFor([PluginCapabilities.storage]);
    final write = await gate.call('store', {
      'op': 'set',
      'key': 'words.json',
      'value': [
        {'word': 'abyss'},
      ],
    });
    expect(write['ok'], isTrue);

    final read = await gate.call('store', {'op': 'get', 'key': 'words.json'});
    expect(read['ok'], isTrue);
    expect(read['result'], [
      {'word': 'abyss'},
    ]);

    final list = await gate.call('store', {'op': 'list'});
    expect(list['result'], ['words.json']);
  });

  test('an unknown kind is refused, not routed elsewhere', () async {
    final result = await gateFor(
      PluginCapabilities.all.toList(),
    ).call('telepathy', {});
    expect(result['ok'], isFalse);
    expect(result['error'], contains('unknown call'));
  });

  test('generated needs both events and usage, and reports content', () async {
    final basic = await gateFor(const [
      PluginCapabilities.events,
      PluginCapabilities.usage,
    ]).call('events.subscribe', {'event': 'generated'});
    expect(basic['ok'], isTrue);
    expect((basic['result']! as Map)['content'], isFalse);

    final content = await gateFor(const [
      PluginCapabilities.events,
      PluginCapabilities.usage,
      PluginCapabilities.chatRead,
    ]).call('events.subscribe', {'event': 'generated'});
    expect((content['result']! as Map)['content'], isTrue);

    final noUsage = await gateFor(const [
      PluginCapabilities.events,
    ]).call('events.subscribe', {'event': 'generated'});
    expect(noUsage['ok'], isFalse);
    expect(noUsage['error'], contains('"usage" capability'));

    final unknown = await gateFor(const [
      PluginCapabilities.events,
      PluginCapabilities.usage,
    ]).call('events.subscribe', {'event': 'message.appended'});
    expect(unknown['ok'], isFalse);
    expect(unknown['error'], contains('unknown event'));
  });

  test('every frozen capability has at least one kind behind it', () {
    final gate = gateFor(const []);
    final capabilities = gate.operations.values
        .map((operation) => operation.capability)
        .whereType<String>()
        .toSet();
    // `panel`, `settings`, `workspace`, `background` and `footer` are declared by
    // the manifest and enforced at their own surfaces, not through host_call.
    const surfaced = {
      PluginCapabilities.storage,
      PluginCapabilities.http,
      PluginCapabilities.footer,
      PluginCapabilities.providers,
      PluginCapabilities.usage,
      PluginCapabilities.chatRead,
      PluginCapabilities.chatWrite,
      PluginCapabilities.events,
      PluginCapabilities.notify,
      PluginCapabilities.secrets,
      PluginCapabilities.theme,
      // The seventeenth: `llm.generate` is a host_call, so it is in the set
      // the gate answers for rather than one enforced elsewhere.
      PluginCapabilities.llm,
    };
    expect(capabilities, surfaced);
  });

  test('a dry run grants only what the creator try allows', () async {
    final gate = PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(const [
        PluginCapabilities.storage,
        PluginCapabilities.theme,
      ]),
      store: PluginDataStore(root: root.path),
      log: (_) {},
      // The draft declares theme; a try must still not restyle the app.
      grantedCapabilities: const {PluginCapabilities.storage},
    );

    final store = await gate.call('store', const {
      'op': 'set',
      'key': 'n',
      'value': 1,
    });
    expect(store['ok'], isTrue);

    final theme = await gate.call('theme.apply', const {'tokens': {}});
    expect(theme['ok'], isFalse);
    expect(theme['error'], contains('not granted in a dry run'));
  });

  test(
    'ui.invalidate checks the capability, the declared slot and a host',
    () async {
      final marked = <String>[];
      final manifest = manifestWith(
        const [PluginCapabilities.footer, PluginCapabilities.storage],
        contributes: {
          'slots': [
            {'slot': 'sidebar.footer'},
            {'slot': 'composer.header'},
          ],
        },
      );
      PluginCapabilityGate gate({void Function(String slot)? onInvalidate}) =>
          PluginCapabilityGate(
            pluginId: 'dev.test.gate',
            manifest: manifest,
            store: PluginDataStore(root: root.path),
            log: (_) {},
            onInvalidate: onInvalidate,
          );

      final denied = await gateFor(
        const [],
      ).call('ui', {'action': 'invalidate', 'slot': 'sidebar.footer'});
      expect(denied['ok'], isFalse);
      expect(denied['error'], contains('requires the "footer" capability'));

      final undeclared = await gate(
        onInvalidate: marked.add,
      ).call('ui', {'action': 'invalidate', 'slot': 'composer.footer'});
      expect(undeclared['ok'], isFalse);
      expect(undeclared['error'], contains('not declared by this plugin'));

      final ok = await gate(
        onInvalidate: marked.add,
      ).call('ui', {'action': 'invalidate', 'slot': 'sidebar.footer'});
      expect(ok, {'ok': true, 'result': true});
      expect(marked, ['sidebar.footer']);

      final noHost = await gate().call('ui', {
        'action': 'invalidate',
        'slot': 'sidebar.footer',
      });
      expect(noHost['ok'], isFalse);
      expect(noHost['error'], contains('no surface to invalidate'));
    },
  );

  test('ui.invalidate is throttled per plugin and slot', () async {
    var now = DateTime(2026, 1, 1, 12);
    final throttle = PluginInvalidateThrottle(now: () => now);
    final marked = <String>[];
    final gate = PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(
        const [PluginCapabilities.footer, PluginCapabilities.storage],
        contributes: {
          'slots': [
            {'slot': 'sidebar.footer'},
            {'slot': 'composer.header'},
          ],
        },
      ),
      store: PluginDataStore(root: root.path),
      log: (_) {},
      onInvalidate: marked.add,
      invalidateThrottle: throttle,
    );

    Map<String, Object?> invalidate(String slot) => {
      'action': 'invalidate',
      'slot': slot,
    };
    expect(await gate.call('ui', invalidate('sidebar.footer')), {
      'ok': true,
      'result': true,
    });
    expect(await gate.call('ui', invalidate('sidebar.footer')), {
      'ok': true,
      'result': false,
    });
    // A different slot is a different mark.
    expect(await gate.call('ui', invalidate('composer.header')), {
      'ok': true,
      'result': true,
    });
    expect(marked, ['sidebar.footer', 'composer.header']);

    now = now.add(const Duration(seconds: 2));
    expect(await gate.call('ui', invalidate('sidebar.footer')), {
      'ok': true,
      'result': true,
    });
    expect(marked, ['sidebar.footer', 'composer.header', 'sidebar.footer']);
  });

  test('ui.invalidate refuses a slot with no host redraw consumer', () async {
    final marked = <String>[];
    final gate = PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(
        const [PluginCapabilities.footer, PluginCapabilities.storage],
        contributes: {
          'slots': [
            {
              'slot': 'selection.actions',
              'actions': [
                {
                  'id': 'lookup',
                  'title': {'en': 'Look up'},
                },
              ],
            },
          ],
        },
      ),
      store: PluginDataStore(root: root.path),
      log: (_) {},
      onInvalidate: marked.add,
    );
    final answer = await gate.call('ui', {
      'action': 'invalidate',
      'slot': 'selection.actions',
    });
    expect(answer['ok'], isFalse);
    expect(answer['error'], contains('no host redraw consumer'));
    expect(marked, isEmpty);
  });

  test('ui.open_panel still reaches the host panel', () async {
    var opened = 0;
    final gate = PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(const [
        PluginCapabilities.footer,
        PluginCapabilities.storage,
        PluginCapabilities.workspace,
      ]),
      store: PluginDataStore(root: root.path),
      log: (_) {},
      openPanel: () {
        opened++;
        return true;
      },
    );
    expect(await gate.call('ui', {'action': 'open_panel'}), {
      'ok': true,
      'result': true,
    });
    expect(opened, 1);
  });

  test('ui.open_panel refuses a plugin that has no page', () async {
    var opened = 0;
    final gate = PluginCapabilityGate(
      pluginId: 'dev.test.gate',
      manifest: manifestWith(const [
        PluginCapabilities.footer,
        PluginCapabilities.storage,
      ]),
      store: PluginDataStore(root: root.path),
      log: (_) {},
      openPanel: () {
        opened++;
        return true;
      },
    );
    final answer = await gate.call('ui', {'action': 'open_panel'});
    expect(answer['ok'], isFalse);
    expect(answer['error'], contains('has no page to open'));
    expect(opened, 0);
  });

  test('ui.open_panel refuses instead of reporting a fake success', () async {
    PluginCapabilityGate gate({bool Function()? openPanel}) =>
        PluginCapabilityGate(
          pluginId: 'dev.test.gate',
          manifest: manifestWith(const [
            PluginCapabilities.footer,
            PluginCapabilities.storage,
            PluginCapabilities.workspace,
          ]),
          store: PluginDataStore(root: root.path),
          log: (_) {},
          openPanel: openPanel,
        );

    final none = await gate().call('ui', {'action': 'open_panel'});
    expect(none['ok'], isFalse);
    expect(none['error'], contains('no panel opener'));

    // A production closure exists but the provider has no opener right now:
    // an opener returning false must not be sold to the page as success.
    var asked = 0;
    final declined = await gate(
      openPanel: () {
        asked++;
        return false;
      },
    ).call('ui', {'action': 'open_panel'});
    expect(declined['ok'], isFalse);
    expect(declined['error'], contains('no page opener'));
    expect(asked, 1);
  });
}
