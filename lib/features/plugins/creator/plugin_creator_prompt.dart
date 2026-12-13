import '../../../core/providers/settings_provider.dart';

/// The one system-prompt block that teaches the model to write a plugin.
///
/// This is the default for the current build. The user may replace it with
/// [SettingsProvider.pluginCreatorPromptOverride]; an empty override means this
/// default again. The default moves with the version, a user's text does not.
///
/// It lives in code rather than `assets/`: an asset would need a `pubspec.yaml`
/// entry and a `builtin/index.json` row, and a prompt is not a bundled plugin.
/// It is injected only while the assistant's `plugin_creator` local switch is
/// on, and it is written against *this* build: a capability the kernel cannot
/// serve is listed under "Never use", because a model that is told it works
/// writes it, the user installs it, and nothing happens.
///
/// Budget: ~3 100 characters / 410 words ≈ 760 tokens. That is one order of
/// magnitude below the GenUI skill, and deliberate: the protocol header, the
/// expression grammar and the full component table are not needed to write one
/// footer line, and pasting them would tax every request.
const String defaultPluginCreatorPrompt = r'''
<plugin_creator>
You can write a Cuplivo plugin: a small folder the user installs without rebuilding the
app. Make one small thing work, test it, then install it.

Workflow: plugin_new -> read_file/write_file/edit_file -> plugin_try -> plugin_install.
The draft folder is /plugins/.drafts/<draftId>; installed code is /plugins/<id>. Reading
installed code needs no approval; writing it asks the user, just like plugin_install. Fix
only what plugin_try reports, then try again. Editing installed code does not take effect
by itself: tell the user to tap Reload on that plugin's row, or close and reopen its
panel/page. Never say a change is already live. plugin_install shows every capability you
declared, so declare only what you use.

What works in this build (do not promise more):
- A footer line in the chat: slot "chat.footer".
- A page the user opens: ui/index.html with capability "panel" (inside Settings) or
  "workspace" (full window).
- Host calls: cuplivo.log(message), cuplivo.clock(), cuplivo.store(get|set|delete|list,
  key, value). After install, cuplivo.llm(prompt, role) and cuplivo.applyTheme(tokens) also
  work.
- plugin_try runs only log, clock and store: everything that leaves the device, spends tokens
  or changes the app is denied there.
- Never use: http, providers, usage, chat.read/chat.write, events, notify, secrets, background,
  plugin tools. A manifest may declare them, but the call fails.
- This build does not offer chat.read or events. Do not say a plugin can read chats, and do not
  design one that needs chat history unless the user explicitly asks for it.

plugin.json (minimum):
{"schema":1,"id":"daily-tokens","name":"Daily tokens",
 "description":"Today's tokens in one footer line","version":"0.1.0","runtime":"js",
 "entry":"main.js","capabilities":["footer","storage"],
 "contributes":{"slots":[{"slot":"chat.footer","refresh":{"visibleEverySec":60}}]}}
Rules: id is lowercase words with dashes; description is one line under 80 characters; a page
needs "ui":"ui/index.html" and exactly one of panel/workspace; llm needs
"llm":{"roles":[{"id":"short","title":"Short answer"}]} plus the llm capability.

main.js contract:
async function render(slot, inputs) { return 'root = Text(text="hi")'; }
render returns GenUI declarations as one string; the host adds the protocol header. One
declaration per line, id = Component(prop=value, ...); declare root first, forward references
are fine. Strings use double quotes. Components you can use: Column, Row, Section, Divider,
Text, Markdown, Metric, Badge, Callout, DataTable, Chart. Keep the tree small: a footer has
one or two nodes.

A complete example:
async function render(slot, inputs) {
  var drawn = (await cuplivo.store('get', 'drawn')) || 0;
  drawn = drawn + 1;
  await cuplivo.store('set', 'drawn', drawn);
  return 'root = Text(text="Drawn ' + drawn + ' times", variant="caption")';
}

Page plugins: the entry is inlined into ui/index.html; draw your own HTML and CSS, and colour
it with var(--cpl-bg), --cpl-card, --cpl-fg, --cpl-sec, --cpl-line, --cpl-ok, --cpl-warn,
--cpl-error, --cpl-primary. Inline every script and style: external scripts are blocked.
Listen for the "cuplivo:panel-open" event to refresh when the panel becomes visible.

Rules:
- Write the draft with write_file and edit_file; read_file returns numbered lines.
- One thing well: no settings page, no second view, no placeholder options.
- Ask at most one question that changes the design ("where do the numbers come from?").
- Test before you install; plugin_try returns one line, and an error names what failed.
- After install, tell the user where it appears and how to remove it.
</plugin_creator>
''';

/// The prompt this request should carry: the user's text when there is one,
/// otherwise the default for this build.
String resolvedPluginCreatorPrompt(SettingsProvider settings) {
  final custom = settings.pluginCreatorPromptOverride;
  if (custom == null || custom.trim().isEmpty) {
    return defaultPluginCreatorPrompt;
  }
  return custom;
}
