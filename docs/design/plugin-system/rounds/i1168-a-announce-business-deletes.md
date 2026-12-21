# #1168 · A — Announce business deletions in the hello

**Proposal.** Give every business key the channel conversations already have. Today a
deletion is an *absence plus a remembered agreement*, and only conversations are
re-stated each hello: `SyncHello.deletedConversations` (`sync_models.dart:653`,
`sync_engine.dart:3778-3788`) is derived from `checkpoint.conversations` and applied
by `_applyDeletionAnnouncements` (`sync_engine.dart:3801-3816`). Business keys have
no such field, so `planBusinessSync` (`sync_merge.dart:274-347`) can only infer.

- `SyncHello.deletedConversations` becomes `deleted: [{kind, id, atUs}]`, derived from
  `checkpoint.entities` / `checkpoint.preferences` instead of conversations alone.
- A business key's checkpoint entry survives until the peer's manifest also lacks it
  (`_advanceBusinessCheckpoint`, `sync_engine.dart:4252-4260` drops it too early today).
- `kSyncProtocolVersion` 15 → 16 (`sync_models.dart`): the hello handler refuses any
  other value (`sync_engine.dart:1529`), so both ends must update.

## Why this shape

It is the shape conversations use, and it answers the issue's question directly: a
deletion that is *stated* cannot be resurrected by a peer that was offline when it
happened, and the receiving side never has to guess from a missing digest. The
"edit beats delete" guard keeps working because an edit is a fresh digest, not a
missing one.

## Cost

- A protocol bump: a v15 peer is refused outright, and the pairing record does not
  need to be redone (the address is unchanged).
- The wire gains a key space (kind + id) that must be versioned and validated; a
  malformed entry that is read as "delete" deletes real rows on the peer.
- Every business kind inherits the new channel at once — skills, workspaces, group
  chats, templates, recipes, preferences — which is the point, and also the review
  surface.
- Still needed either way: the digest churn (`plugin_provider.dart:908-916` writes
  `installedAt`/`updatedAt = now` on every refresh) and a plugin branch in
  `deleteBusinessRow` (`sync_data_plane.dart:750-813`), or a delete arrives and the
  folder stays.
