# #1165 · B — Collapse the plugin step by default

**Proposal.** Make `36` true instead of making the estimate smarter. The plugin step
joins the browser group's shape (`chat_message_widget.dart:7163`): collapsed until
tapped, one header line plus a chevron, body on demand.

- `_ChainOfThoughtToolStep` gains a collapse state for `plg__` steps gated the way the
  browser group's is; today the body shows whenever a card or summary exists
  (`:7825-7855`).
- The estimate stays a constant, now one that models a header.
- The card row and the summary survive behind the tap, where the detail sheet already
  shows them pretty-printed (`_prettyToolJson`, `:841-848`).

## Why this shape

Every other virtualized step that estimates `36` is a one-line row; the plugin step is
the outlier because it drew a card inline. Collapsing it restores the invariant the
other branches already rely on, and the timeline stops paying for content most readers
do not look at.

## Cost

- The card *is* the affordance: "下一手" on the othello sample is a visible card you
  tap to open the board. Collapsed, the tool call becomes a line like any other and the
  page is one tap further away.
- The estimate is still a constant that nothing tests against the real row, so the next
  inline addition (an approval chip, an image) reintroduces the same class of bug.
- Does not touch the l10n gap: the label still borrows `browserCardOpen`.
