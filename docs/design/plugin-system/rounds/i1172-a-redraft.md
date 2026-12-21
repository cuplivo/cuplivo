# #1172 · A — Return to draft (one approval per install)

**Proposal.** Editing an installed plugin goes back through the creator, not through
privileged writes. `plugin_new` gains one parameter and the detail page one action:

```
plugin_new { from: "cpl-othello" }   → seeds <plugins>/.drafts/d-xxxx/ from the installed copy
```

Then `read_file` / `write_file` / `edit_file` / `plugin_try` run against the draft,
which needs no approval (`workspace_file_access.dart:114-121` excludes draft paths),
and the last step is the existing `plugin_install` — one card, one click, the code
lands, and `.install.json` is re-baselined, so `Modified` clears.

## Why this shape

The per-click cost is not in `plugin_install`. A write to `<plugins>/<id>/…` is
`_isInstalledPluginWrite` (`workspace_file_access.dart:104-121`), which asks
`requireOwnApproval` — a gate that survives full access and is **per tool call**
(`conversation_tool_permissions.dart:162`, `:235-319`). So three edits to
`ui/index.html` cost three cards, and the installed copy never records that the user
meant them: `_recordInstall` is the only writer of `.install.json`
(`plugin_catalog.dart:487-506`), and it runs only inside `_commitInstall`.

A draft is the same bytes in a folder the gate already trusts, and `plugin_install`
is already the single all-or-nothing commit (`plugin_catalog.dart:349-381`: stages the
previous copy, `_swapIn` never touches `data/`). So the approval count drops to one per
install/update — the issue's own ask — without weakening the installed-code gate.

## What has to be built

- `PluginDrafts` gains "create this draft from that folder": copy code files only
  (skip `data/`, `.install.json`, `.trash`, `.superseded`, dot-entries), write
  `.draft.json` (`plugin_drafts.dart:315-332`), sweep first like `create` does.
- `plugin_new` accepts `from: <id>`; refuses an unknown or unreadable id.
- Tell the creator prompt and `docs/design/plugin-system/creator-mode.md` that an
  installed plugin is edited this way.

**Not built: a detail-page "Edit as draft" action**, although this artifact first
listed one. `PluginDrafts.open` requires the draft's owning conversation
(`:182-184`), and the only tools that edit draft files run inside a conversation —
so a draft created from the detail page would have no one who could open it. The
entry point is the tool parameter, and the chat is where the editing happens.

## Cost

- The plugin stays live while its draft is edited; the user sees the old page until
  install. `plugin_try` is the preview.
- A draft is conversation-owned (`plugin_drafts.dart:176-197`), so "edit this plugin"
  from another chat seeds a new draft.
- One new parameter and one new action; no wire, no schema, no preference key.
