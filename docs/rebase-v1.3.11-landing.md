# The v1.3.11 landing

The replay of this fork onto Kelivo upstream `3ef8fec56` (`v1.3.11`). This pass also applies the
approved semantic fold: the previous 33-commit landing line (`90f9d3f89`) above the baseline is
rewritten as 18 commits — 17 feature units and this final docs-only landing record — whose code
tree is byte-for-byte the old code tip `6667d414f`. The plugin-chain rules this pass added live in
`docs/rebase-runbook.md` §"Verification of the v1.3.11 replay"; this document records the folded
series, its old-to-new mapping, its protocol sequence, the decisions, measurements and open items.

## Shape

| | |
| --- | --- |
| baseline | `3ef8fec56` — Kelivo `v1.3.11`, tagged on upstream `master` |
| old line | `master` at `57cc3e256` (Cuplivo `6.5.0`), built on Kelivo `v1.3.10` |
| branch | `rebase/onto-v1.3.11` |
| old landing tip (preserved) | `90f9d3f89d52b6ddc1ea0eb78aa893fbf2163091` — the 33-commit series; preserved locally as `backup/series-v1.3.11-33` |
| old code tip | `6667d414fc5989c031241bd02ae30ad60bcf0b66` (tree `8d2c4e35ab494511dff32873ca9b6536fe29011d`) |
| new code tip (commit 17) | `1db2bd7cf23249b9e34a829cd533244875d10329` — protocol 17; tree `8d2c4e35ab494511dff32873ca9b6536fe29011d` |
| tree invariant | `new code tip^{tree}` == `6667d414f^{tree}` — the code is byte-identical to the old code tip |
| commits above the baseline | 18 — 17 feature units and this landing record (a separate final docs-only commit) |
| units not replayed | twelve docs/release commits from the old line (`ea0914850`, `bf135c0ab`, `38d4e9fea`, `20b8dfe22`, `a01e25cc6`, `b323b9071`, `64eb59606`, `d7be150aa`, `de1499c21`, `aac1451ca`, `328fa7e7b`, `57cc3e256`), all carried by the identity unit |
| version | `6.5.0+20`, unchanged; no tag, no release commit |

The old 33-commit series had 18 units on the line, 8 replayed plugin units, 6 plugin
integration/follow-up commits and the landing record. The fold removes exactly 15 commits: 6 tail
fix-ups (`80f80a447`, `ee2608181`, `dc45f6fb3`, `4a6083229`, `4f4cbfab9`, `6667d414f`), 7
plugin-chain merges (the 8 replayed plugin units into one owner) and 2 sync-fold merges
(`e70595367` and `437b4fdbe` into LAN sync). `2762ffd7e` (protocol 17) and `ebe196598`
(harness) remain independent units. No old-line commit was added or dropped; its final code tree
is unchanged.

## The 18-commit folded series

Rows 1–17 are feature units; row 18 is this landing record. Old SHAs are from the old 33-commit
line. "New files, ±" is the net diff of the new owner commit against its parent.

