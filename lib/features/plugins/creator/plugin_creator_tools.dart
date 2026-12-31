/// The three tools the creator kit adds while its local switch is on.
///
/// One switch, three tools: the assistant's `localToolIds` carries
/// `plugin_creator`, and this set is what that id adds. Naming them here rather
/// than scattering string literals keeps the definitions, the handler and the
/// tool card reading the same words. Files are written with the ordinary
/// workspace file tools, not a creator-specific writer.
abstract final class PluginCreatorToolNames {
  const PluginCreatorToolNames._();

  static const String create = 'plugin_new';
  static const String tryRun = 'plugin_try';
  static const String install = 'plugin_install';

  static const Set<String> all = {create, tryRun, install};
}

/// The three schemas, in the order the prompt teaches them.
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
          'Start a plugin draft. To change a plugin that is already installed, '
          'call plugin_new(from: "<id>"): it copies the installed code and '
          'manifest into a draft under /plugins/.drafts with the same plugin '
          'id and version. Then edit the draft files with write_file/edit_file, '
          'run plugin_try, and finish with plugin_install — that one approval '
          'replaces the installed code and keeps its data. To make a new '
          'plugin, pass template, id and name instead. Returns a draftId and '
          'the draft path; plugin_try and plugin_install take the draftId.',
      'parameters': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'from': <String, dynamic>{
            'type': 'string',
            'description':
                'An installed plugin id to edit. Its code and manifest are '
                'copied into the draft with the same id and version; use this '
                'instead of template, id and name.',
          },
          'template': <String, dynamic>{
            'type': 'string',
            'enum': <String>['footer', 'panel'],
            'description':
                'For a new plugin only. footer: one line at the bottom of the '
                'sidebar (slot sidebar.footer, scope global). panel: a page '
                'the user opens from Settings.',
          },
          'id': <String, dynamic>{
            'type': 'string',
            'description':
                'For a new plugin only. Plugin id: lowercase words with '
                'dashes, at most 64 chars, for example daily-tokens.',
          },
          'name': <String, dynamic>{
            'type': 'string',
            'description':
                'For a new plugin only. The name the plugin list shows.',
          },
        },
        'required': <String>[],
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
            'enum': <String>[
              'sidebar.footer',
              'composer.header',
              'composer.footer',
            ],
            'description':
                'Which session slot to draw: sidebar.footer (bottom of the '
                'sidebar), composer.header (above the input) or composer.footer '
                '(below it). Defaults to sidebar.footer.',
          },
          'inputs': <String, dynamic>{
            'type': 'object',
            'description':
                'Values plugin_try passes to render() verbatim. Optional. At '
                'runtime a conversation-scope slot adds conversationId and '
                'conversationTitle; a global slot never receives them, and '
                'keeps its surface across a conversation switch.',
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
