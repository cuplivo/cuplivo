# #1167 · B — Keep `.trash`, identify it by a record

**Proposal.** Leave the store where it is and stop guessing ownership from the name.
Each staged run writes one small file into its own folder — the plugin id and the
stamp — and `_pruneTrash` reads it instead of matching a prefix:

```
<plugins>/.trash/<id>-<stamp>/owner.json   {"id": "cpl-a", "atUs": 1766...}
```

- `_stageForUpdate` writes it (`plugin_catalog.dart:550-566`).
- `_pruneTrash` keeps only runs whose record names this id, sorted by the record's
  clock; a folder without a record (the user's own, or a pre-record run) is not a
  candidate (`:575-603`).
- A pre-record run is adopted on first sweep by reading its manifest, or left alone.

## Why this shape

The bug is ownership, not storage. Ten lines plus one test close it: `cpl-a` pruning
can no longer see `cpl-a-b`'s runs, whatever the ids contain. Nothing user-facing
changes, no restore path has to be invented, and the update path keeps its promise of
a recoverable copy with no dialog in the way.

## Cost

- A third deletion-adjacent store stays: its own naming, its own five-run cap, no UI,
  and the next person has to know that `.trash` is not the bin.
- Uninstall still deletes the folder outright (`plugin_catalog.dart:620-632`), so an
  accidental uninstall is still unrecoverable.
- Nothing about the sync side changes: `deleteBusinessRow` still needs its plugin
  branch, and that branch needs a place to stage the bytes — which is `.trash`, and it
  will need the same record to be prunable.