| # | new commit | old source(s) | subject | new files, ± |
| --- | --- | --- | --- | --- |
| 1 | `b738ea256` | `22766c23c` | `feat!: Cuplivo identity on the Kelivo v1.3.11 baseline` | 2,122, +122,126/−82,527 |
| 2 | `10028e678` | `99087fa7e` + `80f80a447` (scheduled-tasks test) | `fix(tests): the baseline's Windows suite, on both sides of the JVM` | 92, +1,212/−268 |
| 3 | `875312f38` | `1e87a0cb6` | `feat(recycle): a recycle bin for deletions, losing merges and workspace files (#1035)` | 32, +6,847/−72 |
| 4 | `ec57746d9` | `b7210781a` | `feat(sync): the tailcat tunnel's infrastructure — the dependency, the transport seam, the native wiring` | 14, +1,476/−19 |
| 5 | `cd055a7d7` | `22c85ce2a` + `e70595367` + `437b4fdbe` | `feat(sync): LAN sync, the dual stack, candidate probing, and one policy table (#932, #947, #952, #1030, #1037, #1068)` | 318, +112,412/−32,421 |
| 6 | `3e5b7851d` | `9aa0dfe2d` | `feat(recycle): a conversation's documents are captured with it (#1093)` | 4, +576/−36 |
| 7 | `62951aaa7` | `b3a778f2b` + `80f80a447` (assistant layout/test) | `feat(care): 「Ta的来信」, the roleplay tab, and a letter that survives the freezer (#935, #976, #996, #1007, #1008, #1016, #1064)` | 81, +10,951/−53 |
| 8 | `4d2787e77` | `7a4d4b6e5` | `feat(chat): one link for a conversation and a message (#1013, #1034)` | 18, +1,098/−38 |
| 9 | `4ebba4c64` | `fc2b97e74` | `feat(export): a PDF laid out from markstream's tree, no WebView and no second renderer (#1028)` | 62, +11,177/−66 |
| 10 | `9992596d8` | `c0e0eb96b` | `feat(suggestions): a chat-suggestions switch per assistant (#1024, #1040)` | 13, +1,216/−15 |
| 11 | `3cf4a7968` | `d8e4f9df5` + `80f80a447` (vocabulary/backup/model helper) | `feat(group-chat): topics, the director, the roster, and one owner order (#1052, #1074, #1072, #1081)` | 222, +24,495/−2,264 |
| 12 | `79f83f40c` | `fdd499731` | `feat(backup): a backup written for a named reader (#1071) — the data path and the pane` | 49, +1,986/−167 |
| 13 | `725bf27fd` | `cb296e9da` | `feat(markdown-image): one clean picture, one tab's input (#1075, #1077, #1128)` | 74, +4,732/−337 |
| 14 | `99891ad1a` | `ebe196598` | `feat(assistant): 将远程 DeepSeek Harness 作为 Cuplivo 的助手 (#1119)` | 78, +12,948/−134 |
| 15 | `eb5da6dca` | `b8df23892` | `feat(update): the changelog renders as Markdown, in the reader's language (#1129)` | 4, +283/−53 |
| 16 | `b8ddee310` | 13 plugin commits: `fed55c9d3` … `6667d414f` (list below) | `feat(plugins): a WebView + JS plugin system (#1156)` | 456, +68,407/−708 |
| 17 | `1db2bd7cf` | `2762ffd7e` | `feat(sync): protocol 17 for routed models and key groups` | 8, +85/−22 |
| 18 | this commit | `90f9d3f89` (landing record) | `docs(rebase): the v1.3.11 landing record and the plugin-chain rules` | 3 docs-only files |

## What was folded, and the message evidence

- **`80f80a447` is split by path across units 2, 7 and 11.** Its full message body is embedded in
  each of the three unit messages, labelled with its old SHA and subject, and each such section
  names the paths folded there and where the other paths went. No evidence is lost.

  | new unit | paths from `80f80a447` |
  | --- | --- |
  | 2 | `test/features/scheduled_tasks/desktop_scheduled_tasks_page_test.dart` |
  | 7 | `lib/features/assistant/utils/assistant_edit_tab_layout.dart`, `test/features/assistant/pages/assistant_settings_edit_page_mcp_test.dart` |
  | 11 | `lib/core/database/kelivo_vocabulary.dart`, `test/core/database/kelivo_vocabulary_test.dart`, `test/core/database/backup_portability_test.dart`, `lib/features/home/utils/model_display_helper.dart` |

- **`e70595367` (LAN sync batch) and `437b4fdbe` (device name) are folded into unit 5.** They were
  applied on top of the `22c85ce2a` tree, before the later units; both full message bodies are
  appended to unit 5's message, and the unit's protocol ends at 14. The `e70595367` cherry-pick
  conflicted only in `test/features/recycle/pages/recycle_bin_page_test.dart`; the resolution kept
  only the `stageSessionOutput` line introduced by that commit and did not pull the later
  group-chat `stageEntity(..., kindWire: 'groupChat')` line into this unit. Check:
  `git grep -n groupChat cd055a7d7 -- test/features/recycle/pages/recycle_bin_page_test.dart`
  returns no matches. The `d8e4f9df5` unit later adds that group-chat line when it is due, resolving
  its own conflict to both lines, so the final tree keeps both.
