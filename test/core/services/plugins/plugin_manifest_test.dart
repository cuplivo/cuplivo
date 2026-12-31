import 'package:Cuplivo/core/services/plugins/plugin_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> validJson() => {
  'schema': 1,
  'id': 'dev.test.usage-meter',
  'name': {'en': 'Usage meter', 'zh': '用量计'},
  'description': {'en': '独立用量面板', 'zh': '独立用量面板'},
  'version': '0.1.0',
  'api': 1,
  'runtime': 'js',
  'entry': 'main.js',
  'capabilities': ['panel', 'tools', 'storage'],
  'tools': [
    {
      'name': 'usage_report',
      'description': 'Report usage',
      'parameters': {'type': 'object', 'properties': {}},
    },
  ],
  'panel': {
    'title': {'en': 'Usage meter'},
  },
};

void main() {
  test('parses a valid manifest and qualifies tool names', () {
    final manifest = PluginManifest.fromJson(validJson());
    expect(manifest.id, 'dev.test.usage-meter');
    expect(manifest.displayName('zh'), '用量计');
    expect(manifest.icon, isEmpty);
    expect(manifest.has(PluginCapabilities.panel), isTrue);
    expect(manifest.tools, hasLength(1));
    expect(
      pluginFunctionName(manifest.id, manifest.tools.single.name),
      'plg__dev_test_usage_meter__usage_report',
    );
  });

  test('a tool card needs a page and only opens a side panel', () {
    final json = validJson();
    json['tools'] = [
      {
        'name': 'new_game',
        'description': 'Start a game',
        'parameters': {'type': 'object', 'properties': {}},
        'card': {'title': '黑白棋', 'subtitle': '轮到你', 'open': 'side-panel'},
        'page': 'ui/index.html',
      },
    ];
    final manifest = PluginManifest.fromJson(json);
    final tool = manifest.tools.single;
    expect(tool.card?.title, '黑白棋');
    expect(tool.card?.subtitle, '轮到你');
    expect(tool.page, 'ui/index.html');

    final noPage = validJson();
    noPage['tools'] = [
      {
        'name': 'new_game',
        'description': 'Start a game',
        'parameters': {'type': 'object', 'properties': {}},
        'card': {'title': '黑白棋', 'open': 'side-panel'},
      },
    ];
    expect(() => PluginManifest.fromJson(noPage), throwsFormatException);

    final badOpen = validJson();
    badOpen['tools'] = [
      {
        'name': 'new_game',
        'description': 'Start a game',
        'parameters': {'type': 'object', 'properties': {}},
        'card': {'title': '黑白棋', 'open': 'window'},
        'page': 'ui/index.html',
      },
    ];
    expect(() => PluginManifest.fromJson(badOpen), throwsFormatException);
  });

  test('wait accepts "user" only, and needs the page that answers it', () {
    final json = validJson();
    json['tools'] = [
      {
        'name': 'wait',
        'description': 'Open the board and wait for the user',
        'parameters': {'type': 'object', 'properties': {}},
        'card': {'title': '轮到你', 'subtitle': '', 'open': 'side-panel'},
        'page': 'ui/index.html',
        'wait': 'user',
      },
    ];
    final tool = PluginManifest.fromJson(json).tools.single;
    expect(tool.wait, 'user');
    expect(tool.waitsForUser, isTrue);

    // A second value would be a wait the host cannot honour.
    final wrongValue = validJson();
    wrongValue['tools'] = [
      {
        'name': 'wait',
        'description': 'Wait for something',
        'parameters': {'type': 'object', 'properties': {}},
        'page': 'ui/index.html',
        'wait': 'page',
      },
    ];
    expect(
      () => PluginManifest.fromJson(wrongValue),
      throwsFormatException,
      reason: 'only "user" is a wait the host knows how to end',
    );

    // A blocking call with no page has nobody to answer it.
    final noPage = validJson();
    noPage['tools'] = [
      {
        'name': 'wait',
        'description': 'Wait for the user',
        'parameters': {'type': 'object', 'properties': {}},
        'wait': 'user',
      },
    ];
    expect(() => PluginManifest.fromJson(noPage), throwsFormatException);

    // A tool that does not declare it never blocks.
    final plain = PluginManifest.fromJson(validJson()).tools.single;
    expect(plain.wait, isNull);
    expect(plain.waitsForUser, isFalse);
  });

  test('rejects dot-dot ids and unsafe entries', () {
    final badId = validJson()..['id'] = 'dev..evil';
    expect(() => PluginManifest.fromJson(badId), throwsFormatException);

    final badEntry = validJson()..['entry'] = '../main.js';
    expect(() => PluginManifest.fromJson(badEntry), throwsFormatException);
  });

  test('rejects an http allowlist without the http capability', () {
    final json = validJson()
      ..['http'] = {
        'allow': ['api.example.com'],
      };
    expect(() => PluginManifest.fromJson(json), throwsFormatException);
  });

  test('rejects a tool without the tools capability', () {
    final json = validJson()..['capabilities'] = ['panel'];
    expect(() => PluginManifest.fromJson(json), throwsFormatException);
  });

  test('accepts only the js runtime', () {
    // The Lua interpreter was replaced by a real engine (U-Runtime-WebView):
    // a tiny render cost 2 s there, so a drawn UI could not exist. `lua` is
    // refused rather than carried as a second runtime this branch must keep
    // honest, and it has no users to migrate.
    for (final runtime in const ['wasm', 'lua']) {
      expect(
        () => PluginManifest.fromJson(validJson()..['runtime'] = runtime),
        throwsA(isA<FormatException>()),
        reason: 'only js is a runtime',
      );
    }
    expect(
      PluginManifest.fromJson(validJson()..['runtime'] = 'js').runtime,
      'js',
    );
  });

  test('contributes declares slots, actions, prompts and theme tokens', () {
    final json = validJson()
      ..['capabilities'] = [
        PluginCapabilities.panel,
        PluginCapabilities.tools,
        PluginCapabilities.storage,
        PluginCapabilities.footer,
        PluginCapabilities.theme,
      ]
      ..['contributes'] = {
        'slots': [
          {
            'slot': 'sidebar.footer',
            'refresh': {'visibleEverySec': 60},
          },
          {
            'slot': 'selection.actions',
            'actions': [
              {
                'id': 'lookup',
                'title': {'zh': '查词', 'en': 'Look up'},
                'icon': 'lookup.svg',
              },
            ],
          },
        ],
        'prompt': [
          {'id': 'glossary', 'text': '解释时优先用中文。'},
        ],
      }
      ..['theme'] = {'boldColor': '#7aa2f7', 'bubblePadding': 12};

    final manifest = PluginManifest.fromJson(json);
    expect(manifest.slots, hasLength(2));
    expect(manifest.slots.first.slot, 'sidebar.footer');
    expect(manifest.slots.first.refreshSeconds, 60);
    final lookup = manifest.slots.last.actions.single;
    expect(lookup.id, 'lookup');
    expect(lookup.title('zh'), '查词');
    expect(manifest.prompts.single.text, '解释时优先用中文。');
    expect(manifest.themeTokens['boldColor'], '#7aa2f7');
  });

  test('contributes refuses unknown slots and empty action lists', () {
    final unknown = validJson()
      ..['contributes'] = {
        'slots': [
          {'slot': 'chat.header'},
        ],
      };
    expect(() => PluginManifest.fromJson(unknown), throwsFormatException);

    final noActions = validJson()
      ..['contributes'] = {
        'slots': [
          {'slot': 'selection.actions', 'actions': <Object>[]},
        ],
      };
    expect(() => PluginManifest.fromJson(noActions), throwsFormatException);
  });

  test('theme tokens need the theme capability and a scalar value', () {
    final noCapability = validJson()..['theme'] = {'boldColor': '#fff'};
    expect(() => PluginManifest.fromJson(noCapability), throwsFormatException);

    final badValue = validJson()
      ..['capabilities'] = [
        PluginCapabilities.panel,
        PluginCapabilities.tools,
        PluginCapabilities.storage,
        PluginCapabilities.theme,
      ]
      ..['theme'] = {
        'boldColor': {'nested': true},
      };
    expect(() => PluginManifest.fromJson(badValue), throwsFormatException);
  });

  test('a description is required and stays short', () {
    expect(
      () => PluginManifest.fromJson(validJson()..remove('description')),
      throwsFormatException,
    );
    final long = validJson()..['description'] = 'x' * 81;
    expect(() => PluginManifest.fromJson(long), throwsFormatException);

    final short = validJson()..['description'] = '中文一句话';
    expect(PluginManifest.fromJson(short).displayDescription('zh'), '中文一句话');
  });

  test('the capability set is frozen, and each addition is deliberate', () {
    // The set was frozen at seventeen in round 4+5. A11c added an eighteenth
    // (`chat.submit`) and A11g removed it again: a page no longer writes into a
    // finished result, it answers the call still blocking on it.
    expect(PluginCapabilities.all, hasLength(17));
    expect(PluginCapabilities.all, contains('llm'));
    expect(PluginCapabilities.all, isNot(contains('chat.submit')));
    for (final name in const [
      'chat.read',
      'chat.write',
      'events',
      'notify',
      'secrets',
      'theme',
    ]) {
      expect(PluginCapabilities.all, contains(name));
    }

    final json = validJson()
      ..['capabilities'] = [
        PluginCapabilities.panel,
        PluginCapabilities.tools,
        PluginCapabilities.storage,
        PluginCapabilities.chatRead,
        PluginCapabilities.chatWrite,
        PluginCapabilities.events,
        PluginCapabilities.notify,
        PluginCapabilities.secrets,
        PluginCapabilities.theme,
      ];
    final manifest = PluginManifest.fromJson(json);
    expect(manifest.has(PluginCapabilities.chatWrite), isTrue);
    expect(manifest.has(PluginCapabilities.theme), isTrue);

    final unknown = validJson()
      ..['capabilities'] = [PluginCapabilities.storage, 'telepathy'];
    expect(() => PluginManifest.fromJson(unknown), throwsFormatException);
  });

  test('an icon is the plugin\'s own svg, not a bundled glyph name', () {
    expect(PluginManifest.fromJson(validJson()).icon, isEmpty);

    final json = validJson()..['icon'] = 'icon.svg';
    expect(PluginManifest.fromJson(json).icon, 'icon.svg');

    // A name would mean the host has to ship every icon; refuse it.
    final name = validJson()..['icon'] = 'gauge';
    expect(() => PluginManifest.fromJson(name), throwsFormatException);

    final escapes = validJson()..['icon'] = '../icon.svg';
    expect(() => PluginManifest.fromJson(escapes), throwsFormatException);
  });

  test('accepts a workspace plugin and requires its ui', () {
    final json = <String, dynamic>{
      'schema': 1,
      'id': 'dev.test.focus',
      'name': {'en': 'Focus board'},
      'description': '专注看板',
      'version': '0.1.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      'icon': 'icon.svg',
      'capabilities': ['workspace', 'storage'],
      'ui': 'ui/index.html',
    };
    final manifest = PluginManifest.fromJson(json);
    expect(manifest.ui, 'ui/index.html');
    expect(manifest.has(PluginCapabilities.workspace), isTrue);

    final missingUi = Map<String, dynamic>.from(json)..remove('ui');
    expect(() => PluginManifest.fromJson(missingUi), throwsFormatException);

    final noCapability = Map<String, dynamic>.from(json)
      ..['capabilities'] = ['storage'];
    expect(() => PluginManifest.fromJson(noCapability), throwsFormatException);
  });

  test('a page opens either in a panel or in a workspace, exactly one', () {
    Map<String, dynamic> withPage(List<String> capabilities) =>
        <String, dynamic>{
          'schema': 1,
          'id': 'cpl-page',
          'name': 'Page',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'capabilities': capabilities,
          'ui': 'ui/index.html',
        };

    expect(
      PluginManifest.fromJson(withPage(<String>['panel', 'storage'])).ui,
      'ui/index.html',
    );
    expect(
      PluginManifest.fromJson(
        withPage(<String>['workspace', 'storage']),
      ).has(PluginCapabilities.workspace),
      isTrue,
    );
    // Both: the same document would be reachable two ways, which is exactly
    // the shape that made every page full-window by accident.
    expect(
      () => PluginManifest.fromJson(withPage(<String>['panel', 'workspace'])),
      throwsFormatException,
    );
    // Neither: the page would ship unreachable.
    expect(
      () => PluginManifest.fromJson(withPage(<String>['storage'])),
      throwsFormatException,
    );
  });

  test('gates the background interval behind its capability', () {
    final withoutCapability = validJson()..['backgroundIntervalSeconds'] = 60;
    expect(
      () => PluginManifest.fromJson(withoutCapability),
      throwsFormatException,
    );

    final valid = validJson()
      ..['capabilities'] = ['panel', 'tools', 'background']
      ..['backgroundIntervalSeconds'] = 30;
    expect(PluginManifest.fromJson(valid).backgroundIntervalSeconds, 30);

    final tooShort = validJson()
      ..['capabilities'] = ['panel', 'tools', 'background']
      ..['backgroundIntervalSeconds'] = 5;
    expect(() => PluginManifest.fromJson(tooShort), throwsFormatException);
  });

  test('footer requires storage because its GenUI is file-backed', () {
    final noStorage = validJson()..['capabilities'] = ['panel', 'footer'];
    expect(() => PluginManifest.fromJson(noStorage), throwsFormatException);

    final valid = validJson()
      ..['capabilities'] = ['panel', 'tools', 'storage', 'footer'];
    expect(
      PluginManifest.fromJson(valid).has(PluginCapabilities.footer),
      isTrue,
    );
  });

  test('the eleven slots name the three conversation surfaces', () {
    expect(PluginSlotNames.all, hasLength(11));
    expect(
      PluginSlotNames.all,
      containsAll(<String>[
        'sidebar.footer',
        'composer.header',
        'composer.footer',
      ]),
    );
    expect(PluginSlotNames.all, isNot(contains('chat.footer')));
    expect(PluginSlotNames.sessionSlots, <String>{
      'sidebar.footer',
      'composer.header',
      'composer.footer',
    });
  });

  test('a session slot requires the footer capability', () {
    for (final slot in PluginSlotNames.sessionSlots) {
      final withoutFooter = validJson()
        ..['capabilities'] = ['panel', 'tools', 'storage']
        ..['contributes'] = {
          'slots': [
            {'slot': slot},
          ],
        };
      expect(
        () => PluginManifest.fromJson(withoutFooter),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('requires the "footer" capability'),
          ),
        ),
        reason: '$slot must be gated by footer',
      );
      final withFooter = validJson()
        ..['capabilities'] = ['panel', 'tools', 'storage', 'footer']
        ..['contributes'] = {
          'slots': [
            {'slot': slot},
          ],
        };
      expect(PluginManifest.fromJson(withFooter).slots.single.slot, slot);
    }
  });

  test('a slot scope defaults to conversation and accepts global', () {
    final json = validJson()
      ..['capabilities'] = ['panel', 'tools', 'storage', 'footer']
      ..['contributes'] = {
        'slots': [
          {'slot': 'sidebar.footer'},
          {'slot': 'composer.header', 'scope': 'global'},
          {'slot': 'composer.footer', 'scope': 'conversation'},
        ],
      };
    final manifest = PluginManifest.fromJson(json);
    expect(manifest.slots[0].scope, PluginSlotScope.conversation);
    expect(manifest.slots[1].scope, PluginSlotScope.global);
    expect(manifest.slots[2].scope, PluginSlotScope.conversation);
  });

  test('an unknown slot scope is refused', () {
    final json = validJson()
      ..['capabilities'] = ['panel', 'tools', 'storage', 'footer']
      ..['contributes'] = {
        'slots': [
          {'slot': 'sidebar.footer', 'scope': 'session'},
        ],
      };
    expect(
      () => PluginManifest.fromJson(json),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('unknown scope'),
        ),
      ),
    );
  });

  test('a UI locale tag finds the manifest entry', () {
    final manifest = PluginManifest.fromJson(validJson());
    expect(manifest.displayName('zh'), '用量计');
    // The UI hands over a BCP-47 tag, not a bare language.
    expect(manifest.displayName('zh-Hans-CN'), '用量计');
    expect(manifest.displayName('zh-Hant-TW'), '用量计');
    expect(manifest.displayName('en-US'), 'Usage meter');
    expect(manifest.displayDescription('zh-Hans-CN'), '独立用量面板');
    expect(manifest.displayName('de-DE'), 'Usage meter');
  });

  test('a string schema or api is refused instead of normalised', () {
    Map<String, Object?> base() => <String, Object?>{
      'schema': 1,
      'id': 'cpl-x',
      'name': 'X',
      'description': 'd',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
    };

    expect(
      () => PluginManifest.fromJson(base()..['schema'] = '2'),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => PluginManifest.fromJson(base()..['api'] = '2'),
      throwsA(isA<FormatException>()),
    );
  });

  test('sync.merge declares per-path reconciliation', () {
    Map<String, Object?> base() => <String, Object?>{
      'schema': 1,
      'id': 'cpl-x',
      'name': 'X',
      'description': 'd',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
    };

    final manifest = PluginManifest.fromJson(
      base()
        ..['sync'] = {
          'merge': [
            {
              'path': 'data/ledger/**',
              'mode': 'union',
              'recordKey': ['at', 'conversation'],
              'recordClock': 'updatedAt',
            },
            {'path': 'data/config.json'},
          ],
        },
    );

    expect(manifest.mergeRules, hasLength(2));
    expect(
      manifest.mergeRuleFor('data/ledger/2026-11-29.json')?.mode,
      PluginMergeMode.union,
    );
    expect(
      manifest.mergeRuleFor('data/config.json')?.mode,
      PluginMergeMode.lww,
    );
    // An undeclared path stays last-writer-wins.
    expect(manifest.mergeRuleFor('data/words.json'), isNull);
  });

  test('a union rule without a record key is refused, not downgraded', () {
    Map<String, Object?> base() => <String, Object?>{
      'schema': 1,
      'id': 'cpl-x',
      'name': 'X',
      'description': 'd',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
    };

    expect(
      () => PluginManifest.fromJson(
        base()
          ..['sync'] = {
            'merge': [
              {'path': 'data/ledger/**', 'mode': 'union'},
            ],
          },
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => PluginManifest.fromJson(
        base()
          ..['sync'] = {
            'merge': [
              {'path': '../escape', 'mode': 'lww'},
            ],
          },
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('llm roles are what a plugin must declare to use a model', () {
    Map<String, Object?> withRoles(Object? roles) => <String, Object?>{
      'schema': 1,
      'id': 'cpl-roles',
      'name': 'Roles',
      'description': 'test',
      'version': '1.0.0',
      'api': 1,
      'runtime': 'js',
      'entry': 'main.js',
      'capabilities': ['llm'],
      'llm': {'roles': roles},
    };

    final parsed = PluginManifest.fromJson(
      withRoles([
        {
          'id': 'define',
          'title': {'zh': '释义与词源', 'en': 'Definition & origin'},
          'hint': {'zh': '每存一个词调用一次'},
        },
      ]),
    );
    expect(parsed.modelRoles, hasLength(1));
    expect(parsed.modelRoles.single.title('zh'), '释义与词源');
    expect(parsed.modelRoles.single.hintFor('zh'), '每存一个词调用一次');

    // The capability without a purpose leaves "which model pays" unanswerable.
    expect(
      () => PluginManifest.fromJson(withRoles(const [])),
      throwsA(isA<FormatException>()),
    );
    // A role needs a nameable id and a title, and two of them cannot share one.
    expect(
      () => PluginManifest.fromJson(
        withRoles([
          {
            'title': {'en': 'x'},
          },
        ]),
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => PluginManifest.fromJson(
        withRoles([
          {'id': 'Define'},
        ]),
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => PluginManifest.fromJson(
        withRoles([
          {
            'id': 'a',
            'title': {'en': 'A'},
          },
          {
            'id': 'a',
            'title': {'en': 'B'},
          },
        ]),
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('union without a record clock is refused', () {
    Map<String, Object?> manifest(Map<String, Object?> rule) =>
        <String, Object?>{
          'schema': 1,
          'id': 'cpl-ledger',
          'name': 'Ledger',
          'description': 'test',
          'version': '1.0.0',
          'api': 1,
          'runtime': 'js',
          'entry': 'main.js',
          'sync': {
            'merge': [rule],
          },
        };

    expect(
      PluginManifest.fromJson(
        manifest({
          'path': 'data/ledger/**',
          'mode': 'union',
          'recordKey': ['at'],
          'recordClock': 'updatedAt',
        }),
      ).mergeRules.single.recordClock,
      'updatedAt',
    );
    // Without a clock there is no rule between two versions of one record; the
    // merge would keep both and call it a merge.
    expect(
      () => PluginManifest.fromJson(
        manifest({
          'path': 'data/ledger/**',
          'mode': 'union',
          'recordKey': ['at'],
        }),
      ),
      throwsA(isA<FormatException>()),
    );
  });
}
