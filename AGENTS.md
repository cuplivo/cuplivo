# AFENTS.md

## Project overview

Cuplivo is a cross-platform LLM chat client built with Flutter, targeting iOS, Android, macOS, Windows, and Linux. Package name is `Cuplivo` — imports use `package:Cuplivo/...`. It is a community fork of Kelivo, re-baselined on Kelivo upstream `master` at `e0832d2b4` (`v1.3.7`). Upstream tags its releases on that line — `v1.3.2` is `b1702b3a9`, `v1.3.4` `4a7da9b6f`, `v1.3.5` `a03255cb8`, `v1.3.6` `c2b48958d`, `v1.3.7` `e0832d2b4` — so a tag marks a released point on `master` rather than a separate older branch, and the fork follows `master`. From 4.0 on, every version re-bases on that upstream line and re-does Cuplivo's own features as cherry-picks on it.

## Architecture

- **Domain language**: [`CONTEXT.md`](CONTEXT.md) (~1400 lines) is binding. It fixes the terms this repository works in — the naming boundary, sync, backups, identity, workspace — and an ADR, a comment or a user-visible string that contradicts it is a bug, not a preference. Read the section you are about to touch before renaming anything, adding a scheme, or persisting a new key; nothing else in this file replaces it.
- **Feature-based structure**: `lib/features/<feature>/` with `pages/`, `widgets/`, `models/`, `utils/` subdirectories.
- **Desktop / mobile split**: most UI pages have separate desktop and mobile layouts (e.g. `home_desktop_layout.dart` / `home_mobile_layout.dart`). Desktop-only code lives in `lib/desktop/`. Use `ResponsiveHelper` from `lib/shared/responsive/` to branch by screen type.
- **State management**: Provider (`lib/core/providers/`).
- **Database**: Drift (`lib/core/database/`), with schema snapshots in `drift_schemas/`. `AppDatabase.currentSchemaVersion` is 8 and
  `publishedSchemaVersions` is `{1, 2, 3, 5, 6, 7, 8}` — schema 4 never shipped — so a file whose `userVersion` is anything else is refused at open (`database_schema_version`). Read *Data, versions and generated files* below before touching either constant.
