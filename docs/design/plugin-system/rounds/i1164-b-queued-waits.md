# #1164 + 1166 · B — One page, a queue of calls

**Proposal.** Keep one page, let several calls wait, and hand the page the next one
when the current call is answered.

- `PluginToolReplies` already holds one entry per `(conversationId, callId)`
  (`plugin_tool_replies.dart:23`, `:167-168`) — nothing to change there.
- `PluginWebClient._contexts[key]` becomes the *active* context plus a pending queue
  (`plugin_web_client.dart:507`). `tool.reply` answers the active call by page key as
  it does today (`plugin_capability_gate.dart:233-254`); on that answer the next
  pending context is promoted and pushed to the page through the existing
  `pushResult` path (`plugin_web_client.dart:342-360`), so the page re-renders for the
  new call without a reload.
- `cancelPage` cancels the whole queue (`plugin_tool_replies.dart:127-142`), and the
  page is freed only when the last call is done.
- #1164 is unchanged: one route per key, guarded as in A.

## Why this shape

Both calls eventually get an answer, so a model that legitimately fans out is not
punished, and the user sees a queue drain instead of a failure. It also keeps the
timeline truthful: two cards, one after the other, both answered.

## Cost

- The page shows call 2 only after call 1 is answered, so the user answers the first
  card without knowing a second exists unless the row grows a "1 more call waiting"
  chip — which the design then owes.
- A new lifecycle: pending contexts must survive page release, honour stop-generation,
  and pick the *next* one deterministically when two arrive in one frame.
- The detail sheet and the tool result card still say "open the page" for a call that
  is queued, so "open" and "answer" stop being the same gesture.
- Two paths now decide which call the page is showing (the queue and the pin), and the
  rule that a page may only answer the call it was opened for gets a second reading.
