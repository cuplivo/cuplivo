import 'dart:convert';

/// Capability names accepted in `plugin.json`.
///
/// The set was frozen at 17 (round 4+5): the ten the prototype carried, plus
/// the six that let a plugin read usage, speak, observe events, notify, keep
/// secrets and restyle the app. (`chat.submit`, an eighteenth added by A11c, was
/// removed by round A11g: a page no longer writes into a finished result — it
/// answers the call that is still blocking on it, which needs no grant.)
/// Grants happen once, at install; adding a capability in a later version asks
/// again.
abstract final class PluginCapabilities {
  static const String tools = 'tools';
  static const String panel = 'panel';
  static const String settings = 'settings';
  static const String storage = 'storage';
  static const String http = 'http';
  static const String workspace = 'workspace';
  static const String providers = 'providers';
  static const String usage = 'usage';
  static const String background = 'background';
  static const String footer = 'footer';

  /// Counts and usage only, never message bodies.
  static const String chatRead = 'chat.read';

  /// Send, rewrite or react on the user's behalf. Approval per call.
  static const String chatWrite = 'chat.write';

  /// A whitelist of domain events; payloads carry no message text.
  static const String events = 'events';
  static const String notify = 'notify';

  /// Key names and "is set" only; values never cross into Lua.
  static const String secrets = 'secrets';

  /// Whitelisted design tokens, type-checked against the token registry.
  static const String theme = 'theme';

  /// Ask the model the user already configured for a short answer.
  ///
  /// The seventeenth capability, and the first that spends the user's tokens:
  /// one call is one request, bounded by the dispatch budget, and a plugin
  /// without it gets a refusal rather than a silent empty string.
  static const String llm = 'llm';

  static const Set<String> all = {
    tools,
    panel,
    settings,
    storage,
    http,
    workspace,
    providers,
    usage,
    background,
    footer,
    chatRead,
    chatWrite,
    events,
    notify,
    secrets,
    theme,
    llm,
  };
}

/// The prefix every model-facing plugin tool id starts with. Export code uses
/// it to keep plugin ids out of a Kelivo assistant payload.
const String pluginToolPrefix = 'plg__';

/// The id/tool subset the host publishes to a model.
///
/// `plg__` is deliberately not a valid built-in/MCP prefix, and the plugin id
/// is flattened so a name is a single provider-safe identifier.
String pluginFunctionName(String pluginId, String toolName) {
  final id = pluginId.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');
  final tool = toolName.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');
  return '$pluginToolPrefix${id}__$tool';
}

/// Every tool id belonging to one plugin, including one the manifest no longer
/// declares. A whole-suite switch uses this to remove stale ids too.
String pluginToolFamily(String pluginId) {
  final id = pluginId.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');
  return '$pluginToolPrefix${id}__';
}

