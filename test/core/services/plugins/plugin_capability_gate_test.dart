import 'dart:io';

import 'package:Cuplivo/core/services/plugins/plugin_capability_gate.dart';
import 'package:Cuplivo/core/services/plugins/plugin_data_store.dart';
import 'package:Cuplivo/core/services/plugins/plugin_display_metrics.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_page_context.dart';
import 'package:Cuplivo/core/services/plugins/plugin_tool_replies.dart';
import 'package:Cuplivo/features/plugins/creator/plugin_creator_prompt.dart';
import 'package:flutter_test/flutter_test.dart';

PluginManifest manifestWith(List<String> capabilities) {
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
          // No `chat.submit` capability: answering a call is not a new door.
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
          invitation: 'call-42#3',
        ),
      );
      final result = await gate.call('context', const {});
      final value = result['result']! as Map;
      expect(value['conversationId'], 'c1');
      expect(value['conversationTitle'], '周末下棋');
      // The address is top level and the invitation is the only thing a page
      // may hand back; the anchor keeps the display index.
      expect(value['callId'], 'call-42');
      expect(value['invitation'], 'call-42#3');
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
      // The eighteenth: `chat.submit` is the narrow write, and it is the gate
      // that decides whether a page may make it at all.
      PluginCapabilities.chatSubmit,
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

  test('chat.submit needs its grant, an anchor and a wired write', () async {
    // No capability: refused before the handler is even asked.
    var calls = 0;
    final denied = await gateFor(const [PluginCapabilities.tools]).call(
      'chat.submit',
      {
        'invitation': 'call#0',
        'result': const <String, Object?>{'black': 4},
      },
    );
    expect(denied['ok'], isFalse);
    expect(denied['error'], contains('"chat.submit" capability'));

    PluginCapabilityGate granted({bool anchored = true}) =>
        PluginCapabilityGate(
          pluginId: 'dev.test.gate',
          manifest: manifestWith(const [PluginCapabilities.chatSubmit]),
          store: PluginDataStore(root: root.path),
          log: (_) {},
          pageContext: anchored
              ? () => const PluginPageContext(
                  conversationId: 'c1',
                  conversationTitle: '周末下棋',
                  callId: 'call-7',
                  messageIndex: 1,
                  params: {'pluginTurn': 0},
                  locale: 'zh-Hans',
                  invitation: 'call-7#0',
                )
              : null,
          submit: (pluginId, context, invitation, result) async {
            calls++;
            expect(pluginId, 'dev.test.gate');
            expect(context.callId, 'call-7');
            expect(invitation, 'call-7#0');
            expect(result['black'], 4);
            return <String, Object?>{
              'ok': true,
              'result': <String, Object?>{
                'accepted': true,
                'duplicate': false,
                'invitation': 'call-7#1',
              },
            };
          },
        );

    final accepted = await granted().call('chat.submit', {
      'invitation': 'call-7#0',
      'result': const <String, Object?>{'black': 4},
    });
    expect(accepted['ok'], isTrue);
    expect((accepted['result']! as Map)['invitation'], 'call-7#1');
    expect(calls, 1);

    // The pieces of the call itself: everything missing is named.
    final blank = await granted().call('chat.submit', {
      'invitation': '   ',
      'result': const <String, Object?>{},
    });
    expect(blank['error'], contains('invitation is required'));
    final notObject = await granted().call('chat.submit', {
      'invitation': 'call-7#0',
      'result': 'black 4',
    });
    expect(notObject['error'], contains('result must be an object'));
    final unanchored = await granted(anchored: false).call('chat.submit', {
      'invitation': 'call-7#0',
      'result': const <String, Object?>{},
    });
    expect(unanchored['error'], contains('not anchored to a tool call'));
    final unwired =
        await PluginCapabilityGate(
          pluginId: 'dev.test.gate',
          manifest: manifestWith(const [PluginCapabilities.chatSubmit]),
          store: PluginDataStore(root: root.path),
          log: (_) {},
          pageContext: () => const PluginPageContext(
            conversationId: 'c1',
            conversationTitle: '',
            callId: 'call-7',
            messageIndex: 1,
            params: <String, Object?>{},
            locale: 'en',
          ),
        ).call('chat.submit', {
          'invitation': 'call-7#0',
          'result': const <String, Object?>{},
        });
    expect(unwired['error'], contains('not wired on this surface'));
    expect(calls, 1);
  });
}
