# #1164 + 1166 · A — One page, one wait

**Proposal.** Make the two facts the code already assumes true, and say so to the model.

**#1164 — one route per page key.** The mobile branch pushes unconditionally
(`plugin_tool_page_opener.dart:76-87`) and its only guard, `isVisible`, becomes true
only after the route animation settles (`plugin_page_view.dart:261-265`, `:91`,
`:129-136`), so a second call during that window stacks a route whose view cannot
claim the engine (`:311-333`, "already hosted by another view"). The opener keeps the
route it pushed, per `PluginRuntimeKey`:

- second call while it is on the stack → pop back to it if anything sits above,
  otherwise return `true` (the page answers this call);
- the entry is removed when the route's future completes, whichever way it popped.

No new state outside the opener, and `true` still means "a page is on screen or about
to be", which is the contract the blocking caller depends on.

**#1166 — a second wait on one page is refused.** `PluginToolReplies` is already keyed
by `(conversationId, callId)` and can hold two (`plugin_tool_replies.dart:42-58`,
`:167-168`); what cannot hold two is the page's context
(`plugin_web_client.dart:507`, `:318-324`) and the answer path, which resolves by page
key alone (`plugin_capability_gate.dart:233-254`). So the second `wait` returns a
result the model can read:

```json
{"ok": false, "error": "another call is already waiting on this page"}
```

The guard lives where the wait is registered (`tool_handler_service.dart:339-353`),
asks `PluginToolReplies` for the conversation's current wait, and never takes a pin.
A model that needs two boards calls them in sequence — which is what one page per
conversation already requires (`plugin_tool_page_opener.dart:19-21`).

## Why this shape

The alternative designs a second addressing scheme for a shape the product does not
have: a page shows one call at a time. A refusal is a sentence the model can act on,
it costs one query and one result shape, and it does not touch the trust rule that a
page may only answer the call it was opened for. The route handle is the missing
piece the current guard was trying to be.

## Cost

- One more error string the model may have to retry around; it reads as a tool error,
  not a crash, and the model can serialise.
- The opener owns state that must be cleared when a route is popped by something other
  than its own close button — the completion callback covers every pop, which is why
  the route object, not the key alone, is kept.
- `plugin_panel_surface_test.dart:438-507` currently pins the overwrite; it becomes the
  refusal test.
