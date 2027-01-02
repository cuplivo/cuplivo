# AFENTS.md

## Project overview

Cuplivo is a cross-platform LLM chat client built with Flutter, targeting iOS, Android, macOS, Windows, and Linux. Package name is `Cuplivo` — imports use `package:Cuplivo/...`. It is a community fork of Kelivo, re-baselined on Kelivo upstream `master` at `3ef8fec56` (`v1.3.11`). Upstream tags its releases on that line — `v1.3.2` is `b1702b3a9`, `v1.3.3` `12af1d1a6`, `v1.3.4` `4a7da9b6f`, `v1.3.5` `a03255cb8`, `v1.3.6` `c2b48958d`, `v1.3.7` `e0832d2b4`, `v1.3.8` `885be3b2e`, `v1.3.9` `c6ebb3942`, `v1.3.10` `04979dbdf`, `v1.3.11` `3ef8fec56` — so a tag marks a released point on `master` rather than a separate older branch, and the fork follows `master`. From 4.0 on, every version re-bases on that upstream line and re-does Cuplivo's own features as cherry-picks on it.

## Architecture

- **Feature-based structure**: `lib/features/<feature>/` with `pages/`, `widgets/`, `models/`, `utils/` subdirectories.
- **Desktop / mobile split**: most UI pages have separate desktop and mobile layouts (e.g. `home_desktop_layout.dart` / `home_mobile_layout.dart`). Desktop-only code lives in `lib/desktop/`. Use `ResponsiveHelper` from `lib/shared/responsive/` to branch by screen type.
- **State management**: Provider (`lib/core/providers/`).
- **Database**: Drift (`lib/core/database/`). Schema versions tracked in `drift_schemas/`.
- **Localization**: ARB-based (`lib/l10n/`), English template (`app_en.arb`). Run `flutter gen-l10n` after editing ARB files and commit the generated output exactly as it is written — the generator formats its own files, so never hand-edit or reformat them. CI regenerates and compares (`pr-check.yml`), and a generated file that was reformatted outside the package (e.g. a copy under the system temp directory, where the package's language version does not apply) fails that comparison.
- **Plugins**: a plugin is a folder of data, not Dart — `<appData>/plugins/<id>/` (`plugin.json` plus JavaScript, optionally `ui/index.html`) runs in the repository's own `flutter_inappwebview`. The feature lives in `lib/features/plugins/` (list, detail, pages, creator) and the host in `lib/core/services/plugins/` (manifest, capability gate, runtime pool, directory sync). `CONTEXT.md` → Plugins is the vocabulary; the rules below are the ones that bite.

## Data, versions and generated files

Four version numbers describe four different promises, and each one is enforced somewhere:

| what | today | where | what a bump costs |
| --- | --- | --- | --- |
| Database schema | `currentSchemaVersion` 9, `publishedSchemaVersions` `{1,2,3,5,6,7,8,9}` | `lib/core/database/app_database.dart` | nothing on this line: the number is **upstream's** and the fork owns no DDL — see "Upstream policy". The fork rides the next Kelivo bump |
| Backup archive | `current` 4, `minimumReadable` 4; a Kelivo-targeted export is written as 3 | `lib/core/services/backup/backup_archive_format.dart` | a reader and a writer that disagree reject this build's own archive |
| Sync protocol | `kSyncProtocolVersion` 18 | `lib/core/services/sync/sync_models.dart` | the hello handler refuses any other value (`sync_engine.dart:2359`), so both ends move or nothing syncs — and a pair from the LAN era has to pair again, because its record has no tailcat address |
| Kelivo vocabulary | schema 9, archive format 3 (`v1_3_11`) | `lib/core/models/backup_target.dart` | a release that cannot read a Kelivo archive is a shipped regression |

**A backup written for a Kelivo reader is format 3, not `current` (4).** Keeping 3 restorable is what
lets an archive this build writes for a Kelivo user be read back by the build that produced it;
raising `current` without that set turns the build against its own output.

**An unregistered preference key silently does nothing.** `BusinessKeyRegistry.rules`
(`lib/core/database/business_settings_router.dart`) is the whole authority: a key outside it is never
synced and never backed up, and only the debug writer scan
(`test/core/database/business_key_registry_sync_test.dart`) turns that into a failure. A new
`setBool`/`setString` call therefore needs a row, and the row's policy decides whether the value
travels, stays per-device, or is rebuilt on a new device. Lists that look like a second authority —
`BackupPortability.devicePreferenceKeys` — are *derived* from that table; adding a literal to one is
the bug. The converse bites too: a row with no writer is a key that can only arrive from another
device and be ignored, which is why the retired `translate_visible_languages_v1` row was removed.

**A new entity kind must state its Kelivo disposition.** The pin test throws unless the kind appears
in a vocabulary or among the unreadable-kind dispositions; that is what stops an archive
contradicting its own manifest.

**The schema has one owner, and it is not this fork.** `drift_schemas/`, `currentSchemaVersion` and
the `stepByStep` migration are Kelivo's; the fork adds no table, column or index — its features are
rows inside upstream tables — so a fork-only `from9To10` would claim a version upstream never
published. The pre-release check is DDL equality against the released tree plus the upgrade the
released version's users actually run, seeded from `drift_schemas` in
`test/core/database/schema_migrations_test.dart`. If upstream bumps, their five-step procedure
(append-only columns, a frozen `drift_schema_vN.json`, a step callback, `_validateRawSchema`) applies
to *their* tree, which this line re-derives rather than edits. `stepByStep` never creates new
indexes: a step that adds a `@TableIndex` must call `m.create(schema.idx…)` itself.

**`build_runner` prunes two committed `part` files.** `dart run build_runner build` deletes
`lib/core/models/chat_message.g.dart` and `conversation.g.dart` — the current builder no longer emits
them, and `conversation.dart` says in its own comment that the part file is *intentionally stale*.
Restore both from git after any run, and regenerate **before** the reformat, never after.


## Pre-commit checklist

Format changed Dart files with `dart format`, including files under `lib/`,
`test/`, `integration_test/`, `dependencies/markstream/lib/`, and
`dependencies/markstream/test/`. For code changes, run static analysis before
committing:

```bash
dart analyze --fatal-infos lib test integration_test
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

It formats with the Dart SDK bundled in the Flutter version `pr-check.yml` pins
(`FLUTTER_VERSION`, currently 3.47.6 -> Dart 3.13.0), and `release.yml` now pins the same one, so the
release build and the PR check run one SDK and the formatting gate agrees with the shipped binary.
That alignment was a release of its own: the committed lock resolves `meta 1.19.0` through the
native-asset `hooks`/`code_assets` the tunnel dependency needs, and the older 3.44.9 pin could not
solve it at all — its `flutter_test` pins `meta 1.18.0`, so `flutter pub get` failed before the first
compile. A newer local SDK lays the same code out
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
the lock pins `sqlite3 3.5.2`, so a bump is now a commit that changes the lock, never a silent
resolution. The feature units add packages upstream does not have (`pdf`,
`device_info_plus`); from the commit that adds the first of them the fork cannot inherit upstream's
lock verbatim, so seed ours from the baseline's and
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
- **A tag is released when it has something to lose.** A tag created minutes earlier with no assets
  and no announcement — a pre-release whose first build failed, say — may be re-pointed at a fixed
  tip once, with the commit message saying so and why. The moment an asset exists or a user can
  download it, the tag is frozen and the fix takes the next version number.
- **Changelog**: `CHANGELOG.md` (English) and `CHANGELOG_CN.md` (Chinese) carry the same entries,
  newest first, with keep-a-changelog headings (`Added` / `Changed` / `Removed` / `Fixed`). Update
  both in the version-bump commit.
- **Build**: `.github/workflows/release.yml` is the only build workflow (Flutter 3.47.6, the same SDK
  `pr-check.yml` pins;
  `workflow_dispatch` with `publish_release` + `release_tag`; artifacts `Cuplivo_<platform>_*`). It
  is the workflow that uploads to a GitHub Release — do not re-add per-Flutter-version copies.
- **Release body**: the Chinese block first, then the English one, taken from the two changelogs.

## Upstream policy

Cuplivo follows upstream: a new version re-bases the code base on the newest Kelivo line — upstream
`master`, which is also where upstream now tags its releases (`v1.3.2` … `v1.3.10` in the
window this baseline lands in), so a tag is a point on the line the fork follows rather than a
separate, older branch — and re-does Cuplivo's own features on that baseline instead of porting the
fork forward.
Never let the fork diverge permanently — the 3.x line ended because hand-syncing every upstream change
became unmaintainable. See `docs/adr/0004-follow-upstream-rebase.md`.

At v1.3.10 upstream's concurrent assistant delegation supersedes the fork's subagent unit; the
retired fork fields, tools and result parts must not return, `Delegation.name` is the only
`delegate` tool, and the fork-only interactive follow-ups and old-data migration are deferred in
`docs/rebase-v1.3.10-landing.md`.

**The schema version is upstream's, and the fork does not move it.** `currentSchemaVersion`, the
`stepByStep` migration, `publishedSchemaVersions` and `drift_schemas/` are Kelivo's. Cuplivo adds no
table, column or index of its own: its features are *rows* in upstream tables (`tombstone_rows` for
the recycle bin, `extension_entity_rows` with an `extensionKind` for group chats, templates and
recipes, `conversation_rows.extras_json` and `message_prompt_rows.carries_memory_snapshot` for sync
and memory bookkeeping). So there is nothing for the fork to migrate, and a `from9To10` of our own
would claim a version upstream never published while the fork's own data rode on it untouched.
A fork feature that seems to need a column either fits in an existing table (rows or `extras_json`)
or waits for upstream to widen the schema. The check before a release is mechanical and
DDL-only: our `drift_schemas/*` must be entity-equal to the baseline's, `app_database.dart` must not
differ from the baseline's tables, and every released version's file must upgrade to exactly the
shape a fresh database creates — the last of those is now a test
(`test/core/database/schema_migrations_test.dart`, "a schema-5 file upgrades to the shape a fresh
database gets"), and `docs/rebase-v1.3.10-landing.md` records the current run; the v1.3.8 record
remains historical.

A re-base never carries patches to a package we consume. `dependencies/markstream` is upstream's
code, vendored by path; a defect found there is filed on upstream and waited for, not patched
locally — a local patch is the first thing the next re-base silently drops, and it makes the
package's own gate meaningless. The 4.4 re-base deferred the hand-cursor fix (#1014) this way
(Chevey339/kelivo#1269) and recorded the gap in `docs/markstream-delta-audit.md`. That issue was
closed `NOT_PLANNED` upstream on 2026-10-20 and both defects are still in the vendored package at
`199647a5d`, so the gap is now permanent rather than pending: re-check it per re-base, keep it
documented, and do not patch it locally.

## History normalization (rewrite pass)

Between a release and the next re-base the line collects fix-ups, and a pass folds them into replay
units so the next re-base replays a unit series instead of a long tail of fix-ups. The v1.3.10 pass
applied it: the 47-commit 6.1.0 line above v1.3.8 became 16 candidate commits and was replayed as 15
units plus the landing record. The unit table and the procedure live in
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
  Prove it before pushing: `git grep -c Kelivo master -- lib/l10n/` prints nothing, and the generated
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
- **An upstream raw SQL write to a column the fork bookkeeps must move the fork's clock too.**
  Kelivo v1.3.11's `setConversationArchive` writes `conversation_rows.extras_json` with
  `json_set`/`json_remove` and bumps no `sync.clock`; archive state then never travels and a peer's
  row silently overwrites it. On every replay, grep upstream's new raw SQL for the fork's bookkeeping
  columns (`extras_json`, `sync.clock`), apply the clock write in the same transaction, and pin a
  sync round trip for the behavior.
- **A rename is a pair, and the second half is where it breaks.** Renaming one side of a
  producer/consumer pair leaves a build that compiles and then cannot find its input: the Inno `AppId`
  has no brand token for a sweep to catch, the AppImage hook had its test renamed but not the script
  that writes it, and the iOS Live-Activity reference was renamed while the file and the Swift type it
  names stayed. List the pairs before editing (writer/reader, reference/file, enum value/default
  tables, identifier/GUID) and pin each with a test that reads both sides.
- **A verdict comes from the run, not from the watcher.** Use `gh run watch <id> --exit-status` on the
  run you dispatched: a transient TLS or API error can leave a watcher showing `pending`, and a PR
  GitHub marks `DIRTY` dispatches no run at all — so "no run" is not "passed".
- **A number is true only of the tree it was measured on.** Counts, percentages and "the suite is
  green" age faster than they read. Re-measure against the tree you are about to describe, and say
  when a figure is historical.
- **Assert the trigger before asserting the absence.** An absence check passes wherever the mechanism
  never ran, and a fixture that builds the state it then looks for cannot fail.
- **"It was dropped" is a claim about a line, not about a file.** Something can be absent from this
  tree because it never travelled here: `## Working rules` lived on a sibling line whose commits are
  not ancestors of `master`, while `git grep` on the old tip had always been empty. Run
  `git merge-base --is-ancestor <that commit> <this line>` before concluding a re-base dropped
  something, and report the line it does belong to instead of restoring it blind.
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

### Sync, as the UI must present it

- **Peers exchange rows, never files.** No database file or backup archive is handed to a peer; each side applies rows through its own repositories (`docs/adr/0003-lan-sync-architecture.md:33`, still current — that ADR is superseded in its transport half only). A backup archive is a different axis with its own format number.
- **Merge is deterministic and symmetric** — newer `COALESCE(updated_at, timestamp)` wins, ties fall to the higher device id — so "which side wins" is never a question for the user, and a UI control that asks it is a bug (`:38`).
- **"Both ends upgraded" is literal.** `kSyncProtocolVersion` is 18 and the hello handler refuses any other value, so the copy is "update both devices", never "the newer one wins". A LAN-era pairing does not migrate: its record has no tailcat address, so the repair is pairing again, not retrying. 14 is master's session-output root (`sessionFiles`, `/sync/file` with `kind`); 15 carried plugin folders as a `plugin-dir` blob beside it; 16 moves them onto the file plane as a third root kind (`pluginFiles` in the batch and the checkpoint, no blob kind, a plugin row that no longer composes a digest with its folder), so a 15 peer is refused rather than half-spoken to; 17 carries routed models and key groups in the synced provider row family (`balanceMode`, `keyGroups`, `apiProtocol`, `keyGroupId`, pricing `schedule`), so a 16 peer is refused too; 18 carries hello, push and fetch over a sequenced WebSocket (both ends must support 18).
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

Several packages live under `dependencies/` and are referenced by path in `pubspec.yaml` (e.g. `markstream`, `mcp_client`, `flutter_tts`, `flutter_math_fork`, `downsize`). The analyzer excludes `dependencies/flutter_math_fork/**` and `dependencies/flutter_tts/**`.

## Localization gate

`tool/l10n/translate.py check` is the gate CI runs (`pr-check.yml`), and it works locally in a couple of minutes for all four locales. Run it after touching `lib/l10n/`; it fails on a key without an `@key.description`, a stale fingerprint in `tool/l10n/state/`, a key set that differs from English, a stale `zh_Hans` alias, or a broken ICU message.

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

## Message favorites

A starred reply is an `extension_entity_rows` row of kind `messageFavorite`
whose `id` is the message, so nothing cascades. `deleteConversation`,
`_deleteMessages` and `clearAllData` remove it with the message; a new path
that deletes `message_rows` must do the same. On sync it is a hosted
business-face row (`MessageFavoriteSyncStore`), not a conversation document and
not a `BusinessEntityKind`: an absent peer row is an `iDelete`, and the bin
never receives one. `MessageFavoritesProvider` sweeps what is left at startup,
and the list query joins `message_rows` so an orphan is never shown.

## Plugins

Installing or updating a plugin never rebuilds the app, so **no plugin id may be
hard-coded in `lib/`** — the samples are assets, and everything a plugin ships is
data under `<appData>/plugins/<id>/`.

- **A bundled sample is listed twice.** `assets/plugins/builtin/<id>/` must
  appear in `pubspec.yaml` (Flutter lists a directory, it does not recurse) and
  in `builtin/index.json`; `plugin_builtin_samples_test` fails when the pair
  disagrees, so a new sample is one directory plus two entries, never one.
- **Host calls have one choke point.** The 17 names in `PluginCapabilities` are
  granted once at install and checked in `PluginCapabilityGate.operations`; a
  new bridge call is a row there, never a branch in a caller, and the page's CSP
  mirrors the grant (no `http` means `connect-src 'none'`).
- **A plugin names a purpose, not a model.** It asks by `llm.roles` and the host
  resolves the role; `<appData>/plugin-models.json` is deliberately outside
  `BusinessKeyRegistry` and outside `<plugin>/data/` — device-local, never
  synced, never archived. Do not "fix" it into a preference key.
- **Tool ids are `plg__<id>__<tool>`** (`pluginFunctionName`). Assistant settings
  enables them per assistant, `plugin_tool_approval_v1` records approval per
  tool, and every path that writes an assistant payload for a Kelivo target
  strips them by `pluginToolPrefix` — a surviving id would name a row the
  archive deliberately did not ship.
- **Two carriers, two answers.** The folder (code and `data/`) rides sync as a
  file root kind of its own — `SyncFileRootKind.pluginFolder`, root id = the
  plugin id, `<appData>/plugins/<id>/` under protocol 16 — unless the plugin is
  held local-only, in which case it has no root at all; a backup archive carries
  neither, and a Kelivo-target archive also drops the plugin row and folder,
  recorded as `plugins_v1` in `unreadableKindDispositions`. A plugin's `data/`
  path that declares a `union` `PluginMergeRule` is merged on landing, not
  replaced; a *new* merged document is stamped `max(local, peer) + 1` (a value
  neither input had, so only a device that has really merged holds it), a copy of
  the peer's own union keeps the peer's stamp, and a pair that already holds the
  same bytes settles on `max(local, peer)`. A
  *conflict* on such a path is exchanged both ways
  (`WorkspaceFileAction.mergeBoth`), so both devices end holding the union in one
  session instead of one side's records being dropped by the device-id tie.
- **An update may delete only the package's own copy.** `<plugin>/.install.json`
  answers "did the user edit this?"; a folder import, a hand-copied folder or a
  record from before the field existed is staged into the recycle bin as one
  `pluginFolder` entry instead — the entry carries the plugin's id, name and
  version, while `data/`, `.superseded/` and `.install.json` stay in place, and
  the bin's own retention (90 days / 256 MB / 1000 entries,
  `recycle_store.dart`) is the only cap. A bin that refuses cancels the update
  rather than deleting the copy; a restore asks for the capability card first.
- **One list body, several mounts.** `PluginListView` is what both the mobile
  settings page and the desktop settings pane mount. A plugin's own page is
  painted in a panel on desktop (the side panel's tab, or the settings pane) and
  pushed as a route on a phone; a panel never reloads a document it already
  holds.
- **A page's recovery is foreground-scoped; explicit refresh is an owner
  operation.** A WebView renderer drop while the app is backgrounded or the page
  is hidden is a pending remount, not a failure, and must not consume the
  recovery budget; pause the engine in background and rebuild only while the
  page is visible and the app resumed. A terminal failure may rebuild once per
  foreground entry — never loop or auto-retry a duplicate claim. Do not implement
  refresh with `PluginWebClient.stopInstance` or `PluginPageEngines.unmount`:
  those tear down a live runtime and announce a drop to every host for the key.
  Unmount the old `PluginPageView` first, then use `PluginPages.reload`
  (cancelWaits → unmount → stop, pins retained).
- **Plugin registry tests must open the mount seam on Linux CI.** CI's Linux
  host has no embedded WebView, so a test that drives the real
  `PluginPageEngines.viewFor` path must set `mountable = true`; a Windows-local
  pass can hide a test that never created a platform view. When replacing a
  starting engine, wait for the fake headless run to begin (`platform.runs > 0`)
  before unmounting: `viewFor` can return before that.
- **Bundled JavaScript is tested outside `flutter test`.** `pr-check.yml` runs
  `node tool/plugins/othello_rules_test.mjs` and
  `node tool/plugins/othello_page_test.mjs` against the shipped sample; run them
  after touching `assets/plugins/builtin/cpl-othello/`.
- **Android, iOS, macOS and Windows only.** A plugin page needs an embedded
  browser; a Linux build says so instead of offering the list.

## App control

When changing a setting exposed by the `kelivo` tool, update its option,
validation and help in `lib/core/services/app_control/`. Keep credential
values write-only. Update the corresponding page in
`assets/app_control/manual/` and its example tests when rendering changes.
