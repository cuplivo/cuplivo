# #1168 · B — Make the existing absence readable again

**Proposal.** No new wire field. The plan already knows how to read a delete from an
absence (`sync_merge.dart:154-204`); three things currently hide the absence.

1. **The row's digest churns every refresh.** `_publishRow` writes
   `installedAt`/`updatedAt = now` on every publish (`plugin_provider.dart:908-916`),
   and the manifest digest is derived from that payload
   (`combineSkillDigest(payloadDigest, folderHash)`, `sync_data_plane.dart:177-186`).
   So the peer's digest *never* equals the checkpoint's → `copyWrittenSinceAgreement`
   is permanently true (`sync_merge.dart:118-127`) → "edit beats delete" fires on a
   row nobody edited, and A re-imports B's plugin.
   *Fix:* keep the record's own `installedAt`, and move `updatedAt` only when the
   folder hash or the record actually changed.

2. **The checkpoint forgets the delete before the peer can witness it.**
   `_advanceBusinessCheckpoint` drops the entry on `iDelete` (`sync_engine.dart:4252-4257`).
   A peer that was offline then returns, offering a row this device no longer has and
   a checkpoint that no longer remembers it → `peerSends` → resurrection.
   *Fix:* keep the agreement entry until both manifests lack the key (`bothDeleted` /
   `none` drops it), which is what the conversation path already does through its
   announcement.

3. **An applied delete does not remove the bytes.** `deleteBusinessRow`
   (`sync_data_plane.dart:750-813`) has skill and workspace branches and no plugin
   branch, so the row goes and the folder stays — and the next `catalog.scan()`
   (`plugin_provider.dart:547`) puts it back. *Fix:* one plugin branch, staging the
   folder where the local uninstall stages it (see the trash round).

Plus: after a blob lands, nothing invalidates the page. `landedPluginIds` is counted
(`sync_engine.dart:4492`) and never consumed; `_wireSyncReloaders` (`main.dart:202-255`)
lists skills and workspaces but not plugins, and a runtime keeps the document it loaded
(`plugin_web_runtime.dart:26`). *Fix:* one loader registration that invalidates the
plugin runtime, which is the *second half* of the issue ("同步后 WebView 不会自动刷新").

## Why this shape

The checkpoint table is the mechanism the fork already trusts; the defect is that one
rule (absorption) is bypassed in three places, not that a channel is missing. Fixing
those three closes the class for every business kind — the same resurrection happens to
a skill or a workspace deleted while the peer is asleep — and costs no wire change.

## Cost

- The checkpoint lifecycle is shared by every business kind: keeping an entry longer is
  correct for deletes and must be proved not to turn a deferral into a delete (the
  `iDelete` arm's `failedDeleteKeys` guard, `sync_engine.dart:4253`).
- A checkpoint file that keeps entries for keys that are gone forever grows; needs the
  same bound the conversation side has.
- Still requires the folder-staging decision from the trash round, so the two branches
  land in that order.
