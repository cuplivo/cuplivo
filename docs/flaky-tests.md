# Flaky tests

Tests that can pass or fail with no code change, gathered from CI history and a local
run. Measured at `b607c7f00`. Written before any fix landed, so every section is the
evidence as found; what has since been fixed is tracked under **Status** below, and no
claim here was softened to match a fix.

The point of the list is triage: a red PR check currently costs roughly as much time as a
real regression, because the same handful of tests fail, pass, and fail again on
unchanged code. Everything below is either **reproduced** (with the command), **read in
source**, or marked as **not reproduced**.

## Status

**Fixed** — each with the root cause the section below names:

| what | fix |
|---|---|
| §2 — the `'401'` substring probe in `lib/core/providers/mcp_provider.dart` | a URL is stripped from the text and `401` is matched with digit guards, extracted as `mcpErrorTextLooksUnauthorized` and pinned by `test/core/providers/mcp_auth_text_test.dart` |
| §3 — `chat_input_bar_attachment_cleanup_test.dart` › 源文件删除失败会记录日志且保留源文件 | the test waits for the release it asserts on (`debugHasPendingArtifactDeletes`) instead of polling a log for 2 s; it also runs on Windows now, via an open handle rather than `chmod` |
| §3 — `chat_input_bar_attachment_cleanup_test.dart` › 超过 5000 个字符的粘贴内容转为文本附件 | the fixed 100 ms delay is gone; the test waits for the long-paste write tail (`debugTextPasteWriteSettled`), which the paste path completes only *after* it has released the file. That was the first half; the second is **fixed in 4.4**. It was never Windows-specific: it failed the 4.4 full local suite and then Linux CI twice (`refactor/lan-sync-channels` PR #1030, run 39402402618 and its rerun — 8946 passed, 1 failed both times). Mechanism, read in `chat_input_bar.dart`: the third paste is held inside `await dir` by the fake path provider's gate, `retained` is read before that await and the adoption check comes after it, so a dispose landing between the two points adopted the attachment into a composer that no longer existed and its file was never released. The adoption branch now requires `mounted`; a paste whose composer is gone deletes its file and, when a draft store survives, inserts the text instead — which is what the gate and the test always assumed |
| §3 — `restore_bundle_staging_test.dart` › does not delete candidate while the revalidation isolate has not exited, and its db-isolate sibling | the test-only native-sleep hang now precedes the isolate's first cancel check, so the isolate provably cannot exit before the host abandons it |
| same two tests, second pass (2026-10-21) | the remaining exposure was not the hang order but *which side of the cancel* decided first: under full-suite load the host's 120 ms abandon timer (`killGrace` + `isolateExitDeadline`) can be starved past the isolate's 2 s hang, so the isolate's own failure message — a `BackupCancelledException` whose `isolateExited` defaults to `true` — becomes the error, and `backupIsolateStillAlive` answers "gone" while the isolate is still sleeping. Fixing the flag at the source was tried and **reverted**: claiming `isolateExited: false` from inside the isolate moves `data_sync_backup_file_test`'s "cancelling … deletes the work directory" cases to the deferred branch and breaks their contract (the workspace must be gone when the call returns). The assertion was the wrong instrument instead: it now checks the invariant pair — a live isolate keeps its workspace, and nothing may survive once it is gone |
| §9 — the three Windows-only defect families (`workspace_file_navigation_test.dart` ×5, `markstream_adapters_test.dart` › image providers…, `file_preview_test.dart` › code preview lazily…) | none of them was a platform limit: `p.canonicalize` lower-cases the whole path on Windows, `SandboxPathResolver.fix` returned its `/`-folded *matching* form, and the paged preview legitimately holds its file open until disposed. Fixed at each layer, see **§9** |
| §3 — `file_browser_test.dart` › new folder rename and delete through the widget, and the `finish()` budget in `home_page_controller_composer_draft_test.dart` | both surfaced once in a 2026-10-21 full-suite run and pass in isolation. A single `_reload` after a mutation is not a synchronisation point — the mutation triggers its own refresh, and two refreshes can land out of order, so the older listing overwrites the newer one; the test now reloads until the item itself is on screen. `finish()` keeps `done` as the pass condition and bounds only a hung operation, in wall-clock terms instead of 200 × 15 ms (~3 s) |
| §15 — the sync suite's eight panel cases | two layers, both in the test: `pumpAndSettle` cannot settle while the pairing dialog's `Timer.periodic` countdown or the panel's repeating progress bar is on screen, and the teardown's `ChatService.close()` deadlocks when awaited under the fake clock. The five pumping cases now use a bounded `pumpPanel`, and all eight close their side inside `closePanel`'s `runAsync`. The file went from 106 min / 151 passed / 8 failed to **4 min 08 s / 159 passed**, and the 89-minute CI run that reported `11516 passed, 10 failed` loses its eight hangs |
| §20 — `skill_body_lifecycle_test.dart` › *an edit in place keeps the shape and still moves the clock*, and its same-size sibling | neither case races the filesystem's stamp any more: both write the second version and then *set* the stamp, and a fifth case pins the published limit (an edit that keeps path, size and stamp is invisible by design). See **§20** |

Verified with Dart 3.13.0 (the SDK CI pins): `dart format` clean and
`dart analyze --fatal-infos lib test integration_test` clean over the whole project; the four
affected files green, and the full local suite re-run (see §4). The regression test for §2
was shown to fail against the pre-fix implementation before it was accepted.

The 2026-10-21 pass was verified the same way: `dart format` + `dart analyze --fatal-infos`
clean over `lib test integration_test`, the backups directory back to **525 passed, 14 skipped,
0 failed**, the markstream package gate clean (`flutter analyze --fatal-infos` +
**290 passed**), and the full local suite: **8904 passed, 61 skipped, 0 failed** (17 m 41 s).
Every fix was confirmed non-vacuous: the pre-fix run is the red baseline for §9a's two path
defects, and the preview fix was proved by deleting the unmount step (back to `errno 32`).

**Deliberately not changed** — each was in the inventory, and each turned out to have a
reason not to touch it:

* **`sync_engine_integration_test.dart` `_unusedPort()` and the port-release rebinds in
  `mobile_loopback_oauth_test.dart`.** The fix on paper is to hold the socket open, but that
  changes what the test exercises: a bound-but-silent socket *accepts* the connection and
  stalls it, whereas "nothing is listening" gets an immediate refusal, and several of those
  cases assert on the refusal. Holding the port would trade a rare flake for different
  behavior. A correct fix keeps the port free *and* stops anyone else claiming it, which
  needs per-worker port reservation rather than a one-line change.
* **The 250 µs spin at `chat_actions_stream_subscription_test.dart:70-71` is load-bearing.**
  The test asserts that a busy burst yields an event-loop turn *before* draining; the spin
  blocks the thread without yielding, which is what makes that assertion meaningful instead
  of self-satisfying. Replacing it with an `await` would have the test prove that its own
  `await` yields. It costs ~64 ms of CPU and cannot fail for timing reasons — a slower spin
  only makes `processedBeforeTimer` smaller, which is the direction the assertion wants.
* **The fixed ports `1455` (`chatgpt_browser_oauth_test.dart:96`) and `54545`
  (`claude_oauth_test.dart:279`).** Both tests exist to prove fallback *away from the real
  preferred port*, and one asserts `redirect_uri == 'http://localhost:1455/auth/callback'`.
  Injecting a port means threading a preferred-port parameter through
  `ProviderOAuthService` / `ClaudeOAuthAdapter` and weakening that assertion. Neither has
  ever gone red on CI; the exposure is a developer with the app running locally. It belongs
  in its own change alongside the adapter refactor, not folded into a flake fix.

**Still open**: the `pubspec.lock` question in §6, and the fact that `pr-check.yml` only runs
on `pull_request` — so a re-base on `master` is never audited by CI (see *CI after the fix*,
below). The 8 deterministic Windows failures listed in §4 were resolved afterwards — see
**§4a**; the 7 of §9 were resolved on 2026-10-21 — see **§9a**.

### CI after the fix (checked 2026-10-21)

The >5000-character paste case the Status table calls fixed did go red on CI twice, and both
runs predate the fix:

| run | branch | failing test | vs the fix |
|---|---|---|---|
| 39402402618 | `refactor/lan-sync-channels` | `chat_input_bar_attachment_cleanup_test.dart` › 超过 5000 个字符的粘贴内容转为文本附件 | fix `a6a3e268d` landed 11:26 UTC, this ran 09:40 |
| 39410046824 | same | same | ran 10:44 |

Every `pr-check` run after the fix is green (`39419578180`, `39453953826`, and five on 10-21).
The newest red run, `39450433190`, is **not** a test failure: the failing step is
`Dart format (changed files only)` — the §7 item 7 that still logs no remedy. And
`pr-check.yml:6-8` used to be `on: pull_request: branches: [master]` only, so **nothing ran on
`master` itself**: a re-base was not verified until the next PR landed on it. That trigger now
exists (`push: branches: [master]`), and since a re-base rewrites `master`, the rewrite itself
is what the run audits — which is the only way "is the rebase red?" can be answered by CI
instead of by the first PR after it.

## How this was measured

* **CI** — `gh run list --repo cuplivo/cuplivo --workflow pr-check.yml --limit 60`, then
  `gh run view <id> --log-failed` for every red run. `.github/workflows/pr-check.yml` is
  the only test workflow (Ubuntu, Flutter 3.47.6, `flutter test`).
* **Merged tree** — the whole suite is run locally on Windows (`flutter test`), and the
  suspect files were run individually and as whole files.
* **Recorded history** — two sibling worktrees carry a `.toolbridge/known-failures.json`:
  `cuplivo-fix-lan-sync-ui` (the fuller one, 5 entries explicitly `"kind": "flaky"`) and
  `cuplivo-exp-export-pdf-no-web`. **This worktree had none when the numbers below were
  taken**; one was written later, and after §4a it holds zero entries.
* **Static scan** — every `*_test.dart` under `test/` and `integration_test/` (847 files)
  searched for the hazard classes in §5.

### Sandbox note for the next person

`gh run view --log-failed` fails under the DSH sandbox with
`creating cache entry: ... Access is denied` because gh caches logs under
`%LocalAppData%\GitHub CLI`. Point `LOCALAPPDATA` at a writable directory (e.g. one inside
the worktree) and the command works unchanged. Do not escalate for this.

## 1. CI: every red run in the window

Window: 2026-10-08 → 2026-10-18, 60 runs, 11 red.

Nine of the eleven are test failures, and **every one of them is a single test** — each log
ends `N tests passed, 1 failed, 6 skipped` (one run reports `2 failed`). That is the
signature to look for: not a broken feature, a lost race.

| run | date | branch | failing test | assertion |
|---|---|---|---|---|
| 39043220734 | 10-17 | `feat/quote-msg-v4` | `restore_bundle_staging_test.dart` › does not delete candidate while the revalidation isolate has not exited | `expect(backupIsolateStillAlive(error!), isTrue)` → `false` |
| 38861275709 | 10-16 | `fix/backtick-escape-v4` | `chat_input_bar_attachment_cleanup_test.dart` › 超过 5000 个字符的粘贴内容转为文本附件 | upload dir set ≠ pre-paste set — an extra `pasted_1792132717188.txt` appeared |
| 38361856114 | 10-13 | `fix/lan-sync-fk-failure` | `data_sync_backup_file_test.dart` › …size-rejects | `expectLater` wanted `FormatException('manifest_size')`, got `Future` emitting `null` |
| 38104006898 | 10-11 | `fix/proactive-care` | same as above | same |
| 38062264027 | 10-10 | `feat/lan-sync-v5` | same as above | same |
| 38039217137 | 10-10 | `feat/lan-sync-v5` | same as above **+** `mcp_provider_remote_session_test.dart` › unknown tool result is never replayed after a socket drop | `contains('result is unknown')` → got `MCP OAuth authorization is required.` |
| 38022626117 | 10-10 | `feat/lan-sync-v5` | `data_sync_backup_file_test.dart` › …size-rejects | same |
| 37727415920 | 10-08 | `feat/draft-image-preview-crop` | `chat_input_bar_attachment_cleanup_test.dart` › 源文件删除失败会记录日志且保留源文件 **+** the mcp test above | `loggedDeletionFailure()` → `false`; `MCP OAuth authorization is required.` |
| 37724903822 | 10-08 | `feat/draft-image-preview-crop` | `chat_input_bar_attachment_cleanup_test.dart` › 源文件删除失败会记录日志且保留源文件 | same |

Two of the eleven are **not** test failures and are listed so they stop being confused with
flakes:

| run | date | failing gate |
|---|---|---|
| 39045612771 | 10-17 | `Dart format (changed files only)` |
| 38399653216 | 10-13 | `Generate l10n and ensure committed outputs` |

### The distinct set

| test | red runs | verdict |
|---|---|---|
| `test/features/home/widgets/chat_input_bar_attachment_cleanup_test.dart` › 源文件删除失败会记录日志且保留源文件 | 2 | **flaky**, mechanism read in source (§3) — **fixed**, see Status |
| `test/features/home/widgets/chat_input_bar_attachment_cleanup_test.dart` › 超过 5000 个字符的粘贴内容转为文本附件 | 1 | **flaky**, matches the local registry — **fixed**, see Status |
| `test/core/services/backup/restore_bundle_staging_test.dart` › does not delete candidate while the revalidation isolate has not exited | 1 | **flaky**, matches the local registry; wall-clock budgets. **Reproduced locally (§4) and now fixed**, see Status |
| `test/core/providers/mcp_provider_remote_session_test.dart` › unknown tool result is never replayed after a socket drop | 2 | **flaky**, root cause found and proved (§2) |
| `test/core/services/backup/data_sync_backup_file_test.dart` › DataSync backup file export succeeds for a package that restore still size-rejects | 5 | **not a flake** — a wrong test, fixed by #1011 (§6) |

Note the file-level clustering: `chat_input_bar_attachment_cleanup_test.dart` produced red
runs from **two different tests**, and `mcp_provider_remote_session_test.dart` from two
different tests as well (the second, `server without tools capability stays connected with
an empty list`, is in the local registry but has not gone red on CI yet). A file whose
*multiple* tests flake is a file whose harness is racy, not a file with a couple of unlucky
assertions.

## 2. The one root cause that is fully proved: a random port read as "HTTP 401"

`McpProvider._looksUnauthorized` classifies a failure as an authentication failure by
**substring match on the error text** — `lib/core/providers/mcp_provider.dart:1812-1822`:

```dart
bool _looksUnauthorized(Object error) {
  if (error is mcp.McpHttpError) {
    return error.statusCode == 401 ||
        (error.statusCode == 403 && _isInsufficientScope(error));
  }
  final message = error.toString().toLowerCase();
  return message.contains('401') ||
      message.contains('unauthorized') ||
      message.contains('invalid_token') ||
      message.contains('authentication failed');
}
```

For a non-`McpHttpError` it string-matches. When it returns true,
`mcp_provider.dart:2806-2818` throws the real error away, marks the server
`needsAuthorization`, and returns the tool result
`'MCP OAuth authorization is required.'`.

The mock server in that test — `test/core/providers/mcp_provider_remote_session_test.dart:1837-1841` —
simulates a mid-response socket drop with the standard Dart idiom:

```dart
final socket = await request.response.detachSocket(writeHeaders: false);
socket.destroy();
```

That produces a `package:http` `ClientException`, and `ClientException.toString()` embeds
the URI. **The URI contains the ephemeral port.** Proved with a throwaway script against the
identical construct (deleted afterwards):

```
A detachSocket(writeHeaders:false)+destroy port=34010
   type    : ClientException
   toString: ClientException: Connection closed before full header was received, uri=http://127.0.0.1:34010/mcp
   contains("401") -> true
C control (random port) port=64831
   toString: ClientException: ... uri=http://127.0.0.1:64831/mcp
   contains("401") -> false
```

So: whenever the mock server's random port happens to contain the substring `401`, a plain
connection drop is misread as an auth failure and the assertion at
`mcp_provider_remote_session_test.dart:864-867` fails with `MCP OAuth authorization is
required.` — exactly the string in the two red CI logs. On Linux, **0.56 %** of ephemeral
ports (158 of the 28232 in 32768–60999) contain `401`; the raw-socket variant additionally
puts the *client's* local port in the message, widening it.

This is not a test bug. The test is exposing a real defect: user-facing MCP error messages
depend on a random TCP port number. The same `_looksUnauthorized` runs in production.

**Consequence for triage:** this test's failure rate is not "load" and cannot be fixed by
raising a timeout. It fails on ~1 run in 180 and will keep failing on `master` regardless of
who touches the file. Confirm the mechanism reproduces with the script above rather than
waiting for a red run.

## 3. The other mechanisms, read in source

**Log side effect asserted before it lands** —
`chat_input_bar_attachment_cleanup_test.dart:1251-1311`. The test swaps the global
`debugPrint` for a list-capturing closure (`:1254`), calls `mediaController.clearImages()`
(`:1300`), then polls up to 100 × 20 ms for the marker line to appear (`:1301-1306`) and
asserts (`:1307`). Two tells in the red logs: the failure is
`Expected: true / Actual: false` on `deletion failure must be diagnosable via logs`, and in
run 37727415920 the delete-failure line **is present in the captured console output** while
the asserted list was still empty — i.e. the real `debugPrint` was restored by the `finally`
at `:1313-1315` before the fire-and-forget deletion reported. The comment at `:1293-1296`
shows the author already knew the timing was load-bearing.

This test is `skip: !(Platform.isMacOS || Platform.isLinux)` (`:1319`), so **it never runs on
a Windows dev machine** — a Windows dev cannot reproduce it locally at all, while CI runs it
on every PR. That combination (CI-only, load-sensitive, 2 s budget) is why it went red twice.

**Wall-clock budgets as pass conditions** — `restore_bundle_staging_test.dart:1280-1322`
sets `debugIsolateKillGrace = 40 ms`, `debugIsolateExitDeadline = 80 ms`,
`debugIsolateTimeout = 150 ms`, then asserts the isolate is *still alive* by the time the
call returns (`:1322`). Under a loaded runner the 40/80/150 ms ladder resolves before the
test observes it. This file has already been through one unflake pass —
`6a293ef08 "fix(ci): format tool title and unflake restore isolate tests … skip isolate kill
in staging tests so they do not race under full-suite load"`, which is an ancestor of HEAD —
and the test still went red on 10-17. The approach is not converging; the assertion needs to
stop depending on wall-clock margins.

**Resolved 2026-10-21**: that assertion now checks the invariant pair instead of which side of
the cancel won — a live isolate keeps its workspace, and nothing may survive once it is gone
(see the Status table). Note what was *tried and reverted*: making the in-isolate cancellation
claim `isolateExited: false` reads like the truth, but it moves
`data_sync_backup_file_test`'s "cancelling … deletes the work directory" cases to the deferred
branch and breaks their contract, so the flag stayed as it was and the assertion moved.

**A single refresh is not a synchronisation point** — `file_browser_test.dart` › *new folder
rename and delete through the widget* waited 50 ms, awaited `refreshEntries()` once, and
asserted the renamed row. A mutation triggers its own refresh (`file_browser.dart:215`, `:230`),
and two `_reload()`s can land out of order — the older listing wins the `setState` — so the row
can be missing even though the rename succeeded. It now reloads until the row itself is on
screen (`_reloadUntilItem`, bounded by attempts, 40 max), and the delete case polls for it to
disappear. Worth noting the product hazard behind it: `_reload()` has no generation counter, so
a slow listing can overwrite a newer one. That is a UI bug in its own right, left alone here
because the widget test is the only place it reproduces today.

**A cap is not a pass condition, but it can still flake** — `home_page_controller_composer_draft_test.dart:196-216`
settles a future by pumping up to 200 × (10 ms pump + 5 ms real delay) ≈ 3 s, then asserts
`done`. Under full-suite load ("recovery handles in-flight import (edit: false, restore:
empty)") that budget ran out for an import that was merely slow. The condition is still `done`;
only the bound is wall-clock now (20 s), which is what a "how long may a hung operation stall
the suite" number should have been from the start.

**Fixed delay standing in for a signal** — the same file's sibling assertion at
`chat_input_bar_attachment_cleanup_test.dart:377-389` completes a gate, waits
`Future.delayed(100 ms)` (`:380`), then asserts the upload directory is unchanged (`:389`).
Under load the third paste's temp file is still being cleaned up. The fix shape is to await
the cleanup, not to lengthen the delay.

## 4. Locally registered known failures

`cuplivo-fix-lan-sync-ui/.toolbridge/known-failures.json` holds 5 entries marked
`"kind": "flaky"`, all with the same reason — *"Full-suite load only: passes in isolation"*:

| file | test |
|---|---|
| `test/core/providers/mcp_provider_remote_session_test.dart` | server without tools capability stays connected with an empty list |
| `test/core/services/backup/backup_progress_kernel_test.dart` | runBackupIsolate acks sqlite close after timeout returns with isolate still alive |
| `test/core/services/backup/restore_bundle_staging_test.dart` | does not delete candidate while the revalidation isolate has not exited |
| `test/core/services/search/search_request_logging_test.dart` | search and usage requests are written to the common request log |
| `test/features/home/widgets/chat_input_bar_attachment_cleanup_test.dart` | 超过 5000 个字符的粘贴内容转为文本附件 |

CI and the local registry agree by exact name on two of the four CI-red tests —
`restore_bundle_staging_test.dart`, and `chat_input_bar_attachment_cleanup_test.dart` ›
超过 5000 个字符…. They agree on the other two at **file** level: the registry already lists a
*different* test in each of `mcp_provider_remote_session_test.dart` and
`chat_input_bar_attachment_cleanup_test.dart`, and for the latter its own reason reads "the two
other tests in this file are already registered". For both files that is the same conclusion —
the racy harness is the subject, not one unlucky assertion. `search_request_logging_test` and
`backup_progress_kernel_test` share the log-polling shape of §3.

The same registry holds **~80 further entries** that are not flaky — `"kind": "platform"`
(Windows path separators and drive-letter case, temp files still locked at teardown, tests
needing a POSIX shell) and `"kind": "defect"` (`Map addAll` type errors in
`provider_oauth_service_test.dart`, `claude_oauth_test.dart`, `scheduled_task_text_executor_test.dart`).
Those are deterministic and belong to a different list.

**The registries are per-worktree and they drift.** Neither sibling file was written against
`b607c7f00`, and §6 is a worked example of one entry that no longer reproduces.

### What actually reproduces at HEAD (measured, not copied)

A full `flutter test` at `b607c7f00` on Windows: **8578 passed, 62 skipped, 9 failed**, 12 m 35 s.
Eight of the nine are already-recorded platform failures. The ninth is the CI flake from §1,
reproduced locally.

| # | test | how it fails | recorded? |
|---|---|---|---|
| 1 | `test/core/database/composer_draft_store_test.dart` › imported conversation IDs cannot escape the private directory | `Expected: true / Actual: false` | yes |
| 2 | **`test/core/services/backup/restore_bundle_staging_test.dart` › does not delete candidate while the revalidation isolate has not exited** | **`Expected: true / Actual: false` at `1322:9`** | yes — `"kind": "flaky"` |
| 3 | `test/features/home/services/world_book_context_usage_test.dart` › world book invalidation scoped=false force=false | `PathAccessException: Deletion failed … errno = 32` at `:180` — temp tree still locked | yes |
| 4-7 | `test/native_input_attachments_test.dart` › chat / gemini × stream=true/false sends original PDF without image input through tool continuation | `Expected: ['application/pdf','audio/m4a','video/mp4'] unordered` | yes — 4 entries |
| 8-9 | `test/shared/utils/save_file_picker_test.dart` › TargetPlatform.android / .iOS preserves trailing spaces in the source and name | `Expected: 'hello 世界' / Actual: 'selected'` at `:145` — Windows strips trailing spaces | yes — 2 entries |

**Row 2 is the finding.** It is the same failing line as CI run 39043220734 — `1322:9`, same
assertion, same values — but here on **Windows** while CI is Linux, and the file passes when run
alone. That rules out a platform explanation: the assertion depends on how loaded the machine
is, not on the OS. It reproduces on demand, cheapest first:

```bash
flutter test test/core/services/backup/restore_bundle_staging_test.dart   # green
flutter test                                                              # → -1, at 1322:9
```

**The registries over-report, and they disagree with each other on the same machine.**
Cross-checking this one run against both files:

* `cuplivo-exp-export-pdf-no-web` — 9 entries, of which **8 fired, exactly** (rows 1, 3-9). Its
  ninth entry is the `data_sync_backup_file_test` Windows claim, which did **not** fire —
  independent corroboration of §6.
* `cuplivo-fix-lan-sync-ui` — ~80 entries, of which **exactly one fired** (row 2, its `"kind":
  "flaky"` entry). None of its `%TEMP%` path-separator, drive-letter-case or "needs a POSIX
  shell" entries reproduced. Worth noting that those entries' expected values all embed
  `%TEMP%` paths, so they are sensitive to how the temp directory is provided — which is itself
  a reason not to record them as per-test facts.

The practical consequence: "run the suite locally and diff against the registry" is not yet a
usable flake detector — the registry over-reports, and the one real flake (§1's sibling, row 2)
sits *among* the deterministic failures rather than in noise. Refreshing the registry against
HEAD is a prerequisite (see §7).

### After the fix

The table above is the state *before*. Once row 2's fix landed, re-measuring:

* `test/core/services/backup/` run as a whole directory — the load that reproduced row 2 — gave
  **523 passed, 14 skipped, 0 failed**.
* `test/features/home/widgets/chat_input_bar_attachment_cleanup_test.dart` gives **17 passed**
  (it was 16 + 1 skipped on Windows before the fix, because the log test was skipped there), and
  `restore_bundle_staging_test.dart` plus the two MCP files give 60 more, all green.
* **The full suite, run to completion: 8585 passed, 61 skipped, 8 failed** — and the 8 are
  exactly rows 1, 3-9 of the table above, the registered platform failures. The run before the
  fix had **9**: those same 8 plus row 2. Row 2 is the entire difference, and it is the test that
  failed at `1322:9` on both CI (Linux, run 39043220734) and this machine (Windows, inside a
  whole-suite run). The fixed run took 10 m 50 s against the broken run's 12 m 35 s.

So the expected state of a full local run is now: the **8** platform failures of rows 1, 3-9, and
nothing else. `.toolbridge/known-failures.json` in this worktree has been trimmed to match — its
eight entries name exactly the eight tests that failed, line for line, and its `flaky` entry for
row 2 is gone. (That is a name-level match verified against the run's own failure list; the
bridge's own "known / new" digest line was not read back for this run.)

## 4a. The eight Windows failures, resolved

Those eight are **gone** — not registered, not skipped wholesale, fixed. Four of them were not
platform limitations at all: they were one **product bug on Windows** that the test was right to
catch.

### Four `native_input_attachments_test.dart` cases — a real duplicate-upload bug

Both `chat` and `gemini` (× `stream=true/false`) failed with a *duplicated audio part* — chat's
`singleWhere((p) => p['type'] == 'input_audio')` raised `Bad state: Too many elements`, gemini
saw four `inline_data` parts where three were expected:

```
Actual: [... 'application/pdf', 'audio/m4a', 'video/mp4', 'audio/m4a']
  Which: has too many elements (4 > 3)
```

`NativeInputAttachments.build` de-duplicates the parts it emits with
`seen.add(SandboxPathResolver.resolveForIo(ref.uri))` (`native_input_attachments.dart:78-82`).
`resolveForIo` returns an existing path **verbatim**, so two spellings of one file produce two
keys. The test supplies exactly that pair — the structured ref is built as
`'${dir.path}/voice.m4a'`, and on Windows `dir.path` is backslashed, so the ref URI is a
*mixed-separator* string, while `userImagePaths` carries `audio.uri.toString()`, a `file://` URI
that decodes to an **all-backslash** path (`Uri.toFilePath` round-trip verified against the
bundled Dart SDK; the two differ only in separator spelling). Linux has no such pair — every
spelling is `/` — which is why CI was always green.

That is a user-visible defect, not a test artefact: on Windows, the same attachment can reach
the provider **twice** whenever one reference is a path and the other a `file://` URI. The fix
canonicalises only the *comparison key*:

```dart
if (!seen.add(SandboxPathResolver.normalizeForMatch(source))) continue;
```

`normalizeForMatch` is `_normalizeSeparatorsForMatch` made public — the helper `fix()` already
used for the image-side de-duplication, so both halves of that code now key on the same form. It
converts `\` → `/` only for Windows drive paths, so POSIX (where `\` is a legal filename
character) is untouched. The image paths never had the bug: their key goes through
`SandboxPathResolver.fix`, which normalises before probing.

### `composer_draft_store_test.dart` — a separator-brittle assertion

`expect(dir.path.startsWith('${root.path}/files/'), isTrue)` hard-coded `/` while
`ComposerDraftStore.directoryFor` builds the path with `p.join`, which emits `\` on Windows. The
security property under test (an imported id cannot escape the private directory, because the
directory name is the SHA-256 of the owner) holds on Windows — the assertion failed before the
test ever reached it. Now compared with path semantics,
`expect(p.isWithin(p.join(root.path, 'files'), dir.path), isTrue)`, which is platform-neutral and
expressly asserts containment rather than a prefix string.

### Two `save_file_picker_test.dart` cases — a fixture Windows cannot express

The test writes `File('${source.path} ')` to get a *second* file whose name ends in a space, then
asserts the original still reads `'hello 世界'`. Win32 strips trailing spaces from file names, so
on Windows both names resolve to one file and the second write clobbers the first — the
`'selected'` in the failure is the fixture overwriting itself, not the saver misbehaving. That
last assertion is a *precondition* (the two paths must be different files); the behaviour under
test — the trailing space surviving into the `sourcePath` / `fileName` channel arguments and the
staged bytes being the selected file's — is asserted by the mock handler and holds on Windows.
Only the precondition is now POSIX-guarded, so the case keeps running (and keeps testing the
saver) on Windows instead of being skipped whole.

### `world_book_context_usage_test.dart` — a process-global log sink, not a locked temp tree

The teardown failed with `errno = 32` (ERROR_SHARING_VIOLATION) deleting its temp directory, and
only ever in the **first** test of the file. The earlier note here said "temp tree still locked";
the actual holder is a **log file**. None of the leftovers is empty, and the three sampled each
hold the same single entry:

```
kelivo_world_book_usage_<id>\logs\context_logs.txt   (10854 bytes)
```

`ContextLogger` (like `RequestLogger` and `FlutterLogger`) is a static singleton holding an
`IOSink` opened on the first write under `<appData>/logs/` and closed only by `setEnabled(false)`
— `RequestLogger.activeLogFileNames` already documents exactly this hazard. The test's settings
load enables all three, the first write lands in the first test's directory, and the handle then
outlives every teardown in the process: the first teardown cannot remove its directory, and later
tests are unaffected because the sink never moves. This is why the failure was pinned to one test
and why it survived a delete-retry (tried first, 4 attempts over 650 ms, still `errno 32` — the
handle is process-lifetime, so retrying could only have masked it). The teardown now closes the
three sinks before deleting, the same close/reopen dance `StorageUsageService` already performs
around its filesystem work.

### Verification

* the four files: **66 passed, 0 failed** (before: 58 passed, 8 failed)
* `dart format` — 1 file reformatted; `dart analyze --fatal-infos lib test integration_test` —
  `No issues found!`
* non-vacuity: reinstating the old de-duplication key (`seen.add(source)`) puts the four
  `native_input_attachments_test.dart` cases back in the red, so the normalised key is what makes
  them pass — the fix is load-bearing, not incidental
* the whole suite: **8593 passed, 61 skipped, 0 failed** — the first full local run with nothing
  failing, and `.toolbridge/known-failures.json` is now `{"entries": []}`

Upstream shares this code — the registry's earlier note records the same four cases failing at
upstream's own tip on Windows — so the normalised de-duplication key is a fix worth carrying
back rather than keeping as a fork-only patch.

## 5. Structural hazards (static scan of 847 files)

These are the shapes that produce the flakes above; counts are occurrences / files.

| hazard | count | worst example |
|---|---|---|
| real-time waiting instead of fake time — `Future.delayed(` | 309 / 129 | `chat_send_race_test.dart:445` polls 50 ms × 200 |
| `.pump(Duration(...))` used as synchronisation | 553 / 122 | vs `pumpAndSettle` 1593 / 171 |
| `.timeout(` as a pass/fail condition | 120 / 42 | `dio_http_client_handshake_test.dart:79` — a 20 ms budget decides the outcome |
| per-test `Timeout(...)` raised for headroom | 51 files | `mcp_provider_remote_session_test.dart` — 20 declarations at 8 s |
| loopback `HttpServer.bind` / `ServerSocket.bind` | 229 / 76 | mostly `port: 0`, fine; the exceptions are below |
| `DateTime.now()` in assertions / ids | 172 / 58 | `desktop_process_runtime_test.dart:174` asserts `elapsed < 1500 ms` |
| `Stopwatch` / `.elapsed` | 159 / 36 | `restore_business_lease_test.dart:275` asserts `elapsed > 300 ms` |
| assertions on log side effects | 53 / 21 | `chat_input_bar_attachment_cleanup_test.dart:1254`, `dio_http_client_error_logging_test.dart:47`, `search_request_logging_test.dart:103`, `flutter_logger_test.dart:48` |
| process-global test state | — | `SharedPreferences.setMockInitialValues` **120 files**; `debugDefaultTargetPlatformOverride =` **321**; `PathProviderPlatform.instance =` **165**; `HttpOverrides.global =` **19** |

Specific defects worth naming:

* **Fixed ports.** `chatgpt_browser_oauth_test.dart:96` binds `127.0.0.1:1455` (the real
  ChatGPT callback port) and `claude_oauth_test.dart:279` occupies `54545`
  (`lib/core/services/auth/claude_oauth_adapter.dart:34` prefers exactly that port). Both
  collide with a running app or a parallel job. CI is usually clean; a dev machine with the
  app open is not.
* **Bind-then-release (TOCTOU).** `sync_engine_integration_test.dart:757-762`
  (`_unusedPort()` — bind port 0, read it, close, hand the number to the code under test),
  used at 8 call sites; same shape in `mobile_loopback_oauth_test.dart:96-99,128-131`.
  Another process can take the port in the window.
* **`p.canonicalize` as a value, not a key.** On Windows it lower-cases the whole path
  (measured, §9a), so any place that *returns* its result — rather than comparing two of them
  — hands a folded path to the UI, to `File`, or to a persisted field. Grep `p.canonicalize(`
  and ask which of the two it is; the comparison sites (`p.equals`, `p.isWithin`, `!=` against
  another canonical form) are fine, the returning ones are not.
* **An equal-length write used as a clock source.** A test that writes a file and then
  expects a content clock to notice it is asserting the filesystem's mtime granularity on
  top of the code under test. Only *equal-length* edits are exposed — a different size
  moves the fingerprint on its own — which is why this hid among four other `hashOf`
  files that edit content by changing its length. §20 has the case, the proof and the
  scan of every call site.
* **Unseeded randomness: none.** All 10 `Random(` uses are explicitly seeded
  (`image_compress_editor_test.dart:1471`, `output_buffer_test.dart:13`, …). This hazard is
  cleanly absent.
* **Goldens: none.** `test/goldens/frosted_surface_golden_test.dart` deliberately asserts
  widget contracts instead of pixels, because `ui.Image.toByteData` hangs in this VM. No
  font/platform golden risk exists.
* **~18 hand-rolled poll helpers, no shared one** (`pumpUntil`, `_waitFor`, `_waitUntil`,
  `waitForLog`, `_pumpUntilFound`, …), including three near-identical copies of
  `_pumpUntilFound` under `test/features/settings/pages/`. `fake_async` is already a dev
  dependency (`pubspec.yaml`) and is used in **10 of 847 files**.
* **No `retry:` / `@Retry` anywhere**, so no test retries itself. The only place a flake is
  written down is a local `.toolbridge/known-failures.json`, which is gitignored
  (`.gitignore:71`), per-worktree and partly stale (§4) — so on CI every flake is simply a
  red run.

A note on one construct the scan rated highly: the spin at
`chat_actions_stream_subscription_test.dart:70-71`
(`while (work.elapsedMicroseconds < 250) {}`) is inside a test's `onData` callback used to
force overlap. It burns CPU and is worth deleting, but it asserts ordering, not elapsed time
— it is a smell, not a demonstrated flake. The real load-sensitive gates in that file are
the `await ....timeout(const Duration(seconds: 1))` calls (113, 137, 169, 193, 254, 260 …).

## 6. Corrections to the existing records

**`data_sync_backup_file_test.dart` › …size-rejects is not flaky, and the Windows entry for
it does not reproduce.** The five red CI runs (10-10 → 10-13) stop the moment
`2e8a07fd2 "test(backup): target the ZIP size field the reader actually adopts (#1011)"`
landed, and CI has been green on it since. At HEAD the test passes both in isolation and as
a whole file:

```
flutter test test/core/services/backup/data_sync_backup_file_test.dart
→ 96 passed, 1 skipped
```

The `cuplivo-fix-lan-sync-ui` registry records it as a deterministic Windows failure. That
worktree's file is **byte-identical** to HEAD's (`git hash-object` matches:
`2f0333be498c41579208161b3fe4889203b297b8`), so the difference is environmental, and the
obvious candidate was the unpinned `archive` package — that worktree resolved `archive 4.3.0`
while this one resolved `4.5.2` (`pubspec.lock` is **gitignored**, `.gitignore:51`, so every
worktree and every CI run resolves independently). I tested that directly by rewriting the
lockfile to `archive 4.3.0` and re-running the test: **it passed**. The hypothesis is
falsified; the Windows entry should be re-checked against HEAD before anyone acts on it.

**The gitignored lockfile is itself a structural risk**, independent of that result: CI runs
`flutter pub get` with no committed lockfile, so any transitive dependency can change
behaviour between two runs of the same commit. Worth a deliberate decision, separately from
this list.

## 7. Recommended order

Items 1-3 below are **done**; item 5 is **declined for now**, with reasons in **Status**.
Items 4, 6 and 7 remain.

1. ~~**Fix `_looksUnauthorized`** (`lib/core/providers/mcp_provider.dart:1812-1822`) to stop
   substring-matching `'401'` on free text~~ — done. It was a user-visible bug, not just a
   flaky test: the error a user sees for a dropped socket depended on which TCP port the
   socket got.
2. ~~**Make the two `chat_input_bar_attachment_cleanup_test.dart` assertions wait on the work
   instead of on a duration** (`:377-389` fixed 100 ms delay; `:1301-1311` poll for a log
   line the test itself could await). Then un-skip it on Windows so it is reproducible
   locally.~~ — done, and it now runs on Windows too.
3. ~~**Replace the wall-clock margins in `restore_bundle_staging_test.dart:1280-1322`** with a
   deterministic signal.~~ — done, by moving the test-only hang ahead of the isolate's first
   cancel check, so the isolate cannot exit while the host is still deciding. Note for
   whoever touches this next: the *order* of those two statements is the fix, and a later
   baseline may carry it in the other order. The db-isolate sibling at `:1185` had the same
   defect and the same fix.
4. **Land one shared poll/deadline helper in `test/support/`** and a fake-time convention,
   then migrate the ~18 private copies. `fake_async` is already available. The three files
   fixed here each grew their own small wait, which is exactly the pattern this item is
   meant to stop.
5. **Delete the two fixed-port probes** (`1455`, `54545`) and the five bind-then-release
   helpers in favour of a port allocated by the code under test or a real socket pair. Not
   done: the two halves need different things (a preferred-port parameter for the first, a
   per-worker port reservation for the second), and the hold-open shortcut changes what those
   tests exercise. See **Status**.
6. ~~**Refresh this worktree's `.toolbridge/known-failures.json` against HEAD** so local runs
   stop reporting the 8 deterministic Windows failures as new (§4).~~ — done, by fixing the
   eight instead of registering them: **§4a**. The registry is now empty, which is the state to
   keep it in — an entry is a promise that the failure is understood. Note the file is
   gitignored (`.gitignore:71`), so this is local-only either way; a *tracked* baseline list is
   still not available to CI. **Decide on `pubspec.lock`** separately; it is gitignored too, so
   CI re-resolves every transitive dependency on every run. The seven §9 failures followed the
   same route on 2026-10-21 (**§9a**) — no entry was written for them either.
7. **Make the format and l10n gates fail with the remedy in the log.** Two of eleven red runs
   were these, and neither log tells the contributor what to run. `AGENTS.md` already
   documents that CI formats with the *pinned* Dart SDK — the gate should say which version
   it used.

## 8. Reproducing any of this

```bash
# CI history
gh run list --repo cuplivo/cuplivo --workflow pr-check.yml --limit 60
gh run view <run-id> --log-failed          # set LOCALAPPDATA somewhere writable first

# a single suspect test, verbosely
flutter test test/core/providers/mcp_provider_remote_session_test.dart \
  --plain-name "unknown tool result is never replayed after a socket drop" \
  --reporter expanded

# the whole file (catches cross-test state, which isolation hides)
flutter test test/core/services/backup/data_sync_backup_file_test.dart

# README reminder: the file-level cluster is the signal
#   a file whose *several* tests flake has a racy harness
```

Failure-rate estimates in this document are per-run, from the observed CI window; they are
order-of-magnitude, not measured rates.

## 9. The 4.4 baseline: seven Windows failures that were upstream's own

**Status: all seven are fixed in this tree (2026-10-21), and none of them was a
platform limit.** The section below keeps the evidence as it stood, because the
measurement is what identified the three defects; read **§9a** for what they
turned out to be and where each was fixed. `.toolbridge/known-failures.json` is
not involved any more: an entry is a promise that a failure is understood, and
there is nothing left to promise here.

Not flaky — **deterministic on Windows and green everywhere else**, which is why they are
recorded separately from the sections above: nothing in this fork could fix them without
diverging from a test that upstream owns.

Method, and it is the same one `§1`'s registered entries used: the same seven tests were run
in the tree at `cf2af98e6` — upstream's own tip, with no Cuplivo commit applied — and all
seven failed there identically. Upstream's `pr-check.yml` runs `ubuntu-latest` only, so its CI
never observes them.

| test | how it fails on Windows |
|---|---|
| `workspace_file_navigation_test.dart` › search file chips open the file preview (android, macOS) | `Expected: 'C:\Users\…\plot.png'` / `Actual: 'c:\users\…\plot.png'` — the shared thumbnail loader hands back a normalised, lower-cased path |
| `workspace_file_navigation_test.dart` › directory chips and markdown links open a read-only file browser (android, macOS) | same normalisation mismatch |
| `workspace_file_navigation_test.dart` › shell images use the bounded shared thumbnail loader | same |
| `markstream_adapters_test.dart` › image providers support local files with spaces and data URLs | `Expected: 'C:\…\image one.png'` / `Actual: 'C:/…/image one.png'` — separators are normalised, case is not |
| `file_preview_test.dart` › code preview lazily displays files above the old size limit | `PathAccessException: Deletion failed … errno = 32` — the temp tree is still held when the test tears it down |

The first five and `markstream_adapters` looked like one defect wearing six hats: the app
compares a path it normalised against the path the test built with `p.join`, and the two
disagree about case and separators on this platform. `file_preview_test` looked like the
locked-temp-tree class `§3` already documents.

Registered at the time in `.toolbridge/known-failures.json` as `kind: "platform"` so a local
Windows run reported them as baseline rather than as new failures. That file is gitignored and
per-worktree, and this worktree never had one — which is how the 2026-10-21 full-suite run
found them as bare red and got them looked at again.

### 9a. What they actually were (all three fixed here)

**1. `p.canonicalize` lower-cases the whole path on Windows.** Measured against `path` 1.9.1
(the resolved version), not assumed:

```
p.canonicalize(r'C:\Users\jason\AppData\Local\Temp\x\note.txt')
  → c:\users\jason\appdata\local\temp\x\note.txt
p.normalize / p.absolute  → C:\Users\jason\AppData\Local\Temp\x\note.txt   (unchanged)
p.equals(a, a.toLowerCase()) → true      p.isWithin(lower(a), b) → true
```

So the folding was never needed for identity, and it leaked into every value derived from a
workspace root: `WorkspacePaths._canonHost` was `p.canonicalize`, and
`FileLinkResolver._entryUnderRoot` joined `p.canonicalize(root)` with the relative path, which
is the single entry point behind the file preview, the read-only browser and the thumbnail. Both
now return `p.normalize(p.absolute(...))` (`WorkspacePaths.canonicalHostPath`). Containment and
membership stay case-insensitive because they go through `p.equals` / `p.isWithin` /
`p.relative`. `lib/core/services/sync/workspace_content_sync.dart` still compares
`p.canonicalize(...)` strings with `!=` on both sides and was deliberately left alone. Pinned by
`test/core/services/workspace/workspace_paths_test.dart` › *canonical host paths keep the
platform spelling*, which fails on Windows if the folding comes back.

**2. `SandboxPathResolver.fix()` returned its matching form.** It computes
`normalizeForMatch(path)` (Windows `\` → `/`) for the `/avatars/`, `/upload/` … scans and then
returned that value. `markdownImageProvider` feeds the result to `File`, so
`FileImage.file.path` came back `C:/…/image one.png` while the fixture was built with
`'${dir.path}/image one.png'`. `fix()` now returns the platform's own spelling
(`_nativeForIo`, the inverse), and the test asserts two things instead of one spelling: the
provider hands back `file.uri.toFilePath()`, and `p.equals(provider.file.path, file.path)` —
the file is the same file whatever separator the fixture used.

**3. The paged preview keeps its file open, by design.** >128 KB text renders through
`PagedTextFileView`, whose `PreviewTextReader` opens one `RandomAccessFile` on the first
uncached page and closes it in `dispose()`. The test deleted its temp tree while the tree was
still mounted, so Windows reported `errno 32` (Linux allows deleting an open file, which is why
upstream CI never saw it). The test now unmounts, then polls
`PreviewTextReader.debugPendingCloseCount` — the close chain was created inside the fake-async
zone, so releasing it needs both a real event-loop turn and a pump. No delete retry: a handle
still open 50 polls later is a defect, not a slow disk.

**Verification.** The red baseline is the full local run on the same machine at `b7413ecdb`
before any of this: **8895 passed, 61 skipped, 8 failed** (15 m 50 s) — five of them path case,
one `fix()` separators, one the preview handle, one the isolate assertion. After the fixes:
**8904 passed, 61 skipped, 0 failed** (17 m 41 s). The totals differ by exactly one: a new case
pins the case-preserving contract in `workspace_paths_test.dart`, while that file's other ten
changed lines only swap an expectation expressed through the old folding for the new helper.
Interesting intermediate result worth recording: a run between the two had **2** failures —
`file_browser_test.dart` › *new folder rename and delete*, and the `finish()` budget in
`home_page_controller_composer_draft_test.dart`; both passed in isolation and are addressed in
**§3**. They are pre-existing load hazards this branch happened to expose, not regressions from
the path changes.

### Three that were ours, and are fixed

The same full-suite run surfaced three failures that did **not** reproduce upstream: both
`markdown_playground_test.dart` cases and `mobile_background_settings_page_test.dart`, all
reporting `Multiple exceptions (2|3) were detected`. One cause: `assets/app_icon_about.png` was
in the tree and loaded by five call sites but had dropped out of `pubspec.yaml`'s asset list
when the re-base rebuilt that file from upstream's copy, so `rootBundle` could not load it.
Declaring it again fixed all three, and `app_mark_assets_test.dart` — which is this fork's own
guard for exactly that class — had been red for the same reason.

## 10. The `e15df5485` baseline: eight goldens and three test-side Windows assumptions

Same method as **§9**, and it is the reason these are trustworthy: every entry was reproduced at
upstream's own tip in a clean worktree — `git worktree add … e15df5485`, `flutter pub get`, then the
same file — before a line of it was blamed on the platform. `pr-check.yml` still runs
`ubuntu-latest` only, so upstream's CI never observes any of them.

| test | how it fails on Windows |
|---|---|
| `test/goldens/markdown_backdrop_golden_test.dart` › all eight (`wallpaper light\|dark × code\|table\|details\|diagram`) | `Pixel test failed, 0.67 %–2.07 %, 1253–3872 px diff`. The baselines are PNGs of Skia's text rasterisation, which differs between the machine that generated them and this one. Re-measured after the baselines were regenerated **on the CI image**: 2.04/1.32/1.25/0.67 light, 2.07/1.31/1.25/0.67 dark. Control runs at `e15df5485` and `199647a5d` with no Cuplivo commit applied reproduced the same eight (2.07/1.46/1.35/0.71 and 2.04/1.45/1.34/0.70 against the *old* baselines), so the renderer is not the variable. |
| `browser_desktop_layout_test.dart` › blank title row moves window while tabs and toolbar stay interactive | `startDragging` is never invoked. `window_manager` 0.5.2 became `if (Platform.isWindows && await isFullScreen()) return;` ahead of the drag, the test's mock channel answers `null`, and the typed `Future<bool>` `await` throws before the invoke. |
| `data_sync_backup_file_test.dart` › startup snapshot retries after a damaged candidate and keeps the failed run | `Bad state: No element` — the test filters with `endsWith('/previous/preserved.txt')` and Windows spells the path with `\`. |
| `data_sync_backup_file_test.dart` › kelivo-file portable attachments resolve after root change without rewriting persisted URIs | `'${rootB.path}/upload/pic.png'` against the resolver's native separator (`…\upload\pic.png`). |

Repaired in the baseline-repair unit, not registered: the browser case (answer `isFullScreen` with
`false`, the same fix `macos_window_drag_area_test.dart` already carries) and the two
`data_sync_backup_file_test` cases (`p.join` instead of a `/` literal). Those two are this fork's own
tests and both are the §9a-2 shape — a `/` frozen into an expectation — so the repair is the same one
that section records.

Registered instead, because repairing them means rewriting upstream's own test or its assets:
`.toolbridge/known-failures.json`, `kind: "platform"`, `platform: "windows"`, eight entries named
`wallpaper <light|dark> <code|table|details|diagram>`, each carrying the control-run numbers rather
than a promise.

## 11. The `199647a5d` baseline: one timing budget and one non-nullable toolbar

The seven commits between `e15df5485` and `199647a5d` added iOS native selection menus, the world-book
copy/batch transfer, macOS notarization, and the commit that commits both lockfiles. The full suite on
that tree surfaced two test-side defects, neither a product bug, and **no new golden failure**: the
eight registered cases still fail with the same magnitudes (2.07/1.46/1.35/0.71 light,
2.04/1.45/1.34/0.70 dark), which is the control run's own fingerprint. Those baselines were afterwards
regenerated on the CI image (§12), which moved the Windows percentages but not the finding.

| test | how it fails | disposition |
|---|---|---|
| `test/shared/widgets/app_selection_area_test.dart` › the three Reply cases | three `unnecessary_non_null_assertion` warnings under `dart analyze --fatal-infos`. Upstream replaced `AdaptiveTextSelectionToolbar.buttonItems` with its own `AppTextSelectionToolbar`, whose `buttonItems` is `required` and non-nullable, so the `!` the fork's tests wrote became redundant. | repaired — the `!` dropped, nothing else |
| `test/features/migration/migration_app_test.dart` › mobile retry does not export an already saved backup again | failed exactly once in 10063 tests: `_waitUntil` polled 100 × 10 ms — a 1 s budget — for file IO (export the backup, delete the temporary copy) that a loaded machine does not finish in time. The file passes alone, 7/7. | repaired — a 15 s deadline around the same condition |

The migration case is §9a's shape one level up: the assertion was right and the *budget* was tuned on a
quiet machine, exactly like the 2 s interleave window in §10. The helper still asserts the condition,
so a genuinely stuck retry fails — it just fails for its own reason instead of for load.

Two counts moved without a failure: the skip count goes 62 → 65 because the three
`test/tool/macos_signing_test.dart` cases are `skip: !(Platform.isMacOS || Platform.isLinux)`, and the
runtime of the suite grows with upstream's six new test files.

## 12. The CI image is a platform too: five browser cases and eight pixel fixtures

The first `pr-check.yml` run that got past `dart analyze` (it had been red on format, then on analyze,
since the `e15df5485` landing) reported **13 failures on ubuntu-24.04** that never appear on Windows.
Neither class was caused by the re-base; both arrived with the baseline and had simply never been
observed, because no run had reached `flutter test` since:

| test | how it fails on ubuntu-24.04 | disposition |
|---|---|---|
| `browser_library_test.dart` › `bookmarks\|history\|downloads ignores native page progress but refreshes its entries` (3), `browser_scroll_configuration_test.dart` › `browser start and independently pushed management pages have no stretch decoration`, `browser_navigation_test.dart` › `card tab is selected for dock and full page; closed tab falls back` | `UnsupportedError: browser_platform_unsupported` from `BrowserService._engine`: the browser exists for Android, iOS, macOS and Windows only, and these cases mount a page (or `initialize()` a service whose engine gate still runs even with an injected factory). | repaired — `BrowserService.platformSupported` states the platform rule once, `isSupported` derives from it, and the five cases skip where there is no engine. Every other browser test still runs everywhere |
| `test/goldens/markdown_backdrop_golden_test.dart` › all eight | `Pixel test failed, 1.41 %–2.24 %` — the PNGs were generated on a machine whose font stack differs from the runner, so they matched neither this machine (0.70–2.07 %) nor CI. `frosted_surface_golden_test.dart`, whose baselines came from the runner, passes in both places. | repaired — regenerated **on ubuntu-24.04** by a one-off `workflow_dispatch` job (`flutter test --update-goldens`, artifact, copied in, workflow deleted), so CI now compares against its own image; Windows still differs (0.67–2.07 %, see §10) and stays registered |

The lesson is the one §10 already carries on the Windows side, made symmetric: **a pixel fixture belongs
to the image that produced it.** A golden that fails everywhere is not a platform failure to register —
it is a fixture that was never generated where it runs. And a test that mounts a platform service has
to ask that service's platform rule before it runs, or the CI's operating system becomes an implicit,
untested input.


## 13. The `a02ee457a`..`3924a5d0e` baselines: genui fixtures and the browser engine are Windows-host failures

The replay onto `a02ee457a` (2026-10-25), finished on `3924a5d0e` when upstream advanced again
while the gates were running, brought two upstream feature lines that this machine had
never run: the generated-UI component set with its golden fixtures, and the embedded browser's
native engine. Both are green on CI (`ubuntu-24.04`) and red here, and neither is a Cuplivo change -
the control runs below are what says so.

| test | how it fails on Windows | disposition |
|---|---|---|
| `test/goldens/genui_*_golden_test.dart` (241 cases), `tool_permissions_golden_test.dart` (8) | `Pixel test failed, 0.34 %-4.33 %`. The fixtures are new with this baseline - `git ls-tree 199647a5d test/goldens/baselines/genui` is empty, `a02ee457a` has 235 PNGs - and were generated on the CI image. `test/goldens/failures/<case>_isolatedDiff.png` shows the diff is glyph-shaped over every text run with no layout difference: Skia's text rasterisation, the same class as §10. | registered, `kind: "platform"` |
| `browser_native_engine_test.dart` (63 of 64) | `UnimplementedError: addDevToolsProtocolEventListener is not implemented on the current platform`, thrown from `NativeBrowserEngine._installWindowsDialogs`, which `_onCreated` calls under `Platform.isWindows`. In a `flutter test` process that platform is the host, so the real plugin channel is reached and the method it lacks throws; on ubuntu the branch is skipped and the suite drives its fakes. | registered, `kind: "platform"` |

Both were proved with a control run at upstream's own tip, `05506b840`, in a clean worktree
(`git worktree add`, `flutter pub get`, the same file): `flutter test test/goldens` reports
**2 passed, 251 failed** there and here, with the *same* percentages (dark inputs 2.05 %/10811 px on
both, light table 3.46 %/24287 px on both), and `browser_native_engine_test.dart` reports
**1 passed, 1 skipped, 63 failed** on both, with the same `UnimplementedError` 126 times. That is the
fingerprint §10 describes: a registry entry is a claim about the platform, and the claim is only
worth the control run behind it.

One caveat worth writing down rather than re-discovering: four `browser_native_engine_test.dart` cases
have a `:` inside their own description (`same-document back/forward settles loading (same URL: ...)`),
and the local registry's name matching will not key them in any spelling that was tried - the plain
form, the reporter's `>` rendering, or the truncated prefix. They stay the only `new` entries a local
run reports (4 of 2900+), they fail identically at `05506b840`, and CI does not read this file at all
(it is gitignored, `/.toolbridge/`), so the exception costs a sentence of interpretation and nothing
else. If the file format is ever revisited, four cases with a colon in the name are the test corpus.

Two fork-owned `pubspec.yaml` lines had to be put back by the replay, and neither is a platform fact:
the version (upstream's `1.3.1+80` had overwritten `4.3.0+6`) and `assets/app_icon_about.png`, which
the desktop tray, both About pages and `test/desktop/app_mark_assets_test.dart` need declared. That
test loads the mark through `rootBundle`, so a dropped asset line fails it at runtime rather than at
compile time - see the record in `docs/rebase-runbook.md`.


## 14. The `4671dbe48` baseline: upstream retired the golden layer, and two Windows-host failures joined the list

Upstream advanced again while this pass's gates were running, and one of the six commits
`3924a5d0e..4671dbe48` changes what this file has to say: `ccd0815e9` ("test: remove screenshot
goldens and fix Linux browser checks") **deletes** `test/goldens/` — the nine golden test files and
all their PNG baselines. 259 of this file's registry entries named cases in those files.

Dropping them is not a lost registration; it is the same conclusion reached at the source. Those
entries existed because a pixel fixture generated on `ubuntu-24.04` cannot be compared against this
machine's Skia, and a fixture that fails everywhere was never generated where it runs. Upstream's
answer is to stop comparing pixels across platforms; the registry's answer was one entry per case.
With the suites gone there is nothing left for the fragmented answer to name, so the 259 entries were
retired in this pass — a registry entry is a claim about a test that exists, and `flutter test` cannot
fail a file that is not in the tree.

What survives, unchanged and re-proved in a control worktree at `05506b840`, is the embedded browser
engine (63 of 64 cases, `UnimplementedError: addDevToolsProtocolListener ...` — see §13), plus the four
case names the local registry cannot key. Two cases joined the list in this pass, each proved the same
way — a control run at upstream's own tip, same file, same assertion:

| test | how it fails on Windows | control at `05506b840` |
|---|---|---|
| `storage_image_usage_test.dart` › classifies rendered Markdown images without treating code samples as uses | `Expected: StorageImageKind:<StorageImageKind.chat> Actual: <null>`, reason `inline-code.png`. The classifier keeps *resolved* reference paths in a `Set<String>` while the listing hands back the on-disk spelling, so on a case-insensitive filesystem one file can occupy two spellings and the chat-use lookup misses. Upstream runs that suite on Linux only. | identical failure |
| `browser_page_card_test.dart` › completed preview loads its saved file while the next group stays live | `PathAccessException: Deletion failed, path = ...browser_card_snapshot_<hash> (errno = 32)` from the test's own teardown at line 414: the preview's read handle is released after the test deletes its snapshot directory, which Windows refuses while a handle is open (`Linux` unlinks it happily). | identical failure |

Both are the platform's, not the merge's: neither file has a Cuplivo commit in it, and both fail at a
tip that has none of our code. The registry therefore stands at **70 entries** — 68 browser-engine
cases and these two — down from 320, and the drop is upstream's, not a cleanup.


## 15. The sync suite's panel cases never settled, and cost ten minutes each — fixed

`test/core/services/sync/sync_engine_integration_test.dart` holds 159 cases, 14 of them
`testWidgets`. Eight of those never reached `pumpAndSettle`'s quiet state; each one then failed on
the *widget-test deadline* rather than on an assertion, which is why the reported error names no
expectation and why the file alone took **106 minutes** and reported **151 passed, 8 failed**. That
one file was the whole reason a full local suite needed two hours instead of twenty-five minutes.

The eight: `a hand-typed code announces the device it paired with`, `a peer card says how long ago,
and one tile per address`, `the address repair stores the bare host, like pairing does`, `the delete
gesture in the detail is what asks for the delete`, `the address detail is a sheet on a phone and a
dialog on a desk`, `a peer card renders its outcome as chips, not one joined line`, `a settled session
that moved nothing reads as up to date`, and `a card shows the online dot and the first-sync warning`.

**They were not the re-base's damage**, and the proof is that there is nothing left to compare: the
whole `lib/features/sync/` tree, `lib/shared/widgets/animated_progress_bar.dart` and every other
widget those cases drive are byte-identical at `d28bc1cbb` (the old fork tip) and at the replay's tip,
and the test file itself differs only by the pinned-SDK reformat — `git diff backup/master-d28bc1cbb
HEAD -- lib/features/sync test/core/services/sync/sync_engine_integration_test.dart` prints 10
insertions and 7 deletions, all of them line wrapping. The failure was a property of the fork's own
sync UI, which is also the most likely explanation for the previous pass's unexplained
`SyncProvider`-panel cases.

### Why it hung, in two layers

**One: a widget that keeps a frame scheduled.** `pumpAndSettle` loops until *its* deadline (ten
minutes) expires, and the pairing dialog never lets it settle — the countdown
(`sync_pairing_dialogs.dart:94`) is a `Timer.periodic` that calls `setState` every second, and the
panel's indeterminate bar (`animated_progress_bar.dart:75`) is an
`AnimationController.repeat(reverse: true)`. Either one on screen is enough, and neither is what
those cases assert on.

**Two: a teardown awaited across the fake clock.** Fixing the first layer moved the hang, it did not
remove it: `_Side`'s stores close for real, and `ChatService.close()` waits on drift's own shutdown —
a future the widget test's fake clock never advances. Awaiting it in the body deadlocks the case
without failing it, and the database it leaves open is what wedged *every case after it*: those hung
inside the next case's `_Side.start`, which is why one stuck case used to cost eight deadlines. A
`debugPrint` bisection through the first of the eight named the exact line — the body reached
`provider.dispose()` and never reached the `chatService.close()` after it.

### The repair

`pumpPanel` — a bounded `pump` loop, 20 frames of 50 ms — replaces `pumpAndSettle` in the five cases
whose dialog never settles; `closePanel` runs the teardown inside `tester.runAsync`, so the close
happens on the real event loop. Both live next to the test's other helpers, with the mechanism
written down where the next reader will find it.

Measured on this machine, Windows, Dart 3.13.0:

| | before | after |
| --- | --- | --- |
| the file alone | 106 min, 151 passed, 8 failed | **4 min 08 s, 159 passed** |
| one of the eight, alone | 10 min deadline, no assertion | 1 s, passes |
| a full CI run | 89 min, `11516 passed, 10 failed` (8 of them these) | — |

It is not a registry entry, and it never could be: an entry would have to be true on CI too, and a
hang is a property of the test's own clock handling rather than of the platform.

## 16. Two failures in the `b1702b3a9` full run that the baseline did not cause

The full suite at the replayed tip (the sync suite held aside, §15) ended at **11 248 passed, 70
skipped, 67 failed**. Sixty-five are the registered platform set: 63 in `browser_native_engine_test`,
`storage_image_usage_test`'s inline-code classification and `browser_page_card_test`'s teardown. The
other two were new, and neither is the baseline's:

- **`backup_encryption_test`: "cancellation during key derivation never publishes output"** failed in
  its `tearDown`, not on its assertion — `PathAccessException: Deletion failed … errno = 32` on the
  case's temporary directory. `encryptFile` runs in an isolate, and on cancellation that isolate can
  still hold the file it was writing for a few milliseconds after the future completes; Windows will
  not remove a directory that is still open. The repair sits in the test, where the race belongs: the
  removal retries for up to 20 attempts at 25 ms, and the case then passes alone.
- **`search_request_logging_test`: "search and usage requests are written to the common request log"**
  failed once inside the full run and passed alone. It is a file-logging case, and the full run is the
  only place it meets dozens of other suites' writers; there is no registry entry because an entry
  would have to be true on the CI image as well, and nothing here can show that.

Both were paid for on the spot rather than carried as known failures: an entry that names a case which
passes on the next run is worse than none, because the next pass reads it as evidence.

## 17. The `60e032b59` baseline: 75 Windows failures, four mechanisms, and 72 Android cases CI never ran

The landing's first full run ended at **12 250 passed, 72 skipped, 75 failed**. The first draft of this
section grouped them by surface ("browser engine", "desktop drag", "two §14 entries") and blamed the
platform for each. Two of those three attributions were wrong, and the fourth group was not Windows
business at all. What the 75 actually were:

| cases | what it was | repair |
|---|---|---|
| 63 `browser_native_engine_test` | **the test's own fake platform interface.** `NativeBrowserEngine._onCreated` calls `addDevToolsProtocolEventListener` only under `Platform.isWindows` (`browser_native_engine.dart:387`) and `_initialize` awaits the resulting future (`:345`); the fake `_Controller` overrode a dozen methods but not that one, so the platform interface's default `UnimplementedError` failed engine creation before any assertion ran. Linux never reaches the branch, which is why CI could not see it. | the fake now records the listener and answers `callDevToolsProtocolMethod` |
| 6 `home_selection_back_test` | `window_manager` 0.5.2 probes `isFullScreen` at the head of `startDragging` on Windows; the mock channel answered `null` and the typed `Future<bool>` await threw before the invoke. | answer `false`, the repair §10 already records for `macos_window_drag_area_test` |
| 1 `storage_image_usage_test` | **not** the classifier, which the earlier draft blamed. A probe printing both strings showed `entry.path` and the fixture's `File.path` differ only in the last separator — `StorageImagesFixture.file` builds `File('${root.path}/$path')`, so the listing's native spelling and the fixture's literal disagree. | `p.equals` instead of `==`, the §9a-2 shape |
| 1 `browser_page_card_test` | the teardown deleted the snapshot directory while `FileImage`'s `ImmutableBuffer.fromFilePath` still held the file mapped; Windows refuses to unlink a mapped file (`errno 32`) where Linux does not. A probe named the locked entry (`images\mcp_img_<uuid>.png`), which is what ruled out the preview downloader and the snapshot writer. | evict the image cache, delete deepest-first, assert the mapped snapshot is the only file left |
| 3 `android_ime_selection_test` | the cases never declared `TargetPlatformVariant.only(TargetPlatform.android)`, so `AndroidImeSelection.install()` returned before registering the handler; and even with the variant a Windows host's legacy raw-key bridge reports the host's data class, not `RawKeyEventDataAndroid`, which is the only class the guard accepts. | variant declared on all four, `skip: !androidKeyData` on the three extension cases — the suite still runs on ubuntu |
| 1 `conversation_files_panel_test` | the panel hands back its own canonical spelling of the host path (lowercased where the filesystem is case-insensitive) while the expectation was `p.join(root, …)`. | `p.equals` |

Final state: **12 322 passed, 75 skipped, 0 failed** — and 75 is not a regression, it is the three IME
cases plus the 72 that were already skipped.

The first full run *after* those repairs ended at 12 321 passed, 75 skipped, **1 failed**, in a case
none of the above touched: `migration_app_test`'s "mobile retry does not export an already saved backup
again". That is the fifth mechanism, and the one most likely to come back:

| case | what it was | repair |
|---|---|---|
| 1 `migration_app_test` | the failed stage renders the retry button before the page is ready to accept it: the widget is built with `onRetry: _busy ? null : _retry` and `_busy` clears only after `await _deleteTemporaryBackup()`, which is real file IO. The test waited for the retry **icon** with 20 × 50 ms of *fake* time, so it could hand back a rendered-but-disabled button and `retryButton.onTap!()` threw on the null. | wait for a *tappable* button: `_waitForEnabledButton` tolerates a missing icon and runs on the 15 s real-time deadline `_waitUntil` already uses |

Proved by injecting `await Future<void>.delayed(const Duration(seconds: 2))` between the delete and the
`_busy` reset: the old wait reproduced the null-check failure 1/1, the new one passed, and the
injection was reverted byte-exact (sha256 `bd1ee7de…`).

The Android suite needed its own look, and the first thing it taught is that `pr-check.yml` runs **no
Gradle task at all** — the earlier claim in this section that CI compiles these tests was wrong. So
`:app:testDebugUnitTest` is a local gate, and it stood at **324 run, 72 failed**:

| cases | what it was | repair |
|---|---|---|
| 50 `OAuthLifecycleTest` | the fixture still spelled upstream's callback scheme, `psyche.kelivo://mcp-oauth-callback/…`, while the manifest registers `com.cuplivo.cuplivo` and `OAuthHandler.CALLBACK_SCHEME` matches it. **A protocol string the identity sweep missed, and it fails on every host** — not a Windows failure at all. | the fixture uses the registered scheme; the `EXTRA_REDIRECT_SCHEME` expectation now derives from it |
| 4 `ProotArgvTest` | the argv carries host-absolute paths, so a `/nativelib/libproot_exec.so` golden and a `-r /rootfs` literal are POSIX claims: on a Windows JVM `/nativelib` is drive-relative and `File(...).absolutePath` returns `D:\…`. | golden, working directory, `PROOT_LOADER`, `TMPDIR` and `-r` all derived from the same `File`s |
| 17 across `EnvironmentDirectoryCleanerTest`, `RootfsInfoTest`, `RootfsCertificatesTest`, `TarPathEscapeTest`, `WorkspaceDirectoryPathsTest`, `WorkspaceDocumentsProviderTest`, `WorkspaceDirectoryAccessTest`, `ExecShutdownTest`, `MountWriteGuardsTest`, `ProotArgvTest` | these fixtures *are* the Android filesystem: they create symlinks, set `r-x` modes, execute `/bin/sh`, and spell `/storage/My Notes` as an absolute host path. None of those primitives exists on Windows. | `PosixHost.assumeFileSystem()` / `assumeShell()` at the head of each case: skipped on Windows, unchanged on POSIX |
| 1 `IncomingShareHandlerTest` | the private-root guard compared with `startsWith("$privateRoot/")` — a `/` frozen into the rule — so a `file:` URI into the app's own data directory was accepted on Windows. | `File.separator`, which is identical on Android and correct on every host |

Three lessons worth carrying into the next re-base:

- **A control run proves the failure is not yours; it does not prove the mechanism.** The 63 browser
  cases and the `storage_image_usage` case were each reproduced at a baseline tip and each given a
  platform explanation here, and both explanations were wrong. Print the actual values before writing
  the entry.
- **A suite CI never runs is a suite that rots.** The Android tests had been drifting since the fork's
  own rebrand — 50 cases against a scheme the app no longer registers — and nothing was going to say so.
- **A wait on fake time cannot cover real file IO.** `pump(Duration)` advances the clock, not the
  filesystem, so a fixed number of pumps is a wait on nothing: the widget's own `await` completes on
  the real event loop, outside the test's count. Wait on the state the test is about to use — the
  button being enabled — rather than on a proxy for it (the icon), and give that wait a real-time
  deadline.

## 18. The `4a7da9b6f` baseline: twelve commits, six conflict stops, and three wounds of the replay's own making

Upstream moved twelve commits (`60e032b59..4a7da9b6f`, 78 files, +4 678 / −355) and published
`v1.3.3` and `v1.3.4` in the same window. `v1.3.2` is `b1702b3a9` — the *previous* baseline — so
upstream's tags now track `master`, which retires the "its tags are older than ours, so master is the
live line" reasoning that had justified following `master` in the first place. The fork follows
`master` because upstream releases from it, and `AGENTS.md` says so now.

**The forecast was right about files and wrong about units.** Before the replay, the 78 incoming files
were intersected with the fork's 2 026: 36 overlap, and the ranking within them (browser engine +442,
`main.dart` +49, the chat repository +10/−5, the ARBs, `file_browser.dart` +98) predicted the shape
correctly. What it over-predicted was *stops*: 25 of the 42 units were said to be at risk, and 6
actually needed a hand:

| unit | what stopped it |
|---|---|
| `371283109` identity | 21 blocks: four ARBs, three generated l10n files, six import lists, the engine's scheme literal, the workspace host |
| `0dde91463` rebuild | `message_generation_protocol_test.dart` as a whole-file conflict; upstream's 65-line delta is the side to keep |
| `a3114c3ac` #1046 | the engine's `resourceCustomSchemes` hunk, already resolved to its final shape |
| `399132306` group-chat | the ARBs, where upstream's 18 new keys sit in the same region as the unit's 38 |
| `ea264ffc0` release | `pubspec.yaml`'s version line (`4.5.0+8` wins) |
| `06510326d` l10n regen | the three generated files, resolved by regenerating rather than merging |

Everything else — including `main.dart`'s browser-workspace wiring against the fork's own startup
block, and the chat repository's +614/−206 rewrite — auto-merged. The identity unit is why: it rewrites
whole files, so an upstream edit inside one of them is *absorbed* by the fork's side rather than
conflicting with it. Overlap rank over-predicts stops by roughly 4×.

**Three things the forecast got wrong in the fork's favour.** Upstream's `keepOpen` selection-menu fix
and its two new Android cases did *not* need porting to `com/cuplivo/cuplivo/`: git's rename detection
carried the modification across the identity unit's rename, so the fix arrived with the file. The
browser-engine test fake needed no rework — `dart analyze` was clean and all 65 cases passed. And none
of the six new Windows-facing test files (`windows_explorer_test`, `browser_workspace_app_test`,
`workspace_app_storage_test`, the two integration tests, the `.cpp` under `test/native/` that no
harness in this tree compiles) failed for a platform reason.

**The wounds, all of them the replay's own:**

| symptom | cause | repair |
|---|---|---|
| 6 files still importing `package:Kelivo/` | the identity sweep renames what existed at `60e032b59`; files the twelve new commits *add* never pass through it | rename them in a tail commit, then `dart analyze` — the runbook's §"Damage the replay left" row, third time |
| `browser_native_engine.dart` unparsable, 90 analyzer errors | the identity hunk ends at `resourceCustomSchemes`, and upstream's new block arguments (`blockNetworkLoads`, `useShouldInterceptRequest`, `contentBlockers`) pushed the constructor's closing `)` *outside* the hunk. "Ours plus theirs" therefore kept a `)` that upstream's code no longer has | delete the one line |
| `message_generation_protocol_test.dart` began with a line of a test body | the identity conflict on that file was a whole-file block; the resolution helper kept "lines theirs has that ours lacks" by prefixing them, which for a whole-file block puts a body line above the imports | restore upstream's file with only the package rename applied |
| `browser_workspace_app_test` failed: host not `.kelivo.invalid` | the identity sweep branded `ws-<digest>.kelivo.invalid`, which was harmless while it matched nothing outside its own builder. `4a7da9b6f` coupled it to `isInternalHost`'s regex and to a new test assertion — a half-branded origin, the same trap as the `kelivo` scheme | revert the host to `kelivo`; `git grep cuplivo.invalid` prints nothing |
| two `backup_encryption_test` cases timed out at 30 s | pure-Dart pointycastle over megabyte vectors: 39 s and 19 s measured alone, so the package default expires as soon as the rest of the suite competes for the CPU | `@Timeout(Duration(minutes: 2))` on the file |
| `mcp_provider_remote_session_test` lost its teardown | the §4 entry, unmasked now that the local registry is empty: a client still reading when the case ends makes the mock server's forced close raise `Connection closed while receiving data` | tolerate `HttpException`/`SocketException` in the harness's `close()` — a registry entry replaced by the repair it stood in for |

Two lessons, both about resolutions rather than about upstream:

- **A whole-file conflict block is not a list to prepend to.** The helper that merged import lists
  across the identity unit assumed the block was a list of imports; on one file it was the entire
  file, and "add what ours lacks" put a statement above `import 'dart:convert'`. `dart analyze` is
  what caught it — nine thousand passing tests would not have, because the file's own cases had
  already been skipped by the parse error.
- **A hunk boundary is not a semantic boundary.** Git split the settings literal where the *old*
  text ended, which was one argument before upstream's new block began. Resolving "ours + theirs"
  inside that boundary produced a file that read correctly and compiled as nonsense.

**The three full runs**, in order, against a tree that only ever gained the repairs above:

| run | duration | result | what failed |
|---|---|---|---|
| 1 | 23 m 33 s | 12 363 passed, 75 skipped, **3 failed** | the pseudo-host (1), the crypto vectors timing out at 30 s (2) |
| 2 | 24 m 13 s | 12 365 passed, 75 skipped, **1 failed** | the MCP harness's teardown (the §4 entry) |
| 3 | 34 m 31 s | **12 366 passed, 75 skipped, 0 failed** | nothing |

The third run is the slowest of the three and still clean, which is the point: both remaining failures
were load-shaped, and both are now repaired rather than registered.

## 19. The `4857da608` replay: two full runs, two different flakes, and a per-commit l10n gate

The 23 units were replayed onto `4857da608` — `v1.3.5` plus the three commits upstream published
while the previous landing was being pushed — and this pass moved the l10n into the units
themselves, so `translate.py check` is green at all 23 rather than at the tip only. The conflict
surface was 16 files (12 of them generated output, regenerated rather than merged) and the tail
carried one residue: the PDF move's old selection route, reported by the first `dart analyze` of
the finished series as six `undefined_named_parameter` errors. The runbook's "Verification of the
`4857da608` replay" has the full account.

**Gates.** `translate.py check` 0 pending in all four translated locales and `desiredFileName.txt`
`{}`; `dart analyze --fatal-infos lib test integration_test` clean in 44 s; `dart format
--output=none --set-exit-if-changed` 2 657 files, 0 changed; `flutter gen-l10n` idempotent.

**The two full runs, and neither was green for the same reason:**

| run | duration | result | what failed |
|---|---|---|---|
| 1 | 16 m 15 s | 13 344 passed, 79 skipped, **1 failed** | `search_request_logging_test`: `tearDown` could not delete its temp directory — `errno 32`, the request logger's write still holding it |
| 2 | 19 m 53 s | 13 344 passed, 79 skipped, **1 failed** | `message_list_view_image_anchor_test`: "A Timer is still pending even after the widget tree was disposed", a 120 ms one-shot from `TtsProvider._ensureBound` |

Both files are byte-identical to the pre-replay tip, and both pass alone — 1 test and 5 tests
respectively — so neither is this replay's defect. They are the §16 shape again: the failure needs
the rest of the suite competing for the machine, and the run reports it in whichever case lost that
race.

**The first is repaired, and the repair is a wait for a handle the test can name.** Disabling the
logger stops the next write, not one already in flight, so the directory can still be open when
`tearDown` runs. It now calls `deleteDirectoryWhenReleased` from `test/support/` — the helper the
image and backup tests already use — which retries for a bounded 20 × 50 ms and rethrows a leak that
never clears. It did not recur in run 2.

**The second is recorded, not patched.** The pending timer belongs to `TtsProvider`, a provider the
tree mounts rather than something this test sets up, and it fires 120 ms after the frame that binds
the TTS engine. Under load that bind lands in a later frame than the case's last `pump`, and the
tree is disposed first. A repair would be "pump past the timer at the end", which is a wait on a
timer the test does not own and cannot prove it has drained without the full run that produced it —
and unlike the request-log case there is no handle whose release can be waited for. Registered here
as load-shaped rather than in `.toolbridge/known-failures.json`, which is for platform claims proven
at upstream's tip.

## 20. The `885be3b2e` baseline: 195 Dart failures and 75 Android ones, and the eight lines of product code behind them

*Historical record of the `885be3b2e` landing. At `04979dbdf`, upstream's image downloads honor the
app proxy (the `workspaceImageFindProxy` seam and direct guard are gone), and the storage delete flow
no longer re-reads `_usageReady` after the dialog. Section 21 records the current baseline and its
controls.*

The replay's first full run on this machine ended at **13 693 passed, 102 skipped, 195 failed** across
46 files. The Android unit suite — which `pr-check.yml` never runs (§17) — was worse: it did not even
compile, and once it did, **325 tests, 75 failed, 1 skipped**.

The Dart pass is not a diagnosis from scratch: **41 of those 46 files carry a v1.3.7 delta in
`git diff e0832d2b4 c4accaeff`**, so the fork had already met and repaired every one of them on the
previous baseline. Partitioning by whether *upstream* also touched the file at v1.3.8 is what decides
how the repair travels:

| partition | files | how the repair is applied |
|---|---|---|
| upstream did not touch it at v1.3.8 | 24 | `git restore --source=c4accaeff` reproduces the repaired file verbatim. Two of the 24 were reverted instead: their v1.3.7 version also carried the *next* unit's tests (`WorkspacePaths.canonicalHostPath`, `replaceMessageAssetReferences(conversationId:)`), which do not exist until that unit lands |
| both sides touched it | 20 | the repair is re-applied by hand on top of upstream's version, so v1.3.8's own test changes survive |
| new or rewritten at v1.3.8 | 4 | nothing to replay — `startup_database_admission`, `chat_image_generation_service`, `storage_chat_image_removal`, `media_creation` |

The first triage, by the error a case reported: **68** the embedded browser engine, **40** `errno = 32`,
**21** a path spelling, **16** `Bad state`, **7** the window manager, **6** an expected throw, and 37
that had to have a value printed before they could be named at all. That last group is the rule, not a
gap.

**The Dart mechanisms, as they turned out:**

- **The browser engine was the test's own fake platform controller, not the platform.** `67` cases:
  `NativeBrowserEngine._onCreated` calls `addDevToolsProtocolEventListener` only under
  `Platform.isWindows`, and the fake `_Controller` in `browser_native_engine_test` overrode a dozen
  methods but not that one, so engine creation died in the platform interface's default
  `UnimplementedError` before any assertion ran. §17 reached the same conclusion for the 63 cases of
  the earlier baseline; this pass only had to re-apply it (69 passed, 1 skipped).
- **`errno = 32` is a handle, and the test can usually name it.** The teardowns now call
  `deleteDirectoryWhenReleased` from `test/support/` (§19's helper). Six sites cannot win the unlink at
  all — the harness keeps its reader or database open past the test — and there the helper's
  `keepLockedLeftovers` is used, with a comment at each site naming what holds the handle.
- **A path is spelled two ways and the assertion has to say which.** `p.normalize` / `p.canonicalize`
  around the *assertion*, `p.join` in the *fixture*; never at the entry, which is what the recycle bin
  and the attachment-usage map compare. `storage-image-`'s widget key is the one place both sides have
  to agree, so both sides normalize it.
- **The window manager answers `false`.** `home_selection_back_test` and `browser_desktop_layout_test`
  mock the channel and let `isFullScreen` return `null`, which the typed `Future<bool>` await rejects
  before `startDragging` is ever invoked.
- **The platform a test runs on can be the shell.** `view_image_test`'s guard refuses a download when
  the environment routes through a proxy — which is correct, and fatal on a machine that exports
  `HTTP_PROXY`. `workspaceImageFindProxy` is the seam: production resolves it from the environment,
  the test points it at `DIRECT`, and the case that *is* about proxy routing still sets its own answer.
- **`dart:io` and a database can be waited for; a fake clock cannot.** `media_creation_test`'s preview
  and several image flows needed `runAsync` + a real delay rather than `pumpAndSettle`.

**Eight lines of the baseline's own code had to change, and none of them is a test compromise:**

1. `ComposerDraftStore.releaseReplacedFiles` looked its private copies up under
   `SandboxPathResolver.fix(raw)` while `ownFile` registered them under `resolveForIo(raw)`. On Windows
   `fix` rewrites a drive path's separators to `/`, so the two spellings named the same file and the
   lookup missed: **an external image's private copy was never released on Windows**. The lookup now
   accepts both spellings.
2. `StorageSpacePage`'s image tile key is normalised, for the reason §(v1.3.6) gives about keys.
3. The same page's delete confirmation re-read `_usageReady` *after* the dialog returned. The page
   refreshes its report while the dialog is open, and a report whose `isInUse` is still unknown makes
   that reading `false` — so a confirmed deletion was dropped silently, with no toast and no delete.
   The gate belongs to the method's entry, where it already is; the delete itself re-checks every path
   against the live usage data.
4. `supplementalMediaRefs` deduped `userPaths` against the message's own refs by raw string. The same
   attachment arrives as `file:///…` on one side and a native path on the other, so it was uploaded
   twice — two `input_audio` parts where the case expects one. Both spellings are now remembered.
5. `StorageContentsList`'s creation drill opened the artwork lightbox only when
   `resolveForIo(item.path) == file.path`; that raw `==` never matched on Windows, so the artwork
   opened in the generic file preview — which has no More action at all, which is why the case looked
   like a missing toolbar. It compares with `SandboxPathResolver.dedupeKey` now, the codebase's own
   Windows-aware identity for a media source.
6. `StorageAttachmentUsage.deleteUnusedFiles` now retries a Windows unlink that fails with
   `ERROR_SHARING_VIOLATION` (32) or `ERROR_LOCK_VIOLATION` (33), 25/50/100/200/300 ms, then rethrows.
   The retry sits inside the writer transaction that vetted the path, so no invariant moved and the
   budget is bounded (≤675 ms, and only when a file is genuinely held).
7. `OAuthHandler.CALLBACK_SCHEME` / `CALLBACK_HOST` widened from `private` to `internal`, so the
   Android fixture derives both from the registered values instead of restating them.
8. `IncomingShareHandler`'s private-root guard used a frozen `"$privateRoot/"`; it uses
   `File.separator`, which is `/` on Android and correct on every host.

**The Android suite, which CI never runs, was a second front.** It did not compile: `FileSaveEngineHandoffTest`
spelled the application class `CuplivoApplication` in six places and `KelivoApplication` in the seventh,
while the class has always been `KelivoApplication` (the identity spec keeps that name deliberately).
The same six-to-one split exists at `c4accaeff`, i.e. the file has been unbuildable since it was
written, and nothing said so because `pr-check.yml` runs no Gradle task. After it compiled, the 75
failures were four mechanisms:

| cases | what it was | repair |
|---|---|---|
| 52 `OAuthLifecycleTest` | the fixture still spelled upstream's callback scheme, `psyche.kelivo://…`, which `OAuthHandler.validRedirectUri` rejects — the identity moved the scheme and the fixture did not follow | the fixture derives scheme and host from `OAuthHandler`, so a second literal cannot drift again |
| 21 across ten workspace classes | these fixtures *are* the Android filesystem: they create symlinks, set `r-x` modes, run `/bin/sh`, and treat `/storage/My Notes` as an absolute host path. None exists on a Windows JVM | a new `PosixHost.assumeFileSystem()` / `assumeShell()` (the helper §17 prescribed, which this line never had) skips on Windows and changes nothing on POSIX, so ubuntu still runs every case |
| 1 `IncomingShareHandlerTest` | item 8 above — a `/` frozen into a rule | `File.separator` |
| 1 `FileSaveEngineHandoffTest` | `open_filex` calls `FileProvider.getUriForFile` outside its own try/catch, and that class runs with `manifest = Config.NONE`, so the harness has no provider and the plugin throws before launching | a `FileProviderAuthority` shadow in the class `@Config` answers `getUriForFile` with the URI the real provider would build; every assertion stays |

Final Android state: **325 tests, 0 failed, 22 skipped** (one pre-existing skip plus the 21 conditional
POSIX ones).

**Four lessons worth carrying into the next re-base:**

- **A control run proves the failure is not yours; it does not prove the mechanism.** Item 1 is the
  shape: the fix looked obvious and was wrong in a way only printing both strings showed
  (`resolveForIo` returned `C:\…/picked.png`, `fix` returned `C:/…/picked.png`). And item 6 was found
  by falsifying a confident theory: the storage-page delete was blamed on "the decoded image keeps the
  file mapped", a probe that painted, cached and listened dropped the file fine, and instrumented
  timings showed an in-flight `readAsBytes` of the same file spanning the unlink. Neither a control run
  nor a plausible story is a mechanism; a timeline with timestamps is.
- **A test's platform is not only `Platform.isWindows`.** The proxy in the shell, the drive the working
  directory is on, and whether `bin/cache` is writable are all part of the environment a case runs in.
- **Two spellings of one key is a defect wherever it appears.** The composer store, the storage tile
  key, the media-ref dedupe and the artwork lookup were four independent instances in one pass; the
  guard is "one choke point for the key", which is a grep, not a memory.
- **A suite CI never runs is a suite that rots, and a suite that does not compile is worse.** The
  Android tests had been drifting since the identity pass — 52 cases against a scheme the app no longer
  registers, a class name nothing resolves, and 21 cases for a filesystem only CI's image has. §17 said
  this once; this pass found the same suite in the same state, which is the argument for running
  `gradlew :app:testDebugUnitTest` in the local checklist even though CI does not.

**Gates.** `dart analyze --fatal-infos lib test integration_test tool` clean; `dart format
--output=none --set-exit-if-changed` 2 805 files, 0 changed; the root suite at the tip:
**13 883 passed, 107 skipped, 0 failed**; `gradlew -p android :app:testDebugUnitTest` → `BUILD SUCCESSFUL`, 325 tests, 0 failed,
22 skipped; `dependencies/markstream` `flutter test` green.

## 21. The `04979dbdf` baseline: 22 first-pass failures, one CDN hang, and the controls behind the repairs

The replay onto v1.3.10 was exercised with six full-suite runs on this machine. The first, with the
unit's carried repairs applied, stopped before its summary at **14 706 passed, 114 skipped, 22 failed**
and then hung in `test/zhipu_layout_parsing_api_test.dart`; the file's last case was fetching
`https://cdn.bigmodel.cn/static/logo/introduction.png` in `userImagePaths`. The second had
**14 731 passed, 114 skipped, 1 failed**: `storage_space_images_test.dart`'s image-filters case timed
out in `pumpAndSettle` because the post-delete image-classification spinner was still running real
async work. The third had **14 730 passed, 114 skipped, 2 failed**: the 2 s `_waitFor` in
`mcp_provider_stdio_test.dart` and a `SqliteException(5)` from `SettingsProvider._load` while that
file's settings load overlapped a long scan in `storage_space_images_test.dart`. The fourth, after the
test harness was hardened, had **14 730 passed, 114 skipped, 2 failed** from both variants of the MCP
moving-workspace case: the provider's active reconnect future made `reconnect` return early and drop
the next workspace update. The fifth had **14 731 passed, 114 skipped, 1 failed**: the migration
service's Windows unlink of `kelivo.db.migrating` raised errno 32 and left the test's temp directory
undeletable; the unmodified upstream test failed the same way under its own control run. The final run
at the tip is **14 732 passed, 114 skipped, 0 failed**.

Of the first run's 22 failures, eleven were deterministic on this machine and are pinned by controls
at `04979dbdf`; the other eleven were load-shaped and passed when run in isolation
(`mcp_provider_stdio_test`'s two stdio cases, the OAuth-selection cancellation case, four
`chat_service_*` database cases, `data_sync_backup_file_test`,
`home_page_controller_incoming_share_test`, `migration_app_test`, and
`fal_additional_settings_test`). Those load-shaped cases needed their own hardening below; they did not
all stay away under later full-suite load. The zhipu hang was an external-CDN fetch; the case now
writes a one-pixel local PNG and has no network dependence.

### Controls at `04979dbdf`

| control | result | what it reproduced |
|---|---|---|
| `flutter test test/chat_api_custom_image_marker_test.dart test/core/services/storage/storage_chat_image_removal_test.dart test/core/services/storage/storage_upload_session_test.dart` | **39 passed, 19 failed** | The two `Responses` video-input cases report the new media errors; the storage files fail on `/`-spelled assertion sets and comparisons that upstream's tests still make. |
| `flutter test test/core/services/memory/memory_pipeline_test.dart test/features/chat/widgets/chat_message_widget_mcp_and_assistant_attachments_test.dart test/features/favorites/message_favorites_test.dart` | **51 passed, 3 failed** | All three are `errno = 32` teardowns; the gallery case also fails the unnormalized `startsWith('${root.path}/cache/')` check on backslash paths. |
| `flutter test test/features/chat/widgets/timeline_step_memo_test.dart` | **11 passed, 1 failed** | The collapsed-step budget is 26 render objects against a `<= 25` assertion. |
| `flutter test --no-pub test/features/migration/hive_to_sqlite_migration_service_test.dart --plain-name "backs up Hive files and migrates chat data into SQLite"` | **0 passed, 1 failed** | Both the migration service's `kelivo.db.migrating` unlink and the test's temp-directory teardown fail with errno 32 at the unmodified tip. |

The controls are at the unmodified upstream tip; they are the claim behind the repairs. The zhipu hang
is not a Windows test and was not control-run; it is a network dependence replaced with a local file,
not a platform claim.

### What changed, by mechanism

- **The old proxy seam was obsolete.** Upstream v1.3.10's image download honors
  `SettingsProvider.proxyForUrl` directly and no longer has the direct guard. The test-only seam is now
  `workspaceImageProxyEnvironment` (defaults to `Platform.environment`), and the public-image group
  sets it to `{}` so the shell's `HTTP_PROXY` cannot route the fixture; production still reads the
  saved settings.
- **The old delete-usage gate was obsolete.** Upstream's storage page now refreshes its report while
  the dialog is open and no longer re-reads `_usageReady` afterwards; that U2 fix is gone. The
  normalized `storage-image-...` key and the UI's delete flow stay.
- **Paths are normalized at the assertion, never at the entry.** `storage_chat_image_removal_test` and
  `storage_upload_session_test` use `p.normalize` for their sets and `singleWhere` checks; the gallery
  test compares normalized paths with `p.isWithin`. The old U2 path repairs carried into v1.3.10's
  newer tests still hold.
- **Three new `errno = 32` sites name their holder.** `memory_pipeline_test`, `message_favorites_test`
  and `chat_message_widget_mcp_and_assistant_attachments_test` now call the existing
  `deleteDirectoryWhenReleased(..., keepLockedLeftovers: true)` with a comment naming the pending
  memory retry, the open image widget and the image decoder.
- **Upstream test drift is handled at the assertion.** The two `Responses` video cases now expect the
  actual v1.3.10 errors; the timeline budget goes from 25 to 26 with the control record; the zhipu case
  uses a local PNG.
- **A Windows sharing violation in migration cleanup is retried.**
  `HiveToSqliteMigrationService._deleteSqliteFamilyStatic` and its sidecar deletions now retry
  Windows errno 32/33 with a bounded 0.05–12.8 s backoff (25.55 s total), so a just-closed SQLite
  handle cannot make a completed migration appear failed. The migration test carries a two-minute
  file timeout and its temp-directory teardown waits up to 30 s for the handle. The controlled
  upstream test fails both unlink sites with errno 32.
- **Both schema tests remain.** Upstream's schema-8 media-ledger test and the folded schema-5 test both
  run, with the comments updated to the 5→9 path; `AGENTS.md`'s duplicate schema paragraph now says
  `from9To10`. The unit's Kotlin test fixes are carried; the Android unit suite was not re-run in this
  phase.

### Load hardening from the full runs

- The MCP wait helper now polls for 3000 × 10 ms and names the condition in its give-up message; the
  moving-workspace case also waits for `McpProvider.hasPendingReconnect` to clear before it moves the
  workspace again, and carries a two-minute test timeout. The getter is `@visibleForTesting`: without
  the wait, a workspace update arriving while the previous reconnect was still settling was dropped.
- The OAuth-cancellation test's outer future windows went from 3 s to 15 s; its product-level 500 ms
  request timeout is unchanged.
- The migration retry case now polls the retry icon through a real-async helper (1000 turns) instead
  of 20 fake-time pumps, with a named give-up reason.
- The incoming-share APK-rejection case cancels the toast it raised inside `tester.runAsync`; that
  toast's auto-dismiss timer was real and could fire `AnimationController`'s
  `elapsedInSeconds >= 0.0` assertion in a later test.
- The first-run 30 s timeouts in four `chat_service_*` files, `data_sync_backup_file_test`,
  `fal_additional_settings_test` and the browser-preview tests now have explicit two-minute ceilings.
- The storage image-filters case polls the post-delete image-classification spinner through the
  file's `_until` helper (raised from 500 to 1000 iterations, with a named give-up reason) before
  settling.
- The storage page tests now wait for `SettingsProvider.loaded` after pumping, through the same
  bounded real-async poll, so the settings-load transaction cannot overlap a long scan.

**Gates.** `dart analyze --fatal-infos lib test integration_test` clean; the 70 changed Dart files
format clean (`dart format`, 0 changed); `flutter test --no-pub` **14 732 passed, 114 skipped, 0 failed**.
`dependencies/markstream` is unchanged by this unit.

## 22. The `skill_body_lifecycle_test` clock: an equal-length write is not a clock source

`skill_body_lifecycle_test.dart` › *an edit in place keeps the shape and still moves the
clock* went red twice on `master` (`44861597905`, `44934105202`) and printed the same
hash on both sides:

```
Expected: not 'ec7e4195066ff93b4970a835d96d4b49fc0beab686823870e7c7585f3c9c7d1b'
  Actual:     'ec7e4195066ff93b4970a835d96d4b49fc0beab686823870e7c7585f3c9c7d1b'
```

**The log names its own mechanism.** The bytes went `# v1\n` → `# v2\n`, so a recomputed
sha256 cannot match; the only path to the pre-edit hash is the per-launch memo at
`skill_directory_sync.dart:99-107`, which answers from cache when
`fingerprintOfSkillBody` is unchanged. That fingerprint is `relPath\0size\0mtimeMs`
(`skill_body_policy.dart:226-233`), and the two writes share the path and the size — so
the stamps were *the same millisecond*. Between them sits one `Isolate.run`, which is
the whole of the margin.

**The millisecond is this project's, not Dart's.** On Linux, `File.stat` reads `st_mtim`
and converts it to *microseconds* (`runtime/bin/file_linux.cc`, `TimespecToMicroseconds`);
the truncation to milliseconds happens in the fingerprint's own
`millisecondsSinceEpoch`.

**Proved by injection, and the proof reproduced the CI hash.** Dropping the `mtimeMs`
term from `fingerprintOfSkillBody` — the violation the assertion exists to catch — put
both cases back in the red with *exactly* `ec7e4195…` on both sides: the state CI
reported, not a lookalike. The other two clock cases (rename, move) stayed green under
it, because a changed path moves the fingerprint on its own. The injection was reverted
byte-exact (sha256 `d8ae5a60…`) and the group re-run clean.

**Why Windows never sees it.** A one-off probe mirroring the case (write with `flush`,
one `Isolate.run`, write again, compare `statSync().modified`) gave **300 rounds, 0
collisions**, gaps 5–22 ms, median 7.9 ms. So this is not "load" in the sense every
other entry here uses: an *idle* runner makes it likelier, because two writes are more
apt to share a bucket. It also cannot go in `.toolbridge/known-failures.json` — that
file is a claim about Windows, and this case is green there always.

**The repair is to stop racing.** Both cases now write the second version and then set
the stamp on purpose: `2030-01-01` for the plain edit, and `2029-01-01` for the sibling
whose point is a *newer* neighbour, so the body's newest stamp stays the untouched file.
That is the convention the workspace file plane's tests already use —
`putFile(..., mtimeMs:)` in `workspace_content_sync_test.dart:81-87` and
`sync_engine_integration_test.dart:518-526` — so it adds no new idea, and it keeps every
assertion the two cases were written to make.

**The limit is pinned rather than merely documented.** A fifth case writes `# v2\n` and
then puts the stamp *back*, asserting the hash does **not** move. That turns the
published limit (`skill_body_policy.dart:213-216`, "an edit that keeps both the size and
the mtime … is invisible here") into a contract: a later change that adds a content
digest to the fingerprint fails this case instead of quietly making every call read every
body.

**Blast radius, measured.** Every `hashOf`/`hashesOf` call site in `test/` was read for
the shape — a real write, then a hash expected to move (35 matches over 4 files; three of
them are `BlobFileHasher`, a different hash). Only these
two are equal-length edits. `skill_directory_sync_test.dart:42` (`echo hi` → `echo bye`)
and `:227` (`on: push` → `on: pull_request`) keep the size moving;
`skill_body_recycle_test.dart` and `sync_engine_integration_test.dart` compare across
roots or read a body the plane just installed. The narrowness is the finding worth
carrying: **the hazard is not "a write as a clock", it is "an equal-length write as a
clock".**

## 22. The `d12dc87ea` replay: one real tool-list omission and one load-only MCP case

The plugin series replayed onto `d12dc87ea` (`v6.0.0`) produced two failures in a full run
of **15 886 passed, 107 skipped, 2 failed**:

- `built_in_tool_names_test` expected `LocalToolNames.all` to end at `interrupt`; the
  merge kept master's list, while the plugin creator adds `plugin_creator` after it. The
  expected list now carries `LocalToolNames.pluginCreator` in the same position as
  `local_tools_service.dart:81`. This was the real omission.
- `mcp_provider_stdio_test` › `workspace stdio on iOS moving a linked workspace reconnects
  and missing folders fail` failed once in the loaded run. The file then passed **5/5**
  standalone (46 cases each), so it is load-shaped, not a merge defect. The case has no
  fixed sleep; it waits through `_waitFor`, a 10 ms poll bounded at 200 attempts (2 s).
  Under a full suite that budget is what expires first. Recorded here rather than in
  `.toolbridge/known-failures.json`, which is for platform claims proved at upstream's tip.
