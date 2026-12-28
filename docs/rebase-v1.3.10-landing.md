# The v1.3.10 landing

The replay of this fork onto Kelivo upstream `04979dbdf` (`v1.3.10`). The unit table lives in
`docs/rebase-runbook.md` §"The replay units, in order"; this document is the record of what the
replay decided, what it measured, and what it left open.

## Shape

| | |
| --- | --- |
| baseline | `04979dbdf` — Kelivo `v1.3.10`, tagged on upstream `master` |
| old line | `master` at `28f3ddf19` (Cuplivo `6.1.0`), built on Kelivo `885be3b2e` (`v1.3.8`); 47 commits above that baseline |
| branch | `rebase/onto-v1.3.10` |
| working line | `rebase/phase3-v2` — the 15-unit line plus this landing commit; `rebase/onto-v1.3.10` points at the same final 16-commit tip |
| measured tree | `7d264ec9f95021a9b47c67db59ae65a816fedb00` — the 15-unit tip; the landing commit after it changes only documentation |
| commits above the baseline | 16 — fifteen replay units and this landing record |
| units not replayed | one — the fork's subagent `397a622f3`; upstream's concurrent assistant delegation takes its place |
| version | `6.1.0+16`, unchanged; no tag, no release commit |

The old line's 47 commits were normalized into 16 candidate commits in Phase 1; the retired
subagent scaffold (`397a622f3`) was kept in that normalization for comparison but skipped here,
leaving the approved fifteen-unit sequence. The old remote-sync candidate (`c8c34e26a`) is not a
separate commit on this line either: its feature half is folded into the sync unit (row 5), with the
tunnel unit (row 4) replayed before it. The target is the `v1.3.10` tag, not `upstream/master`; the
eleven later upstream commits are outside this baseline. The retained commit bodies refer to the
Phase 1 candidate labels (old U4, U6, U7, U15, …); this record and the runbook table use the final
fifteen-row order.

The two candidate tips differed only in `test/core/services/sync/sync_engine_integration_test.dart`
(the named 60 s condition wait and the two-minute file timeout) and
`test/features/media/fal_additional_settings_test.dart` (the catalog singleton seed and the
four-minute ceiling). `rebase/phase3-v2` was kept because it carries both later repairs; the older
`rebase/onto-v1.3.10` tip lacked them. The docs commit is made on `rebase/phase3-v2`, and
`rebase/onto-v1.3.10` is moved to that final 16-commit tip.

## The unit that did not come back: the fork's subagent

Upstream `v1.3.10` already ships concurrent assistant delegation (`32a9e5f60` and its follow-up
series): the built-in general subagent, assistants made available as subagents with a description
and an `@` mention, the `delegate` tool, a global concurrent-subtask limit and per-task request
budget, optional model choices, and desktop completion notifications. The fork's old U15
(`397a622f3`, "把一件事交给子会话，做完再回报") independently registers the same local tool name,
`delegate`; keeping both would leave two implementations of one feature. It is retired, and
upstream delegation is the one implementation.

The audit is mechanical, not a claim: the retired fork-only identifiers
(`subagentTargetIds`, `subagentDepth`, `subagentEscalation`, `subagentModelProvider`,
`subagentModelId`, `await_job`, `send_message`, `SubagentResultPart`, `subagentConfig*`,
`subagentPanel*`, `subagentResult*`, `subagentStrip*`, `subagentViewParent`, `subagentTag`,
`subagentMail*`) have zero occurrences in `lib`, `test`, `integration_test`, `tool` and `lib/l10n`;
the five upstream `lib/features/subagent/*` files in this tree are byte-identical to `04979dbdf`;
and `Delegation.name` is the only `delegate` tool. App control stays upstream's one front approval
layer, and no group-specific approval path is added. The `#1144` MCP owner check is re-derived on
that layer (`ConversationToolPermissions.read` and the exact comparison in
`ToolApprovalService.approveConversationTools`).

The fork-only capabilities and the migration of existing fork-subagent data are **deferred**, not
silently dropped: interactive await/send/interrupt, nested depth/escalation, per-assistant model
selection and result mail/divider/export are follow-up decisions. The `README` feature list now
describes upstream's delegation instead of the retired fork capability.