- **The 13 plugin commits are one unit, unit 16.** They were replayed in this order:
  `fed55c9d3`, `504643996`, `eb02a6716`, `db4945376`, `d9a26138a`, `55769bf27`, `c704860e7`,
  `93e792d50`, `ee2608181`, `dc45f6fb3`, `4a6083229`, `4f4cbfab9`, `6667d414f`. They applied
  cleanly and were squashed with `git reset --soft` onto unit 15 after verifying that the tree was
  unchanged by the squash. Unit 16's message keeps the subject of `fed55c9d3` and appends all 13
  full commit bodies in chronological order, each labelled with its old SHA and subject. The
  folded history's internal protocol changes 14 → 15 (`fed55c9d3`) and 15 → 16 (`93e792d50`) are
  contained in this unit; its net code change is 14 → 16 and the protocol never goes back to 16
  after unit 17.
- **`2762ffd7e` (protocol 17) stays its own unit, unit 17, after plugins.** Its original message is
  kept unchanged; it owns the 16 → 17 pins, docs and tests. It was applied after the plugin unit
  (old history had it between plugin commits) and the final tree equals the old code tip.
- **`ebe196598` (harness) stays independent, unit 14.** It was not folded into another feature.
- **The other old-line units map one-to-one** (1, 3, 4, 6, 8, 9, 10, 12, 13, 15), with the identity
  unit keeping its original message. The landing record is a separate final docs-only commit.

## Protocol sequence

`lib/core/services/sync/sync_models.dart` was inspected with
`git log -p -- lib/core/services/sync/sync_models.dart` and `git grep` at the units. The baseline
has no such file; the sequence above `3ef8fec56` is:

