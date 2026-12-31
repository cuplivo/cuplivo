# #1187 · A — Three conversation slots and the author API around them

**Decision.** The accepted plan is A (`chat-slots.md`): `sidebar.footer`,
`composer.header` (above the input) and `composer.footer` (below it). The old
`chat.footer` name is removed — it never described the sidebar position it
occupied; the eleven-slot vocabulary keeps its size.

**What a session slot receives.** While a conversation is on screen:

```json
{"conversationId": "c-…", "conversationTitle": "…"}
```

With no conversation both keys are omitted, not empty strings. These inputs are
not added to `cuplivo.context()`; the default/footer runtime keeps `{}` there.
`conversationId` is the same id as `generated.conversation.id` and the plugin
ledger's `conversation`, drafts and temporary conversations included. `title`
is a label; message bodies stay behind `chat.read`.

**Rendering rules.** A conversation switch (or a title/inputs change) is a new
surface: the old GenUI tree is hidden at once, the old controller is disposed
and late answers are dropped by epoch. A same-conversation revision, timer or
generated-event refresh keeps the controller and its local input state (R2c
carry). The runtime key stays the default one; no WebView is rebuilt per
conversation. The three slots share the plugin's default runtime.
`composer.header`/`composer.footer` live in the `inputBarKey` measurement subtree
and hide with the composer in message selection; `sidebar.footer` lives in
`SideDrawer`'s own footer column (not `inputBarHeight`), hides on mobile
selection and stays on desktop selection as before.

**Event order.** The host writes the plugin ledger, queues the generated event
for every live page, and bumps that plugin's slot revision (`generatedRevision`
remains a global compatibility counter) / notifies slots only after all those
pages' batch `evaluate` calls settle (success or failure). No live
runtime means no new runtime, no replay and no bump. This fixes the duplicate
count in `cpl-token-ratio`: its ledger summary already includes the round before
the event is delivered, so the footer now renders after its synchronous event
handler ran.
`evaluate` only guarantees the synchronous part of an event handler:
`__cuplivo.emitBatch` calls handlers without awaiting their returned promises, so
an async handler that updates state after an `await` must call
`cuplivo.ui.invalidate(slot)` when its work is done.
If a plugin's ledger append fails, that plugin is not offered the event (the
failure is logged), so a delivered event always means its summary holds the round.
Each plugin's delivery notifies on its own (no global wait across plugins) and
each plugin has its own `slotRevision`, so another plugin's delivery never moves
this plugin's slots. Queue overflow drops the oldest event but its waiter still
settles only after the next batch taken after the drop completes its `evaluate`
(an earlier batch already in flight when the drop happened does not settle it),
or when the runtime is forgotten/disposed. The
render path bounds `ready`/`evaluate`; first-load creation and the creator
draft's whole load/cut-off also bound
`catalog.read`/`mountView`/`documentFor`/`runtime.load` within the same timeout,
so one stalled page cannot freeze every plugin's revision.

**Author API.** `cuplivo.ui.invalidate(slot)` uses the existing `ui` channel
and the `footer` capability. The slot must be in `manifest.contributes.slots`
and must be one of the three session slots (other declared slots have no host
redraw consumer and are refused); the same plugin+slot is throttled to one mark per 2 s and
a throttled call resolves `false` (still `ok: true`). It marks dirty only and
the host redraws that plugin's contribution on the next frame — no document
reload, no WebView rebuild, no cross-conversation carry. A mounted slot that is
covered by a full-screen panel or another route still redraws (no visibility
trimming); an unmounted slot keeps its revision until the next mount.
`cuplivo.ui.open_panel()` is exposed beside it and only succeeds where the
surface has a real opener and the plugin has a page (`manifest.ui` non-empty);
otherwise it answers a readable `ok:false` error instead of a fake success. The
selection-action opener is cleared when its dialog/sheet ends, accepts only that
plugin id, and is installed once the surface is ready; another surface of the
same plugin sharing it while the sheet is open is a known boundary. The shim
version is 5.

**Capability.** Contributing to any of the three slots requires `footer`
(which already requires `storage`). The consent card, the `plugin_install`
approval card and the plugin detail page all show the footer disclosure: the
plugin can appear in those slots and see the current conversation's id and
title. No `chat.read` widening and no eighteenth capability: the set stays at 17.

**Not in this round.** No `conversation.changed` event; no message count, usage
or message body in inputs; no runtime per conversation; no schema or sync
protocol change; the right-hand topics drawer does not mount the footer a
second time. `composer.*` and `sidebar.footer` keep the ≈44 px inline budget
(documented, not validated).

## Follow-up: slot scope (`clarity-myazmt1d-17d97c`, plan A)

`contributes.slots[]` gains an optional `"scope": "conversation" | "global"`.
Session slots default to `conversation`; an invalid value fails manifest
validation.

- `conversation` keeps the contract above: `{conversationId, conversationTitle}`
  while a conversation is open (both omitted with none), and a switch is a new
  surface (old tree hidden, controller replaced, late answers dropped).
- `global` is independent of the conversation: no conversation keys are passed,
  and a switch leaves its inputs unchanged, so `PluginSlotView` does not reload,
  dispose or show loading; controller, JS runtime and timer state survive. It
  still redraws on a timer, a `generated` event or `cuplivo.ui.invalidate`.
- Scope travels from `PluginSlotSpec` to `PluginSummary.slotScopes`, then
  `PluginProvider.slotScopeFor` feeds `PluginFooterSlot`/`PluginSlotStrip`'s
  per-plugin `inputsByPlugin`; non-session slots and `selection.actions` are
  untouched.
- The bundled `cpl-hello` (0.1.2) and `cpl-token-ratio` (0.2.9) declare
  `"scope": "global"` on `sidebar.footer`; the creator prompt, `plugin_try`
  descriptions and the footer draft template mention the two scopes.
- Consent copy is unchanged this round (per user direction); the disclosure
  text describes conversation-scoped slots, and a `global` contribution receives
  no conversation id or title.
