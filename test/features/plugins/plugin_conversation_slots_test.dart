import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/plugins/plugin_catalog.dart';
import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:Cuplivo/core/services/plugins/plugin_summary.dart';
import 'package:Cuplivo/core/services/plugins/plugin_web_client.dart';
import 'package:Cuplivo/features/plugins/providers/plugin_provider.dart';
import 'package:Cuplivo/features/plugins/widgets/plugin_footer_slot.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../support/fake_plugin_engine.dart';

final class _SlotChat extends ChatService {
  String? _current;
  final Map<String, Conversation> _conversations = <String, Conversation>{};

  void show(String id, String title) {
    _current = id;
    _conversations[id] = Conversation(id: id, title: title);
    notifyListeners();
  }

  void clear() {
    _current = null;
    notifyListeners();
  }

  @override
  String? get currentConversationId => _current;

  @override
  Conversation? getConversation(String id) => _conversations[id];
}

/// A provider whose plugin list and client are fixed by the test; scanning the
/// folder and the real client's file reads happen outside the widget's fake
/// async.
final class _SlotProvider extends PluginProvider {
  _SlotProvider(this._client)
    : super(directoryLoader: () async => Directory.systemTemp);

  final PluginWebClient _client;
  int revision = 0;

  @override
  PluginWebClient? get client => _client;

  @override
  Future<List<String>> pluginsForSlot(String slot) async => const ['cpl-slot'];

  @override
  int get generatedRevision => revision;

  @override
  int slotRevision(String pluginId, String slot) => revision;

  void bump() {
    revision++;
    notifyListeners();
  }
}