| new commit | change to `kSyncProtocolVersion` | after |
| --- | --- | --- |
| baseline `3ef8fec56` | file absent | — |
| unit 5 `cd055a7d7` | introduces the file at **14** (the folded history's 13 → 14) | 14 |
| units 6–15 | no change to the constant | 14 |
| unit 16 `b8ddee310` | net **14 → 16** (folded 14 → 15 → 16) | 16 |
| unit 17 `1db2bd7cf` | **16 → 17** | 17 |
| unit 18 (this landing record) | docs only | 17 |

Only unit 5 introduces the file and changes the constant to 14; unit 16 changes 14 → 16; unit 17
changes 16 → 17. No unit reverts it; the final value is 17.

## What the replay decided

The old-line SHAs named in this section are the pre-fold source commits; the fold map above places
each in its new owner unit (units 5, 7, 11 or 16).

- **Plugin approval goes through upstream's `allowFullAccess`.** v1.3.11's
  `ToolCallPermission.authorize` / `ToolApprovalRequest` / `ToolApprovalService.requestApproval`
  carry `bool allowFullAccess = true`; the fork's parallel `requireOwnApproval` parameter, its
  3-attempt retry and the custom final denial are removed. Both
  `WorkspaceFileAccess` authorize calls (before and after the real-path recheck) pass
  `allowFullAccess: !_isInstalledPluginWrite(...)`; drafts and reads keep the conversation's normal
  rule. `requestPluginInstallApproval` makes one `requestApproval(..., allowFullAccess: false, ...)`
  and returns its answer; `PluginCreatorService._install` is unchanged.
  `ToolApprovalService` keeps the pending `(scope, toolCallId)` key, the `call_id_conflict` refusal
  when either request denies full access, the exact-owner check
  (`req.assistantId != assistantId`, ownerless → `context_changed`) and skips `!allowFullAccess`
  requests in `approveConversationTools`. The outcome is explicit per-call consent for installed
  `<id>/` writes and plugin installs even in a full-access conversation. Stale `requireOwnApproval`
  notes are removed from code and the plugin handoff note.
- **Every removed conversation releases its plugin pages.** The hook added in `dc45f6fb3`
  (`onConversationRemoved` called only from `_deletePersistedConversation`) missed the paths the
  reviewer found: draft/temporary deletion returned from `_deleteDraftConversation` without an
  announcement, parent-message deletion/regeneration removed delegated child rows while only their
  caches were forgotten, and a sync peer deletion reloaded the cache without telling the plugin
  layer. The follow-up `4f4cbfab9` makes `_forgetDeletedConversation` the cache-forget/removal
  choke point and its `_announceRemoved` helper the single, deduplicated announcement: persisted
  parent+children (normal delete, recycle bin, archive purge, batch delete), a delegated child
  removed with its parent message, and a truncated/regenerated subtask all pass through it after
  the repository operation succeeds. `_deleteDraftConversation` announces draft/temporary
  deletions; `_discardTemporaryConversation` has no opt-out — every actual temporary discard
  (including switch, new chat, selection clear and fork) announces via `_announceRemoved`,
  recursively including temporary children removed with their parent.
  `cancelActiveGenerationsForAssistant`/`...ForGroup` now include the draft cache so an active
  draft/temporary generation stops first. `reloadAfterExternalChange` snapshots the
  persisted cache before the reload and announces only ids the refreshed cache confirms gone, never
  from the bare row write. A removal-epoch set cleared for conversations seen present again makes
  each release once; a stale, raced or failed deletion still returns before any announcement.
  Archive purge and normal persisted deletes keep releasing parent+child once, and recycle-bin
  `origin`/`group` stay on `_deletePersistedConversation`.
- **Wait cancellation sits at the generation's end, not at the surface's.** Round A11k's keepalive
  is kept: closing a tab, collapsing the panel or leaving the route still does not cancel a blocked
  wait, a wait still pins its page (`PluginPageOwner.wait`), and a page that is dropped or crashes
  still cancels its calls. `ChatActions._withdrawPendingInteractions` (called at the top of
  `_cancelStreamingByIdOnce`, shared by Stop, background cancel and deletion) now also calls
  `PluginToolReplies.instance.cancelConversation(cid, reason: 'the generation was stopped')`; the
  end of `_stopOwnedGenerations` (exit, Stop-all, the null-id `beforeRemovingSubtask` path) calls
  `cancelAll(reason: 'all generations were stopped')`. The native `interrupted`/`cancelTasks`
  method calls funnel through the coordinator's task cancel into `cancelStreamingById`, so they
  reach the same hook. `ask_user_input_v0` background behaviour is untouched; wait tools stay
  eligible for iOS continued processing (their task keeps `continuedProgress` after pause) and are
  not added to `_restrictedInSubtask`.
- **Protocol 17 is the provider-row widening, not the plugin folders.** v1.3.11 adds
  `balanceMode`/`keyGroups` to `ProviderConfig`, `apiProtocol`/`keyGroupId` to
  `ModelSpecOverride` and `ModelPricing.schedule`; those fields live in the synced `providers` row
  family, so a v1.3.10-based protocol-16 peer would decode the row without them and write its own
  copy back, silently dropping the other device's routing. `kSyncProtocolVersion` is 17 and a 16
  peer is refused at hello. Pins updated: `sync_models_test` ("is 17"), `sync_merge_test`'s
  SyncHello round-trip literal, and the integration test's shipped-predecessor case (15 → 16 with
  its reason); the written-provider travel case now carries `balanceMode`, a `keyGroups` row, an
  `apiProtocol`/`keyGroupId` override and a time-pricing schedule to the peer. The plugin folder
  wire stays as protocol 16 left it: `SyncFileRootKind.pluginFolder`, local-only hold semantics,
  plugin data merge rules, update staging to the recycle bin and deletion by absence are all
  preserved from `a2aae72cf`; no plugin key was removed from `BusinessKeyRegistry`. Live protocol
  statements are 17 in AGENTS, CONTEXT, README and the plugin HANDOFF; historical "protocol 16
  moved…" comments, the older design rounds and the changelog history are left as the record of
  when the plugin-folder wire changed.
- **The Kelivo vocabulary pin and its exports stay at `v1_3_11`.** The carried identity points
  `BackupTarget.kelivo` at `v1_3_11` (schema 9, archive format 3); a Kelivo-targeted export is
  format 3 and Cuplivo's own archives stay format 4. `plugins_v1` is added to
  `unreadableKindDispositions` with no conversation link (the slot is resolved from the installed
  set at render time); the carried `group_chats_v1` (with `groupChat.id`) and compression
  template/recipe dispositions remain. No plugin sample id is hard-coded in `lib/`, and the bundled
  samples are listed in both `pubspec.yaml` and `builtin/index.json`.
- **`v1_3_10` and `v1_3_8` stay frozen.** The pin test, the archived `plugins_v1` disposition and
  the reverse-import contract pass; the carried `v1_3_11` vocabulary and its exports were not
  reverted to the plugin commits' `v1_3_10` base.
