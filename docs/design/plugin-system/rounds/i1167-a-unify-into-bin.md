# #1167 + 1168 · A — One undo bin: retire `<plugins>/.trash`

**Proposal.** The recycle bin already stages a *directory* body (a skill body,
`RecycleEntryType.skillBody`, `recycle_store.dart:19-38`) and already stores rows by
typed key. A replaced or uninstalled plugin folder becomes one more kind:

- `RecycleEntryType.pluginFolder` (`recycle_store.dart:19-26`) with the plugin id in
  the entry's own metadata — no name parsing anywhere, so #1167's
  `startsWith('$id-')` (`plugin_catalog.dart:581`) is deleted, not repaired.
- The two writers join it: `PluginCatalog._stageForUpdate` (`plugin_catalog.dart:550`)
  and the uninstall path (`:620-632`, which deletes outright today).
- `<plugins>/.trash` and `_pruneTrash` (`:568-603`) are removed — the bin's own
  eviction (90 d / 256 MB / 1000 entries, `recycle_store.dart:297-304`) replaces the
  five-run cap, so there is one retention policy instead of two.
- Restore puts the folder back **through the normal import consent**: a restored
  folder is code, and code that arrives without the capability card would be a silent
  grant.

The code already names this as the intended home — `plugin_catalog.dart:539-542`:
*"Not the recycle bin service: that one stages typed bodies … and a plugin folder is
not one of its kinds yet."* This is the "yet".

## Why this shape

There are three deletion-adjacent stores, and only two jobs: the sync ledger
(`tombstone_rows`, digests, no bytes) and the undo bin (bytes plus a row, with a UI).
`.trash` is a third store doing the bin's job with its own naming, its own retention
and no UI — which is exactly why its ownership has to be guessed from a prefix.
Folding it in removes a system rather than adding one, and #1167 stops being a bug
class: the entry knows which plugin it belongs to because it says so.

## Cost

- Restore grows a consent step for this kind, so `recycle_service.restore`
  (`:737-760`) needs a plugin branch, and an entry restored without its record must
  say so instead of producing an invisible row.
- Every update that replaces a user-modified copy now leaves a bin entry; the bin's
  list must stay readable with plugin entries in it (icon, kind label, size).
- `.trash` folders that exist on a device today become orphans. Ship the removal with
  one sweep that moves them into the bin (or deletes them, stated in the changelog).

## Landed

`RecycleEntryType.pluginFolder` carries the code folder as a moved `body.d`, with the
plugin id as its key, the display name as its title and the version in
`pluginVersion`. One staging helper (`RecycleService.stagePluginFolder`, fed by
`PluginCatalog._preserveCode`) serves the update, the uninstall, the sync row delete
and the restore's own displacement; `data/`, `.superseded` and `.install.json` stay
where they are. **The five-run window is gone**: the bin's own retention (90 days,
256 MB, 1000 entries) is the only cap a replaced folder answers to. A restore runs
through the plugin consent card and refuses without it
(`RecycleRestoreOutcome.consentRequired`). `.trash` is retired; the first scan adopts
a run by the id in its `plugin.json` — never by the `<id>-<stamp>` folder name, which
is the #1167 guess — and removes a run with no readable manifest.
