# #1172 · B — Trust this plugin for this chat

**Proposal.** Keep editing the installed folder directly, but let the approval card
carry a second answer: *allow edits to this plugin until this chat ends*.

- The card (`conversation_tool_permissions.dart:235-319`) gets a checkbox on the
  plugin-write branch only; ticking it records `(conversationId, pluginId)`.
- `requireOwnApproval` consults that record before asking again: the first write in a
  chat still asks, every later write to the same plugin does not.
- Clearing: chat deletion, or a *Revoke* row on the plugin detail page.

## Why this shape

It is one gate change and nothing else. No new folder shape, no seeding, no second
install path, and `plugin_install` keeps meaning what it means today. The user's click
budget becomes 1 per plugin per chat instead of 1 per file write.

## What it does not fix

- `.install.json` is still never advanced, so the plugin keeps showing `Modified`
  (`plugin_catalog.dart:521-531`) and every later update still asks *"You changed this
  plugin"* (`plugin_consent_card.dart:221-274`). The state the reporter called "不知道
  草稿会被清空还是怎么样" stays exactly as it is.
- The security model changes: the gate that survives full access exists because a
  write there is code injection into a page that already holds the plugin's granted
  capabilities. After the checkbox, one injected turn can rewrite that code silently
  for the rest of the chat — the same class of risk the consent card was built to
  name (`plugin_manifest.dart:10-11`).

## Cost

- One branch in `ToolCallPermission`, one sentence of UI copy, one revoke action.
- A per-conversation grant is new state: it must not sync, must not survive the chat,
  and must be tested against the stop-generation path.