Widget _app(_SlotProvider provider, _SlotChat chat, Widget child) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<PluginProvider>.value(value: provider),
        ChangeNotifierProvider<ChatService>.value(value: chat),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(body: child),
      ),
    );

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late FakePluginEngine engine;
  late PluginWebClient client;
  late _SlotProvider provider;
  late _SlotChat chat;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('plugin_slots_test');
    final plugins = Directory(p.join(root.path, 'plugins'));
    final dir = Directory(p.join(plugins.path, 'cpl-slot'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'plugin.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 1,
        'id': 'cpl-slot',
        'name': 'Slot',
        'description': 'test',
        'version': '0.1.0',
        'api': 1,
        'runtime': 'js',
        'entry': 'main.js',
        'capabilities': ['footer', 'storage'],
        'contributes': {
          'slots': [
            {'slot': 'sidebar.footer'},
            {'slot': 'composer.header'},
            {'slot': 'composer.footer'},
          ],
        },
      }),
    );
    await File(p.join(dir.path, 'main.js')).writeAsString(
      'function render() { return "root = Text(text=\\"ok\\")"; }',
    );
    engine = FakePluginEngine(
      key: const PluginRuntimeKey(pluginId: 'cpl-slot'),
    );
    engine.renderSource = (script) {
      if (script.contains('conv-a')) {
        return 'ui 1 catalog "kelivo.native/1"\n'
            'root = Text(text="tree conv-a")';
      }
      if (script.contains('conv-b')) {
        return 'ui 1 catalog "kelivo.native/1"\n'
            'root = Text(text="tree conv-b")';
      }
      return 'ui 1 catalog "kelivo.native/1"\n'
          'root = Text(text="tree no conversation")';
    };
    client = PluginWebClient(
      catalog: PluginCatalog(directory: plugins),
      storeRoot: (_) => p.join(root.path, 'store'),
      mountView: (_) async => engine,
    );
    // Create the runtime before the widget test starts its fake async: the
    // client's first render reads plugin.json/main.js from disk, which a
    // `testWidgets` body cannot await.
    await client.render('cpl-slot', slot: 'sidebar.footer');
    provider = _SlotProvider(client)
      ..installed = const <PluginSummary>[
        PluginSummary(
          id: 'cpl-slot',
          name: 'Slot',
          description: 'test',
          installed: true,
          enabled: true,
          availableBuiltin: false,
          capabilities: ['footer', 'storage'],
          slots: ['sidebar.footer', 'composer.header', 'composer.footer'],
        ),
      ];
    chat = _SlotChat()..show('conv-a', 'Title A');
  });

  tearDown(() async {
    provider.dispose();
    chat.dispose();
    await client.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets('the footer follows the conversation and hands it to render', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(provider, chat, const PluginFooterSlot(slot: 'sidebar.footer')),
    );
    await _settle(tester);
    expect(find.text('tree conv-a'), findsOneWidget);
    final first = engine.scripts.last;
    expect(first, contains('conversationId'));
    expect(first, contains('conv-a'));
    expect(first, contains('Title A'));

    chat.show('conv-b', 'Title B');
    await tester.pump();
    expect(
      find.text('tree conv-a'),
      findsNothing,
      reason: 'switching conversations hides the old tree immediately',
    );
    await _settle(tester);
    expect(find.text('tree conv-b'), findsOneWidget);
    expect(find.text('tree conv-a'), findsNothing);
    final second = engine.scripts.last;
    expect(second, contains('conv-b'));
    expect(second, contains('Title B'));
    expect(second, isNot(contains('conv-a')));
    expect(engine.loads, 1, reason: 'the page is never reloaded for a switch');

    chat.clear();
    await tester.pump();
    await _settle(tester);
    final none = engine.scripts.last;
    expect(
      none,
      isNot(contains('conversationId')),
      reason: 'no conversation means the key is omitted, not an empty string',
    );
    expect(none, isNot(contains('conversationTitle')));
    expect(find.text('tree no conversation'), findsOneWidget);
    await client.dispose();
  });

  testWidgets('a revision refresh keeps the current conversation inputs', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(provider, chat, const PluginFooterSlot(slot: 'sidebar.footer')),
    );
    await _settle(tester);
    expect(find.text('tree conv-a'), findsOneWidget);
    final before = engine.scripts.length;

    provider.bump();
    await tester.pump();
    await _settle(tester);
    expect(engine.scripts.length, greaterThan(before));
    expect(engine.scripts.last, contains('conv-a'));
    expect(find.text('tree conv-a'), findsOneWidget);
    expect(engine.loads, 1);
    await client.dispose();
  });

  testWidgets(
    'a global slot ignores a conversation switch and keeps its surface',
    (tester) async {
      provider.installed = const <PluginSummary>[
        PluginSummary(
          id: 'cpl-slot',
          name: 'Slot',
          description: 'test',
          installed: true,
          enabled: true,
          availableBuiltin: false,
          capabilities: ['footer', 'storage'],
          slots: ['sidebar.footer', 'composer.header', 'composer.footer'],
          slotScopes: {'sidebar.footer': PluginSlotScope.global},
        ),
      ];
      await tester.pumpWidget(
        _app(provider, chat, const PluginFooterSlot(slot: 'sidebar.footer')),
      );
      await _settle(tester);
      expect(find.text('tree no conversation'), findsOneWidget);
      expect(
        engine.scripts.last,
        isNot(contains('conversationId')),
        reason: 'a global slot never receives conversation inputs',
      );
      final rendersBefore = engine.scripts
          .where((script) => script.contains('__cuplivo.render'))
          .length;

      chat.show('conv-b', 'Title B');
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        find.text('tree no conversation'),
        findsOneWidget,
        reason: 'the global tree is kept, not replaced by loading',
      );
      await _settle(tester);
      expect(
        engine.scripts
            .where((script) => script.contains('__cuplivo.render'))
            .length,
        rendersBefore,
        reason: 'a conversation switch must not render a global plugin again',
      );
      expect(find.text('tree no conversation'), findsOneWidget);
      expect(engine.loads, 1);

      // Generated/timer refreshes still redraw it, still without session data.
      provider.bump();
      await tester.pump();
      await _settle(tester);
      expect(
        engine.scripts
            .where((script) => script.contains('__cuplivo.render'))
            .length,
        rendersBefore + 1,
      );
      expect(engine.scripts.last, isNot(contains('conversationId')));
      expect(engine.scripts.last, isNot(contains('conversationTitle')));
      expect(find.text('tree no conversation'), findsOneWidget);
      await client.dispose();
    },
  );

  testWidgets('a non-session slot never receives conversation keys', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(provider, chat, const PluginFooterSlot(slot: 'settings.section')),
    );
    await _settle(tester);
    expect(engine.scripts.last, isNot(contains('conversationId')));
    expect(engine.scripts.last, isNot(contains('conversationTitle')));
    await client.dispose();
  });

  testWidgets('the footer still renders when no ChatService is in the tree', (
    tester,
  ) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<PluginProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: const Scaffold(body: PluginFooterSlot(slot: 'sidebar.footer')),
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('tree no conversation'), findsOneWidget);
    expect(engine.scripts.last, isNot(contains('conversationId')));
    await client.dispose();
  });
}