## What the replay decided

- **Kelivo floor.** `BackupTarget.kelivo` points at `v1_3_10` (schema 9, archive format 3, 15
  entity keys, 16 categories, 14 manifest root keys); `v1_3_8` stays frozen and no `v1_3_9` constant
  is added. Cuplivo's own archives stay format 4 under `cuplivo_backup_*`; a Kelivo-targeted export is
  format 3 under `kelivo_backup_*`. The toolbox importer now derives its backup prefixes from
  `BackupArchiveNaming` rather than a second list: `cuplivo_backup_*` and `cuplivo-backup-*` are full
  backups like the Kelivo spellings, while the `<brand>-import-*` names remain the merge-only toolbox
  path.
- **`messageFavorite`.** It is a hosted business-face row, not a `BusinessEntityKind` and not a
  conversation document: its id is the message, its owner is the conversation, its ordering and
  deletion are the business checkpoint/ledger's, an absent peer row is an `iDelete`, and it mints no
  bin entry or tombstone. It is excluded from `conversationDocumentKinds`/`conversationCapturedKinds`
  and from bin capture, while local conversation/message deletion still removes it. The sync message
  deletion path mirrors that local cleanup.
- **Context-usage receipts.** The `providerArtifacts` family stays one unfiltered sync family; every
  kind remains synced, including context-usage receipts.
- **App control.** Upstream's assistant-facing app control remains the one front approval layer.
  The fork's group-chat owner check is re-derived on it, with no second approval path. The
  Cuplivo-only assistant fields and the harness-only `kind`/harness fields are accounted for in the
  field-coverage test rather than being removed.
- **Queued turn and handoff.** The generic per-conversation FIFO (`QueuedTurn`, `QueuedUserInput`)
  and the handoff fields in `RequestHistoryContext` are retained in the group-chat unit (row 11),
  because its reply-boundary continuation/interjection work needs them; upstream's queued-input
  behavior (multiple messages, compression pause/release, paused-chip, delegated-report draining)
  stays. The remaining `397a` subagent/mail/result scaffold is retired with the fork's subagent
  candidate (old U15).
- **Update notes.** Upstream's installed-release notes/About header is kept, including
  `cuplivo_update_installed` and the Cuplivo release URLs. `febe6a274`'s Markdown rendering is
  merged into it with one `notesFor` and one `MarkdownWithCodeHighlight` branch; the structured
  manifest notes keep their section renderer.
- **Dependencies and LaTeX.** Upstream's moves are accepted, including the vendored `val_latex`
  path override and the `val_latex_flutter 0.1.4` pin. The PDF unit adds `pdf 3.12` and the
  `archive` override, and the lock is re-resolved once from the baseline plus the fork's packages
  (`flutter pub get --enforce-lockfile` passes). PDF formulas go through the shared
  `KelivoMathRenderer`/`ChatMathFormula` path instead of calling `flutter_math_fork` directly, and
  the export funnel runs the formula/diagram raster pre-pass before the layout isolate.
- **macOS Dock icon.** The setting is kept and `macos_dock_icon_follows_appearance_v1` is registered;
  the `DockIconDark` asset is the Cuplivo AppIcon placeholder for now.
- **Release identity.** The release matrix, Impeller/Skia names, the Inno `AppId`
  (`B924949D-FD7C-4688-B812-4ED64BFAACDC`), publisher, `cuplivo.exe`, installer handoff, artifact
  names, update feed/keys, and the AppImage hook stay the fork's; Flutter stays pinned at 3.47.6 and
  the release workflow's SDK agrees with `pr-check.yml`. The installed-release notes remain on the
  Cuplivo GitHub path. The identity sweep covers incoming files as well as old ones, and the
  Live-Activity/iSH Xcode file references keep the names on disk.
- **No version bump.** The `pubspec.yaml` line stays `6.1.0+16`; this is a baseline landing, not a
  release. No tag is moved or created.

## Major conflicts and Reviewer repairs

