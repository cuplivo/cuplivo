# Next re-base: the v1.3.8 plan

Companion to [rebase-runbook.md](rebase-runbook.md). This is the *forecast and compression* pass — it
measures and decides, it does not replay. Everything below was read from the repository on
2026-11-30; the numbers are reproducible from the commands in the runbook.

> **Resuming after a context reset?** Read §4 first: it is the decided unit table and the decisions
> that produced it. §3 is the measurement it was derived from.

## 1. Where the line stands

| | |
| --- | --- |
| merge base | `e0832d2b4` = upstream tag **v1.3.7**, still a plain ancestor of both sides — upstream did not rewrite |
| fork | `6e5f32045`, **27 commits** above the baseline, `pubspec.yaml` says `5.0.1+13` |
| upstream target | `885be3b2e` = tag **v1.3.8**, **117 commits** above the baseline |
| upstream beyond the tag | `f621167ce`; the base is the tag, because the policy is the latest stable release, not the tip of `master` |
| upstream delta | 763 files, +184 460 / −38 355 (258 added, 12 deleted, 493 modified) |
| fork delta | 2 544 files, +279 150 / −73 572 (the identity unit's rename dominates) |
| schema | `currentSchemaVersion` **5 → 8**, `publishedSchemaVersions` `{1,2,3,5}` → `{1,2,3,5,6,7,8}` |

## 2. What the new baseline brings, and what it supersedes

- **The media/creation stack.** `lib/core/services/media/**` (41 files: the adapters, the runner, the
  polling, the catalogues) plus `chat_image_generation_service.dart`, `generate_image_tool.dart` and
  `ImagePart.generationItemId`. This is the fork's **image-job** feature, done natively and with a
  persisted generation row — see §4 for what happens to ours.
- **Custom translation languages.** `lib/core/models/translation_language.dart`,
  `translation_languages_page.dart`, `translation_languages_editor.dart`: a user-managed target set
  with flags. This is the fork's ADR-0014 unit (#1039), in a different shape.
- **Usage ledger and statistics**, indexed conversation search, the sidebar rail and layout, in-app
  update and install, local database copies — none of them fork features, all of them new files the
  identity sweep has to cover.
- **~24 new preference-writer sites** (15 `setString`, 9 `setBool` call sites added between the two
  tags). Each one needs a `BusinessKeyRegistry` row, or it is silently never synced and never backed
  up — the baseline-repair unit owns that, and the debug writer scan is the proof.
- **The Kelivo vocabulary pin breaks.** `test/core/database/kelivo_vocabulary_test.dart` asserts
  `currentSchemaVersion <= pinned.schemaVersion` with the pin at `1.3.2` / schema 5, so adopting
  schema 8 fails it until a `v1_3_8` entry exists (release `1.3.8`, schema 8) and `BackupTarget.kelivo`
  is re-pinned. Every new entity kind still needs its disposition; the pin test throws otherwise.
- **No fork-side schema work.** `lib/core/database/app_database.dart` carries no fork table — the
  fork's features go through the business/extension layer — so the schema move is regeneration plus
  the two gates above, not a migration of our own.

## 3. The collision surface (measured)

- 355 of the fork's 2 622 changed paths are also changed by upstream.
- Per unit, simulating each patch onto `885be3b2e` on its own (`merge-tree --merge-base=<parent>`):
  the numbers below. They are per-unit and independent; a sequential replay differs, because each
  unit lands on the previous resolution.
- Upstream deletes 12 files, and our series still touches **7** of them:
  `lib/core/services/api/providers/openai_images.dart`, `lib/features/chat/widgets/image_recall_control.dart`,
  `lib/features/stats/widgets/{stats_rank_section,stats_usage_chart}.dart`,
  `test/core/database/chat_database_repository_stats_test.dart`,
  `test/features/search/services/global_session_search_service_test.dart`,
  `test/openai_images_{api,custom_request}_test.dart` — the first two are the image-job conflict in
  file form. `assets/icons/bangladesh-flag.svg` is the translate unit's in file form.

## 4. The decided plan: 27 → 18 units

One unit per line. `#` is the replay order. The last column is the simulated conflict count from §3.

| # | Unit | Source commits | Conf |
| --- | --- | --- | --- |
| 1 | `feat!: Cuplivo identity on the Kelivo 1.3.8 baseline` + the content carry | `77089c3f7` + 8 tail commits | 56 |
| 2 | `fix(tests): baseline repair — Windows suite, CI, l10n, registry rows` | `36041b066` | 22 |
| 3 | `feat(recycle): a recycle bin for deletions, losing merges and workspace files` | `9b67aca3d` | 1 |
| 4 | `feat(sync): LAN sync, the dual stack, candidate probing, and one policy table` | `95f1121ce` | 1 |
| 5 | `feat(recycle): a conversation's documents are captured with it` | `f8d7b5cf9` | 0 |
| 6 | `feat(sync): the tailcat tunnel's infrastructure` | `aaef8a7ea` | 1 |
| 7 | `feat(sync): remote sync over the tailcat tunnel, the feature half` | `89973f7d8` | 0 |
| 8 | `feat(care): 「Ta的来信」, the roleplay tab, and a letter that survives the freezer` | `33079b3ab` | 3 |
| 9 | `feat(chat): one link for a conversation and a message` | `ca54ed3d3` | 2 |
| 10 | `feat(export): a PDF laid out from markstream's tree` | `98102c43a` | 2 |
| 11 | `feat(translate): the visible target set is the user's, Bengali included` | `7f9d7142c` | 5 |
| 12 | `feat(suggestions): a chat-suggestions switch per assistant` | `76f6d16ac` | 0 |
| 13 | `feat(group-chat): topics, the director, the roster, and one owner order` | `b2fe1b7d5` | 13 |
| 14 | `feat(backup): a backup written for a named reader — the data path` | `9b5c31ca6` | 0 |
| 15 | `feat(markdown-image): one clean picture, one tab's input` + `#1128` | `3d764fdfa` + `5ebfef2c6` | 2 + 9 |
| 16 | `feat(image-job): the picture on the line the model wrote` | `9e45cdb3b` | 7 |
| 17 | `feat(subagent): 把一件事交给子会话，做完再回报` | `ce9356288` | 14 |
| 18 | `feat(assistant): 将远程 DeepSeek Harness 作为 Cuplivo 的助手` | `27cb30635` | 18 |

The 8 commits the carry absorbs: `c4accaeff` (runbook, ADRs, design records), `b199dcdc2` (the 5.0.1
release), `611263e0f` (changelog), `85ab46a71`, `fae1343b9`, `a2690cfd5` (READMEs), `28ca525f1`
(`release.yml`), `6e5f32045` (AGENTS). They are absorbed by **content**, not replayed: unit 1 takes the
old tip's files for those paths.

### Decisions this table records

- **recycle and sync stay five commits.** They are the fork's main features, and a future upstream
  release replacing either is a decision worth taking with the feature still separable, so the
  4.4-style fold into two units is deliberately not done here. The cost is three extra replay stops
  and, per §3, three conflicts.
- **`#1128` folds into markdown-image.** It moves five commits up; it shares one path with
  `27cb30635` (`chat_message_widget.dart`) and none with the other three it crosses. If that one path
  conflicts, the fold is undone into its own unit rather than resolved blind.
- **image-job is kept by the squash and dropped by the replay.** Its replacement only exists on the
  new baseline, and three of the later units reference it: `ce9356288` adds one import each in
  `tools_popover.dart`, `chat_tools_sheet.dart`, `tool_handler_service.dart`; `27cb30635` adds five
  imports and about thirty lines of `ImageJob*` UI in `chat_message_widget.dart`, one import in
  `chat_actions.dart` and a provider registration in `main.dart`. Dropping the commit before the
  replacement is reachable would leave a tree that cannot analyze, and would cost the lossless proof
  below. So the replay skips unit 16, and units 17–18 re-point those edges at
  `generate_image_tool` / `ChatImageGenerationService` / `ImagePart.generationItemId`.
- **translate is kept by the squash and dropped after the replay.** Upstream's custom-language work
  is the same feature in a different shape; the unit is replayed once so the decision is made on code
  that runs, then withdrawn with its l10n keys.
- **The mechanical reformat is not part of the squash.** It is re-derived at the replay tip
  (runbook rule 10) and is what keeps the `~1` cut correct.

## 5. The carry, measured

- The 8 tail commits touch **172 paths**; **171** of them are touched by no other unit, so unit 1
  takes the old tip's content for exactly those.
- The one split path is `pubspec.yaml`: the carry takes the `version:` line only, and the dependency
  changes stay with units 6–7 (tailcat), or the later patch becomes a no-op.
- Not carried: `.github/workflows/pr-check.yml`, `e2e-android*.yml` and
  `.github/pull_request_template.md`, which belong to unit 2.

## 6. Gates

Per unit, in this order, and `git add` comes last:

1. resolve the conflict by reading both sides (runbook rules 1–9), never by taking a side wholesale;
2. `flutter pub get --enforce-lockfile` where the lock moved;
3. `dart analyze --fatal-infos lib test integration_test tool`;
4. `flutter test` on the affected paths — as few red as the baseline allows, and every red either
   fixed or registered only after a control run at upstream's tip.

The re-base is done when the second gate is green: the whole suite in both packages, plus the PR
check list — `gen-l10n` + `git diff --exit-code -- lib/l10n`, `translate.py check`,
`unittest tool/l10n`, `identity/verify.py --forward`, `unittest tool/identity`,
`test_build_report.py`, and `dart format --output=none --set-exit-if-changed` with the pinned SDK.

## 7. Left open on purpose

- What image-job's and translate's intent become on the new media and language stacks — a separate
  decision, taken with the replay's tree in front of us.
- Whether the fork's 4-file `dependencies/markstream` delta survives upstream's 16-file change to the
  same package. The policy says upstream wins and we do not patch; the delta audit is re-measured at
  the replay tip.
- The version bump and the tag: a re-base is not a release (`pubspec.yaml` keeps `5.0.1+13` in the
  carry until a release commit says otherwise).