- **No version bump, no tag, no vendored patch.** The version line stays `6.5.0+20`. The plugin
  commits' `flutter_inappwebview` paths come from the v1.3.11 baseline stack; `dependencies/` is
  untouched.

## Measurements at the code tip

The folded code tip `1db2bd7cf23249b9e34a829cd533244875d10329` has the same tree
(`8d2c4e35ab494511dff32873ca9b6536fe29011d`) as the old code tip
`6667d414fc5989c031241bd02ae30ad60bcf0b66`, so the full-suite and targeted readings below are
measurements of exactly the bytes in the new tip. After the fold, on the new code tip,
`dart analyze --fatal-infos lib test integration_test tool` was re-run (No issues found) and
`flutter gen-l10n` was run again with no diff (idempotent). The format check on the identical
tree remains 3,469 files, 0 changed. No full test rerun was needed because the tree equality is
byte-for-byte. These readings were taken with local Flutter's Dart 3.13.5 (CI pins Dart 3.13.0):

| gate | reading |
| --- | --- |
| `flutter gen-l10n` | pass; no diff after generation |
| l10n mechanical checks | 7 ARBs, **6,942** messages each; every en message has an `@description`; `zh_Hans` mirrors `zh`; the four locale state files have 0 stale and 0 extra fingerprints |
| `python tool/l10n/translate.py check` (redirected `APPDATA`/`LOCALAPPDATA`, 5-minute bounded attempt) | **unobserved**: printed `ru: 0 pending / 6942 messages`, then produced no further output and was cancelled. Mechanical checks above cover the key sets, descriptions, `zh_Hans`, and fingerprints; the Dart ICU/native validation for `ko`, `tr` and `zh_Hant` was not reached |
| `dart analyze --fatal-infos lib test integration_test tool` | No issues found |
| `dart format --output=none --set-exit-if-changed lib test integration_test tool` | 3,469 files, 0 changed |
| `flutter pub get --enforce-lockfile` | passed |
| root `flutter test` | **17,570 passed, 126 skipped, 0 failed** (21:48) |
| `dependencies/markstream` | `flutter pub get --enforce-lockfile`, `dart analyze --fatal-infos` clean, `flutter test` **419 passed**; package unchanged by this pass |
| `python tool/identity/verify.py --forward` and `--inverse` | clean against `3ef8fec56` |
| `python -m unittest discover -s tool/identity -p 'test_*.py'` | 11 passed |
| Android `:app:testDebugUnitTest -x compileFlutterBuildDebug -x fetchProot` | BUILD SUCCESSFUL (3m 58s); **368 tests, 0 failures, 22 skipped** (43 JUnit XML files); debug Flutter build and proot fetch excluded |
| `node tool/plugins/othello_rules_test.mjs` | ok, 293 checks passed |
| `node tool/plugins/othello_page_test.mjs` | ok — the page and bridge shim agree |
| targeted plugin/approval suites | **1,820 passed** (plugin core/feature tests, approval tests, vocabulary, backup portability, chat, side panel, desktop) |
| targeted sync/archive/plugin suite | **405 passed** (sync models/merge/engine integration, chat archive, chat actions terminal persist, plugin waits/pages/panel, side panel claim, mobile background, vocabulary, backup, business-key registry) |
| targeted removal/plugin/sync suite (reviewer follow-up) | **865 passed** (chat removal, archive, temporary conversations, chat actions, side-panel controller/claim, plugin feature/core, sync models/merge/engine integration, vocabulary, backup, business-key registry, mobile background) |

No `.toolbridge/known-failures.json` entry was added. No baseline or platform failure was observed
in the full run; the targeted runs and the full run all ended green.

## Reviewer follow-up: deletion coverage

The independent review of the plugin landing found two defects in `dc45f6fb3`'s announcement:

1. `deleteConversation` reached `_deleteDraftConversation` for a non-persisted conversation and
   returned true without ever announcing it. Deleting the assistant or group that owned a
   temporary conversation therefore left its blocked plugin wait/page pinned, and the static
   `cancelActiveGenerationsForAssistant`/`...ForGroup` helpers (which only walked
   `getAllCompleteConversations`) never stopped an active temporary/draft generation either.