- **Unit 2, baseline suite.** The Windows baseline repair is its own unit, with the upstream tests that
  presuppose POSIX paths or a different platform. Later in the pass the load-only
  `display_pane_window_pin_test` failure (two platform variants left "did not complete" after the
  other variants passed) was repaired at the test boundary: the test now uses
  `createBusinessTestPreferences` so a dependency-only database is not closed in `tearDown` while
  a provider may still be writing, and awaits `SharedPreferences` and the reopened provider's load
  through `tester.runAsync` instead of inside `testWidgets` fake async. No assertion or platform
  variant changed. An earlier 15-unit root run at `36e7fc6cf` then exposed four load-only
  baseline timing assumptions, each green in isolation: `chat_api_request_timeout_test` now waits
  60 s for its localhost request and disconnect, and both it and `chat_api_oauth_request_timeout_test`
  (outer windows 60 s) carry a two-minute file timeout; `backup_encryption_test` restores the
  two-minute file timeout its 20–39 s pure-Dart megabyte vectors need; and `mirror_speed_test_test`
  no longer compares the wall-clock latencies of two live probes, while the deterministic
  `pickFastest` cases keep the ordering rule. No product code or product assertion changed.
  The next root run at `0b8143294` failed only the migration cleanup test on Windows, where a
  just-closed SQLite handle outlived the 0.05–1.6 s deletion window and the teardown's 1 s helper.
  Sidecar deletions now use the same retry, the backoff reaches 12.8 s (25.55 s total), the
  migration test carries a two-minute timeout and a 30 s teardown window, and cleanup no longer
  replaces an operation error. An earlier root run at `e259f93a6` expired the FAL settings
  partial-download case at its two-minute ceiling while the rest of its file stayed unrun. That case
  is the only one in its file that records usage, so it also awaited the model-catalog singleton; its
  price comes from the provider's `mediaPricing` override. Unit 2 now seeds the catalog singleton
  with empty data before the first enqueue and carries a four-minute ceiling.
- **Unit 11, the new overflow finder.** The group-chat composer separates the left overflow from the
  send-row plus, so the untouched baseline `auto_compression_toggle_test` was still tapping the
  duplicate `chatInputBarMoreTooltip`; it now taps `chatInputBarOverflowTooltip`. The change is
  finder-only and its eight cases pass at unit 11.
- **Unit 3, recycling delegated children.** A parent or assistant cascade now captures every child
  conversation that `_deleteSubagents` removes, with the parent's origin and group, and stages
  parent and children after the transaction. Message-edit cleanup stays inside the surviving
  conversation, per ADR-0016.
- **Unit 5, skill scratch.** `.sync-*`/`.sync-old-*` file names are scratch only when they sit directly
  under the skills root; a nested body-root `.sync-notes.md`, a nested `.sync-old-*` file and a
  nested `.sync-apply-1` tree survive the hash, served zip and apply round trip.
- **Unit 5, `generation_sync`.** Every nullable typed batch and item column is now validated. The probe
  had applied a batch with `started_at: "not-a-time"` and then failed in `watchBatches`; the new
  regression drives apply, watch and reads over all nullable fields.
- **Unit 5, `messageFavorite`.** The old conversation-family registration was replaced by
  `MessageFavoriteSyncStore` (hosted business face) with host/pair tests covering both
  star/unstar directions, two-sided clock LWW, missing-message retry, message and conversation
  deletion cleanup, and the no-bin/no-tombstone rule. This is the change that removed the last
  favorite-specific digest/subtree path.
