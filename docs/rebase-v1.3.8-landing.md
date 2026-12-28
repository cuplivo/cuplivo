# The v1.3.8 landing

The replay of this fork onto Kelivo upstream `885be3b2e` (`v1.3.8`). The unit table lives in
`docs/rebase-runbook.md` §"The replay units, in order"; this document is the record of what the
replay decided, what it measured, and what it left open.

## Shape

| | |
| --- | --- |
| baseline | `885be3b2e` — Kelivo `v1.3.8`, tagged on upstream `master` |
| old line | `master`, built on Kelivo `v1.3.6`; eighteen units |
| branch | `replay/v1.3.8` |
| commits above the baseline | 19 — sixteen unit commits, three repairs |
| units not replayed | two, both because v1.3.8 already ships the capability (`#1096`, `#1039`) |

Eighteen units on the old line, minus the two drops, is sixteen; `99e0041fe`, `d49463048` and
`c2ae49522` stand alone (the runbook says why).

## The two units that did not come back

### `9e66aed8` — the drawing stack (`#1096`)

Dropped whole. v1.3.8 ships the same feature under the same tool name — `GenerateImageTool`
(`lib/core/services/tools/generate_image_tool.dart`), `ChatImageGenerationService`
(`lib/core/services/media/chat_image_generation_service.dart`), `MediaGenerationRunner`, ten-odd
adapters under `lib/core/services/media/adapters/`, the Creation studio under
`lib/features/media/**`, and the picture rendered at the tool call's own position
(`chat_creation_images.dart`, keyed by `imageCallOrdinal`). The built-in catalog already skips a
local tool named `generate_image`, so carrying the fork's copy would have left two definitions of
one name.

What survived the drop: the subagent row's second line. The unit's `ImageModelSubRow` became
`lib/shared/widgets/tool_summary_row.dart` — the same geometry, no image dependency — because that
row genuinely needs a summary line under a label.

### `f10f73713` — user-managed translation targets (`#1039`)

Not replayed. v1.3.8 ships the capability itself, in the v1.3.7→v1.3.8 window
(`493380ba5 feat(translate): manage visible target languages`): `lib/core/models/translation_language.dart`
(`LanguageOption`, `supportedLanguages`, `standaloneTranslationLanguage`, `formatTranslationPrompt`),
`SettingsProvider.visibleTranslationLanguages` under `translate_visible_language_codes_v1`, and the
settings surface (`lib/features/translate/pages/translation_languages_page.dart`,
`widgets/translation_languages_editor.dart`), reachable from both translate pages.

The baseline's model is the stronger one, which is why the fork's unit is not merged into it:

| the unit | the baseline |
| --- | --- |
| a `Set<String>` of codes under `translate_visible_languages_v1` | an **ordered** `List<String>` under `translate_visible_language_codes_v1`, so the picker's order survives |
| catalog of 16, Turkish dropped, custom languages unsupported | 13 entries **plus** `custom:<id>` entries the editor can add |
| `effectiveTranslateLanguage` hardcodes `en` as the locale fallback | `standaloneTranslationLanguage` honours the actual UI locale |
| naming keyed by code, falling back to the raw code for a custom language | naming keyed by the option, falling back to its `displayName` |

So the fork's translation unit is a regression against this baseline, not an addition.

**The retired key.** `v4.8.0` shipped `translate_visible_languages_v1` with users' trimmed lists.
This tree has no reader for it — its single remaining trace was a sync rule
(`business_settings_router.dart`, `KeyPolicy.synced`) that could only ever receive a value and ignore
it. The decision is **no migration**: the project's rule is that a compatibility layer is not kept
for its own sake, and the cost of dropping it is a one-time widening — a list the user had trimmed
falls back to the full catalog they can trim again in the language editor. The key and its rule are
retired in `39777f110 fix(translate): the visible-set key v4.8.0 wrote is retired`, and the changelog
says so in the user's words. `docs/adr/0014-translate-language-catalog-and-visible-set.md` is
amended in the same commit: it described an implementation this line does not carry.

## What the carry cost

