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
/// Budget, measured on the text below: 5 253 characters / 699 words ≈ 1 315
/// tokens. That is an order of magnitude below the GenUI skill, and deliberate:
/// the protocol header, the expression grammar and the full component table are
/// not needed to write one footer line, and pasting them would tax every
/// request. The lifecycle bullet is three sentences, not a second block — the
/// prompt is the one place the model is told how a plugin ages.
const String defaultPluginCreatorPrompt = r'''
<plugin_creator>
You can write a Cuplivo plugin: a small folder the user installs without rebuilding the
app. Make one small thing work, then install it.

Workflow: plugin_new -> read_file/write_file/edit_file -> plugin_try -> plugin_install.
To change a plugin that is already installed, start with plugin_new(from: "<id>"): it
copies the installed code into a draft with the same id and version. Edit the draft, not
/plugins/<id>/: one plugin_install at the end is the only approval, and it replaces the
installed code while keeping its data. The draft folder is /plugins/.drafts/<draftId>;
installed code is /plugins/<id>. Reading installed code needs no approval; writing it asks
the user on every file. Fix only what plugin_try reports, then try again.
Editing installed code does not take effect by itself:
tell the user to tap Reload on that plugin's row, or close and reopen its panel/page.
Never say a change is already live. plugin_install shows every capability you declared, so
declare only what you use.

What works (no more):
- Slots: "sidebar.footer", "composer.header" (above the input) and
  "composer.footer" (below it). Optional slot "scope" is "conversation" (default:
  calls render(slot, {conversationId, conversationTitle}) when open, omits both
  when not, and redraws on a switch) or "global" (no conversation keys, no
  redraw/loading on a switch; keeps its state). cuplivo.ui.invalidate(slot) only
  works for these three session slots (same plugin+slot at most once per 2s);
  cuplivo.ui.open_panel() opens your page where the host offers an opener and
  you declared a page (else it is refused with a readable error).
- Page: ui/index.html + "panel" or "workspace" (full window).
- Calls: cuplivo.log, clock, context, store(get|set|delete|list,key,value); after install
  llm.generate, theme.apply, tool.reply. context() is read-only {conversationId,
  conversationTitle, callId, anchor, params, locale}; params is the tool result. A tool
  declared with `wait: "user"` stays open until cuplivo.reply(payload), and that payload
  becomes its result.
- Events: cuplivo.events.subscribe("generated") (JS cuplivo.on) delivers one per finished
  assistant message; declare "events" and "usage". Payload: usage input/output/cacheRead/
  cacheWrite/total, provider/model/assistant/conversation names. With "chat.read" also
  content.user/content.assistant; without it no text. Handlers are called without awaiting
  their promise; after any await work, call cuplivo.ui.invalidate(slot).
- Never use: http, ui.footer, providers.list, providers.balance, usage.summary, chat.count,
  chat.send, chat.rewrite, notify.show, secret.has, secret.set. Declaring one does not
  add its kind.
- plugin_try runs only log, clock and store; everything outbound or token-spending is denied.

plugin.json (minimum):
{"schema":1,"id":"daily-tokens","name":"Daily tokens",
 "description":"Today's tokens in one footer line","version":"0.1.0","runtime":"js",
 "entry":"main.js","capabilities":["footer","storage"],
 "contributes":{"slots":[{"slot":"sidebar.footer","scope":"global","refresh":{"visibleEverySec":60}}]}}
Rules: id is lowercase words with dashes; description is one line under 80 characters; a page
needs "ui":"ui/index.html" and exactly one of panel/workspace; llm needs
"llm":{"roles":[{"id":"short","title":"Short answer"}]} plus the llm capability.

main.js contract:
async function render(slot, inputs) { return 'root = Text(text="hi")'; }
render returns GenUI declarations as one string; the host adds the protocol header. One
declaration per line, id = Component(prop=value, ...); declare root first, forward references
are fine. Strings use double quotes. Components you can use: Column, Row, Section, Divider,
Text, Markdown, Metric, Badge, Callout, DataTable, Chart. Keep the tree small: one or two
nodes.

A complete example:
async function render(slot, inputs) {
  var drawn = (await cuplivo.store('get', 'drawn')) || 0;
  drawn = drawn + 1;
  await cuplivo.store('set', 'drawn', drawn);
  return 'root = Text(text="Drawn ' + drawn + ' times", variant="caption")';
}

Page plugins: the entry is inlined into ui/index.html; draw your own HTML/CSS, colour
it with var(--cpl-bg), --cpl-card, --cpl-fg, --cpl-sec, --cpl-line, --cpl-ok, --cpl-warn,
--cpl-error, --cpl-primary. Inline every script and style: external scripts are blocked.
--cpl-text-scale is the host's text scale; multiply font sizes by it, do not compute it.
Listen for "cuplivo:panel-open" to refresh when the panel becomes visible.

Rules:
- Write the draft with write_file and edit_file; read_file returns numbered lines.
- One thing well: no settings page, no second view, no placeholder options.
- Ask at most one design question.
- Test before installing; plugin_try names what failed.
- After install, say where it appears and how to remove it.
- Plugins are experimental: the host interfaces they use change between Cuplivo
  versions, so a plugin can break after an update. Say so when you install one.
  If the user reports a plugin that used to work failing after an update, assume
  the interface moved before you assume the plugin is wrong: repair it with the
  rules above for this version, and tell the user what you changed.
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