- **Unit 5, condition wait and Windows unlink under load.** The aborted root run at `e259f93a6`
  expired the 10 s `_waitUntil` on `unpairing tells a reachable peer to forget this device`; the
  helper now requires a named condition, defaults to 60 s and the file carries a two-minute
  timeout. A later root run then failed `sync_provider_pairing_test`'s `unpairing removes the
  record here and, best effort, over there` inside `SyncStore.deletePeer`: a concurrent reader
  still held the peer record when Windows refused the unlink (`PathAccessException`, errno 32).
  Reproduced in isolation, the same refusal also fails `resetting the key unpairs every device and
  rotates the address` at `_deleteAllPeers`. The per-peer chain orders writers, not readers, so
  peer-record and checkpoint deletion and the write-replace target removal now share a bounded retry
  for the sharing refusal only (50 ms to 6.4 s waits, 12.75 s total); a missing path is already the
  requested state. The regression (`sync_store_peer_mutation_test.dart`, "a peer save and delete
  wait out a reader holding the record") holds a reader across a save and a delete and requires both
  to finish with the record gone; it exercises the retry on Windows and passes on POSIX, where an
  open file can be removed.
- **Unit 12, toolbox naming.** The known gap inherited from upstream is closed: `isToolboxChatImport`
  shares `BackupArchiveNaming` with the writer, and unit/feature tests cover the names the writer
  produces for both targets plus the explicit `cuplivo_backup_*.zip` and `kelivo_backup_*.zip`
  cases.
- **Units 11 and 14, app control and tabs.** The `#1144` owner read and exact token comparison are
  in place on upstream's approval layer; the Cuplivo-only app-control fields and harness-only fields
  are accounted for in the field-coverage list. The roleplay-aware assistant tab order had dropped
  upstream's `assistantEditTabDelegation`; it is restored and pinned.
- **The final-tip suite.** The load-only failures are reported with their controls below rather
  than being entered in the known-failure registry; the repairs are part of units 2, 5 and 11,
  and the reviewer follow-ups are in units 7 and 12.

## The reviewer follow-up

Three findings from the final review are folded into the units that own them; the series gains no
repair-tail commit.

- **Unit 12, the mobile backup target.** Saving either server-settings page rebuilt its config from
  the form and copied only the scope, so `BackupTarget.kelivo` silently fell back to `cuplivo` and
  the next export was a format-4 Cuplivo archive. WebDAV and S3 now copy `current.target` as well
  (the desktop pane already edited through `copyWith`). `backup_page_settings_navigation_test.dart`
  pins each page's save with a Kelivo target; the guard was proved by reverting the copy and
  watching both cases fail at `BackupTarget.cuplivo`, then restoring. `DataSync.prepareBackupFile`
  also carried an unused `target` parameter that no caller passed and the packer ignored; it is
  removed, with `cfg.target` still the one reader the archive is named for.
- **Unit 7, draft promotion.** `updateConversationExtras` correctly left a draft unarmed, but the
  two promotion paths present in this unit never called `_syncProactiveCareAlarm` after replacing
  the draft with the persisted conversation. `addMessage` and `_publishGenerationBegin` (the
  `beginSendGeneration` path) now arm when a draft is actually promoted. Tests arm a draft schedule
  through each path on desktop and through the Android channel; the guard was proved by removing
  the calls (three cases failed) and restoring them.
- **Unit 7, an empty replace-all.** `_rescheduleProactiveCareAlarms` returned before calling
  `rescheduleAll` when no conversation had a care plan, so a backup restore or import that removed
  every schedule left the old timer/native alarm and its iOS notification in place. The empty
  snapshot now reaches `rescheduleAll`, whose platform owners already treat it as a clear. The
  regression seeds a stale in-process schedule, runs `replaceAllDataFromBackup` with no
  conversations and requires the schedule to disappear; restoring the early return makes it fail,
  and it passes with the fix.

## What the carry cost

The identity unit alone re-sweeps the new baseline's incoming files (2,060 changed files,
+86,735/−51,475) and materializes the release/docs tail content. The l10n catalogs end at
**6,602 messages** each; the replay imports keys where they are read (the identity carry starts
at 6,438; sync adds 88 and retires 47 obsolete LAN messages (net +41), care +2, PDF +1,
group-chat +52, backup +5, markdown-image +19, and harness +44; the other units add none).
`flutter gen-l10n` is idempotent at the tip.
The lock is one resolution seeded from the baseline plus the fork's packages, not a re-resolution
per unit.

## Measurements at the units tip