Twelve of the branch's nineteen commits carry ARB their unit commit did not. On the old line those
messages live in `c55182f7c` (the settle-to-the-tip commit), never in the units that read them, so
each replayed unit imports the keys it uses: sync 13, remote sync 43, care 2, PDF 1, group-chat 52,
backup 5, markdown-image 19, subagent 60, harness 35 — 230 keys across seven locales, each with a
`@description`, a `zh_Hans` alias and a `tool/l10n/state/` fingerprint. The recycle unit needed
none: all 58 `recycle*` messages were already in the identity commit's tree.

Two line-ending repairs exist because a commit can be green and still be wrong:

- `d49463048` — `app_zh_Hant.arb` was CRLF while the other six were LF; the content was identical,
  so nothing failed, and every later write would have replayed as a twelve-thousand-line diff.
- `c2ae49522` — `lib/features/chat/utils/export_document.dart` arrived as CRLF from the PDF unit.
  `git diff --ignore-cr-at-eol` against its parent is empty, which is the proof that the repair is
  the only change in it.

## Measurements at the tip

| gate | reading |
| --- | --- |
| `dart analyze --fatal-infos lib test integration_test tool` | No issues found |
| `dart format --output=none --set-exit-if-changed` | 3139 files, 0 changed |
| `python tool/l10n/translate.py check` | 0 pending / 6356 messages in each of `ko`, `ru`, `tr`, `zh_Hant` |
| `flutter test` | **15568 passed, 107 skipped, 0 failed** (25:06) |

The full run reported four `Failed to load model list metadata` lines from tests that still pass —
a `debugPrint` from the provider list, not a failure. No case in the run belongs to the three
machine classes `docs/flaky-tests.md` registers, which is the first clean full run this line has
had: the earlier readings (15434/107/4 at the subagent unit) came from the same tree under load.

## What this landing learned

1. **A baseline release can retire a unit.** Two of eighteen were superseded inside the window
   between the old baseline and the new one — and both times the superseding implementation was
   published under a different name, so the unit only looked missing. The check is not "does the
   fork's symbol exist" (it will not, because the fork names its own things) but "does the baseline
   do what the unit does", read from the baseline's own files.
2. **A unit commit can be unbuildable and still be in the history.** `aefacecb8` shipped literal
   conflict markers inside two Dart files and a `dart analyze: 86` in its message; the next unit
   cleaned it up. A replay that takes the unit verbatim inherits the markers — here they were
   resolved inside the unit, which is why this line never had a red commit.
3. **ARB belongs to the unit that reads it.** A key carried by an earlier commit is invisible in the
   unit's diff, and a cherry-pick of that unit yields a tree that cannot analyse. Nine units needed
   this; the count is in the section above and in each unit's own commit message.
4. **The fork's own tool list is a moving target.** The old line's `AppTool.lanSync` /
   `DesktopTab.lanSync` entries have no home in v1.3.8, whose desktop rail is a closed
   `SidebarEntry` enum with a customizable sidebar. They are **not re-carried**: see "Decided, not
   open" below.

## The sidebar, audited

v1.3.8 replaced the fork's tool rail with a customizable sidebar: an `SidebarEntry` enum, two default
tables (desktop and mobile), a per-user order and visibility, and a decoder that migrates a stored
profile. The replay added exactly one entry to it — `SidebarEntry.markdownImage` — and the price of
one entry is measurable: seven files, twenty-four lines, three of them the two default tables and one
the enum. The decoder needed no edit, because insertion is generic.

**No unit is owed.** Every entry the fork's old `app_tools.dart` exposed is either in the model
(`translate`, `storage`, `markdownImage`) or reachable elsewhere (sync through Settings → Convenient
Sync, which the fork's own sync unit added; the recycle bin from the storage page; the tools in the
composer's popover). The two tables differ on purpose: the desktop rail carries all six entries, the
phone drawer four.

What the audit did find was a **test gap**, now closed. Nothing exercised the decoder's insertion
path — both fixtures happened to contain every default key, so an old profile gaining a new entry
was never decoded. The new cases pin: an old profile gaining the entry in place (desktop, before
`storage`) and at the end of its shorter list (mobile); a payload naming an entry the platform's
table no longer carries being dropped, which is how a retired entry leaves a profile; a corrupt
payload becoming the whole default list; and both tables' exact order — which is the *rail's* order,
not the enum's declaration order. The injection that proves them is recorded in the commit: emptying
`defaultOrder` turns four of the nine cases red, and the file was restored byte-exact.

Two checks for the next re-base: a new entry must not come back through `app_tools.dart` (the file is
gone; the rail is the enum), and `defaultMobileSidebarEntries` must keep omitting `search` and
`storage` deliberately — the phone's entry handler has no route for `storage` (`side_drawer.dart`'s
`case SidebarEntry.storage: break;`), so putting it on the mobile list would swallow the tap in
silence.