class PluginToolSpec {
  const PluginToolSpec({
    required this.name,
    required this.description,
    required this.parameters,
    this.approval = false,
    this.card,
    this.page,
    this.wait,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parameters;
  final bool approval;

  /// Present when this tool's result gets a "open page" entry. The host draws
  /// the entry; the plugin declares its copy and where it opens.
  final PluginToolCardSpec? card;

  /// Plugin-relative page path opened by [card]. Required when [card] is set.
  final String? page;

  /// Blocks this call until the page answers (`"user"` is the only value).
  ///
  /// Declared by the author, never chosen by the model: a model that could ask
  /// to be suspended would be deciding how long a generation may sit still.
  /// When set, the tool's result **is** what the page hands back — the call has
  /// not finished until the user acted, so the context has not moved on either.
  final String? wait;

  bool get waitsForUser => wait == 'user';

  Map<String, dynamic> toModelDefinition(
    String pluginId, {
    String? pluginName,
  }) => {
    'type': 'function',
    'function': {
      'name': pluginFunctionName(pluginId, name),
      'description': [
        if (pluginName != null && pluginName.isNotEmpty)
          '[plugin: $pluginName]',
        description,
      ].join(' '),
      'parameters': parameters,
    },
  };
}

/// The optional tool-result card declaration.
class PluginToolCardSpec {
  const PluginToolCardSpec({
    required this.title,
    required this.subtitle,
    required this.open,
  });

  final String title;
  final String subtitle;

  /// Only `side-panel` today. The phone maps it to a full-screen route; the
  /// declaration does not get to invent a third presentation.
  final String open;
}

/// The eleven slots a plugin may contribute to (frozen in round 4+5).
abstract final class PluginSlotNames {
  static const String composerHeader = 'composer.header';
  static const String composerFooter = 'composer.footer';
  static const String messageActions = 'chat.message.actions';
  static const String selectionActions = 'selection.actions';

  /// The one name other layers spell, instead of a literal that can drift.

  static const String composerActions = 'composer.actions';
  static const String sidebarHeader = 'sidebar.header';
  static const String sidebarFooter = 'sidebar.footer';
  static const String settingsSection = 'settings.section';
  static const String panelPage = 'panel.page';
  static const String workspace = 'workspace';
  static const String chatWebview = 'chat.webview';

  static const Set<String> all = {
    composerHeader,
    composerFooter,
    messageActions,
    selectionActions,
    composerActions,
    sidebarHeader,
    sidebarFooter,
    settingsSection,
    panelPage,
    workspace,
    chatWebview,
  };

  /// Slots that are tied to the conversation currently on screen. Their render
  /// inputs carry the conversation's id and title, and contributing to one
  /// requires the `footer` capability.
  static const Set<String> sessionSlots = {
    sidebarFooter,
    composerHeader,
    composerFooter,
  };

  /// Slots whose content is a list of actions rather than a GenUI tree.
  static const Set<String> actionSlots = {
    messageActions,
    selectionActions,
    composerActions,
  };
}

/// How one slot contribution relates to the conversation on screen.
///
/// Only session slots use this. `conversation` (the default) receives the
/// current conversation's id and title and is redrawn as a new surface when it
/// changes; `global` is independent of the conversation: it receives no such
/// keys and its surface stays alive (and is not re-rendered) across switches.
enum PluginSlotScope {
  conversation,
  global;

  static PluginSlotScope? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final value in values) {
      if (value.name == raw) return value;
    }
    return null;
  }
}

/// One action a plugin offers in an action-shaped slot.
///
/// When the host runs it, the action's [id] is also sent to the page as
/// `inputs.action`; `text` alone cannot tell two actions of one plugin apart.
final class PluginActionSpec {
  const PluginActionSpec({
    required this.id,
    required this.titles,
    required this.icon,
  });

  final String id;
  final Map<String, String> titles;

  /// Relative `.svg` the action draws for itself; empty means "no icon".
  final String icon;

  String title([String locale = 'en']) {
    return PluginManifest._lookup(titles, locale) ?? id;
  }
}

/// One model role a plugin declares: what it uses a model *for*.
///
/// A plugin never names a provider or a model — it names a purpose, and the
/// user points that purpose at a model. That is what keeps "which model pays
/// for this" a decision the person with the bill makes.
final class PluginModelRole {
  const PluginModelRole({
    required this.id,
    required this.titles,
    required this.hint,
  });

  final String id;
  final Map<String, String> titles;

  /// One line about how often it is called, in the plugin's own words.
  final Map<String, String> hint;

  String title([String locale = 'en']) =>
      PluginManifest._lookup(titles, locale) ?? id;
  String hintFor([String locale = 'en']) =>
      PluginManifest._lookup(hint, locale) ?? '';
}

/// One slot a plugin contributes to.
final class PluginSlotSpec {
  const PluginSlotSpec({
    required this.slot,
    this.titles = const <String, String>{},
    this.refreshSeconds = 0,
    this.actions = const <PluginActionSpec>[],
    this.scope = PluginSlotScope.conversation,
  });

  final String slot;
  final Map<String, String> titles;

  /// How often the host may re-ask while the slot is visible; 0 means "only on
  /// an explicit invalidation".
  final int refreshSeconds;
  final List<PluginActionSpec> actions;

  /// Conversation scope (the default) gets the current conversation's id and
  /// title and is a new surface on a switch; global scope gets neither and
  /// keeps its surface across a switch.
  final PluginSlotScope scope;

  String title([String locale = 'en']) {
    return PluginManifest._lookup(titles, locale) ?? '';
  }
}

/// One prompt fragment a plugin injects while it is installed.
final class PluginPromptSpec {
  const PluginPromptSpec({required this.id, required this.text});

  final String id;
  final String text;
}

/// How a plugin's data is reconciled when two devices edited it (U-Sync).
///
/// Default is last-writer-wins per file. A path may opt into `union`, which
/// merges *records* instead of whole files — the case that matters for an
/// append-only ledger, where LWW silently drops the other device's entries.
enum PluginMergeMode { lww, union }