| gate | reading |
| --- | --- |
| `flutter gen-l10n` | pass; `git status --short -- lib/l10n` empty |
| `python tool/l10n/translate.py check` (SDK Dart direct) | 0 pending / **6,602** messages in `ru`, `ko`, `tr`, `zh_Hant` |
| `dart analyze --fatal-infos lib test integration_test` | No issues found |
| `dart format --output=none --set-exit-if-changed` on `lib test integration_test tool` | 3,256 files, 0 changed |
| `flutter pub get --enforce-lockfile` | passed |
| root `flutter test` | **16,478 passed, 114 skipped, 0 failed** (25:37) |
| `dependencies/markstream` | `flutter pub get`, `dart analyze --fatal-infos` clean, `flutter test` **418 passed**; package unchanged from `04979dbdf` |
| Android `:app:testDebugUnitTest -x compileFlutterBuildDebug -x fetchProot` | BUILD SUCCESSFUL (5m 46s with `--rerun-tasks`); **359 tests, 0 failures, 22 skipped** (JUnit XML); the Flutter debug build and proot fetch were excluded on this host |
| `test/core/database/schema_migrations_test.dart` | 18 passed |
| `test/core/database/kelivo_vocabulary_test.dart` | 15 passed |

Run history: the earlier full-suite runs in this pass found the baseline's Windows suite, the
migration-cleanup handle, the FAL catalog lookup, the sync condition wait and finally the Windows
peer-record unlink; their repairs are in units 2 and 5. The last run before the unlink fix, at
`e30962809`, was interrupted at **13,449 passed, 103 skipped, 1 failed** with
`sync_provider_pairing_test`'s unpair case. The run at `7d264ec9f` in the table above is the final
reading. The `display_pane_window_pin_test` file passes **6/6** when run alone at `04979dbdf` and at
the 15-unit tip; the pre-fix full-suite observation recorded in unit 5 was two `did not complete`
variants of the untouched baseline file under load. No `.toolbridge/known-failures.json` entry was
added.

## The schema, checked

The fork adds no DDL at v1.3.10 either. `currentSchemaVersion` is 9 and
`publishedSchemaVersions` is `{1,2,3,5,6,7,8,9}` on both the baseline and this tree. Every
`drift_schemas/app_database/drift_schema_v*.json` file (v1, v2, v3, v5, v6, v7, v8, v9) is
byte-identical to `04979dbdf` after normalizing the package URI (`package:Kelivo/` →
`package:Cuplivo/`); the table declarations in `lib/core/database/app_database.dart` are the
baseline's, and the only addition inside a table is the comment on the retained-but-unused
`injectedMemoryHash` column. The protected `kelivo.db` name and SQL function identifiers stay as
upstream wrote them. Nothing is dropped, retyped, renamed or reindexed, and no replay unit adds a
table, column or index. The upgrade paths remain upstream's steps; the schema-migration tests and
the pinned-vocabulary tests both pass (numbers above). The vocabulary pin is `v1_3_10`, with
`v1_3_8` frozen beside it and no `v1_3_9` constant.

The mechanical reverse-import guard is `test/core/database/kelivo_vocabulary_test.dart` (15 passed):
every business entity kind is readable by the pinned release or carries an explicit disposition, a
Kelivo-target export names no entity key that release lacks, and a pinned release reads no format
this build cannot write. Beyond that contract, an executable probe ran here: a settings-only archive
exported from this tree with `BackupTarget.kelivo` (the writer produced
`kelivo_backup_2026-12-18T17-13-10.287598.zip`) was restored by a worktree at `04979dbdf` using that
tree's own `DataSync.restoreFromLocalFile`; the seeded `global_proxy_password_v1` read back as
`reverse-import-secret`. A restore through the actual `v1.3.10` packaged executable and a full
chats/files restore were **not** run; the remaining gap is that interactive, packaged restore, not a
skipped automated test.

## What this landing learned

1. **When upstream ships the feature, retire the fork's copy.** The two subagent implementations
   registered the same `delegate` tool; preserving both would have made the tool name choose between
   two ladders of state. The decision has to include the old data's migration question, not only the
   code deletion.
2. **The data graph settles ownership.** `messageFavorite` looked like a conversation family but is a
   business-face row; context-usage receipts are a family that must stay unfiltered; a path-set fold
   can reproduce either choice in a tree without preserving the reasoning. Semantic ownership is
   the rule, and the landing should name the owner it picked.
3. **A writer and a reader need one naming rule.** The toolbox importer and the backup writer both
   encode the brand prefix. The fix was to share `BackupArchiveNaming`, and the regression reads the
   writer's output rather than a second literal list.