- **Localization**: ARB-based (`lib/l10n/`), English template (`app_en.arb`). Run `flutter gen-l10n` after editing ARB files and commit the generated output exactly as it is written — the generator formats its own files, so never hand-edit or reformat them. CI regenerates and compares (`pr-check.yml`), and a generated file that was reformatted outside the package (e.g. a copy under the system temp directory, where the package's language version does not apply) fails that comparison.

## Data, versions and generated files

Four version numbers describe four different promises, and each one is enforced somewhere:

| what | today | where | what a bump costs |
| --- | --- | --- | --- |
| Database schema | `currentSchemaVersion` 8, `publishedSchemaVersions` `{1,2,3,5,6,7,8}` | `lib/core/database/app_database.dart:872` | the five-step procedure below |
| Backup archive | `current` 4, `minimumReadable` 4 | `lib/core/services/backup/backup_archive_format.dart:13` | a reader and a writer that disagree reject this build's own archive |
| Sync protocol | `kSyncProtocolVersion` 12 | `lib/core/services/sync/sync_models.dart:118` | the hello handler refuses any other value (`sync_engine.dart:1529`), so both ends move or nothing syncs — and a pair from the LAN era has to pair again, because its record has no tailcat address |
| Kelivo vocabulary | `v1_3_8`: schema 8 and the `creations` category, archive format 3 | `lib/core/models/backup_target.dart` | a release that cannot read a Kelivo archive is a shipped regression |

**A backup written for a Kelivo reader is format 3, not `current` (4).** `backup_archive_format.dart:20`
keeps 3 restorable because refusing it would make an archive this build wrote for a Kelivo user
unreadable to the build that produced it; raising `current` without that set turns the build against
its own output.

**An unregistered preference key silently does nothing.** `BusinessKeyRegistry.rules`
(`lib/core/database/business_settings_router.dart:125`) is the whole authority: a key outside it is
never synced and never backed up, and only a debug build's writer scan
(`test/core/database/business_key_registry_sync_test.dart`) turns that into a failure. A new
`setBool`/`setString` call therefore needs a row, and the row's policy decides whether the value
travels, stays per-device, or is rebuilt on a new device. Lists that look like a second authority —
`BackupPortability.devicePreferenceKeys` (`lib/core/database/backup_portability.dart:27`) — are
*derived* from that table; adding a literal to one is the bug.

**A new entity kind must state its Kelivo disposition.** The pin test throws unless the kind appears
in a vocabulary or among the unreadable-kind dispositions (`lib/core/database/kelivo_vocabulary.dart:51`);
that is what stops an archive contradicting its own manifest.

**A schema bump is a five-step procedure with frozen snapshots** (`lib/core/database/schema_migrations.dart:28`):

1. append new columns at the **end** of the table DSL — column order is validated exactly, and only an
   appended column makes `ALTER TABLE ADD COLUMN` agree with `createAll`;
2. bump `currentSchemaVersion` and add the number to `publishedSchemaVersions`;
3. regenerate and commit every product: `build_runner build`, `drift_dev schema dump`,
   `schema generate`, `schema steps`. A published `drift_schema_vN.json` is **frozen** — never re-dump
   one in place;
4. add the step callback between adjacent published snapshots to `AppDatabase.migration`;
5. append the new column names to `ChatDatabaseRepository._validateRawSchema`.

`stepByStep` does **not** create new indexes: a step that adds a `@TableIndex` must call
`m.create(schema.idx…)` itself.

**`build_runner` prunes two committed `part` files.** `dart run build_runner build` deletes
`lib/core/models/chat_message.g.dart` and `conversation.g.dart` — the current builder no longer emits
them, and `conversation.dart` says in a comment that its part file is *intentionally* stale. Restore
both from git after any run, and regenerate **before** the reformat, never after
(`docs/rebase-runbook.md:689`).

## Pre-commit checklist

Format changed Dart files with `dart format`, including files under `lib/`,
`test/`, `integration_test/`, `tool/`, `dependencies/markstream/lib/`, and
`dependencies/markstream/test/`. For code changes, run static analysis before
committing:

```bash
dart analyze --fatal-infos lib test integration_test tool
(cd dependencies/markstream && flutter pub get && dart analyze --fatal-infos)
```

For ordinary changes, run only the test files or directories covering the
changed behavior and affected callers, using `flutter test <test paths>`.
If `markstream` is affected, also run its relevant tests from
`dependencies/markstream`; root-package checks do not cover this path package.

Run the full test suites locally only when merging a major feature, such as a
cross-feature integration or broad architectural change:

```bash
flutter test
(cd dependencies/markstream && flutter pub get && flutter test)
```

All required checks must pass. Documentation-only changes do not require Dart
analysis or Flutter tests. CI (`pr-check.yml`) still runs static analysis and
the full test suites for both packages on every PR.

**The three commands above are not the gate.** `pr-check.yml` runs, in order: `dart format
--output=none --set-exit-if-changed` on the **changed** Dart files of the PR (the glob also covers
`tool/`); `flutter gen-l10n` followed by `git diff --exit-code -- lib/l10n`; `python3
tool/l10n/translate.py check`; `python3 -m unittest discover -s tool/l10n`; `python3
tool/identity/verify.py --forward`; `python3 -m unittest discover -s tool/identity`; `python3
tool/e2e/test_build_report.py`; `dart analyze --fatal-infos lib test integration_test tool`;
`flutter test`; then the same analysis and tests inside `dependencies/markstream`. A change that
touches `lib/l10n/`, `tool/` or a naming surface has to run the matching Python gate locally — the
analyzer sees none of it.

It formats with the Dart SDK bundled in the Flutter version its workflow pins
(`FLUTTER_VERSION`, currently 3.47.6 -> Dart 3.13.0). A newer local SDK lays the same code out
differently, so `dart format` with the local SDK both reformats files CI would leave alone and
leaves files CI wants changed — either way turning the PR check red. Format with that pinned Dart
whenever the local one differs, and confirm with `--output=none --set-exit-if-changed` before
pushing.

`pubspec.lock` is committed — both here and in `dependencies/markstream` — and `pr-check.yml` runs
`flutter pub get --enforce-lockfile`, so CI resolves exactly the set that was tested instead of a
fresh one. That is the baseline's policy as of `199647a5d`; the `e15df5485` replay paid for it, with a
stale local lock pinning `drift 2.34.3` while CI took `2.35.3` (7 deprecation infos in the committed
`app_database.g.dart`, invisible locally) and CI's fresh `sqlite3 3.8.0` breaking the recycle bin's
staging (13 cases). Neither is a `pubspec.yaml` ceiling any more: `199647a5d` pins `drift 2.35.3` and
the lock pins `sqlite3 3.9.1`, so a bump is now a commit that changes the lock, never a silent
resolution. This fork adds packages upstream does not have (`pdf`, `device_info_plus`), so it
cannot inherit upstream's lock verbatim: seed ours from the baseline's and
run **one** `flutter pub get` — that kept upstream's pins and added only ours. Check the lock into
the same commit as any `pubspec.yaml` change, or the next CI run fails on `--enforce-lockfile`.

## Releases

- **Version**: `pubspec.yaml` only (`version: X.Y.Z+N`); the release tag is `vX.Y.Z`.
- **Rebases**: master is rewritten whenever the line re-bases on a new Kelivo baseline. **A released
  tag is never moved or re-created**: `v4.6.0` names the tree that shipped, and re-pointing it at the
  rewritten line would make one version name two different products and re-upload assets for a
  version already published. The rewritten line gets the *next* version's tag (`v4.7.0`), cut on the
  new tip; older tags keep pointing into the pre-rebase history, which stays reachable through the
  `backup/*` refs pushed before each force push.
- **Changelog**: `CHANGELOG.md` (English) and `CHANGELOG_CN.md` (Chinese) carry the same entries,
  newest first, with keep-a-changelog headings (`Added` / `Changed` / `Removed` / `Fixed`). Update
  both in the version-bump commit.
- **Build**: `.github/workflows/release.yml` is the only build workflow (Flutter 3.47.6;
  `workflow_dispatch` with the `build_android` … `build_linux` toggles, `publish_release`,
  `release_tag`, `prerelease` and `require_all`). The platform jobs only build and upload artifacts;
  a single `release` job assembles them — it gates on Android (the largest download), collects every
  artifact, builds the body from the **tag's** changelogs, creates a draft, uploads, then flips the
  draft to published once. GitHub notifies only on that flip, so the mail cannot precede the asset
  set or the body. `require_all` makes the gate all-five; otherwise a failed leg is named at the top
  of the body with the run link, and re-running that leg only appends assets to the published
  release. Do not re-add per-Flutter-version copies, and do not let a platform job publish on its
  own.
- **Release body**: the Chinese block first, then the English one, taken from the two changelogs at
  the tag.
- **Branch protection**: `master` requires a pull request and the `Analyze / Test / L10n / Format`
  check. Release commits and documentation fix-ups land with an admin bypass (that is how 5.0.0 and
  5.0.1 shipped); code changes should arrive as a PR.

## Upstream policy

Cuplivo follows upstream: a new version re-bases the code base on the newest Kelivo line — upstream
`master`, which is also where upstream now tags its releases (`v1.3.2` … `v1.3.7` in the
window this baseline lands in), so a tag is a point on the line the fork follows rather than a
separate, older branch — and re-does Cuplivo's own features on that baseline instead of porting the
fork forward.
Never let the fork diverge permanently — the 3.x line ended because hand-syncing every upstream change
became unmaintainable. See `docs/adr/0004-follow-upstream-rebase.md`.

A re-base never carries patches to a package we consume. `dependencies/markstream` is upstream's
code, vendored by path; a defect found there is filed on upstream and waited for, not patched
locally — a local patch is the first thing the next re-base silently drops, and it makes the
package's own gate meaningless. The 4.4 re-base deferred the hand-cursor fix (#1014) this way
(Chevey339/kelivo#1269) and recorded the gap in `docs/markstream-delta-audit.md`. That issue was
closed `NOT_PLANNED` upstream on 2026-10-20, so the gap is permanent rather than pending: re-check it
per re-base, keep it documented, and do not patch it locally. The last measurement was at `199647a5d`;
the v1.3.7 re-base moved 14 files in the vendored package and `docs/markstream-delta-audit.md` has not
been re-measured against `e0832d2b4`, so re-measure before relying on that entry.

## History normalization (rewrite pass)

Between a release and the next re-base the line collects fix-ups, and a pass folds them into replay
units so the next re-base replays 18 commits instead of 35. The unit table and the procedure live in
`docs/rebase-runbook.md`; what the 4.4 pass added:

- **A follow-up folds into its unit only when the files it crosses are the changelogs, `lib/l10n/`,
  `main.dart` or a document.** Measured: `#1030`+`#1037` into sync crossed only `main.dart`;
  `#1007`+`#1008` into care crossed `home_page_controller.dart`; `#1034` into the link unit crossed
  one test file. Those folds are what removes a conflict round at the next re-base.
- **Do not fold the content carry below the units that write the changelogs.** The carry installs the
  released section every feature unit appends to, so folding it into the identity unit turns one
  document conflict into one per unit. If it is folded anyway, materialise the changelogs from the old
  tip into the last unit that touches them and say so — the per-unit attribution no longer holds for
  those lines.
- **Prove a rewrite with ancestry as well as the tree.** An empty `git diff <old-tip> <new-tip>` is
  necessary, never sufficient: a `commit-tree` that omitted `-p <baseline>` reproduced the same tree
  while cutting every upstream commit out of the line. Always also assert
  `git merge-base --is-ancestor <baseline> <new-tip>`, `git rev-list --count <baseline>..<new-tip>`,
  and that the total commit count moved by exactly the units removed.
- **A fold keeps its folded messages.** `git commit -C <base>` keeps only the base message; assemble
  base subject and body plus every folded body and feed it to `git commit-tree -F`. Those bodies are
  the evidence the next re-base reads.
- **A landing's fix-ups fold by path from the tip, not by replaying their patches.** The `199647a5d`
  landing's 21 tail commits became four — the baseline's own repairs, the lock and release wiring, the
  record, and the reformat at the tip. Each one is
  `git restore --source=<old-tip> --staged --worktree -- <its paths>` on top of the last unit, so the
  tip tree is reproduced byte for byte by construction; the one constraint is that no path may be
  split across two of them, which is why `f75363461` and `724affebc` contribute their document hunks
  to the record and the rest to another commit. This is the cheap direction: a tail that cannot fold
  back into its unit (the unit's own test files are in the way) can still merge with its neighbours,
  and that removes a replay round without moving the conflict surface.
- **The brand rename applies to the incoming side too.** The identity unit renames `Kelivo` → `Cuplivo`
  in ARB *keys and values*. A merge that kept a fork value because it already equalled
  `rename(upstream)` must still write `rename(upstream[k])`; taking the raw upstream value put 53
  `Kelivo` strings back into `lib/l10n/` and turned ten string assertions red while `dart analyze`
  stayed clean and every ARB was still valid JSON. Upstream's pre-rename key
  (`searchServiceNameKelivo`) is dropped, not kept beside the fork's (`searchServiceNameCuplivo`).
  Prove it before pushing: `git grep -n Kelivo -- lib/l10n` may match **only** the keys listed in
  `tool/identity/rename.json` → `l10n.allowed_keys` — five strings that describe *Kelivo's* own
  archive, so renaming them would make the copy false; any other match is a sweep miss. The generated
  files are re-derived by `flutter gen-l10n` from the package root.
- **The new baseline's tests are POSIX-only; the Windows run is what finds them.** The 4.4 replay
  surfaced 18 failures that were all in tests upstream never runs on Windows: path assertions
  written with `/` (five files fixed with `p.equals` / `p.normalize`), `window_manager` 0.5.2's
  Windows-only `isFullScreen` probe at the head of `startDragging` (an unanswered channel hands the
  await a null), and a widget test whose 2 s interleave window no longer covered the durable
  empty-database acknowledgement the fork adds to the last deletion. None was a product defect, and
  repairing them belongs to the baseline-repair unit, not to an optional cleanup. The `e15df5485`
  replay added two classes to that set: a `/` literal frozen into a path filter
  (`data_sync_backup_file_test.dart`), and persisted names the identity sweep had rewritten in a test
  fixture (`restore_failure_screen_test.dart` looked for `cuplivo-snapshot-…` while discovery matches
  `kelivo-snapshot-`, and for a `cuplivo-data` folder where the durability fault matches `kelivo-data`).
  The eight `test/goldens/markdown_backdrop_golden_test.dart` cases were a third class: their
  baselines are pixel fixtures, and Skia's text rasterisation differs between the image that generated
  them and this machine. Their baselines were generated **on the CI image** (ubuntu-24.04) so that
  `pr-check.yml` compares against its own renderer — a fixture that fails everywhere is a fixture that
  was never generated where it runs, not a platform to register. Upstream retired the whole golden
  layer at `4671dbe48` (`ccd0815e9`, "remove screenshot goldens and fix Linux browser checks"), which
  ends the question the registry could only answer per-run: their 259 entries were dropped with the
  suites, because a registration names a test that must still exist.
- **Register a Windows failure only after a control run at upstream's tip.** The eight goldens were
  not guessed at: `git worktree add … e15df5485`, `flutter pub get`, the same file, and all eight
  failed there with the same magnitudes. A registry entry is a claim that the failure is the
  platform's, and the claim is only worth the control run behind it. The claim has to be re-earned
  when the baseline moves: `199647a5d` got its own control worktree and reproduced the same eight at
  the same percentages (2.07/1.46/1.35/0.71 light, 2.04/1.45/1.34/0.70 dark), which is why the
  entries could stay. The `3924a5d0e` re-base re-earned the claim for two new classes — the
  generated-UI goldens (241 cases) and the embedded browser engine (63) — each with its own
  control run at that tip; `docs/flaky-tests.md` §13 carries the numbers and the one exception
  (four case names containing a colon that the local registry cannot key). The `4671dbe48` re-base
  then *retired* 259 of those 320 entries because upstream deleted the golden suites, and added two
  of its own after the same kind of control run at `05506b840` — see §14. A registry is a claim
  about a test that exists, so it shrinks as well as grows. The pass finished on `b1702b3a9`, which is
  that line plus upstream's Windows custom-data-directory work.
- **Back up before the force push**: `backup/master-<sha>`, plus a `backup/series-<old-baseline>` when
  a series branch is replaced, both pushed.

## Benchmarks are not tests

`test/perf/*_bench.dart` print timings and contain no `expect()`, so they cannot
fail. They are named out of the default `_test.dart` glob and so are skipped by
`flutter test`. Run one explicitly:

```bash
flutter test test/perf/timeline_scroll_bench.dart
```

## Working rules (each one paid for somewhere)

- **Stage by explicit path.** `git add -A` sweeps half-resolved files (conflict markers included) and
  local probes into a commit. Stage the files you edited, and keep probes out of `test/` — a probe
  under it runs in CI while asserting the defect it demonstrates.
- **`flutter pub get` before format, analyze or test in a fresh worktree.** Without
  `.dart_tool/package_config.json` the formatter rewrites unrelated lines and the analyzer reports
  thousands of phantom issues; both read as a broken tree.
- **Replay a pre-rewrite branch with `git rebase --onto <new-base> <old-base> <branch>`.** Every
  release rewrites the line, so the old base is not an ancestor of the new one and a bare
  `git rebase origin/master` reopens every conflict in the files the two sides disagree about.
- **A verdict comes from the run, not from the watcher.** Use `gh run watch <id> --exit-status` on the
  run you dispatched: a transient TLS or API error can leave a watcher showing `pending`, and a PR
  GitHub marks `DIRTY` dispatches no run at all — so "no run" is not "passed".
- **A number is true only of the tree it was measured on.** Counts, percentages and "the suite is
  green" age faster than they read. Re-measure against the tree you are about to describe, and say
  when a figure is historical.
- **Assert the trigger before asserting the absence.** An absence check passes wherever the mechanism
  never ran, and a fixture that builds the state it then looks for cannot fail.
- **No fixed sleeps, no short wall-clock ceilings.** Suites here run beside an engine suite that takes
  minutes: poll a condition and, on timeout, name what never appeared. A 2 s window or a
  `pumpAndSettle` that passes alone fails under load.
- **Real I/O in a widget test goes through `tester.runAsync`.** `testWidgets` runs in fake async, so a
  `dart:io` call never completes and the symptom is a timeout rather than a failure.

## UI guidelines

- **Use app-defined widgets** from `lib/shared/widgets/` and `lib/shared/dialogs/` instead of raw Flutter/Material widgets wherever an equivalent exists (e.g. `SectionCard`, `CustomBottomSheet`, `IosFormTextField`, `IosCheckbox`, `InteractiveDrawer`).
- **BottomSheet**: both Flutter's built-in bottom sheet and `CustomBottomSheet` are fine on mobile. Never use any bottom sheet on desktop — use a dialog or another interaction pattern instead.
- **Icons**: use `lucide_icons_flutter`, not `Icons.*` from Material.
- **Animations**: use `flutter_animate` / `animations` for motion.
- When building a new page, create separate desktop and mobile layouts unless the page is trivially simple. Wire them together via `ResponsiveHelper`.

### Where a surface opens

- **Desktop never pushes a full page and never shows a sheet.** A desktop surface is a dialog (`show*DesktopDialog`) or an anchored popover (`show*Popover`), both under `lib/desktop/`. Mobile is a sheet or `Navigator.push`. Branch at the call site so one body gets the right host — `lib/features/home/pages/home_page.dart:1848` is the shape: `isDesktop ? showDesktopToolsPopover(…) : showChatToolsSheet(…)`.
- **A shared sheet that does not guard its own platform is a trap.** `lib/features/chat/widgets/chat_tools_sheet.dart:63` opens a bottom sheet unconditionally and relies on every caller to check desktop first; a new caller that forgets ships a sheet on a desktop.
- **Pick the desktop predicate once per decision, and do not add a fifth.** `PlatformUtils.isDesktopTarget` (`lib/utils/platform_utils.dart:15`) answers "is this a desktop build"; `ResponsiveHelper.isDesktop(context)` answers "is this window wide". Four predicates already coexist — reuse one.
- **Dialogs come from the helpers, never inline.** `showAppDialog` (`lib/features/settings/widgets/custom_theme_widgets.dart:32`: 420 wide, radius 14, scrim 25%, 200 ms scale-in), `showAppSnackBar` (`lib/shared/widgets/snackbar.dart:460`, a top overlay — not `ScaffoldMessenger`), `showCustomBottomSheet` (`lib/shared/widgets/custom_bottom_sheet.dart:15`), `DesktopFormDialog` (`lib/desktop/widgets/desktop_form_dialog.dart:13`). A raw `AlertDialog`/`showDialog` is a defect, not a shortcut; `lib/features/group_chat/group_navigation.dart:61` is the one that got in.

### How a row looks

- **A settings list is `SectionCard` + `IosNavRow`/`IosSwitchRow`**, separated by `IosRowDivider`, headed by `IosSectionHeader`, footed by `IosSectionFooter` — `lib/shared/widgets/ios_settings_rows.dart:12`, `:272`, `:291`, `:315`; `lib/shared/widgets/section_card.dart:30`. Raw `ListTile`, `Card`, `Switch` and `Checkbox` are effectively unused in this tree; do not reintroduce them.
- **An explanation lives behind a `TipIcon`, not in always-visible grey prose.** `lib/shared/widgets/tip_icon.dart:21` is a 16 px `Lucide.BadgeInfo` whose tooltip opens on tap (and hovers on desktop), 280 px wide, 8 s. `MemoryTipIcon` (`lib/features/settings/widgets/memory_ui.dart:82`) is a copy that swallows the tap — prefer the original. When text must always be visible, that is `IosSectionFooter`, not a paragraph under every row.
- **An action list is `ActionSheetItem` + `showAdaptiveActionMenu`** (`lib/shared/widgets/action_sheet.dart:17`, `:70`): the same items become a desktop context menu and a mobile sheet. Do not call `showModalBottomSheet` for an action list.
- **A reorderable list uses `ReorderableList` with `buildDefaultDragHandles: false`.** Desktop drags by a visible grip (`ReorderableDragStartListener`), mobile by long-press (`ReorderableDelayedDragStartListener`) — `lib/features/world_book/pages/world_book_page.dart:593`, `:726`; handle chrome `lib/desktop/setting/providers_pane.dart:6085`. A long-press listener without the desktop branch removes dragging on desktop entirely.

### Where a chat feature attaches

- **Composer-level** goes on the input bar's action row (`lib/features/home/widgets/chat_input_bar.dart:3408`). Icons do not grow the row: items are dropped until a `+` fits, and the rest collapse into an anchored ellipsis menu (`:4076`, `:4092`). A second `+` is the wrong answer.
- **Message-level** goes into the single action list in `lib/features/chat/widgets/message_more_sheet.dart:106` — a sheet on mobile, a context menu on desktop. Do not add a parallel menu.
- **Assistant configuration** is a desktop settings pane plus `showAssistantDesktopDialog`, and a full page on mobile (`AssistantSettingsEditPage`). A **per-conversation** override belongs to the conversation, not the assistant, and is committed through `ChatService.updateConversationExtras` (`lib/features/chat/widgets/reasoning_level_sheet.dart:441` is the reference).

### Sync, as the UI must present it

- **Peers exchange rows, never files.** No database file or backup archive is handed to a peer; each side applies rows through its own repositories (`docs/adr/0003-lan-sync-architecture.md:33`, still current — that ADR is superseded in its transport half only). A backup archive is a different axis with its own format number.
- **Merge is deterministic and symmetric** — newer `COALESCE(updated_at, timestamp)` wins, ties fall to the higher device id — so "which side wins" is never a question for the user, and a UI control that asks it is a bug (`:38`).
- **"Both ends upgraded" is literal.** `kSyncProtocolVersion` is 12 and the hello handler refuses any other value, so the copy is "update both devices", never "the newer one wins". A LAN-era pairing does not migrate: its record has no tailcat address, so the repair is pairing again, not retrying.
- **Three grains decide what does not travel**: a device-local family, a device-local column (stripped on the wire read, restored when applied), and a key inside a column that does travel. A new setting is a `BusinessKeyRegistry` row with a `KeyPolicy`; unregistered means never synced and never backed up.
- **tailcat is the only transport, and pairing lives on the device.** Every request crosses the tailcat WireGuard tunnel (`docs/adr/0022-tailcat-sole-sync-transport.md`); there is no LAN listener, no firewall rule, no address enumeration and no second mode, and the UI must not offer one. The tailcat address is a capability: it is shown only in the pairing dialog, never resident in the panel, never logged, and **Reset key** rotates it and unpairs every device. Pairing is the QR/PIN ceremony plus the per-peer secret; no server of ours brokers it. The trust is the tunnel's (the address embeds the server node key) plus the per-peer secret on `/sync/*`; the TLS/pinned-certificate layer is deleted.
- **Presence and path are two measurements.** The online dot means an authenticated `POST /sync/ping` answered — the peer is reachable, a `204` also proves it is still paired, and a `401` is an answer too — or a finished session answered; a probe miss and a `ping_busy` are forgiven. The peer card's path chip is the tunnel's own `discoPing`: `Direct · 12 ms` / `Relay nyc · 48 ms`, refreshed by the presence tick, never persisted. There are no address tiles, no endpoint detail, no add/edit/rename/delete of an address, and re-pairing is the only repair.
- **Report state per peer**, and remember a workspace switch governs only that workspace's files — the record always travels, or the peer reads its absence as a deletion (`lib/features/sync/widgets/sync_panel_body.dart:415`).

## Code style

- Do not preserve backward compatibility. Remove obsolete paths instead of adding compatibility layers, fallbacks, or migrations.
- Choose the simplest implementation that fully meets the current requirements. Avoid speculative abstractions, configuration, and indirection.
- Grow the system in layers. Start from the smallest version that works end to end, and add each new capability on top of a product that already works. Never trade a working product for unfinished complexity.
- Keep components modular and concerns clearly separated.
- Prefer established, well-maintained libraries when they reduce overall complexity or improve reliability. Do not reimplement common functionality without a clear reason.
- Lean on the dependencies already in the project before writing your own implementation or adding packages. Do not assume a library lacks a capability without checking its documentation and types.
- Make architectural decisions for the long term. Do not accept a stopgap that only works for now and is meant to be replaced later.

## Blast radius (blast radius)

A shared rule — a predicate, a TTL, a cap, a sweep, a fold, a default — is changed by *every* call
site it has, not by the one being edited. The LAN sync review of slices 18–21 found the same defect
twice: a fix added a second caller to a rule whose body assumed the first one's state (a sweep keyed
on age-since-hello swept a live session; a "not a verdict" guard existed on one of the two probe
paths). Before editing one:

- **List every caller and say what changes for each.** Unchanged callers are named as unchanged — in
  the commit message or the PR description, not only in your head. A grep for the symbol is the
  minimum; a rule reachable from two flows needs both flows read.
- **A new call site gets the rule's state table, not its happy path.** Enumerate the states the rule
  can be asked about (for a session: never answered a round, dialing, answered, yielded and unbeaten,
  idle, a beat in flight) and write the test per cell — or assert the invariant where the state is
  built, so an unenumerated state fails loudly instead of silently.
- **Give the rule one choke point.** If the same decision is implemented twice, the second
  implementation is the bug: extract it before adding a third caller.
- **A limit that another limit depends on is derived, not restated.** Numbers that must agree
  (a fan-out and the cap that answers it) live in one file, one computed from the other, with a test
  asserting the relationship.
- **Prove the guard.** A new assertion, refusal or default is shown to fail when the violation it
  guards is injected, then reverted byte-exact (see the global protocol: back up *before* injecting).
  Where the shape allows, make the proof permanent: assert that the broken state is itself broken.

## Local dependencies

Several packages live under `dependencies/` and are referenced by path in `pubspec.yaml` (e.g. `markstream`, `mcp_client`, `flutter_tts`, `flutter_math_fork`, `downsize`). The analyzer excludes four trees (`analysis_options.yaml:33`): `dependencies/flutter_math_fork/**`, `dependencies/flutter_tts/**`, `dependencies/flutter_inappwebview_*/**` and `dependencies/liquid_glass_widgets/**`. Nothing inside them is analysed locally or in CI, so a warning there reaches neither you nor the gate.

## Localization gate

`tool/l10n/translate.py check` is the gate CI runs (`pr-check.yml`). Measured 2026-11-29: **59 s** for all four translated locales (5752 messages each, 0 pending) with the profile redirect below — so run it after touching `lib/l10n/`. It fails on a key without an `@key.description`, a stale fingerprint in `tool/l10n/state/`, a key set that differs from English, a stale `zh_Hans` alias, or a broken ICU message.

`app_zh_Hans.arb` must stay a **byte-identical copy** of `app_zh.arb`: `translate.py:377` compares the two, and `:479` writes the alias at the end of a `sync` run. Edit `app_zh.arb` and let the tool refresh the alias (or copy it byte for byte) — hand-editing both diverges silently, and a missing Hans key then falls back to `zh` instead of failing.

`tool/l10n/state/*.json` holds one fingerprint per key per locale, computed over the English *and* Chinese `@key` block. Never hand-merge it: rewording a description invalidates every locale's entry at once, and only the tool recomputes the hash (`sync` rewrites the state file and the alias; it needs an API key for new or changed strings, while `check` and `status` do not).

```bash
flutter pub get --directory tool/l10n     # once per worktree; revert the pubspec.lock rewrite
python tool/l10n/translate.py check
```

The Dart SDK needs a writable profile here, because it writes `%APPDATA%\.dart-tool` on every start and dies with `errno = 5` when it cannot — the tool names that cause when it happens:

```powershell
$env:APPDATA = "$PWD\.tmp\dart"; $env:LOCALAPPDATA = "$PWD\.tmp\dart-local"; python tool/l10n/translate.py check
```

It invokes the SDK's own `bin/cache/dart-sdk/bin/dart` rather than the `bin/dart` wrapper, and bounds every SDK call with a timeout: the wrapper takes `bin/cache/flutter.bat.lock` first and retries that lock forever where `bin/cache` is read-only, so it turns a missing report into a hang.

## Useful commands

```bash
flutter pub get                             # install dependencies
flutter gen-l10n                            # regenerate l10n files
python tool/l10n/translate.py check          # localization gate (see above)
dart run build_runner build                 # regenerate Drift code
```

## Message search index

`message_search_fts` is a derived index tokenized on the SQLite worker by
`kelivo_search_text`. `AppDatabase.open` registers it; a test that searches an
in-memory database must pass `setup: AppDatabase.installSearchFunctions` to
`NativeDatabase.memory`, as `test/support/business_test_harness.dart` does.