final class PluginMergeRule {
  const PluginMergeRule({
    required this.path,
    this.mode = PluginMergeMode.lww,
    this.recordKey = const <String>[],
    this.recordClock = '',
  });

  /// Glob relative to the plugin folder, e.g. `data/ledger/**`.
  final String path;
  final PluginMergeMode mode;

  /// Fields that identify one record inside the file; required for [union].
  final List<String> recordKey;

  /// The field that decides which of two versions of *the same record* is
  /// newer, e.g. `updatedAt`. Required for [union]: without it, two devices
  /// holding one record with different fields would have no rule between
  /// them, which is the whole reason this is declared rather than guessed.
  final String recordClock;

  bool matches(String relativePath) =>
      _globMatches(path, relativePath.replaceAll('\\', '/'));
}

/// Minimal glob: `*` inside a segment, `**` across segments. Deliberately not a
/// regex translation — a plugin author's `**` must never become `.*` over the
/// whole string.
bool _globMatches(String pattern, String path) {
  final patternParts = pattern.split('/');
  final pathParts = path.split('/');
  return _matchParts(patternParts, 0, pathParts, 0);
}

bool _matchParts(List<String> pattern, int pi, List<String> path, int si) {
  while (pi < pattern.length) {
    final segment = pattern[pi];
    if (segment == '**') {
      for (var skip = si; skip <= path.length; skip++) {
        if (_matchParts(pattern, pi + 1, path, skip)) return true;
      }
      return false;
    }
    if (si >= path.length) return false;
    if (!_matchSegment(segment, path[si])) return false;
    pi++;
    si++;
  }
  return si == path.length;
}

bool _matchSegment(String pattern, String segment) {
  if (!pattern.contains('*')) return pattern == segment;
  final parts = pattern.split('*');
  var index = 0;
  for (var i = 0; i < parts.length; i++) {
    final part = parts[i];
    if (part.isEmpty) continue;
    if (i == 0) {
      if (!segment.startsWith(part)) return false;
      index = part.length;
      continue;
    }
    final at = segment.indexOf(part, index);
    if (at < 0) return false;
    index = at + part.length;
  }
  if (!pattern.endsWith('*') && parts.isNotEmpty) {
    return segment.endsWith(parts.last);
  }
  return true;
}

class PluginManifest {
  PluginManifest({
    required this.schema,
    required this.id,
    required this.names,
    required this.descriptions,
    required this.version,
    required this.api,
    required this.runtime,
    required this.entry,
    required this.icon,
    required this.ui,
    required this.backgroundIntervalSeconds,
    required this.capabilities,
    required this.httpAllow,
    required this.tools,
    required this.panelTitle,
    required this.panelVisibleEverySec,
    required this.slots,
    required this.prompts,
    this.mergeRules = const <PluginMergeRule>[],
    required this.themeTokens,
    this.modelRoles = const <PluginModelRole>[],
    required this.raw,
  });

  final int schema;
  final String id;
  final Map<String, String> names;

  /// One short line per locale, in the spirit of a skill description: it is
  /// what the list shows under the name (U1), so it must stay short.
  final Map<String, String> descriptions;
  final String version;
  final int api;
  final String runtime;
  final String entry;

  /// Relative `.svg` the plugin draws for itself (round U1 revision: the host
  /// bundles no icon set, so every plugin ships its own). Empty means "no
  /// icon": the UI draws a generic tile instead.
  final String icon;

  /// Relative HTML entry for the optional workspace surface. Empty for panel-only
  /// plugins. The file is loaded into an isolated WebView, never into the Lua
  /// sandbox.
  final String ui;
  final int backgroundIntervalSeconds;
  final Set<String> capabilities;
  final List<String> httpAllow;
  final List<PluginToolSpec> tools;
  final Map<String, String> panelTitle;
  final int panelVisibleEverySec;

  /// Slots this plugin contributes to (`contributes.slots`). Empty means the
  /// plugin only answers tool calls.
  final List<PluginSlotSpec> slots;

  /// The model roles this plugin declares under `llm.roles`. Empty for every
  /// plugin that does not use a model.
  final List<PluginModelRole> modelRoles;

  /// Prompt fragments injected while the plugin is installed (`prompt`).
  final List<PluginPromptSpec> prompts;

  /// Per-path reconciliation rules, in declaration order; the first match
  /// wins. Empty means every file is last-writer-wins.
  final List<PluginMergeRule> mergeRules;

  PluginMergeRule? mergeRuleFor(String relativePath) {
    for (final rule in mergeRules) {
      if (rule.matches(relativePath)) return rule;
    }
    return null;
  }

