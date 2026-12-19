/// The canonical identity of a workspace-relative path.
///
/// Two devices sharing one workspace need not spell a name the same way. An
/// NTFS or APFS volume folds case, so `bank/c001.md` there *is* `bank/C001.md`;
/// on a case-sensitive peer (Linux, Android) the same two spellings are two
/// files. A plan keyed on the raw strings therefore produces two plans for one
/// NTFS file: each walk advertises its own spelling, `land()` re-plans one
/// spelling while the ledger recorded the other, its lookup misses, and the
/// guard refuses the landing with "it was written here since the plan was
/// computed" every round — the loop in #1161.
///
/// So every table, plan, ledger and guard on the workspace file face is keyed
/// by this function, and the actual spelling travels beside the key wherever a
/// byte is to be read or written (`WorkspaceFilePlan.localPath` /
/// `WorkspaceFilePlan.peerPath`, `WorkspaceContentIndex.paths`).
///
/// The fold is unconditional, on **every** platform — not only where the local
/// filesystem folds. A case-sensitive peer that kept raw keys would see the
/// Windows side's `c001.md` and its own `C001.md` as two files and duplicate
/// the tree; the identity has to be the same on both ends for the plan to be
/// symmetric, so it cannot depend on the local volume's rules.
///
/// Dart's [String.toLowerCase] is the fold: it is locale-independent (the
/// `String` API applies Unicode's default case conversion, never a locale's
/// tailoring) and deterministic across devices and Dart versions, which is the
/// property a two-peer plan needs. It is deliberately not NTFS's exact
/// `$UpCase` table — that table folds a few code points differently, and
/// matching it byte for byte would tie the wire's identity to one filesystem.
/// What the identity requires is only that both ends compute the *same* key: a
/// name outside the tables' agreement is still one key on both sides, which is
/// the case that would otherwise delete or duplicate files. It is also not
/// Unicode full case folding (`ß` does not become `ss`), for the same reason:
/// the pair of ends, not the filesystem, is the contract.
String workspacePathKey(String relPath) => relPath.toLowerCase();
