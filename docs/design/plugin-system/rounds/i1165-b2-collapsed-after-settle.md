# #1165 · B2 — Collapse the plugin step once the call settles

**Revised after the round's first question.** The step row is not the only one with a
body; it is the only one that paints a *button* inside the row. That button is needed
while the call is unanswered and redundant once it is answered — provided the detail
sheet carries it. **Corrected while building:** it did not. `chat_message_widget.dart:8179`
is `_ToolCallItem`'s stored-tool card, not the sheet, and `PluginToolResultEntry`
returned nothing at all while `loading`, which is why the card was never the entry to a
page that a `wait` was blocking on. The branch therefore carries the card into the
sheet through `_showToolDetail(header:)` (the slot the browser step already uses) and
removes that internal `loading` gate, so "one tap away" is true by construction rather
than by assumption.

## What is inline today (generic `_ChainOfThoughtToolStep`, `:7741-7855`)

| body | default | can collapse? |
|---|---|---|
| any tool's result text, ≤4 lines, `showToolResultSummary` | shown | no |
| image thumbnails | shown | no |
| approval actions | shown | no |
| `appControl` facts / approval | shown | no |
| `askUser` inline form | shown | **yes**, default expanded (`:7737`, `:7879-7890`) |
| `screenTime`, `weather`, text-to-speech replay | shown | no |
| **plugin card row** (`PluginToolResultEntry`) | shown | **no** |
| workspace group | shown | yes |
| browser group | **collapsed** | yes, until tapped (`:7163`) |
| subagent (`Delegation`) | expanded when the run failed | yes |

So "one line" is the title plus one line of the summary in the common case — the
plugin step differs by owning a second, taller control, not by having a body.

## Proposal

As built, with the two corrections the code forced (see below):

- The plugin card is visible while `part.loading` — the window a `wait` blocks in —
  and gone once the call settles. No `_expanded` state and no second chevron: the row
  already has one tap, which opens the detail sheet, so a toggle would have had to
  fight it.
- The summary text keeps rendering: a settled plugin step is title + one line, the same
  class of row as every other tool.
- The estimate is the one every other summary-bearing step gets — not a bare `36`. The
  review of this branch measured the difference at +46 px with "show tool result
  summary" on, which is why the nested and message-level estimators now derive from the
  same summary height instead of restating a constant.
- The card, its "Open" action and the pretty-printed result are in the detail sheet
  (`:1078`); the card reaches it through `_showToolDetail(header:)`.

## Why

It removes the special case instead of modelling it: a conversation re-entered later
contains only header-height plugin rows, so the correction that produces the jitter has
nothing to correct. The one thing the card was for — being reachable while the model
waits — is exactly the window where it stays expanded.

## Cost

- A user who wants to open the page from the timeline now taps the step, then the card
  (one extra tap) — for a settled call only.
- The card's label no longer borrows `browserCardOpen`: it is `pluginCardOpen`, a
  plugin-owned key in all seven locales.
