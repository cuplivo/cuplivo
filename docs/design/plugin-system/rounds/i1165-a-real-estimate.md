# #1165 · A — Give the plugin step a real estimate

**Proposal.** Stop returning `36` for a plugin step and compute what the row actually
draws, in the shape the app-control step already uses.

There are two estimators and both are wrong for this row:

- nested step list: `return 36;` (`chat_message_widget.dart:5856`), and the outer
  block that sums `8 + 36.0 * steps.length` (`:3997-4003`);
- message-level: `_estimateCollapsedCard = 44.0` plus `estimateToolExtraHeight`
  (`message_list_view.dart:726`, `:1267-1283`), which never counts the card row.

What the row draws (`_TimelineStepShell` header ~34 at `:6080-6103`; body padding
4 + 8 at `:6180-6187`; card row ~33 at `plugin_tool_result_entry.dart:58-96`; summary
12 px × 1.4 × up to 4 lines = 67.2 at `:7771-7781`) is **~146 px** — the "about a
hundred pixels" the issue measured, and the reason the bottom pin is re-derived twice
on re-entry.

Concretely:

- One constant per fixed part next to the other timeline constants
  (`timeline_visibility.dart:161-178`), so the widget and the estimate read the same
  number instead of restating it.
- A `plugin` branch in `estimateToolExtraHeight` (`:237-300`): header + padding +
  card row + a `TextPainter` layout of the summary at the real style, width and
  `fontScale`, exactly as `estimateAppControlStepExtent`
  (`app_control_step.dart:156-192`) does.
- The nested list calls the same function instead of `36` (`:5856`, and `:4002`).

Also in scope, because it is this row's copy: the card's label borrows a
browser-named key (`l.browserCardOpen`, `plugin_tool_result_entry.dart:77`,
`app_en.arb:4346`). It gets a `plugin*` key; the step title stays plugin-authored
(`card.title`), which is the intended contract, not a missing translation.

## Why this shape

The jitter is a consequence of a constant that was never measured against the widget
it models. Deriving both from shared constants makes the estimate wrong only when the
layout changes — and the test that asserts estimate ≈ real height then fails in the
same commit.

## Cost

- Two files' constants must be moved, not copied: a test that lays out the real row at
  a fixed width and compares it with the estimate (within a few px) is what keeps them
  from drifting again.
- The summary is raw JSON (`_cleanText`, `:7587-7598`), so its line count depends on
  the string; the estimate must lay it out, not count characters.
- No behaviour change when the estimate is right: the post-frame correction still runs,
  it just has nothing to correct.
