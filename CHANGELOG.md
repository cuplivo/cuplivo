# Changelog

## [6.7.0] - 2027-01-02

> ⚠️ Upgrading from v5? You still need to **pair again**.
> ⚠️ Sync protocol 18: every device on v6.x must be **upgraded together** to this build before sync can continue; no re-pairing is needed.
> ⚠️ **Plugin migration**: the `chat.footer` slot name has been removed; use `sidebar.footer` instead.
> ⚠️ **Plugins are experimental**: they rely on host interfaces that change between Cuplivo versions, so a plugin may need an update to keep working after Cuplivo is updated.

### Added

- **Plugin API**: `cuplivo.ui.invalidate(slot)` asks the host to redraw on the next frame; `cuplivo.ui.open_panel()` opens a panel (#1193 by @cup113)
- **Plugin slot scope**: a slot can declare `"scope": "conversation"` or `"global"`; conversation-scoped slots receive the conversation id and title, while a global slot keeps its rendered surface when switching conversations (#1193 by @cup113)

### Changed

- **Sync protocol 18**: session exchange now runs over an authenticated WebSocket, avoiding the large latency and pagination inconvenience of repeated requests; every device must be **upgraded together** to this build before sync can continue; no re-pairing is needed (#1186 by @Pheobe-Southwood)
- Sync progress UI improvements (#1186 by @Pheobe-Southwood)
- **Conversation plugin slots changed**: plugins can appear in `sidebar.footer`, `composer.header` (above the input) and `composer.footer` (below it); `chat.footer` is removed, so existing plugins need to migrate. They receive the current conversation's id and title (never its message text) and re-render when the conversation changes (#1193 by @cup113)

### Fixed

- **Workspace sync case conflicts**: when workspace sync is paused, "name conflict" and "unreadable" are distinguished, and clicking shows and copies the specific problem; fixed pushed files creating new case conflicts when sibling directories differ only by case (#1186 by @Pheobe-Southwood)
- **Trackpad scrolling on Windows**: the built-in browser and plugin panels scroll with a two-finger trackpad again (#1192 by @cup113)
- **Opening an assistant or group from Create**: returns to the chat surface before opening the conversation, fixing the case with no existing chats where the conversation opened behind Create with no way back (#1195 by @cup113)
- **Plugin panel background recovery**: self-heals from the "Needs attention" state (#1198 by @cup113)
- The bundled usage sample no longer double-counts (#1193 by @cup113)

## [6.6.0] - 2026-12-29

> ⚠️ Upgrading from v5? You still need to **pair again**.
> ⚠️ Sync protocol 17: every device on v6.x must be **upgraded together** to this build before sync can continue; no re-pairing is needed.
> ⚠️ **Plugins are experimental**: they rely on host interfaces that change between Cuplivo versions, so a plugin may need an update to keep working after Cuplivo is updated.

### Changed

- **Re-based on Kelivo v1.3.11**: everything the upstream line has shipped since v1.3.10 (by @Chevey339)
  - **Conversation archiving**: archive and restore conversations, with an optional automatic cleanup period
  - **Provider quota and balance**: shown in the model picker, with an in-chat alert when quota runs out
  - **Per-model routing and API key groups**: set an API protocol per model and group API keys with different prices or available models
  - **Time-of-use pricing**: apply different rate multipliers by request time
  - Translate individual thinking steps on demand
  - Open code blocks and tables in a full-screen reader on mobile
  - Fractional chat scale; separate code font size and terminal font settings
  - Optionally show conversation token totals in usage details
  - Regenerate speech for a single reply
  - Edit and delete calendar events on mobile
  - Continue chats and tool runs in the background on iOS
  - Reference videos in Creation, plus Kling and MiniMax H3 video relay protocols
  - Per-assistant defaults for in-chat image generation; Nano Banana 3 layer splitting
  - Assistants can choose which subagents are available; subtasks report progress and can continue after hitting the round limit
  - Multiple world book keywords at once, separated by commas
  - Gemini Helium thinking levels and mixed tools
  - Opt-in Astra audio input for third-party Responses endpoints
  - Custom JSON in custom reasoning when thinking is off
  - App Control scheduled tasks can target specific conversations and delivery options
  - Sentence capitalization in natural language input fields
  - Performance and fixes: better prompt-cache hits and reliability for Responses, Grok, Claude subscription and Command Code requests, and blocking mixed-up arguments in parallel tool calls plus incomplete or repeated client tool calls; fix the iOS launch crash, Windows WebView click/pen-input/notification/share issues, iOS/macOS notification permission requests and the Linux desktop icon; retry and resume TTS and fix Doubao 2.0 cloned voices; fix model-name display, API key selection and one-tap copy, per-subagent token usage and timing, and Kimi search placeholders; fix Gemini image counts, duplicate submissions on HTTP 524, the Creation clock format, streaming auto-scroll and upright LaTeX text; fix workspace image viewing, text-file saving on iOS, leftover session cleanup, unresponsive HTTP response pages in the built-in browser, the Volcengine Ark Agent Plan base URL, ordinary retries counted as tool rounds in usage stats, and lingering tab-bar tooltips on desktop; deleting selected files and images in Storage no longer waits for usage details to load
- **Sync protocol 17**: every device must be **upgraded together** to this build before sync can continue
- Deleting an archived conversation manually or through automatic cleanup sends it to the recycle bin first

### Fixed

- Plugin sync: plugin folders now use the same file plane as workspace files and session outputs; uninstalling a plugin propagates to the peer and does not come back, and the previously declared plugin data merge semantics are now implemented

## [6.5.0] - 2026-12-21

> ⚠️ Upgrading from v5? You need to **pair again**.
> **Plugins are experimental**: they rely on host interfaces that change between Cuplivo versions, so a plugin may need an update to keep working after Cuplivo is updated.

### Added

- **Redraft an installed plugin**: the installed copy is cloned into a temporary draft you can edit without a new approval per edit, and only the final overwrite install asks once (#1178 by @cup113)

### Changed

- **Plugin pages are re-rendered through the built-in browser**: each page owns its engine, which removes the flash and the wrong stacking order (#1174 by @cup113)

### Fixed

- **Device names in LAN sync**: Android no longer announces itself as `localhost`, it reports a meaningful device name (#1180 by @cup113)
- **Plugin UI**: the detail page shows the full description, and the phone sidebar gained a plugin shortcut (#1175 by @cup113)
- **No plugin tool-card height jumps when switching conversations**: the card only expands while its call is active (#1177 by @cup113)
- An assistant can no longer open several side-panel tools at once (#1176 by @cup113)
- A replaced plugin folder is moved to the recycle bin (#1179 by @cup113)

## [6.4.0] - 2026-12-19

> ⚠️⚠️ Upgrading from v5.x? You need to **pair again**.
> ⚠️ Sync protocol 15: all devices must be **upgraded together** before they can sync again; no re-pairing is needed.
> **Plugins are experimental**: they rely on host interfaces that change between Cuplivo versions, so a plugin may need an update to keep working after Cuplivo is updated.

### Added

- **Plugins**: a WebView + JavaScript plugin system — install, run and write your own (#1156 by @cup113)
  - **Install from a folder, a `.zip` or a GitHub repository**, or start from the six built-in samples
  - **Capabilities**: (1) keep its own data, (2-6) read chats and token counts, read the provider list and balances, write into chats, offer tools to the model, receive events, (7-10) appear in the footer, have a panel of its own, add a settings section, open a workspace page, (11) reach allowed sites, (12-13) run in the background, send notifications, (14) use stored secrets, (15) override theme tokens, (16) use a model on your behalf
  - **Plugin creator**: open the creator kit from Local Tools and let the assistant write, simulate and install a plugin
  - **Data sync**: plugin data syncs between devices automatically, and individual plugins can be set to stay on this device
  - Android, iOS, macOS and Windows only: plugins need an embedded browser; Linux is not supported yet

### Changed

- **Sync protocol 15** (#1156 by @cup113)

## [6.3.0] - 2026-12-19

> ⚠️⚠️ Upgrading from v5.x? You need to **pair again**.
> ⚠️ Sync protocol 14: from v6.x, every device must be **upgraded together** before it can sync again; no re-pairing is needed.
> ⚠️ 6.2.0 replaced the subagent with Kelivo's implementation, which is breaking in places.

### Changed

- **Sync protocol 14**: both ends must run this version; `/sync/wsfile` becomes `/sync/file`, with `kind` telling the file roots apart (#1163 by @cup113)
- Workspace file downloads are capped at 4 in flight (#1163 by @cup113)

### Fixed

- **Conversation outputs sync between devices**: the files a conversation's tools produce (`outputs`) now travel with sync (#1163 by @cup113)
- **Workspace file name case**: names that differ only by case converge in one sync round instead of retrying forever (#1163 by @cup113)
- **Cancelling ends on the answering side immediately**: no more getting stuck on "cancelling" (#1163 by @cup113)
- Sync pairing is hardened (#1163 by @cup113)

## [6.2.0] - 2026-12-18

> ⚠️ **Delegation now uses upstream's implementation**: upstream's concurrent assistant delegation replaces Cuplivo's subagent. **Subagents need to be configured again**, old data is not migrated automatically, and the changed tools and prompts may affect prompt-cache hits within a conversation. Cuplivo's asynchronous context injection and collaboration, depth limit, per-assistant model choice and similar features are dropped.

### Changed

- **Delegation now uses upstream's implementation**: concurrent subtasks, a favorite model per task, follow-ups and promotion to a standalone chat replace Cuplivo's own subagent
- **Re-based on Kelivo v1.3.10**: everything the upstream line has shipped since v1.3.8 (by @Chevey339)
  - **Message favorites**
  - **Concurrent assistant delegation**: subtasks can run in parallel, with follow-ups and promotion to a standalone chat
  - **LaTeX, rebuilt**: a new parser library with broader syntax support
  - **AI app control**: view and change settings in a conversation, with approvals and undo
  - **Model picker, rebuilt**: a two-line mobile layout, a scrubbable provider index, and a rebuilt provider details page
  - **Creation studio**: reuse prompts in the composer, more model-specific options, and image and video usage counted in stats
  - **Safe Launch on mobile**: avoid endless crash loops and keep data exportable in exceptional situations
  - **Context and usage**: streamlined context-compression settings, calibrated token estimates
  - Cumulative conversation cost can be shown
  - Native GPT-6.3 Astra audio and video inputs
  - Other upstream features and fixes

## [6.1.0] - 2026-12-16

> ⚠️ Sync protocol 13: every device must be **upgraded together** before it can sync again (because the tailcat transport reworked the network, devices upgrading from v5 must pair again; pairings made on v6.0.0 are kept).

### Added

- **Create works across devices**: the image studio's records sync, and generated pictures a chat message refers to now show on the other device (#1157, #1162 by @cup113)

### Changed

- **Sync protocol 13**: both ends must be on this build before they can sync (#1159 by @cup113)

### Fixed

- **A fresh device no longer wrongly overwrites an existing device's provider configuration** (#1159 by @cup113)
- **Chat backgrounds did not sync**: a push whose only payload is business settings (a background) now includes the files it references; earlier cases of the same kind are caught up too (#1158 by @cup113)
- The quick-sync “Sync” button in the sidebar had a different tint from the row beside it (#1155 by @cup113)
- The device rename dialog was stretched to full height (#1155 by @cup113)

## [6.0.0] - 2026-12-12

> ⚠️ Breaking change: local and remote sync are now one, so every device must be **upgraded together and paired again**.

### Added

- **A sidebar sync entry**: the current sync progress shows in the sidebar itself (#1153 by @cup113)
- **DSH remote-control polish**: clearer connection status, a cleaned-up UI, and an open-at-launch option (#1133 by @Pheobe-Southwood)
- **Interject in a group chat mid-round** (#1141 by @cup113)
- Update details in the reader's language: takes effect from the next update after installing (#1129 by @Pheobe-Southwood)
- Cancel a running sync (#1153 by @cup113)
- A sync log (#1153 by @cup113)

### Changed

- **One sync transport, tailcat**: a breaking change — pairing records are cleared and every device pairs again (#1131 by @Pheobe-Southwood)
- **The peer card shows the path, not the address** (#1131 by @Pheobe-Southwood)
- **The director may pick the same assistant again**: a member who has just spoken is no longer banned, so assistants can carry a conversation without the user (#1141 by @cup113)
- The sync dependency is upgraded to Tailcat v0.8.0 (#1131 by @Pheobe-Southwood)

### Fixed

- **MCP calls in a group conversation no longer fail** (#1148 by @cup113)
- **Their Letter wastes a round trip, and can loop after its prompt is edited**: a valid decision now ends the call immediately (#1130 by @cup113)
- Sync progress shows while files are pushed, so a slow push no longer looks like a broken connection (#1153 by @cup113)
- The receiving side shows sync progress too, not only the sender (#1153 by @cup113)
- Files a session could not push are counted on the report and retried next round, instead of being skipped silently (#1153 by @cup113)

### Removed

- The old LAN connection layer and the old pairing connection, both replaced by tailcat (#1131 by @Pheobe-Southwood)

## [5.1.0] - 2026-12-07

### Changed

- **Re-based on Kelivo v1.3.8**: everything the upstream line has shipped since v1.3.7 (by @Chevey339)
  - **An image and video creation studio**
  - **Token statistics, rebuilt**
  - **Image generation inside the chat**: a text model calls `generate_image`, and the picture is drawn on the line the call sits on — this replaces Cuplivo's own implementation
  - **Translation targets the user manages**: reorder, add and remove, with custom languages — this replaces Cuplivo's own implementation
  - Markdown performance work
  - Other upstream features and fixes

## [5.0.0] - 2026-11-26

### Added

- **Experimental remote sync**: devices sync through a tailcat WireGuard tunnel even when they are not on the same network — NAT traversal first, the official relay as the fallback, with no account (#1111 by @Pheobe-Southwood)
- **Experimental DSH remote control**: a remote DeepSeek Harness instance can act as an assistant, rendered in a WebView, reached through a tokenized public link or, with `@ds-hu/dsh-tailcat-remote` installed on the DSH, through a tailnet address (#1119 by @Pheobe-Southwood)
- **A subagent can be delegated to a named assistant**: the v3 capability comes back — besides the general subagent, a delegation can go to another assistant and inherit its prompt and model configuration (#1115 by @cup113)
- **Messaging between agents**: the subagent tools gain `send_message` and `interrupt` (#1121 by @cup113)
- Subagent depth is selectable from 1 to 3 (#1122 by @cup113)

### Changed

- **LAN sync protocol v11**: both ends must be upgraded before syncing again. The conversation and workspace hard caps are gone, and resumption and progress reporting are filled out (#1116 by @cup113)
- **The message queue changed**: the default is now steer — besides the end of an assistant reply, a tool call ending also inserts the queued message, which is what long workflows and subagents need (#1121 by @cup113)
- **macOS 12 and below are no longer supported**: tailcat requires macOS 13, so macOS 13.0 is the new minimum (#1111 by @Pheobe-Southwood)
- The installer grows: bundling tailcat's native libraries adds about 6 MB per architecture (#1111 by @Pheobe-Southwood)
- The LAN Sync settings entry is renamed **Convenient Sync**: it now also carries remote sync (#1111 by @Pheobe-Southwood)

### Fixed

- The PDF export button returns to upstream's placement and shows progress, which makes exporting a PDF on a phone a better experience (#1118 by @cup113)
- A drawing tool's picture is no longer injected automatically: the model fetches it through the tool when it wants it, so a finished picture is no longer injected as the user and pollutes the context (#1124 by @cup113)
- Their Letter evaluates the world book when it builds the request: entries that are not active in a normal conversation are no longer injected (#1124 by @cup113)
- A group chat can regenerate a single assistant reply (#1123 by @cup113)
- Subagents, the group director and drawing show the model's name rather than its ID (#1123 by @cup113)
- The subagent settings rows are restyled to match drawing (#1122 by @cup113)

## [4.8.0] - 2026-11-22

### Added

- **A built-in drawing tool**: a text model can call the drawing model configured in Kelivo and write a Markdown placeholder in its reply; the picture appears when it is generated (#1096 by @cup113)
- **Subagents, reworked**: a subagent needs no assistant of its own, inherits the workspace, can run a different model, does not block the reply, and can be woken and awaited (#1108 by @cup113)
- **A decision model can direct a group chat**: the director slot that picks the next speaker can hold a decision model (#1103 by @cup113)
- **MCP servers gain a This device only switch**: so a STDIO server whose path differs on each machine stops being synced back and forth (#1106 by @cup113)

### Changed

- **LAN sync, largely rebuilt, moves to protocol 10**: update every device before syncing (#1088, #1093, #1100, #1101, #1102, #1107 by @cup113)

### Fixed

- **Compression and prompt caching broke after a sync**: the conversation fields LAN sync was missing now travel (#1087 by @cup113)
- **The backup target is complete**: the file prefix follows the target, and the Kelivo label reads 1.3.2+ (#1098 by @cup113)
- **Switching assistants and group chats in the sidebar**: a tap now opens the conversation that matches the assistant or group it names, and follows Auto switch to Topics and New chat when switching assistants (#1094 by @cup113)

## [4.7.0] - 2026-11-16

### Changed

- **LAN sync rebuilt to close latent defects** (#1083, #1084 by @cup113, @hstate)
- **Re-based on Kelivo v1.3.6**: everything the upstream line has shipped since v1.3.4 (by @Chevey339)
  - Context compaction reworked
  - Start at login, with an option to stay in the tray
  - Russian, Korean and Turkish
  - Other changes and fixes
- Cuplivo's own manual compaction, tap-to-preview and crop implementations are replaced by upstream's, which do more (by @Chevey339)

## [4.6.0] - 2026-11-09

### Added

- **Markdown as a picture**: paste, import or drop Markdown and get both the preview and the exported image from Kelivo's own Markdown renderer — on desktop and mobile, from the same tools entry as translation (#1075 by @cup113)
- **Assistants and group chats can be shown apart**: configurable in Settings › Assistants and group chats (#1074 by @cup113)
- **A group chat's composer carries the quick entries**: control each member's search, reasoning, tools, quick phrases, skills, instruction injection and world book quickly and independently inside a group chat (#1081 by @cup113)
- Multi-image viewing pages on a phone (#1067 by @cup113)

### Changed

- **Re-based on Kelivo `master` at v1.3.4**: everything upstream has shipped since `v1.3.2` (by @Chevey339)
  - The desktop sidebar
  - A desktop layout that narrows into a compact one
  - Image-context management
  - Select-text quoting and translation (replacing Cuplivo's own implementation)
  - Other features and fixes
- The backup archive format moved from 3 to 4: a new backup cannot be imported by an older build (#1071 by @cup113)
- **Backup file names follow the backup target**: `cuplivo_backup_*.zip` for this build, `kelivo_backup_*.zip` for Kelivo; both namings are still discovered and cleaned up, whichever version wrote them (#1078 by @cup113)

### Added

- **Copy a link to a conversation, or to one message**: the conversation menu and the message ⋯ menu now offer **Copy Link**, writing `cuplivo://conversation/<id>` — with `?message=<id>` when copied from a message — which iOS opens straight into that conversation, scrolled to the message. A link is a pointer, not a copy: it resolves where the conversation exists (the device that copied it, or a device LAN sync carried it to), and a link whose conversation is not on this device now says so instead of doing nothing (#981)

### Fixed

- **A Cuplivo backup could not be imported into Kelivo at all**: the export now has a Kelivo-compatible target, so the `group_chats_v1` entity Kelivo 1.3.4 rejects outright never reaches the archive — even for a user who never created a group (#1071 by @cup113)
- **LAN sync lost what was switched on**: the per-assistant selections for instruction injection, world books and the like sync now, so context no longer changes by surprise (#1068 by @cup113)
- **Switching between a group chat and an assistant**: New conversation no longer stays inside the group — it opens the chosen assistant's own chat — and a group's backdrop no longer keeps the previous assistant's artwork (#1069 by @cup113). **This fix did not reach the 4.7.0 tree** — the re-base did not replay it, and the behaviour was restored structurally afterwards (#1092)
- A group chat on a phone showed two "+" (#1072 by @cup113)
- **Their letter could not arrive in time**: the background process and its notification are fixed (#1064 by @Pheobe-Southwood)

### Fixed

- A file dropped on a desktop tab stays on that tab: a tab that is not on screen no longer registers a drop target, so the chat composer behind it cannot swallow the file, and it no longer keeps the keyboard focus either
- A long pasted document still becomes one picture: past the pixel budget the sheet is drawn at a smaller whole ratio instead of failing, and the page says when that happened
- The Markdown image preview draws Mermaid diagrams the way the exported file does, redraws the sheet once per pause in typing rather than on every keystroke and caret move, and the desktop rail no longer keeps its own copy of the tab order

## [4.5.0] - 2026-11-01

### Added

- **Multi-assistant group chat**: a director decides which model speaks, so several assistants talk to each other (#1052 by @cup113)

### Changed

- The 「Assistants」 settings page is now 「Assistants & Group Chats」 (#1052 by @cup113)

### Fixed

- PDF export polish: weight, colours, the reasoning panel and code blocks all render properly in the export (#1045 by @cup113)
- The desktop assistant's gradient-background switch was missing: a gradient LAN sync carried over from a phone could not be turned off on a PC; the desktop assistant dialog has the full gradient settings again (#1053 by @cup113)
- Their Letter could stop altogether because of one ownerless letter: a future-dated letter whose owner assistant is gone no longer vetoes the re-arm of every other pending letter (#1051 by @cup113)

## [4.4.0] - 2026-10-27

### Added

- **Message replies**: a QQ-style quote interaction for messages (#1027 by @cup113)
- **PDF export**: export a conversation as a PDF from the share sheet (#1028 by @cup113)
- **Recycle bin**: recover a recently deleted conversation or assistant — and content a LAN sync overwrote by mistake — within 90 days, 256 MB or 1,000 entries (#1035 by @cup113)
- **LAN sync for workspaces**: LAN sync now syncs workspaces (#1030 by @cup113)
- Chat suggestions per assistant: each assistant can switch them off on its own, so different uses stay apart (#1024 by @cup113)
- Android conversation links: Android can copy a message as a `cuplivo://` link, so an outside app such as a note-taking one can open that conversation (#1034 by @capsudo, @cup113)

### Changed

- **Re-based on Kelivo `master` at `b1702b3a9`** (Flutter 3.47.6): everything upstream has shipped since Kelivo `v1.3.1` (by @Chevey339)
  - A built-in browser
  - Reworked Markdown rendering
  - DeepSeek search support
  - Better context management
  - A Windows data directory that can be moved
  - A number of bug fixes
- **LAN sync connectivity reworked**: address management is stronger for people who move between several places, with less standing text (#1030 by @cup113)

### Fixed

- Their Letter delivery: each letter is delivered at most once (#1025 by @Pheobe-Southwood)
- Several settings were not carried by LAN sync: the scattered settings it had missed — the memory injection count among them — now sync, with a test so the next omission cannot happen (#1022 by @cup113)
- LAN sync dropped after closing to the tray: with "close to tray" on, hiding the window no longer stops the LAN sync port listening (#1036 by @cup113)

## [4.3.0] - 2026-10-14

### Added

- **A LAN sync that brings data says so**: a LAN sync that receives messages shows a toast, so you no longer have to open the LAN Sync panel to check (#1006 by @cup113)
- **Conversation and message links**: the message ⋯ menu now offers **Copy Link**, writing a `kelivo://` link — on iOS, tapping it opens that conversation scrolled to the message (#1013 by @cup113)
- **A configurable "Focus Input" shortcut**: desktop only; the chat interface can bind a shortcut that focuses the composer (#1012 by @cup113)

### Fixed

- **LAN sync no longer fails permanently**: when one device had deleted (or regenerated past) a message that the other device had generated, every sync session with that peer failed with `FOREIGN KEY constraint failed` (#1009 by @cup113)
- **The LAN sync status dot**: an automatic sync that has not actually connected no longer turns the dot green for a while (#1006 by @cup113)
- **A re-pair keeps the networks already used**: moving between n locations now needs n pairings, instead of a re-pair every time the location changes (#1006 by @cup113)
- **Clickable things in assistant replies show the hand cursor**: hovering a link, an inline image, a `<details>` label and the like shows the hand instead of the I-beam (#1014 by @cup113)
- **Composer focus after returning to the foreground**: re-applies the v2/3 change — on platforms other than iOS the composer no longer loses focus when the app is resumed (#1012 by @cup113)
- **Their Letter delivery**: a fired letter is no longer dropped when the app is alive but backgrounded (#1008 by @Pheobe-Southwood)
- **Their Letter on iOS**: a care time reached while the app is alive now generates the letter in-app, the same foreground executor Kelivo's own iOS scheduled tasks run, instead of waiting for the next resume (#1008 by @Pheobe-Southwood)
- **Proactive care readiness on Android**: with the exact-alarm grant missing (or unreadable), a scheduled conversation shows 「Waiting for permission」 rather than a time the system will not honour (#1008 by @Pheobe-Southwood)
- **Care letters in the open chat**: a delivered letter reloads the conversation the moment it is stored instead of after the trailing next-time decision, so it no longer looks like the letter never arrived (#1008 by @Pheobe-Southwood)
- **Assistant name in chat**: 「Use Assistant Name」 now shows the name on its own instead of being suppressed by the global 「Show Model Name」 switch (#1008 by @Pheobe-Southwood)
- **A stale "Their Letter" notification on iOS**: `IosProactiveCareScheduler.rescheduleAll` now cancels arrival notifications for conversations that dropped out of the pending set (past-due, disabled, or replaced on restore) and passes the bare conversation id that Kelivo's notification adapter prefixes in both `schedule` and `cancel`, so stale arrival notifications no longer survive re-arming (#1007 by @Pheobe-Southwood)
- **A letter taking minutes to show up after tapping its notification**: on a cold start `resumed` arrives before the conversation cache is loaded, so the overdue catch-up could only see an empty list; `initChat` now kicks off the catch-up again (`unawaited`) once the data is ready, and `onLetterPersisted` reloads the open window as soon as the letter is stored (#1007 by @Pheobe-Southwood)
- **A fired letter on Android waiting for the app to come back to the front**: while the process is alive but the UI is not in front, the letter is handed straight to Dart instead of waiting for a foreground-service start or the next `MainActivity.onStart` (it still posts its own notification once stored) (#1007 by @Pheobe-Southwood)
- **iOS logs when an arrival notification was refused**: a missing notification grant or a full pending queue is logged so it is explicit that the letter then depends on the in-app executor and the catch-up (#1007 by @Pheobe-Southwood)

## [4.2.0] - 2026-10-09

> Cuplivo 4.2 re-bases on Kelivo **v1.3.1**. As with every re-base, Cuplivo's own features are re-implemented on the new baseline rather than ported forward from the old one, so this release also carries every upstream change since Kelivo v1.3.0.
>
> Worth repeating as well: Cuplivo v4 and v3 have different package names, so both can be installed side by side — and data has to be migrated by hand.

### Changed

- Re-based on **Kelivo v1.3.1** (Flutter 3.47.6). The upstream changes this brings in are mainly:
  - A **context indicator bar**
  - **Queued sending** for the composer button
  - Native **audio, video and PDF input**
  - DeepSeek can return its thinking on turns without a tool call
  - Ctrl+C on desktop copies directly instead of requiring a right-click
  - MCP tool schemas are persisted, so API requests no longer break once an MCP tool's state changes
  - Per-conversation draft persistence (QQ-style; it absorbs and improves on the Cuplivo feature)
  - A better Bing search experience
  - Improved OAuth request and callback compatibility
  - Fine-grained scope selection for backup / import
  - Fewer cases where a restore leaves the app locked
- **Unsent image preview and cropping**: clicking an image draft in the composer now opens a preview whether or not manual compression is on, with manual compression and cropping moved into its toolbar — so on mobile, users who enable the crop setting no longer land in the cropper automatically after choosing or taking a photo (#992 by @hstate, @cup113)

### Fixed

- **Their Letter (Proactive Care) on desktop**: Windows, macOS and Linux now have an entry point, in the **Roleplay** tab of the assistant settings dialog. Windows still shows no system notification for a delivered letter; the letter itself lands in the conversation (#996 by @Pheobe-Southwood)

## [4.1.0] - 2026-10-04

### Added

- **Their Letter (Proactive Care) returns, now cross-platform**: the proactive care of v3.2.1 is back, reusing Kelivo v1.3.0's scheduled-tasks infrastructure and broadened from Android to every platform, with a new **Roleplay** tab (#935, #976 by @Pheobe-Southwood)

### Fixed

- **LAN sync panel**: peer connectivity is now correct in an environment that has a proxy (#952 by @cup113)

## [4.0.1] - 2026-09-30

### Fixed

- **Manual image compression**: the resolution is shown as soon as the editor opens instead of waiting for the decode to finish, the before/after preview reflects the change more truthfully and reacts immediately, and compressing the same image twice is prevented (#946 by @cup113)
- **LAN sync**: IPv6 support, refined filtering, multi-IP connection probing and a polished panel make it markedly more usable (#947 by @cup113)
- Developer experience: contributors to this repository no longer see unrelated Windows-side errors

## [4.0.0] - 2026-09-28

> Cuplivo 4.0 — a restart
>
> v3.2.1 was the last release of the line that forked from Kelivo v1.1.17 and kept developing on top of it. The divergence grew too large: every change had to be synced by hand and checked for compatibility, which made that line unsustainable.
>
> In 4.0 we moved the whole code base onto the Kelivo v1.3.0 baseline and re-implemented part of Cuplivo's own features. From here on this repository also re-bases on every Kelivo release instead of diverging permanently; when upstream lands an architectural change, Cuplivo's own features are re-done as cherry-picks on the new baseline.

### ⚠️ Before you upgrade

- **4.0 is not an incremental update on 3.x**: with the new baseline, some features of v3.x have not been re-implemented yet (see *Removed*). What you get in exchange is much stronger compatibility with Kelivo, plus upstream's more complete workspace / sandbox, Skills, scheduled tasks and more.
- **Nothing you have installed is overwritten**: 4.0's package name and install location differ from both Kelivo's and Cuplivo 3.x's, so the three can coexist and never overwrite each other's data; for the same reason, **data is not migrated automatically either**.
- **Migrating from Cuplivo 3.x**: in 3.x, open **Data Migration → Export Kelivo-Compatible Backup** (the "Move out to…" entry — **not** the plain Backup / Export), then restore that file in 4.0 via **Backup & Restore → Import Backup File**.
- **Migrating from Kelivo**: export a backup in Kelivo and restore it in 4.0 directly — no conversion needed.

### Added

> (Relative to Cuplivo v3.x these are re-implementations: changes made on the Kelivo v1.3.0 baseline.)

- **LAN sync**: a more complete LAN sync — pair once, no restart needed after syncing (#932 by @cup113)
- **Manual-first image compression**: manual compression alongside Kelivo's automatic pipeline, so the level can be chosen per image, with a rich preview (#925 by @cup113)
- **Input draft**: unsent composer content (text, image paths and document attachments) is kept, so an accidental exit no longer loses it (#930 by @cup113)

### Changed

- Workspace / sandbox, Skills, background generation, scheduled tasks and more come upgraded with the Kelivo v1.3.0 baseline
- Platform identity unified as Cuplivo: application id `com.cuplivo.cuplivo`, Dart package `Cuplivo`, covering window titles, notifications, share text and the User-Agent and other outward-facing identity

### Removed

Features of v3.x that the new baseline does not carry over: multi-assistant group chat (director-orchestrated), multi-AI side-by-side comparison, delete recovery / recycle bin, and subagent delegation.

## [3.2.1] - 2026-09-12

> Kelivo v1.2.7 shipped more mature workspace/sandbox, Skills, background generation and scheduled tasks. We consider Cuplivo to have fulfilled its mission, so v3.2.1 is the last major update for the current stage. Contributors will move on to Kelivo's Issues and PRs to keep contributing to our mainline.

### Added

- **Inbound system share**: Other apps can send text/images/files to Cuplivo via the system share sheet; content lands in the input box without auto-send — friendly to phones with weak file management (#833 by @cup113)
- **User-managed translation target languages**: The target-language list is now user-managed, expanded from 9 to 16 languages (#826 by @cup113)
- **LAN sync quick connect**: Remembers the last 5 endpoints and adds QR-code / copy-link quick connect (#830 by @cup113)
- Statistics filters: filter the stats page by model/provider, assistant and topic; overview metrics, heatmap, usage trend and rankings all react (#811 by @ook826092-cloud, @cup113)
- Qwen Audio streaming ASR: ports upstream Qwen Audio real-time recognition with the sample-rate fix (#792 by @cup113, @YnSaki)
- Per-model reasoning-effort vocabulary override: declare supported reasoning levels for niche/unlisted models, enabling higher levels such as `xhigh` (#797 by @cup113)
- Preset sync to existing conversations: adding/editing assistant preset messages can now be applied to existing conversations (#796 by @cup113)
- Location local tool: ports upstream `get_current_location` (Android + iOS) (#794 by @cup113, @Chevey339)
- Desktop process restart: ports upstream process-restart; desktop now uses `Restart.restartApp` (#799 by @cup113, @Chevey339)

### Fixed

- Android chat input: keeps the selection toolbar visible after Select All (#838 by @cup113)
- WeChat IME image paste: byte-driven `image/*` negotiation fixes the "this input does not support image pasting" prompt still shown on v3.1.2 (#829 by @cup113)
- Thinking-step expand/collapse persistence: manual toggles are written back into the message payload, surviving restart / switching / sync (#832 by @cup113)
- Group chat queued sends: queued input is kept when leaving the group chat page instead of being silently dropped (#793 by @cup113)
- Android Alpine sandbox rootfs: re-resolves guest symlinks, fixing "no bin/sh" during base install (#825 by @cup113, @Chevey339)
- Desktop logs folder: opened via platform commands (fixes unresponsive / crash on Windows) (#828 by @cup113)
- Desktop provider settings dialog: custom-request expansion and balance-query loading state now refresh in place (#822 by @cup113)
- Windows title bar: matches the page background again in non-pure-background mode (#821 by @cup113)
- Gemini streaming: ignores empty STOP frames at the head of a response, avoiding premature completion (#790 by @cup113)

## [3.2.0] - 2026-09-07

### Added

- **Android workspace sandbox auto-start & keep-alive** — terminal keep-alive and auto-open on app launch, so MCP servers, gateways and other long-running services start with the sandbox (#692 by @Pheobe-Southwood)
- **Android background keep-alive guide page** — a new settings guide walks Chinese OEM ROM users through foreground-service whitelist config (#704 by @cup113)
- **Configurable exponential-backoff auto-retry** — off by default; helps multi-round tasks and flaky model calls (#675 by @cup113, @Chevey339)
- **Multi-bubble rendering** — optional setting splits assistant replies into independent bubbles by blank lines, improving long-reply reading (#688 by @Pheobe-Southwood, @xuanxuan9929)
- **Per-conversation care schedules** — "Ta's Letters" plans moved from assistant-shared to per-conversation, with follow-assistant / explicit on / off states, avoiding same-assistant schedule conflicts (#640 by @Pheobe-Southwood)
- **Conversation model locking** — optional setting: switching assistant models no longer disturbs the model selected in existing conversations (#611 by @cup113)
- **New model adapters** — GPT-6 Astra, Claude Fable 5.1, Qwen 3.8, Muse 1.3, GLM-5.3 (#752 by @cup113, @Chevey339)
- **Group chat image input** — images can now be sent in group chats, matched to each assistant's model capabilities (#699 by @cup113)
- **Shortcut commands** — quick phrases and command injection merged into unified "shortcut commands": four injection points (system prompt / before & after user message / on input focus), per-round or session-persistent activation (#693 by @Pheobe-Southwood)
- **Backup auto snapshots** — automatic local backup snapshots, capped at 3, guarding against data loss from missed manual backups (#612 by @banana4432, @cup113)
- **Reasoning budget slider** — the mobile reasoning budget sheet redesigned as a custom animated slider (#759 by @cup113, @Chevey339)
- Dedicated subagent config page: consolidates subagent settings, replacing the incomplete old dialog (#701 by @cup113)
- Save temporary conversations: one tap promotes a temporary conversation to history (#745 by @cup113)
- Font file deletion: storage management can list and delete imported fonts (#747 by @cup113)
- Desktop group chat embedding: no longer a full-window route over the shell; embedded in a tab with dialog-based settings (#756 by @cup113)
- Model compatibility: GLM-5.2, Kimi K2.6 and DashScope thinking-only rules (issue #732) (#753 by @cup113, @Chevey339)

### Fixed

- **Math rendering** — vendored flutter_math_fork fixes ovalbox/operatorname/\tag rendering errors (#655 by @cup113, @Chevey339)
- **Desktop group chat creation** — fixed silent creation failure (#716 by @cup113)
- **Zero-width characters in copy** — rendered-text selection no longer copies U+200B (#757 by @cup113)
- **Workspace root settings** — restored Windows workspace-root relocation, moved into the workspace settings pane to help save C-drive space (#758 by @cup113)
- Memory tool feedback: writes return JSON with explicit success, stopping infinite memory creation (#719 by @cup113)
- Android dependency installs: mirror source selection prevents install hangs (#703 by @cup113)
- iOS keep-alive permissions: restored/synced toggles now match OS permission state, fixing silent failure on new-device restores (#746 by @cup113)
- Thinking-tag leakage: utility text generation (titles/summaries/suggestions) strips `<think>` tags, including re-generated titles (#697 by @cup113)
- MiniMax no-thinking mode: request now carries thinking-control params (#721 by @cup113)
- Workspace export: skips Unix socket files, no longer fails on unreadable special files (#727 by @cup113)
- Streaming tables & preview: table scroll offset preserved during streaming; HTML preview spinner stops restarting (#718 by @cup113, @Chevey339)
- Stale tool card extents: no longer corrupt the timeline render range during streaming (#670 by @cup113, @Chevey339)
- Markdown emphasis: stronger bold/italic boundary matching in code blocks (#683 by @cup113)
- Gemini thought-signature: upstream artifact-storage fix ported; no more 400s from missing/leaked tool history (#702 by @cup113, @Chevey339)
- OpenCode session headers: stable session headers for OpenCode Go (#715 by @cup113, @Chevey339)
- Markdown paragraphs & bubbles: copy/select-all keeps paragraph breaks; bubble size matches streamed vs final states (#717 by @cup113, @Chevey339)
- Web dialog-style import: fixed GitHub import dialog full-height and horizontal truncation (#720 by @cup113)
- Desktop deletion conflicts: "View" opens the conflict page directly, no longer routing via the storage page (#748 by @cup113)
- Auto-retry countdown: visible in later rounds and tool-only rounds (#749 by @cup113, @Chevey339)

## [3.1.2] - 2026-09-03

### Added

- **Message bubble styles** — synced upstream bubbles (#667 by @cup113, @Chevey339)
- Android IME image paste: chat bar supports pasting images from the IME clipboard (e.g. Gboard / WeChat) (#658 by @cup113, @Chevey339)
- Android WebView PDF export: conversations can be exported/printed to PDF from WebView mode on Android (#627 by @Pheobe-Southwood)
- Android high refresh rate: supported devices can request high refresh rate (#657 by @cup113)
- LAN sync overwrite optimization: devices can be assigned a data weight to prevent old data from silently overwriting newer data (#622 by @cup113)
- Cache file listings: storage page lists cache files per subcategory for viewing and selective cleanup (#653 by @cup113)
- Backup entry redesign: quick entry can be disabled in settings; UI optimized against truncated display (#660 by @cup113)

### Fixed

- **Parallel tool approvals**: each tool call keeps its own approval state; UI no longer affected by same-named tools (#671 by @cup113)
- **Markdown selection**: code blocks and table cells are selectable across boundaries (#659 by @cup113)
- Markdown code fences: underscores adjacent to letters no longer misdetected as italics (#674 by @cup113)
- TTS: read-aloud excludes markdown code (#654 by @cup113, @Chevey339)
- Desktop WebView experience: quick toggle to enable WebView from the style config page on desktop (#684 by @Pheobe-Southwood)

## [3.1.1] - 2026-08-30

### Added

- **Backup page redesign**: the backup page has been redesigned with a shortcut entry added on the home page for a smoother experience (#306 by @cup113)
- **Conversation export to PDF**: export conversations to PDF — limited to Windows + WebView mode (#293 by @cup113)
- **Message multi-select & share merged**: conversation message multi-select and share are unified into a single entry (#561 by @cup113)
- **Import restore progress modal**: backup imports are locked behind a modal with live restore progress, preventing accidental operations and blind waiting (#583 by @cup113)
- **World book discovery**: expanding the input bar shows world books grouped, and active assistants can be bound quickly when creating/editing entries (#501 by @cup113)
- **Hide built-in providers**: built-in providers can be hidden (#295 by @cup113)

### Fixed

- **WebView font rendering**: fixed the Web conversation view not using the selected app/code fonts (#600 by @cup113)
- **WebView mobile scrolling & iOS compatibility**: mobile touch panning is handed back to the WebView; iOS now serves the shell from a loopback HTTP origin, fixing WebView failure to open (#619, #617 by @cup113)
- **Desktop panel width persistence**: side panel widths are restored on restart (#594 by @cup113)
- **Chat background bounce with keyboard**: the chat background stays still when the keyboard opens (#297 by @cup113, @Chevey339)
- SSRF guard now passes through fake-IP DNS answers, no longer blocking legitimate domains (#547 by @HowieATP, @cup113)
- Context management entry became dead after folding into "+" — the button now works again (#603 by @cup113)
- Preset messages: fixed infinite preset creation; preset-only conversations are recycled on leave and the send queue is scoped per conversation (#592 by @cup113)

## [3.1.0] - 2026-08-28

### Added

- **Experimental Web conversation view**: with the experimental toggle enabled, regular conversations on Android/iOS/macOS/Windows can switch to WebView rendering, supporting import of declarative "Web conversation style library" JSON styles, including bubble styling once enabled (#555 by @Pheobe-Southwood)
- **Backup v2 (JSONL + LWW)**: the backup format is upgraded to streaming JSONL writes, lowering peak memory for large backup restore and export, while keeping the Kelivo-compatible export path (#560 by @cup113)
- **Backup export experience**: export stages now show progress and elapsed time, avoiding blind re-taps; fixes silent export failures (#549 by @cup113)
- **Message reply**: added a QQ-style reply feature (via long-press text selection or the message-level "More" button), with smart quote display and context trimming (#559 by @cup113)
- **Assistant & conversation-level working directories**: assistants and conversations can keep independent working directories per workspace, and automatically load `AGENTS.md` into the system prompt (#495 by @Pheobe-Southwood)
- **Customizable input bar buttons**: input bar buttons can be reordered and shown directly or tucked into "More" (#532 by @cup113)
- **Local device tools**: ported upstream screen time and calendar local tools (screen time is Android-only; calendar supports Android/iOS, with optional reminders for `calendar_create`) (#534 by @cup113, @Chevey339)
- Workspace dependency expansion: new detection for GitHub CLI, curl, OpenSSH Client, zip/unzip, compile toolchains, plus dependency prerequisites
- Keep message versions when forking: new "Keep message versions when forking" switch, off by default (#548 by @cup113, @Chevey339)
- Smart time injection compatibility: synced upstream time injection UI — append current time row, volatile-variable ⚠ badges, and format info (#541 by @cup113, @Chevey339)
- Import from new Kelivo: backup page gains an import entry and guide for newer Kelivo versions (#566 by @Pheobe-Southwood)
- Opt-out for screen awake during generation: mobile screen-awake during generation can now be disabled (#568 by @cup113)

### Changed

- **Business preferences migrated to SQLite**: business preferences now live in a SQLite KV table instead of SharedPreferences, making persistence more reliable (#560 by @cup113, @Chevey339)
- **Subagent UX upgrade**: unified terminology to "delegate to subagent", improved setup guidance, and retired the rarely-useful non-waiting delegation to avoid user/AI confusion (#542 by @cup113)
- **MCP connection synced with upstream**: safe session reuse, heartbeat mechanism retired (#558 by @cup113, @Chevey339)
- Search service copy: Fetch functionality is now uniformly phrased as "Browse" (#563 by @Pheobe-Southwood)

### Fixed

- **Android SAF mount sync**: fixed zero-file copies caused by `path_provider` directory layout not matching the native path allowlist (#529 by @HowieATP, @cup113)
- **Markdown code block rendering**: unified the code scanning engine, correctly rendering text like `D:\` instead of treating it as escaped (#561 by @cup113)
- Tools Hub: the Tools Hub button no longer requires an MCP server, improving discoverability of local tools and terminal; row pitch tightened for a more compact UI (#550 by @cup113)
- Workspace dependency detection: failures no longer overwrite previous successful results (#567 by @Pheobe-Southwood)
- Fixed post-send chat "bounce": ported upstream `super-silver-list` to prevent mis-framed scroll (#530 by @cup113, @Chevey339)
- iOS Live Activities: orphaned activity cards are cleaned up on launch and before creating a new one (#536 by @HowieATP); fixed ActivityKit build compatibility (#564 by @Pheobe-Southwood)
- Math formula export: keeps display-math source intact; wide formulas scale down to fit the export canvas (#539 by @HowieATP)
- Sandbox runtime: fixed iOS Node termination without fetch, removed fixed exit waits and polling, Android tar buffer reuse (#562 by @Pheobe-Southwood)
- iOS sandbox pipes: transferred pipe read-end ownership to fix fd races (#535 by @HowieATP)

## [3.0.3] - 2026-08-22

### Added

- **Android SAF external-directory mounts**: mount Android external directories into the workspace via SAF with scheduled syncing (#316 by @cup113, @Pheobe-Southwood)
- **Search services sync**: synced upstream search services (new providers, account usage) (#510, #511 by @cup113, @Chevey339)
- **Custom themes**: ported upstream custom theme system (#516, #300 by @cup113, @Chevey339)
- **Markdown performance**: ported upstream incremental streaming Markdown block renderer for smoother live rendering of long answers (#334 by @cup113, @Chevey339, @banana4432, #527 by @Pheobe-Southwood)
- New model support: deepseek-v4-flash-vision, Qwen3.8 series, muse spark series, grok-4.6, gemini-3.7-flash, dots3-note (#513 by @cup113, #524 by @cup113, @VictorSun92)
- Pin a startup assistant: a chosen assistant is auto-selected when the app restarts (#517 by @cup113)
- Keep screen on while generating: mobile keeps the screen on during AI generation (#520 by @cup113)
- GLM-OCR support: official GLM-OCR service and empty prompts (#519 by @cup113, @Chevey339)
- Manual database compaction: one-click compact the SQLite database to reclaim freelist holes (#508 by @cup113)
- Live panel visual unification: live entries unified inside the input bar card with a unified rounded-border style (#523 by @cup113, @getpaseo)

### Fixed

- **LAN sync**: added restore progress display; no longer uploads unnecessary files; blocked sync sessions are closed, fixing long-duration syncs and weak signals (#509, #515 by @cup113)
- **Gemini compatibility**: stripped `additionalProperties` from tool schemas, fixing tool call failures (#425 by @cup113)
- Android 32-bit ARM sandbox: sandbox runtime now supports 32-bit ARM devices (#496 by @Pheobe-Southwood)
- iOS sandbox: uses the system DNS to prevent network unavailability; rootfs is installed atomically to prevent mid-install corruption; fixed sandbox commands escaping the working directory (#463 by @cup113, #471 by @HowieATP, #456 by @HowieATP)
- World-book keywords: the input keeps focus after adding a keyword, so the keyboard stays open for quick additions (#514 by @cup113, @xuanxuan9929)
- Storage scan: tolerates unreadable subdirectories, no longer interrupting usage scans (#525 by @cup113)
- Backup merge: restore merge no longer syncs proxy settings (#512 by @cup113)

## [3.0.2] - 2026-08-18

### Added

- **Tools Hub**: MCP servers, local tools, and workspace management (including mounts and Android terminal launch) unified into the original MCP entry, for quick adjustments during chat (#491 by @cup113)
- **iOS background keep-alive**: ported OpenMinis' advanced background keep-alive to iOS, so proactive care and background tasks can run on iOS (#434 by @banana4432, @OpenMinis)
- **Translucent Markdown blocks**: code, table, and `<details>` blocks now use translucent backgrounds, improving the look over chat background images (#452 by @cup113)
- **Batch pin/unpin**: pin or unpin multiple conversations at once from conversation select mode (#487 by @cup113)

### Fixed

- **Memory race**: memory edits are now serialized to prevent duplicate IDs from parallel `create_memory` calls and similar issues (#479 by @xuanxuan9929, @cup113)
- **Backup compatibility**: `chats.json` is exported as version 1, so Cuplivo backups can be imported back into Kelivo (#453 by @banana4432)
- **Backup & sync**: importing Kelivo v1.2.x backup files now guides users to the website to downgrade instead of silently overwriting and losing data; backups restore reliably when importing files; LAN sync now covers settings (#480 by @cup113)
- **Storage space manager**: new usage categories (workspace/skills/fonts/sandbox) so the size distribution displays completely; new sandbox cleanup; statistics now use streaming scanning to avoid freezes (#451 by @cup113)
- Edited message versions now keep their original timestamp (#488 by @cup113, @xuanxuan9929)
- Storage cleanup: iOS automatically cleans up clipboard paste temp files and honors the Dart-provided file name on save (#469 by @HowieATP)
- Google API: non-string enum values are filtered out so tool calls no longer fail for models like Gemini 3.5 Flash Lite (#489 by @cup113, @rikkahub)
- Ta's message: world-book time is now injected into the context, grounding the AI in the current in-world time (#494 by @Pheobe-Southwood)
- Log analysis: a filename marker with a token budget prevents token explosion during log analysis (#435 by @banana4432)
- Workspace files: on mobile, HTML files render in the built-in WebView and images render in-app, avoiding system viewers that lack format support (#492 by @cup113)
- Math formula PNG export: transparent background; mobile now saves the PNG to the gallery (#490 by @cup113)
- Reminder improvements: backup reminder now uses a one-shot timer instead of 1-minute polling; update checks respect the disabled setting (#375 by @HowieATP, @cup113, @Chevey339)
- Sandbox: Android rootfs extraction skips `./` root-dir entries instead of failing (#472 by @HowieATP)
- Sandbox: shell output truncation no longer splits UTF-16 surrogate pairs (#468 by @HowieATP, @cup113)
- Mini-map and global search strip `<thinking>` tags, matching message rendering (#455 by @HowieATP)
- Chinese locales: remaining "skills" strings localized to 技能 (#482 by @banana4432, @cup113)

## [3.0.1] - 2026-08-15

> ℹ️ v3.0.1 is the first stable release of the v3 line. v3 mainly introduced the sandbox and speech recognition, improved multi-workspace, and retired the built-in fetch, filesystem, and subagent MCP servers — this may be a breaking change. See [https://github.com/cuplivo/cuplivo/releases/tag/v3.0.0](https://github.com/cuplivo/cuplivo/releases/tag/v3.0.0) for details.

### Added

- **Android interactive terminal**: a Termux-like terminal can be opened on Android, independent of the Shell tool; no keep-alive yet, no persistence across restarts (#428 by @Pheobe-Southwood)
- Image-mode refactor: image-generation options moved into a collapsible live panel, with quick switching from chat mode to image mode and usage notes (#438 by @cup113)
- AI log analysis: let AI analyze redacted logs right from the request log UI (#390 by @banana4432)
- Tool API: OpenRouter image generation tool compatibility (#346 by @cup113, @Chevey339)
- Skills: collapsible groups (#426 by @xuanxuan9929, @cup113)
- Rendering: compatible with `<thinking></thinking>` reasoning tags (#354 by @cup113, @Chevey339)

### Changed

- Multi-assistant group chats merged into the assistant list to reduce entry clutter (#403 by @banana4432)
- Disabled .so compression for faster cold start and lower post-install storage (#353 by @Pheobe-Southwood)
- Updated the reasoning content replay mechanism (#351 by @cup113, @Chevey339)
- Sandbox commands now inject GOMAXPROCS/GODEBUG to lower Go runtime overhead under emulation (#376 by @xuanxuan9929)

### Fixed

- Fixed **iOS** background tasks not starting due to an identifier naming mismatch (#382 by @HowieATP)
- Fixed **shell** tool calls causing **crashes/freezes** (#431 by @Pheobe-Southwood, #383 by @HowieATP)
- Fixed an Android sandbox dependency-install race that could corrupt the filesystem (#408 by @Pheobe-Southwood)
- Fixed proactive care "Ta's message" not triggering when the foreground countdown elapsed (#424 by @Pheobe-Southwood)
- Fixed sandbox dependencies being invisible (#427 by @Pheobe-Southwood)
- Fixed DeepSeek Responses API reasoning and cache-hit anomalies (#368 by @cup113, @Chevey339)

## [3.0.0] - 2026-08-13

> ⚠️ Major release — features may be unstable. Replacing built-in MCP with local tools is a breaking change: historical task context may be polluted, but newly-created conversations are unaffected.

### Added

- Linux sandbox support: **Android** can select a distribution in-app, **iOS** runs the sandbox via iSH; users who complete the setup **can execute command-line tools** (#301)
- Built-in multi-workspace: on all platforms, simple file read/write without downloading a Linux kernel; the built-in workspace does not support command-line execution (#301)
- Speech recognition (ASR): ported from upstream, selectable ASR services with per-assistant configuration (#330)
- Text-to-speech (TTS) expansion: synced upstream TTS providers Qwen Audio / StepFun / Fish Audio (#332, #337)
- Skills built-in tools: the assistant can now call tools to import and create Skills (#319)
- Skills panel revamp: improved UI mimicking the MCP style; removed the "+" button in the bottom-right of the management interface to avoid blocking (#313, #344)
- Math formula export: **block-level formulas** can be copied as LaTeX / copied as PNG / downloaded as PNG (#345)
- Batch export conversations: export multiple conversations to Markdown in one go (#276, #305)
- Live panel expansion: the live panel now shows download progress and unifies the image-generation mode and ignore-image-warning design style (#347)

### Changed

- Windows rounded app icon (#327)
- Rebranding completed: remaining Kelivo user-visible/outbound identity replaced with Cuplivo; removed the Discord link and the KelivoIN built-in provider (#286)
- Refactored conversation generation: general chat, multi-assistant group chat, multi-AI comparison, and subagents now flow through a single engine, eliminating incomplete duplicate implementations (#287)

### Removed

- Retired the built-in fetch, filesystem, and subagent MCP servers: replaced by the workspace local tools above (#301)

### Fixed

- Switching conversations mid-chat no longer resets the thinking card's timer to zero and auto-collapses it (#287)

## [2.7.1] - 2026-08-11

> ℹ️ If you've been experiencing crashes on Windows, please upgrade: this release fully fixes the crash that occurred after maximizing the window, closing dialogs, or navigating between pages, introduced in v2.2.0.

### Added

- Message-level search: search within a conversation's mini-map, filter to matching messages, and highlight the matches (#270)
- Image-compression backup sync: bidirectional import/export of the new Kelivo image-compression settings (#124)
- Test connection improvements: the current model is now auto-selected (#280)

### Fixed

- Windows crash fix: replaced the built-in slider with Syncfusion (SfSliderTile) to fix crashes caused by a corrupted accessibility tree (#281, fixes the regression introduced by #119, a Flutter compatibility issue)
- MiniMax TTS emotion parameter support: clearing the "emotion" input lets the AI decide the emotion from content (auto mode) (#284)

## [2.7.0] - 2026-08-10

> ℹ️ Android users please note: the in-app auto-update previously always downloaded the x86_64 build; this was fixed in 2.6.3, but if you are still on a version older than 2.6.3, you still need to grab the arm64-v8a APK from the GitHub Release page.

### Added

- Full subagent experience: new wait mode lets a subagent return its result to the main agent for further processing, with a live progress panel in the parent conversation; parallel calls supported (#251)
- Workspace enhancements: the built-in workspace directory is now user-configurable on desktop; added "open externally" and share buttons; improved file preview line numbers; fixed empty-folder display (#250)
- HTML rendering enhancement: HTML code blocks now render inline in the chat list — just have the assistant output an HTML code block — enhancing role-play and other chat experiences (#203)
- Input drafts: your typed input is saved as a draft and restored when the app restarts, recovering your last unsent content (#246)
- Image generation options panel: visual configuration for OpenAI Images API models — quickly control quality, size/aspect ratio, output format, count, and more (#248)
- Default behavior changes: DeepSeek provider enabled by default; assistant temperature / top_p and similar parameters disabled by default; request logging on by default with a 50 MB cap; users with existing configurations are unaffected (#240)
- Slightly smaller install package size (#241)

### Fixed

- Long-message streaming performance: smart throttling added for rendering and database writes (#232)
- Multi-assistant group chat: assistants are now aware of the members in a group chat; fixed the settings UI; group avatars can now be set (#219)
- Kaomoji rendering: bundled a fallback font for rare characters so kaomoji are no longer rendered incorrectly (#249)
- Token statistics: assistant messages with multi-round tool calls now count their tokens as a sum — in-app statistics no longer undercount token consumption (#247)

## [2.6.3] - 2026-08-08

> ℹ️ Android users please note: the in-app auto-update previously always downloaded the x86_64 build; this has been fixed, but to obtain this version you still need to grab the arm64-v8a APK from the GitHub Release page.

### Added

- Migrate from RikkaHub: import backups converted to the Cuplivo-compatible format via the migration website (#165)
- Built-in filesystem enhancements: browse mounted directories in an in-app file browser; grep results now return paginated matches with surrounding context; inspect code structure via `kelivo_outline`; download internet resources into the workspace; long webpages overflow to a workspace cache for continued reading (#221, #222)
- Compression mode enhancement: manual "keep recent N messages" compression, improving role-play / novel-writing sessions and reducing style drift (#236)
- Default compress/OCR prompt presets: more detailed built-in prompts with quick switching (#143)

### Fixed

- Markdown math rendering: multi-line formulas inside lists, plus `\tag` support (#227)
- Android update download: the in-app update now picks the APK matching the device ABI instead of always grabbing x86_64 (#230)
- LAN sync: proxy bypass, firewall auto-allow prompt, and mobile bottom-sheet fixes (#182)
- MCP UI simplification: advanced settings folded behind a disclosure (#224)

## [2.6.2] - 2026-08-07

### Fixed

- Temporary conversation: user messages can now be edited and resent (#215)
- Storage: iOS can now clear its temp file directory, and the system frees finished temp files more promptly (#223)
- Gemini API: parallel tool calls are now consolidated (#214)
- MCP OAuth: expired tokens are automatically refreshed (#225)
- Stability: uncaught errors are handled more gracefully — logged forcibly instead of crashing (#216)
- Rebranding: replaced the remaining icons, moved the QQ group to a dedicated one, and updated iOS usage instructions

## [2.6.1] - 2026-08-06

> v2.6.0 was a preview release; highlights include the new app icon, built-in filesystem MCP server, and Smart OCR mode decisions.

### Fixed

- Multi-assistant group chat: fixed a crash on Windows when navigating back from a group conversation (#206)
- Chat rendering: fixed a white screen on mobile when opening tool details while the AI is streaming (#208)
- Image sharing: fixed abnormal table background colors in exported images on iOS since v1.1.16 (#193)
- Backup restore: fixed skills failing to restore from backups and MCP servers being lost (#204, #207)
- Skills: completed the assistant-level quick entry on mobile (#201)
- Fixed several uncaught but non-crashing bugs (#191)

## [2.6.0] - 2026-08-04

### Added

- New app icon: switched to Cuplivo's custom artwork (commissioned by @Pheobe-Southwood)
- Built-in filesystem MCP server: read, write, and regex search, with local directory mounting — no command line, security-first (#173)
- OCR mode extension: new "Smart" OCR mode that keeps OCR off for vision-capable models and turns it on for those without vision (#171)
- Ta's letter (proactive care) decision mechanism: migrated from JSON output to more systematic tool calls

### Fixed

- Multi-assistant group chat: director logs are now displayed
- LAN sync: fixed a mobile-side UI issue and added a firewall hint

## [2.5.0] - 2026-08-03

### Added

- OAuth account sign-in: Grok xAI (#164) and OpenAI Codex (#157)
- MCP new standard support: OAuth v2.1 (#156)
- MCP image enhancement: send MCP tool result images back to LLM providers (#159)
- Rendering enhancement: reading mode for long assistant answers to reduce fatigue (#160)
- Skills enhancement: category mechanism, improved entry discoverability, optimized selection experience (#161)
- Logging enhancement: request logs now cover MCP, TTS, and search services (#162)

### Fixed

- Database intelligent self-healing: prevents permanent database version drift caused by a single failed migration or version anomaly

## [2.4.0] - 2026-08-01

### Added

- Multi-assistant group chat: a background director model decides which assistant speaks (#150)

## [2.3.0] - 2026-07-31

### Added

- Multi-key rotation for web search: configure multiple API keys to raise effective rate limits (#139)
- Handoff (subagent MCP): delegate subtasks to other assistants via an MCP tool; results are not returned yet (#140)
- LAN sync: device-to-device chat sync over local network with a two-round-trip protocol; 4-digit PIN authentication, reuses the incremental backup zip + merge restore infrastructure, syncs chats + referenced files + missing assistants (#136)
- Enhanced deletion: trash bin with configurable capacity (default 10 KB) to prevent accidental loss; sync carries local deletion markers so content deleted on one side is promptly removed on the other (#137)

## [2.2.1] - 2026-07-29

> **ℹ️ Windows users on v2.1.3–v2.2.0 please upgrade.**
>
> v2.1.3 introduced Win+V support via a Flutter workaround, but it was observed to cause the input box to become unresponsive after prolonged use. This version fixes the issue.

### Added

- Resolve MCP tool conflicts: auto-detect same-name tools, then choose to disable or add a prefix (#133)
- Storage space manager upgrade: sort by time/size, find unreferenced images/files, reverse-locate chat records (#128)
- Allow saving cloud-generated TTS audio locally (#131)
- Right-click / long-press selected assistant message text to speak it (#130)
- Beautify request logs: make message turns in the request body more readable (#127)

### Fixed

- One-click compression stat fix: correctly count and display the number of compressed images, and add proper text hints to the button (#129, #125)
- Fix input-box unresponsiveness caused by the Win+V change: pass through Flutter's probe to prevent keyboard mode regression (#135)

## [2.2.0] - 2026-07-26

### Added

- **Cache-friendly smart time injection**: injects the corresponding send time at each message (#121)
- **One-click image compression**: automatically compress images on send, no need to manually adjust each one (#119)
- **Preset messages enhancement**: preset messages can be collapsed; block new conversations when only preset messages exist (#116)
- **Provider-level custom Headers/Body**: each provider can attach custom request headers and body fields (#120)
- **Enhanced assistant message direct copy**: naive subsequence Markdown copy + quote (#122)
- Thinking toggles for summary/suggestion/compress/translate/OCR models (#117)

### Changed

- Refactor built-in Fetch MCP: merged into a single tool with enhanced token control (#115)

## [2.1.4] - 2026-07-25

### Added

- Batch select/delete/move conversations (#82)
- Custom theme color (#107)
- Configurable MCP heartbeat interval to avoid 429 rate limit (#108)
- Desktop markdown table toolbar with multi-format copy — image, TSV (for pasting into Excel), Markdown (#109)
- Configurable Grok reasoning effort for Web Search (#114)
- Model capability support: Sonnet/Opus 5, Gemini 3.6 Flash & 3.5 Flash Lite, Grok 4.5, Muse Spark 1.1 (#113)

### Fixed

- Restore legacy SSE compatibility for MCP servers (#110)
- Ensure Gemini tool call ID consistency (#111)
- Preserve provider reasoning effort/detail signatures across streaming (#112)

## [2.1.3] - 2026-07-25

### Added

- Skills v2: YAML-based skill definitions, async I/O, GitHub import, auxiliary file tools (#103)
- Render update release notes as markdown in side drawer (#106)

### Fixed

- Win+V clipboard history paste on Windows — workaround for Flutter engine bug (#105)
- Fix log viewer categorization on Windows — application logs tab was always empty due to backslash path separator handling (#100)

## [2.1.2] - 2026-07-22

### Added

- Toast notification when a response is truncated due to max_tokens or context window exceeded (#97)

### Fixed

- Stop button no longer requires two presses — `sub.cancel()` exception no longer leaves loading state stuck (#77)
- Translate stop button now actually closes the HTTP connection via CancelToken force-close (#96)
- Correct interleaved order of inline think blocks and tool calls across split boundaries (#95)
- Improved mobile background layout and iPad floating window support (#98)

## [2.1.1] - 2026-07-22

> ℹ️ **This release fixes a long-standing billing issue.** Since upstream Kelivo v1.1.6, clicking "Stop" never actually closed the underlying TCP connection. Providers were not notified of the cancellation, so even models supporting streaming cancellation could continue generating silently in the background — leading to unexpected token consumption and overcharges. **All users are recommended to upgrade.**

### Fixed

- Stop button now forcefully closes the underlying TCP connection, ensuring providers are immediately notified of cancellation and preventing silent background generation that caused overbilling (present since upstream Kelivo v1.1.6) (#79)
- Update about page GitHub links and update check URL to cuplivo/cuplivo (#80)

## [2.1.0] - 2026-07-21

> ⚠ **This release includes a critical backup-restore fix.** In versions 1.5.0–2.0.2, "Smart Merge" did not merge assistants from the backup file into the local database — now fixed to merge correctly.
> 
> v2.0 introduced **Android-specific Proactive Care** ("Ta 的来信"). Extra permissions may be requested; existing features are unaffected without granting them.
> 
> v2.1 introduces the **Skill** mechanism. This is a first cut — not fully featured yet; improvements will follow in subsequent releases.

### Added

- SKILLS mechanism — filesystem-based skill storage, import from file/manual entry, assistant binding, `load_skill` tool, backup support

### Fixed

- Smart Merge now correctly restores assistants from backup files (affects versions 1.5.0–2.0.2)
- Restore assistants to SQLite instead of SharedPreferences (prevents data loss) (#74)
- Multi-AI anchor system uses `groupId` instead of `messageId` for correct thread resolution (#72)
- Rename `userImagePaths` to `userMediaPaths`; fix office document handling in Responses API (#66)

## [2.0.2] - 2026-07-21

> ✅ **"Ta 的来信" (proactive care) is now fully functional in this release.**
> 
> **Proactive Care** lets AI assistatns send care messages to you on a configurable schedule **on Android only**. Extra permissions may be requested; for users who don't need this feature, just ignore them. **Existing features will not be affected without new permissions**.
> 
> Users on other platforms can still install this version as it introduces other fixes around the feature of MultiAI.

### Added

- Add model mid-conversation: a + button on the first-round card footer lets you insert a new model into an ongoing comparison (#68)

### Fixed

- Proactive care alarm not firing — `AlarmManager` is now initialised unconditionally, replacing the flawed permission-gated initialisation from v2.0.1 (#71)
- Multi-AI adopt now sets version selection for all rounds of the adopted thread, not just the first (#67)
- Badge editor: toggling off multi-select correctly returns to single model selection; badge tap opens editable selector at round 0
- Remove stale `version` parameter and redundant thread-resolution check

## [2.0.1] - 2026-07-20

> ❌ **This version is unusable.** The alarm-scheduling fix introduced in v2.0.1 was incomplete — proactive care alarms still never fire on most devices. Please upgrade to v2.0.2.

### Fixed

- Remove `USE_EXACT_ALARM` permission request, fixing the permission check that blocked "Ta 的来信" on Android
- Update default proactive care prompts

## [2.0.0] - 2026-07-20

> ❌ **This version is unusable.** The permission check logic for "Ta 的来信" (proactive care) is broken — the feature never works on any device. Please upgrade to v2.0.2.

### Added

- Proactive care (Ta的来信): AI sends care messages to users on a configurable schedule (#58)

## [1.9.1] - 2026-07-20

### Added

- Configurable focus-input hotkey (#60)

### Fixed

- Ensure assistant loaded before message generation to prevent system prompt race (#63)
- Gate input unfocus on resume to iOS only (#62)
- Markdown image regex stack overflow (definitive fix) (#61)

## [1.9.0] - 2026-07-19

> ⚠️ **Image generation users must update**
> 
> Since 1.4.1 switched image responses to base64 (`prefer b64_json`),
> the regex-based image-reference scanner hits catastrophic backtracking
> on large base64 payloads, causing a stack overflow on the second turn
> of any image-generation conversation. 1.9.0 replaces the regex with
> linear indexOf scanning.

### Added

- PDF/Office file attachments: upload PDF, Word, Excel, and PowerPoint documents directly, with document processing configuration (#26)

### Fixed

- Multi-AI retry matrix: context truncation, version selection timing, and guard toasts (#54)
- MCP: skip heartbeat reconnect on rate-limit errors (429 / -32106) (#53)
- Large base64 images no longer cause regex stack overflow — replaced with indexOf scanning (#55)

## [1.8.0] - 2026-07-19

### Added

- Multi-AI synthesize mode: after comparing model responses, fork the conversation and let an AI summarize, fuse, or comment on all outputs — like a more flexible OpenRouter Fusion (#52)

## [1.7.2] - 2026-07-19

> ⚠️ **SVG preview users on 1.7.0–1.7.1 must update**
> 
> Previous releases crash when LLM streams SVG code blocks: flutter_svg's
> isolate parser spawns repeated `compute(encodeSvg)` on partial / invalid
> XML chunks during streaming output, causing an isolate storm. 1.7.2 adds
> streaming debounce (360 ms alive / 220 ms settled), auto-switches to Code
> tab during streaming, enforces a 1 MB size limit, and adds an error
> fallback. SVG preview users should upgrade immediately to avoid random
> app kills.

### Added

- Desktop comparison view now shows 2 model columns per page instead of
  single-card swiping (#50)

### Fixed

- SVG preview isolate storm crash during LLM streaming (#46)
- Thread anchor lost on `dropThread` causing auto-adopt failure (#51)

## [1.7.1] - 2026-07-17

> ⚠️ **Mobile users on 1.7.0 must update**
> 
> 1.7.0 shipped with a critical multi-select UX regression on mobile:
> the model picker auto-entered multi-select mode on every open, making
> normal model switching nearly impossible. This release restores the
> intended behavior and adds missing multi-select visual feedback.

### Added

- Kimi K3 model support with max reasoning and both naming variants (#43)

### Fixed

- Multi-AI mode: mobile no longer auto-enters multi-select on model open;
  model tiles now show checkboxes and highlight during multi-select;
  active model pre-selected on entering multi-select;
  clicking current conversation no longer exits multi-AI (#41)
- reasoning tags now stripped from auto-generated conversation titles (#42)

## [1.7.0] - 2026-07-17

### Added

- Multi-AI side-by-side comparison mode (#16)

## [1.6.1] - 2026-07-14

### Added

- GPT-5.6 model family support (sol/luna/terra) with low/medium/high/xhigh/max reasoning effort

### Fixed

- Tool schema sanitization now preserves `additionalProperties` for OpenAI and Claude function/tool definitions

## [1.6.0] - 2026-07-13

> 💡 **What's new**
> 
> This release introduces the **Memory Mode Switcher** — a per-assistant toggle that
> lets you choose between **Auto Injection** (memories always injected into the system
> prompt) and **On Demand (Tool)** (memories accessed via the `read_memory` tool only
> when needed). Tool mode keeps the system prompt stable, significantly improving API
> cache hit rates and reducing latency.

### Added

- Memory mode switcher — per-assistant toggle between Auto Injection and On Demand (Tool) mode
- `read_memory` tool for on-demand memory retrieval in Tool mode

### Changed

- Memory system now supports on-demand (Tool) mode: instead of always injecting all
  memories into the system prompt, assistants can read memories via tools only when
  needed. This keeps the system prompt stable, dramatically improving API cache hit rates
- Extracted `_cleanupStreamingError` utility; fixed copy-paste log tag error

## [1.5.0] - 2026-07-13

> ⚠️ **Before Upgrading**
> 
> This release migrates assistant storage from SharedPreferences to SQLite.
> **Please back up your chat history via Settings before upgrading** to guard
> against any edge-case data anomalies.
> 
> It also fixes a critical issue where old conversations could not be resumed
> after restart due to immutable `messageIds` lists. If you encountered this,
> the upgrade will restore normal functionality.

### Added

- Server tool events — OpenAI server-executed tool calls rendered as native tool cards

### Changed

- Assistant storage migrated from SharedPreferences to SQLite, improving reliability and extensibility

### Fixed

- Old conversations could not send messages after restart due to immutable `messageIds` (#22)
- Past OCR results were lost after app restart (now persisted to SQLite via `CacheRows` table)
- `fetch_markdown` tool output did not strip `<script>` and `<style>` tags (#17)

## [1.4.1] - 2026-07-12

### Added

- SVG code block preview — render SVG diagrams inline within svg code fences

### Fixed

- Prefer `b64_json` key for OpenAI image response parsing

### Changed

- Tool descriptions rewritten for conciseness and accuracy (tool prompt optimization)
- Shared PreviewLoadingView and PreviewErrorView components

## [1.4.0] - 2026-07-06

### Added

- Image compression: interactive compression with size overlay and quality dialog
- Memory: record prompt editor in Memory tab

### Changed

- Backup: refactored shared code extraction (formatBytes, RestartRequiredDialog, etc.)

### Fixed

- Backup: import error feedback with try/catch wrapping
- Backup: conservative file inclusion on stat error

## [1.3.0] - 2026-07-05

### 🚀 Features

- Incremental backup with message-level filtering and scope preview
- Incremental attachment export with mtime filtering
- Persist includeSettings and updateBackupTime toggles across sessions

### 🐛 Fixes

- Fix multiple bugs across importers, models, API streaming, and desktop UI
- Chatbox/cherry importer regex and path escaping on Windows
- S3 client error response variable reference
- ChatMessage groupId defaulting to null instead of generated id
- Conversation fromJson crash on missing messageIds key
- Settings avatar path double-backslash check on Windows
- Emoji picker TextEditingController leak
- Assistant settings edit page null guard in desktop dialog
- Claude/OAI unsafe `as` casts causing silent chunk loss in streaming

### ⚡ Performance

- Batch insert restore data in single transaction

## [1.2.0] - 2026-07-02

### 🚀 Features

- Migrate chat history storage from Hive to SQLite
- Add image warning pill when draft images exceed model capability
- Add emoji preset for title prompt with hash fingerprint matching
- Update storage usage tracking to account for SQLite database files
- Improve migration UI with _Saving backup ZIP_ status and schema stage
- Update migration UI and localization text

### 🐛 Fixes

- Read `cachedContentTokenCount` from Gemini `usageMetadata` for Vertex AI
- Broaden Qwen 3.5-3.7 and Doubao seed-2 model capability detection
- Retry triggers title generation after first conversation failure

### ♻️ Refactors

- Unify duplicate tabbed-preview UI into shared components
- Use seconds-based timestamps for SQLite DateTime conversion

### ⚡ Performance

- Optimize Hive to SQLite migration with batch inserts

### 🔧 Chores

- Fork to Cuplivo — rebrand package to `com.cup11.cuplivo`
- Rename package from Kelivo to Cuplivo, bump to 0.1.0
- Remove Hive and migration code
- Bump `reel_text` to 0.4.0
- Remove stale workflows, update build-stable-44 target name
