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
  correct for deletes and must be proved not to turn a deferral into a delete. The two
  delete arms keep the entry unconditionally now (only `bothDeleted` spends it), and a
  deferral is still not a deletion: the row itself only goes when the deletion ran, so a
  deletion that did not run leaves the row here and the next session re-plans it. The
  deferral guard lives on the send arms (`applyDeferred`/`peerApplyDeferred`), which is
  the only place an unapplied write can be mistaken for a peer that has moved on.
- An install upgraded from 6.5.0 can still lose **one** uninstall. A device whose plugin
  entry was recorded the old way (this device's own folder composed into the digest, or a
  payload-only digest) deletes before any session has re-recorded it, so its next plan
  reads the peer's surviving copy as newer (`peerSends`) and adopts it back once. The same
  session's advance repairs the entry, so the case does not repeat — and it cannot be
  recognised any earlier: a combined digest names its folder only inside the hash, so a
  stale entry is indistinguishable from an agreement on a different folder. That is a
  malfunction of the upgrade window, not the crossed deletion this round removes.
- A checkpoint file that keeps entries for keys that are gone forever grows; needs the
  same bound the conversation side has.
- Still requires the folder-staging decision from the trash round, so the two branches
  land in that order.