2. Row-removal paths bypassed `_deletePersistedConversation`: a parent-message delete or
   regeneration removes delegated child conversation rows through `_deleteSubagents`, but
   ChatService only forgot those caches; and a sync peer deletion runs `syncApplyPeerDeletion`
   followed by `reloadAfterExternalChange` with no page release.

`4f4cbfab9` fixes both without adding a second opinion about removal:

- `_forgetDeletedConversation` — the cache-forget point every persisted parent/child delete,
  message-delete child row and regeneration-removed subtask already passes through after the
  repository operation succeeded — now calls the single `_announceRemoved` helper. The helper
  deduplicates through a removal-epoch set that `_loadConversationsCache` clears for conversations
  seen present again, so archive purge, normal persisting delete and a later reload release once.
  `_deletePersistedConversation` keeps its child-then-parent order and its stale/failed guard by
  reaching that point only after `_repo.deleteConversation` returns.
- `_deleteDraftConversation` announces draft and temporary deletion (temporary children are
  announced recursively through `_discardTemporaryConversation`); the release
  is what cancels the wait. `cancelActiveGenerationsForAssistant`/`...ForGroup` now also walk
  `getAllDraftConversations`, so an active draft/temporary generation is stopped before its rows
  disappear.
- `reloadAfterExternalChange` snapshots the persisted conversation cache before the reload and
  announces only ids the refreshed cache confirms are gone; the bare row write announces nothing,
  and a conversation that still exists keeps its pin and wait.

Regressions: new `test/core/services/chat/chat_conversation_removal_test.dart` (7 cases; 13 after
the second follow-up) covers
temporary and draft deletion releasing the page and wait, deleting the owning assistant, parent
message delete and regeneration releasing the delegated child's page/wait while the parent stays
pinned, sync peer deletion releasing only after reload, and a normal persisted delete announcing
the parent and child exactly once.
`chat_service_temporary_conversation_test.dart`'s assistant-delete case now asserts the parent and
child announcement; `desktop_side_panel_controller_test.dart` covers `forgetConversation` dropping
its plugin tab; `chat_actions_terminal_persist_test.dart` covers stopping an active draft that is
outside the complete cache. Targeted gates on `4f4cbfab9`: the removal/archive/temp/side-panel
files 131 passed; `chat_actions_terminal_persist_test.dart` 22 passed; the broader
plugin/archive/sync/deletion selection 858 passed; `dart analyze --fatal-infos lib test
integration_test tool` clean; format check clean; full root `flutter test` is recorded in the
measurements table above.

## Second Reviewer follow-up: temporary discards and bulk removals

The second review found three remaining gaps:

1. `_discardTemporaryConversation` still defaulted to `announce = false`, so the
   switch/new-chat/selection-clear/fork call sites discarded a temporary conversation (and its
   temporary children) without announcing it; a blocked plugin wait/page stayed pinned.
2. `clearAllData` and `_resetAfterOverwriteRestore` cleared/reloaded conversation caches and drafts
   without announcing the ids they removed, so plugin pages and side-panel tabs survived a
   clear-all or an overwrite restore.
3. The previous landing record's Shape paragraph still said "four integration commits" while its
   table listed five, and the runbook still described that record as a 31-commit table. Those old
   documents were corrected before this semantic fold; this record supersedes their count with
   the 18-commit mapping above.

`6667d414f` fixes the behaviour without a second removal rule:

- `_discardTemporaryConversation` has no opt-out: every actual discard announces the id (and its
  temporary children recursively) through `_announceRemoved`, whose removal-epoch dedup makes the
  switch/new-chat/selection-clear/fork cleanup announce once. `ChatActions.onConversationRemoved`
  now also cancels that conversation's blocked waits directly, releases its pages/tabs through
  `PluginProvider.releaseConversationPages`, and stops its own active generation when one is still
  running. `deleteConversation`'s temporary/draft cases keep their single announcement.
- `clearAllData` snapshots the persisted cache, draft ids and temporary ids before clearing and
  announces every removed id; `_resetAfterOverwriteRestore` snapshots the same set and announces
  the replaced ids before its reload, so the old page/tab releases even when the restored cache
  reuses an id. A non-bulk reload still announces only ids the refreshed cache confirms gone, so
  untouched conversations stay pinned.
