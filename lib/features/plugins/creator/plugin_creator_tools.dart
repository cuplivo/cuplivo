/// The four tools the creator kit adds while its local switch is on.
///
/// One switch, four tools: the assistant's `localToolIds` carries
/// `plugin_creator`, and this set is what that id adds. Naming them here rather
/// than scattering string literals keeps the definitions, the handler and the
/// tool card reading the same words.
abstract final class PluginCreatorToolNames {
  const PluginCreatorToolNames._();

  static const String create = 'plugin_new';
  static const String write = 'plugin_write';
  static const String tryRun = 'plugin_try';
  static const String install = 'plugin_install';

  static const Set<String> all = {create, write, tryRun, install};
}

/// The four schemas, in the order the prompt teaches them.
///
/// The descriptions are the model's contract: they name the arguments, what a
/// call returns, and — for `plugin_try` — what a dry run refuses. They are not
/// localized on purpose: the model reads them, not the user.
List<Map<String, dynamic>>
pluginCreatorToolDefinitions() => <Map<String, dynamic>>[
  <String, dynamic>{
    'type': 'function',
    'function': <String, dynamic>{
      'name': PluginCreatorToolNames.create,
      'description':
          'Start a plugin draft from a template. Returns a draftId that '
          'plugin_write, plugin_try and plugin_install take. A footer '
          'plugin draws one line in the chat; a panel plugin opens a page '
          'of its own from Settings.',
      'parameters': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'template': <String, dynamic>{
            'type': 'string',
            'enum': <String>['footer', 'panel'],
            'description':
                'footer: one line under a chat. panel: a page the user '
                'opens from Settings.',
          },
          'id': <String, dynamic>{
            'type': 'string',
            'description':
                'Plugin id: lowercase words with dashes, at most 64 chars, '
                'for example daily-tokens.',
          },
          'name': <String, dynamic>{
            'type': 'string',
            'description': 'The name the plugin list shows.',
          },
        },
        'required': <String>['template', 'id', 'name'],
      },
    },
  },
  <String, dynamic>{
    'type': 'function',
    'function': <String, dynamic>{
      'name': PluginCreatorToolNames.write,
      'description':
          'Replace one file of a plugin draft. plugin.json is checked '
          'against the plugin rules before it is saved, and the error '
          'names the rule that failed. Allowed paths: plugin.json, '
          'main.js, ui/index.html, icon.svg.',
      'parameters': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'draftId': <String, dynamic>{
            'type': 'string',
            'description': 'The id plugin_new returned.',
          },
          'path': <String, dynamic>{
            'type': 'string',
            'enum': <String>[
              'plugin.json',
              'main.js',
              'ui/index.html',
              'icon.svg',
            ],
          },
          'content': <String, dynamic>{
            'type': 'string',
            'description': 'The whole file. There is no append and no patch.',
          },
        },
        'required': <String>['draftId', 'path', 'content'],
      },
    },
  },
  <String, dynamic>{
    'type': 'function',
    'function': <String, dynamic>{
      'name': PluginCreatorToolNames.tryRun,
      'description':
          'Run a draft once and return one line: what it would draw, or '
          'the first thing that failed. The run has only log, clock and a '
          'temporary store; network, model calls, theme changes and chat '
          'access are denied. It is cut off after 10 seconds.',
      'parameters': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'draftId': <String, dynamic>{
            'type': 'string',
            'description': 'The id plugin_new returned.',
          },
          'slot': <String, dynamic>{
            'type': 'string',
            'enum': <String>['chat.footer'],
            'description': 'Which slot to draw. Only chat.footer exists.',
          },
          'inputs': <String, dynamic>{
            'type': 'object',
            'description': 'Values the slot passes to render(). Optional.',
          },
        },
        'required': <String>['draftId'],
      },
    },
  },
  <String, dynamic>{
    'type': 'function',
    'function': <String, dynamic>{
      'name': PluginCreatorToolNames.install,
      'description':
          'Install a draft after the user approves its capabilities. The '
          'approval card lists every capability, model role and host in the '
          'manifest, so declare only what you use. Installing replaces an '
          'installed plugin with the same id and keeps its data.',
      'parameters': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'draftId': <String, dynamic>{
            'type': 'string',
            'description': 'The id plugin_new returned.',
          },
        },
        'required': <String>['draftId'],
      },
    },
  },
];