  /// Theme tokens this plugin wants to override (`theme`), already type-
  /// checked against the token registry's expectations.
  final Map<String, Object> themeTokens;
  final Map<String, dynamic> raw;

  bool has(String capability) => capabilities.contains(capability);

  String displayName([String locale = 'en']) {
    return _lookup(names, locale) ?? id;
  }

  /// Picks a manifest entry for a UI locale.
  ///
  /// UI tags look like `zh-Hans-CN`; manifests key on `zh`, `zh_Hans` or
  /// `en`. Try the full tag, then the bare language, then the script variant.
  static String? _lookup(Map<String, String> map, String locale) {
    final raw = locale.toLowerCase().replaceAll('-', '_');
    final language = raw.split('_').first;
    final script = raw.contains('hant')
        ? '${language}_hant'
        : raw.contains('hans')
        ? '${language}_hans'
        : null;
    for (final candidate in <String>[
      raw,
      language,
      if (script != null) script,
      'en',
    ]) {
      final value = map[candidate];
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  String get title => displayName();

  String displayDescription([String locale = 'en']) {
    return _lookup(descriptions, locale) ?? '';
  }

  /// Throws [FormatException] with a field-level message.
  static PluginManifest fromJson(Map<String, dynamic> json) {
    final errors = <String>[];
    final schema = _int(json['schema'], 1);
    // A string "2" would otherwise normalise to the fallback and pass the
    // version check, running a future manifest as schema 1.
    if (json.containsKey('schema') && json['schema'] is! int) {
      errors.add('schema must be an integer');
    }
    if (schema != 1) errors.add('schema must be 1');

    final id = _string(json['id']);
    final idPattern = RegExp(
      r'^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?)*$',
    );
    if (id.length > 64 || !idPattern.hasMatch(id)) {
      errors.add(
        'id must be lowercase segments separated by dots, at most 64 chars',
      );
    }

    final version = _string(json['version']);
    if (version.isEmpty) errors.add('version is required');

    final api = _int(json['api'], 1);
    if (json.containsKey('api') && json['api'] is! int) {
      errors.add('api must be an integer');
    }
    if (api != 1) errors.add('api must be 1');

    // Round U-Runtime-WebView replaced the Lua interpreter with a real engine:
    // a tiny render cost 2 s under it, so a drawn UI could not exist. `lua` is
    // gone rather than accepted alongside `js` — this branch has no users, and a
    // second runtime is a second thing to keep honest.
    final runtime = _string(json['runtime'], 'js');
    if (runtime != 'js') {
      errors.add('runtime must be "js"');
    }

    final entry = _string(json['entry'], 'main.js');
    if (!_isSafeRelativeFile(entry)) {
      errors.add('entry must be a relative file inside the plugin folder');
    }
    if (!entry.endsWith('.js')) {
      errors.add('a js plugin entry must end with .js');
    }

    final icon = _string(json['icon']);
    if (icon.isNotEmpty) {
      if (!_isSafeRelativeFile(icon)) {
        errors.add('icon must be a relative file inside the plugin folder');
      } else if (!icon.toLowerCase().endsWith('.svg')) {
        errors.add('icon must be an .svg file');
      }
    }

    final ui = _string(json['ui']);
    if (ui.isNotEmpty && !_isSafeRelativeFile(ui)) {
      errors.add('ui must be a relative file inside the plugin folder');
    }
    final backgroundInterval = json['backgroundIntervalSeconds'] is num
        ? (json['backgroundIntervalSeconds'] as num).toInt()
        : 60;

    final nameMap = <String, String>{};
    final rawName = json['name'];
    if (rawName is String && rawName.trim().isNotEmpty) {
      nameMap['en'] = rawName.trim();
    } else if (rawName is Map) {
      for (final e in rawName.entries) {
        final value = e.value;
        if (value is String && value.trim().isNotEmpty) {
          nameMap[e.key.toString()] = value.trim();
        }
      }
    }
    if (!nameMap.containsKey('en') && nameMap.isNotEmpty) {
      nameMap['en'] = nameMap.values.first;
    }
    if (nameMap.isEmpty) errors.add('name is required');

    final descriptions = <String, String>{};
    final rawDescription = json['description'];
    if (rawDescription is String && rawDescription.trim().isNotEmpty) {
      descriptions['en'] = rawDescription.trim();
    } else if (rawDescription is Map) {
      for (final e in rawDescription.entries) {
        final value = e.value;
        if (value is String && value.trim().isNotEmpty) {
          descriptions[e.key.toString()] = value.trim();
        }
      }
    }
    if (descriptions.isEmpty) {
      errors.add('description is required');
    }
    for (final entry in descriptions.entries) {
      if (entry.value.length > 80) {
        errors.add('description (${entry.key}) must be at most 80 characters');
      }
    }

    final capabilities = <String>{};
    final rawCapabilities = json['capabilities'];
    if (rawCapabilities is List) {
      for (final c in rawCapabilities) {
        if (c is! String || !PluginCapabilities.all.contains(c)) {
          errors.add('unknown capability: $c');
        } else {
          capabilities.add(c);
        }
      }
    } else if (rawCapabilities != null) {
      errors.add('capabilities must be an array');
    }

    // A page has exactly one home. `panel` draws it inside the settings pane;
    // `workspace` opens it full-window on its own route. Declaring both would
    // make the same document appear two different ways, and declaring neither
    // leaves the page unreachable.
    final wantsWorkspace = capabilities.contains(PluginCapabilities.workspace);
    final wantsPanel = capabilities.contains(PluginCapabilities.panel);
    if (ui.isNotEmpty) {
      if (wantsWorkspace == wantsPanel) {
        errors.add(
          'a page opens either in the panel or in a workspace: declare exactly '
          'one of "panel" or "workspace"',
        );
      } else if (!ui.endsWith('.html')) {
        errors.add('ui must point at an .html file');
      }
    } else if (wantsWorkspace) {
      errors.add('workspace requires ui');
    }

    if (capabilities.contains(PluginCapabilities.background)) {
      if (backgroundInterval < 10 || backgroundInterval > 3600) {
        errors.add('backgroundIntervalSeconds must be between 10 and 3600');
      }
    } else if (json.containsKey('backgroundIntervalSeconds')) {
      errors.add(
        'backgroundIntervalSeconds requires the "background" capability',
      );
    }
    if (capabilities.contains(PluginCapabilities.footer) &&
        !capabilities.contains(PluginCapabilities.storage)) {
      errors.add('footer requires the "storage" capability');
    }

    // `http.allow` is the page's `connect-src`, so it accepts exactly what a
    // CSP source list accepts: a host, a `*.` subdomain wildcard, a scheme
    // wildcard (`https:`), or `*`. Round U-WebView-Connect-Decl chose to pass
    // these through rather than police them — the consent card names what the
    // plugin asked for, and a list that cannot be read is the author's problem,
    // not a restriction the user never sees.
    final http = <String>[];
    final rawHttp = json['http'];
    if (rawHttp is Map) {
      final allow = rawHttp['allow'];
      if (allow is List) {
        for (final host in allow) {
          final value = host is String ? host.trim().toLowerCase() : '';
          if (value.isEmpty ||
              value.contains(' ') ||
              (value.contains('/') && !value.contains('://')) ||
              value.contains('?') ||
              value.contains('#')) {
            errors.add(
              'http.allow entries must be a host, *.host, https: or *',
            );
          } else {
            http.add(value);
          }
        }
      } else if (allow != null) {
        errors.add('http.allow must be an array');
      }
    } else if (rawHttp != null) {
      errors.add('http must be an object');
    }
    if (http.isNotEmpty && !capabilities.contains(PluginCapabilities.http)) {
      errors.add('http.allow requires the "http" capability');
    }

    final tools = <PluginToolSpec>[];
    final rawTools = json['tools'];
    if (rawTools is List) {
      final seen = <String>{};
      for (final t in rawTools) {
        if (t is! Map) {
          errors.add('each tool must be an object');
          continue;
        }
        final name = _string(t['name']);
        if (!RegExp(r'^[a-z][a-z0-9_]{1,63}$').hasMatch(name)) {
          errors.add('invalid tool name: $name');
        } else if (!seen.add(name)) {
          errors.add('duplicate tool name: $name');
        }
        final description = _string(t['description']);
        if (description.isEmpty) errors.add('tool $name needs a description');
        final parameters = t['parameters'];
        final schemaMap = parameters is Map
            ? Map<String, dynamic>.from(parameters)
            : <String, dynamic>{'type': 'object', 'properties': {}};
        // `page` is read whether or not there is a card: a `wait` tool needs a
        // page to answer it, and that page is the one the card opens.
        final page = _string(t['page']).trim();
        final wait = t['wait'] == null ? null : _string(t['wait']).trim();
        if (wait != null && wait != 'user') {
          errors.add('tool $name wait must be "user"');
        }
        if (wait != null && page.isEmpty) {
          errors.add('tool $name declares wait but no page');
        }
        final rawCard = t['card'];
        PluginToolCardSpec? card;
        if (rawCard != null) {
          if (rawCard is! Map) {
            errors.add('tool $name card must be an object');
          } else {
            final title = _string(rawCard['title']).trim();
            final subtitle = _string(rawCard['subtitle']).trim();
            final open = _string(rawCard['open']).trim();
            if (title.isEmpty) {
              errors.add('tool $name card needs a title');
            }
            if (open != 'side-panel') {
              errors.add('tool $name card.open must be "side-panel"');
            }
            if (page.isEmpty) {
              errors.add('tool $name card needs a page');
            }
            card = PluginToolCardSpec(
              title: title,
              subtitle: subtitle,
              open: open,
            );
          }
        }
        tools.add(
          PluginToolSpec(
            name: name,
            description: description,
            parameters: schemaMap,
            approval: t['approval'] == true,
            card: card,
            page: page.isEmpty ? null : page,
            wait: wait == 'user' ? wait : null,
          ),
        );
      }
    } else if (rawTools != null) {
      errors.add('tools must be an array');
    }
    if (tools.isNotEmpty && !capabilities.contains(PluginCapabilities.tools)) {
      errors.add('tools require the "tools" capability');
    }

    // Sync: per-path reconciliation (U-Sync). A union rule without a record key
    // would have nothing to merge on and would silently behave as LWW, so it is
    // refused rather than downgraded.
    final mergeRules = <PluginMergeRule>[];
    final rawSync = json['sync'];
    if (rawSync != null && rawSync is! Map) {
      errors.add('sync must be an object');
    } else if (rawSync is Map) {
      final rawMerge = rawSync['merge'];
      if (rawMerge != null && rawMerge is! List) {
        errors.add('sync.merge must be a list');
      } else if (rawMerge is List) {
        for (final raw in rawMerge) {
          if (raw is! Map) {
            errors.add('sync.merge entries must be objects');
            continue;
          }
          final path = raw['path'];
          if (path is! String || path.trim().isEmpty) {
            errors.add('sync.merge needs a path');
            continue;
          }
          if (path.contains('..')) {
            errors.add('sync.merge path must stay inside the plugin: $path');
            continue;
          }
          final mode = switch (raw['mode']) {
            null || 'lww' => PluginMergeMode.lww,
            'union' => PluginMergeMode.union,
            _ => null,
          };
          if (mode == null) {
            errors.add('sync.merge mode must be "lww" or "union": $path');
            continue;
          }
          final recordKey = <String>[];
          final rawKey = raw['recordKey'];
          if (rawKey != null && rawKey is! List) {
            errors.add('sync.merge recordKey must be a list: $path');
            continue;
          }
          if (rawKey is List) {
            for (final field in rawKey) {
              if (field is! String || field.isEmpty) {
                errors.add(
                  'sync.merge recordKey entries must be strings: $path',
                );
                continue;
              }
              recordKey.add(field);
            }
          }
          if (mode == PluginMergeMode.union && recordKey.isEmpty) {
            errors.add('sync.merge union needs a recordKey: $path');
            continue;
          }
          final rawClock = raw['recordClock'];
          if (rawClock != null && rawClock is! String) {
            errors.add('sync.merge recordClock must be a string: $path');
            continue;
          }
          final recordClock = (rawClock is String ? rawClock : '').trim();
          // Union without a clock has no rule between two versions of one
          // record: it would keep both and call it a merge.
          if (mode == PluginMergeMode.union && recordClock.isEmpty) {
            errors.add('sync.merge union needs a recordClock: $path');
            continue;
          }
          mergeRules.add(
            PluginMergeRule(
              path: path,
              mode: mode,
              recordKey: recordKey,
              recordClock: recordClock,
            ),
          );
        }
      }
    }

    final panelTitle = <String, String>{};
    var refresh = 0;
    final rawPanel = json['panel'];
    if (rawPanel is Map) {
      final title = rawPanel['title'];
      if (title is String) {
        panelTitle['en'] = title;
      } else if (title is Map) {
        for (final e in title.entries) {
          if (e.value is String) {
            panelTitle[e.key.toString()] = e.value as String;
          }
        }
      }
      final r = rawPanel['refresh'];
      if (r is Map && r['visibleEverySec'] is int) {
        refresh = (r['visibleEverySec'] as int).clamp(0, 86400);
      }
    } else if (rawPanel != null) {
      errors.add('panel must be an object');
    }
    if (rawPanel != null && !capabilities.contains(PluginCapabilities.panel)) {
      errors.add('panel requires the "panel" capability');
    }

    final rawSettings = json['settings'];
    if (rawSettings != null && rawSettings is! List) {
      errors.add('settings must be an array');
    }
    if (rawSettings is List &&
        rawSettings.isNotEmpty &&
        !capabilities.contains(PluginCapabilities.settings)) {
      errors.add('settings require the "settings" capability');
    }

    final slots = <PluginSlotSpec>[];
    final prompts = <PluginPromptSpec>[];
    final modelRoles = <PluginModelRole>[];
    final rawLlm = json['llm'];
    if (rawLlm != null && rawLlm is! Map) {
      errors.add('llm must be an object');
    }
    if (rawLlm is Map) {
      final rawRoles = rawLlm['roles'];
      if (rawRoles != null && rawRoles is! List) {
        errors.add('llm.roles must be an array');
      }
      if (rawRoles is List) {
        final seen = <String>{};
        for (final rawRole in rawRoles) {
          if (rawRole is! Map) {
            errors.add('llm.roles entries must be objects');
            continue;
          }
          final role = rawRole.cast<String, dynamic>();
          final roleId = _string(role['id']);
          if (roleId.isEmpty) {
            errors.add('llm.roles: every role needs an id');
            continue;
          }
          if (!RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(roleId)) {
            errors.add('llm.roles: "$roleId" must be lowercase snake_case');
            continue;
          }
          if (!seen.add(roleId)) {
            errors.add('llm.roles: duplicate role "$roleId"');
            continue;
          }
          final titles = _localeMap(role['title']);
          if (titles.isEmpty) {
            errors.add('llm.roles: role "$roleId" needs a title');
            continue;
          }
          modelRoles.add(
            PluginModelRole(
              id: roleId,
              titles: titles,
              hint: _localeMap(role['hint']),
            ),
          );
        }
      }
    }
    // Declaring the capability without saying what for leaves the user unable
    // to answer "which model pays"; the manifest says, or it is not accepted.
    if (modelRoles.isEmpty && rawLlm != null) {
      errors.add('llm.roles needs at least one role');
    }
    final themeTokens = <String, Object>{};
    final rawContributes = json['contributes'];
    if (rawContributes != null && rawContributes is! Map) {
      errors.add('contributes must be an object');
    }
    if (rawContributes is Map) {
      final rawSlots = rawContributes['slots'];
      if (rawSlots != null && rawSlots is! List) {
        errors.add('contributes.slots must be an array');
      }
      if (rawSlots is List) {
        final seen = <String>{};
        for (final rawSlot in rawSlots) {
          if (rawSlot is! Map) {
            errors.add('each contributes.slots entry must be an object');
            continue;
          }
          final name = _string(rawSlot['slot']);
          if (!PluginSlotNames.all.contains(name)) {
            errors.add('unknown slot: $name');
            continue;
          }
          if (!seen.add(name)) {
            errors.add('duplicate slot: $name');
            continue;
          }
          var scope = PluginSlotScope.conversation;
          final rawScope = rawSlot['scope'];
          if (rawScope != null) {
            final parsed = PluginSlotScope.tryParse(rawScope);
            if (parsed == null) {
              errors.add(
                '$name: unknown scope "$rawScope" '
                '(expected "global" or "conversation")',
              );
            } else {
              scope = parsed;
            }
          }
          final titles = _localeMap(rawSlot['title']);
          var refresh = 0;
          final refreshSpec = rawSlot['refresh'];
          if (refreshSpec is Map && refreshSpec['visibleEverySec'] is int) {
            refresh = (refreshSpec['visibleEverySec'] as int).clamp(0, 86400);
          }
          final actions = <PluginActionSpec>[];
          final rawActions = rawSlot['actions'];
          if (rawActions != null && rawActions is! List) {
            errors.add('$name: actions must be an array');
          }
          if (rawActions is List) {
            final seenActions = <String>{};
            for (final rawAction in rawActions) {
              if (rawAction is! Map) {
                errors.add('$name: each action must be an object');
                continue;
              }
              final id = _string(rawAction['id']);
              if (!RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(id)) {
                errors.add('$name: invalid action id "$id"');
                continue;
              }
              if (!seenActions.add(id)) {
                errors.add('$name: duplicate action id "$id"');
                continue;
              }
              final actionTitles = _localeMap(rawAction['title']);
              if (actionTitles.isEmpty) {
                errors.add('$name: action "$id" needs a title');
              }
              final icon = _string(rawAction['icon']);
              if (icon.isNotEmpty && !_isSafeRelativeFile(icon)) {
                errors.add('$name: action "$id" icon must be a relative file');
              }
              actions.add(
                PluginActionSpec(id: id, titles: actionTitles, icon: icon),
              );
            }
          }
          if (PluginSlotNames.actionSlots.contains(name) && actions.isEmpty) {
            errors.add('$name needs at least one action');
          }
          slots.add(
            PluginSlotSpec(
              slot: name,
              titles: titles,
              refreshSeconds: refresh,
              actions: actions,
              scope: scope,
            ),
          );
        }
      }

      final rawPrompt = rawContributes['prompt'];
      if (rawPrompt != null && rawPrompt is! List) {
        errors.add('contributes.prompt must be an array');
      }
      if (rawPrompt is List) {
        for (final rawEntry in rawPrompt) {
          if (rawEntry is! Map) {
            errors.add('each prompt entry must be an object');
            continue;
          }
          final id = _string(rawEntry['id']);
          final text = _string(rawEntry['text']);
          if (id.isEmpty || text.isEmpty) {
            errors.add('prompt entries need id and text');
            continue;
          }
          prompts.add(PluginPromptSpec(id: id, text: text));
        }
      }
    }
    // Every session slot shows the current conversation's id and title, so it
    // is the same footer capability the author already asks for to appear
    // there; the manifest rule keeps a slot from riding a grant it never
    // declared.
    for (final spec in slots) {
      if (PluginSlotNames.sessionSlots.contains(spec.slot) &&
          !capabilities.contains(PluginCapabilities.footer)) {
        errors.add('${spec.slot} requires the "footer" capability');
      }
    }
    // Prompt fragments are not a runtime grant: they are declared in the
    // manifest and shown verbatim on the install card, which is where the user
    // consents to them. No capability gates them.

    final rawTheme = json['theme'];
    if (rawTheme != null && rawTheme is! Map) {
      errors.add('theme must be an object');
    }
    if (rawTheme is Map) {
      for (final entry in rawTheme.entries) {
        final value = entry.value;
        if (value is String || value is num) {
          themeTokens[entry.key.toString()] = value as Object;
        } else {
          errors.add('theme.${entry.key} must be a string or a number');
        }
      }
    }
    if (themeTokens.isNotEmpty &&
        !capabilities.contains(PluginCapabilities.theme)) {
      errors.add('theme requires the "theme" capability');
    }

    if (errors.isNotEmpty) {
      throw FormatException(errors.join('\n'));
    }

    return PluginManifest(
      schema: schema,
      id: id,
      names: nameMap,
      descriptions: descriptions,
      version: version,
      api: api,
      runtime: runtime,
      entry: entry,
      icon: icon,
      ui: ui,
      backgroundIntervalSeconds: backgroundInterval,
      capabilities: capabilities,
      httpAllow: http,
      tools: tools,
      panelTitle: panelTitle,
      panelVisibleEverySec: refresh,
      slots: slots,
      prompts: prompts,
      mergeRules: mergeRules,
      themeTokens: themeTokens,
      modelRoles: modelRoles,
      raw: json,
    );
  }

  static bool _isSafeRelativeFile(String value) {
    if (value.isEmpty || value.startsWith('/') || value.startsWith('\\')) {
      return false;
    }
    if (value.contains('..') || value.contains(':') || value.contains('\\')) {
      return false;
    }
    return true;
  }

  static Map<String, String> _localeMap(Object? value) {
    final out = <String, String>{};
    if (value is String && value.trim().isNotEmpty) {
      out['en'] = value.trim();
    } else if (value is Map) {
      for (final e in value.entries) {
        final text = e.value;
        if (text is String && text.trim().isNotEmpty) {
          out[e.key.toString()] = text.trim();
        }
      }
    }
    return out;
  }

  static String _string(Object? value, [String fallback = '']) =>
      value is String ? value.trim() : fallback;

  static int _int(Object? value, [int fallback = 0]) =>
      value is int ? value : fallback;

  Map<String, dynamic> toJson() => raw;

  String encode() => const JsonEncoder.withIndent('  ').convert(raw);
}