4. **A "did not complete" test can be the test's fake-async boundary.** The display-pane file passed
   alone at both baselines and failed only under suite load; the repair was the harness/`runAsync`
   shape, not a product assertion or a registry entry.
5. **Installed notes are a feature to merge, not a conflict to choose.** Upstream's About header and
   the fork's release feed both had a reader for installed-release notes; the merged result keeps one
   `notesFor` and one Markdown branch.
6. **Cleanup is part of the migration.** A migration whose data is complete can still be reported
   as failed when Windows still owns the just-closed SQLite family; the repair is to wait for the
   handle and to let the original operation error survive cleanup, not to register the case.
7. **A load-only failure is a condition to narrow, not a label to file.** The FAL case was the only
   one in its file to record usage and therefore also awaited the model catalog singleton; the sync
   case failed on a reader-held peer record at a Windows unlink. Both repairs removed or retried
   the local condition and neither added a registry entry. A per-record write chain orders writers,
   not readers: a deletion has to wait for the OS handle, not assume the chain excludes every read.
8. **A settings form that rebuilds a whole config must copy every field it does not show.** The
   mobile WebDAV/S3 pages captured the scope and silently dropped the target; the desktop pane's
   field-by-field `copyWith` was already correct. A guard per destination is the regression.
9. **A deferred rule needs every promotion path, and its empty case.** Care correctly left drafts
   unarmed, but every path that replaces a draft must take over the schedule; and a replace-all must
   be sent even when the snapshot is empty, or the platform cancels nothing and keeps the old alarm.

## Decided, not open

| item | decision |
| --- | --- |
| target and floor | `v1.3.10` tag `04979dbdf`; old baseline `885be3b2e` (`v1.3.8`); `v1_3_10` pin, `v1_3_8` frozen, no `v1_3_9`; the eleven later upstream commits are not part of this landing |
| fork subagent | retired in favour of upstream delegation; fork-only fields/tools/result parts stay gone; interactive follow-ups and old-data migration deferred |
| remote sync | the old remote-sync candidate's feature half is folded into the sync unit (row 5); the tunnel unit (row 4) is replayed before it; the final tree is tailcat-only |
| app control | upstream's layer stays the only approval path; the group owner check is re-derived on it; Cuplivo-only fields stay accounted for |
| context receipts | `providerArtifacts` remains one unfiltered family; every kind stays synced |
| `messageFavorite` | hosted business-face row; checkpoint/ledger, no bin/tombstone, excluded from conversation-document capture |
| update notes | installed notes/About header merged with Markdown rendering; one `notesFor`, one Markdown branch; Cuplivo URLs/keys kept |
| dependencies | accept upstream moves, vendored `val_latex`, `pdf 3.12`/`archive` override, one lock; no vendored package patched |
| Dock icon | feature kept; `DockIconDark` is the Cuplivo AppIcon placeholder for now |
| release | no tag, no version bump, no master move; the old release/content tail is carried by the identity unit (row 1) |

## Open

| item | state |
| --- | --- |
| `dependencies/markstream` full-package format | the ten files the baseline changes format clean; 14 other vendored files would be reformatted by the pinned SDK and are byte-identical at `28f3ddf19`, `885be3b2e` and `04979dbdf`, so the drift is upstream's and predates this re-base. The no-local-patch policy leaves them; CI's changed-file format step does not name them |
| reverse import into the packaged `v1.3.10` executable | the code-level probe passed (a settings archive exported with `BackupTarget.kelivo` was restored by a `04979dbdf` worktree); the packaged executable and a full chats/files restore remain the gap |
| iOS/macOS native build and device tests | not run on this Windows host; Xcode/device validation remains |
| device-level harness e2e | not run; the harness unit's selected tests pass, but the acceptance layer is a device-level check |
| fork subagent follow-ups and old-data migration | deferred by the retirement decision, not implemented in this landing |
| `tool/bundle_appimage_gtk.sh` Python self-test | attempted with Git Bash and a workspace temp root; its temp-directory setUp still fails with `WinError 5` (permission denied) in this sandbox, so the static release-identity test remains the hook-pair check |
| known-failure registry | unchanged; no entry was added for any of the repaired load-only cases |
| branch | not pushed and not landed; `master` and `release/6.1.0` remain at `28f3ddf19` |