## The schema, checked

The fork owns no DDL. `@DriftDatabase(tables:)` lists the same 35 classes at HEAD as at `885be3b2e`,
and the fork's features are **rows inside upstream tables** — the recycle bin in `tombstone_rows`, a
group chat as `extension_entity_rows` with an `extensionKind`, templates and recipes in the same
table, sync and memory bookkeeping in `conversation_rows.extras_json` and
`message_prompt_rows.carries_memory_snapshot`. That is why the schema number is upstream's to move
and the fork's to inherit, and why there is nothing here for a `from8To9` to do.

What the DDL audit found, measured rather than assumed:

- `v5.0.0` and `v5.0.1` ship the **same** shape — 30 tables, 176 columns, 17 indexes, zero
  differences — both at `user_version = 5`, so the two released databases are one shape.
- This tree adds exactly **five tables, ten indexes and 75 columns**, every one of them upstream's
  (`generation_topic_rows`, `generation_batch_rows`, `generation_item_rows`, `usage_event_rows`,
  `usage_day_rows`). Nothing was dropped, retyped, renarrowed or reindexed.
- No replay commit introduces them: `git log -S UsageDayRows 885be3b2e..HEAD` is empty, and the only
  replay commit touching `app_database.dart` in that range contributes a comment block. The v8 export
  in `drift_schemas/` is entity-equal to the baseline's after the package rename alone
  (`git diff --stat 885be3b2e HEAD -- drift_schemas` is 4 lines per file, all `package:Kelivo/`).
- The upgrade path is upstream's three steps (`from5To6`, `from6To7`, `from7To8`), and each creates or
  recreates only objects whose shapes are identical to `createAll`'s. A v5 file is not admitted on an
  ordinary open (`acceptsLiveSchema`); it goes through `DatabaseInstallationGate` →
  `migrateInstalledDatabase`, which copies a `.premigrate-v5` file, takes `BEGIN EXCLUSIVE`, runs DDL
  and `user_version` in one transaction and restores the copy on failure.
- Resident coverage of the residual axes (index SQL, CHECK/FK, triggers) existed only from v1 and on a
  fresh database, so the check is now a test:
  `test/core/database/schema_migrations_test.dart`, "a schema-5 file upgrades to the shape a fresh
  database gets". It seeds a real `drift_schemas` v5 file and runs `migrateAndValidate` against
  `createAll`.

The rule this leaves behind is in `AGENTS.md` § "Upstream policy": the schema version, the migration
and `drift_schemas/` are Kelivo's; a fork feature that seems to need a column either fits in an
existing table or waits for upstream to widen the schema.

## Decided, not open

| item | decision |
| --- | --- |
| the tool-shortcut surface (`AppTool.lanSync`, the rail entries, the settings-search destination) | not carried. v1.3.8's sidebar is the shortcut surface now and it is the user's to arrange; the fork's entries have no counterpart in it, and each is still reachable elsewhere (sync through Settings → Convenient Sync, the recycle bin through its page, the tools through the composer). Re-expressing them would add rows to a model the user already curates |
| `translate_visible_languages_v1` + ADR-0014 | retired in `39777f110`; no migration, and the ADR keeps its reasoning with a re-base note at the top |
| `CHANGELOG` #1096 wording | the next release's `Changed` section describes what the app does now (`generate_image`, the picture where the call sits); the released sections stay as history |

## Open

| item | state |
| --- | --- |
| the machine-only test classes (`HTTP_PROXY`, Windows file handles, host font metrics) | unchanged by this replay; `docs/flaky-tests.md` is the registry, and each entry keeps its control run |