- The old landing record's shapes were corrected to six integration/follow-up commits and a
  33-commit series (32 commits before the landing record) before this fold; this folded record
  replaces that table with the 18-commit mapping above.

Regressions: `test/core/services/chat/chat_conversation_removal_test.dart` grows to 13 cases —
temporary conversation plus temporary child released on switch, new chat, selection clear and
fork cleanup (each announced once, wait cancelled, page released); clear-all releasing cached,
draft and temporary pages/waits once with their side-panel tabs gone; overwrite restore releasing
the replaced conversation's page/tab even when its id is reused. The existing sync-peer reload
case still asserts only the gone id is announced and a kept conversation stays pinned.
`test/features/home/controllers/chat_actions_terminal_persist_test.dart` grows to 23 cases,
adding the removal-hook case: a blocked wait is cancelled and the removed conversation's active
generation stops. Targeted gates on `6667d414f`: the removal/archive/temp/side-panel/plugin/sync
selection 865 passed; `dart analyze --fatal-infos lib test integration_test tool` clean; format
check 3,469 files, 0 changed; full root `flutter test` is recorded in the measurements table
above.

## Fold proofs

Commands run on the new series (the landing record is this final docs-only commit):

- `git rev-parse 1db2bd7cf23249b9e34a829cd533244875d10329^{tree}` = `8d2c4e35ab494511dff32873ca9b6536fe29011d`, equal to `git rev-parse 6667d414f^{tree}`.
- `git merge-base --is-ancestor 3ef8fec56 HEAD` exits 0.
- `git rev-list --count 3ef8fec56..HEAD` = 18 after this commit (17 before this landing record); the old series had 33.
- `git diff --stat 90f9d3f89..HEAD` lists only the landing-record docs files (`docs/rebase-v1.3.11-landing.md`, `docs/rebase-runbook.md`); all code files are identical to the old tip. The plugin HANDOFF note is brought to the same final text as the old tip, so it does not appear in that diff.
- `git log -p -- lib/core/services/sync/sync_models.dart` shows only the three steps in the sequence table above: unit 5 at 14, unit 16 at 16, unit 17 at 17.
- The folded messages are present: `git log --format=%B` contains the old SHA and subject for `80f80a447` in units 2, 7 and 11; for `e70595367` and `437b4fdbe` in unit 5; and for all 13 plugin commits in unit 16.
- The old optional-`announce` wording for `_discardTemporaryConversation` no longer appears anywhere in `docs/` (checked with `git grep`).
- The worktree is clean; the branch is not pushed; `master` and the main worktree are untouched at `57cc3e256`; `backup/series-v1.3.11-33` exists at `90f9d3f89`.

## Open

| item | state |
| --- | --- |
| `tool/l10n/translate.py check` full validation | unobserved: hung after the first locale in the bounded attempt; the mechanical ARB/state checks all pass. `flutter gen-l10n` is idempotent |
| native Windows WebView2 plugin-page smoke | not run. The plugin page host compiles under the `v1.3.11` shared `flutter_inappwebview` stack (Dart analysis + unit/widget tests pass); Windows WebView2 hit targets/pen input are exercised only by the baseline packages, not by a native smoke here |
| iOS/macOS native build and device tests | not run on this Windows host; Xcode/device validation remains |
| Android device WebView smoke / `integration_test/plugin_web_*` | not run; the Android JVM unit suite passed, but the instrumentation tests need a device/emulator |
| plugin device-level acceptance | not run; plugin sample/page/unit tests pass, and the othello JavaScript suite passes, but device-level harness e2e remains |
| unawaited late `cancelStreamingById` from `onConversationRemoved` | Reviewer's unverified lead: the hook's late `cancelStreamingById(id)` is unawaited with no error handler. A hypothetical direct persisted-conversation deletion while its generation is live could hit a deleted generation-run row during finalize. No current UI path was found, and this combination is not covered by a test — an open risk, not a confirmed defect |
| Chrome debug build / proot fetch | excluded from the Android unit run (`-x compileFlutterBuildDebug -x fetchProot`) as in the prior landing |
| branch | not pushed and not landed; `master` and the main worktree are untouched; this branch's worktree is clean |
