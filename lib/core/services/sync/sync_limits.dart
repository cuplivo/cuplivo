/// The bounds the sync feature's pieces impose on each other.
///
/// A limit that only its own module knows about is a limit nobody can check
/// against the one beside it. Every bound another bound depends on lives here,
/// and the ones that depend on another are *derived* from it rather than
/// restated, so raising the base cannot silently break the relationship. The
/// relationships are asserted in `test/core/services/sync/sync_limits_test.dart`.
///
/// The transport's endpoint cap and probe fan-out used to live here: the
/// address memory and the listener's ping cap were chosen in separate files,
/// the first was raised past the second, and the feature disabled its own
/// measurements. Tailcat replaced that connection layer with one address per
/// pair, so those two constants and their derivation are gone; what remains is
/// about pairing, transfers and files.
library;

/// How many liveness probes one listener answers at once. Past this the probe
/// route refuses with 503 `ping_busy`, which the caller reads as "not now"
/// rather than as a verdict about the peer.
///
/// It used to be derived from the per-peer endpoint cap: the probing side could
/// fan out over a peer's whole address memory, so the listener's cap had to
/// clear it. There is one tunnel per peer now, but the cap still has a job: a
/// presence tick probes every peer at once, and the number of paired peers is
/// not bounded, so this is a plain device-wide concurrency bound rather than a
/// relationship with another constant.
const int kMaxPingsInFlight = 16;

// ---- one request's deadline ----

/// The quiet automatic round's cadence, and the base of every policy phrased in
/// rounds rather than seconds.
///
/// One authority: the provider's trigger and the failure log's folding window
/// both derive from it, so changing the cadence moves both together.
const Duration kSyncAutoRoundInterval = Duration(seconds: 60);

/// The control beat's budget: the hello carries a manifest, nothing more.
const Duration kSyncHelloDeadline = Duration(seconds: 60);

/// The budget for one push or fetch: rows for every conversation in play.
const Duration kSyncDataDeadline = Duration(minutes: 20);

/// The budget for one blob: a file up to the import cap, or a skill's zip.
const Duration kSyncBlobDeadline = Duration(minutes: 15);

/// The budget for one liveness probe over the tunnel.
const Duration kSyncPingDeadline = Duration(seconds: 30);

/// The budget for the pairing round.
const Duration kSyncPairDeadline = Duration(seconds: 60);

/// The answering side's budget for one data route. Larger than the caller's
/// [kSyncDataDeadline] on purpose: the responder performs the initiator's
/// reverse blob pulls *inside* that beat, so it needs the caller's budget plus
/// room to land what it asked for.
const Duration kSyncServerDataDeadline = Duration(minutes: 30);

/// How long a session may go **without any progress** before it is given up on:
/// the longest silence a legitimate beat can produce, plus the next-longest so a
/// beat running at its own limit is not mistaken for a stall.
///
/// This is a stall window, not a transfer budget. A session is a sequence of
/// beats, one per page ([kSyncDataDeadline]'s page loop), so its total length has
/// no useful upper bound: a first sync of a large history is hundreds of pages,
/// each comfortably inside its own budget, and any "whole session" cap derived
/// from the beat budgets would cut a healthy transfer. What *is* bounded is how
/// long the session can be silent: the responder's data beat may spend up to
/// [kSyncServerDataDeadline] inside one request, the initiator's up to
/// [kSyncDataDeadline]. Past the sum of those two with no frame published, no
/// legitimate beat can still be making progress.
///
/// The backstop still has a job: a session that went quiet *between* beats — a
/// peer that vanished after its hello, a reply that was never sent — publishes
/// nothing, and the window releases the pair's single-flight lock and the
/// provider's busy set. It is checked by the initiator's round timer and by the
/// answering side's sweep. The answering sweep spares a beat in flight: that
/// beat carries its own admission, and a handler inside a transaction is the one
/// state a rule phrased as silence cannot judge. A transfer that runs long
/// publishes a frame per file (the blob pull and the workspace walk both do), so
/// it is never silent in the first place.
///
/// `syncSessionStalled` is the one predicate both reads share, so "no progress
/// for the window" cannot be implemented twice.
final Duration kSyncSessionStallWindow =
    kSyncServerDataDeadline + kSyncDataDeadline;

/// Whether a session that last made progress at [lastActivityAt] is stalled at
/// [now]: the stall window elapsed with no beat of any kind.
///
/// Pure and separate from both callers on purpose: this is the rule the old
/// whole-session budget got wrong (it measured age, not silence), and a rule
/// with two implementations would drift back.
bool syncSessionStalled({
  required DateTime lastActivityAt,
  required DateTime now,
  required Duration window,
}) => now.difference(lastActivityAt) > window;

/// How long a stopped initiator round may take to unwind before it is written
/// off.
///
/// The answering side needs no deadline: a cancel there ends the session in the
/// call that marks it, so there is no half-finished session to reap. A round is
/// the other half — it is the pair's single-flight lock until its own body
/// returns, and the body is what removes it. A round stopped by the user, by the
/// peer's hello or by the stall backstop normally returns within milliseconds;
/// one waiting on a socket nobody closes is the case this window bounds. Past it
/// the round is reaped and its progress entry released, so one unwinding request
/// cannot hold the pair's lock for the rest of the launch.
///
/// Thirty seconds: longer than an apply inside one transaction needs to finish
/// and short enough that the user's next attempt does not look hung. It is
/// deliberately shorter than the idle window ([SyncEngine.kSessionIdleTtl]), so
/// a cancel is never the slower of the two ways to end a session.
const Duration kSyncCancelGrace = Duration(seconds: 30);

/// Whether something stopped at [stoppedAt] has outlived [kSyncCancelGrace] at
/// [now].
///
/// The reaper's own predicate rather than an inline comparison, so the boundary
/// ("past the grace", not "at it") is pinned by a test and the constant stays in
/// this file with the other bounds.
bool syncCancelGraceExpired({
  required DateTime stoppedAt,
  required DateTime now,
  Duration grace = kSyncCancelGrace,
}) => now.difference(stoppedAt) > grace;

/// How long a measured tunnel path stays on the peer card after a probe that
/// could not measure it.
///
/// The path chip is a live reading, never persisted, and the tunnel can lose a
/// single `discoPing` while it re-traverses NAT — the same reason the online dot
/// forgives one ping miss. A chip that disappears on the first miss and returns
/// on the next tick reads as "there is no path", which is a different and wrong
/// statement. Past this window the reading is dropped: an old figure is not a
/// current one either, and the card should say it does not know.
///
/// Forty-five seconds — a few presence ticks ([presenceRefreshInterval]), so a
/// transient miss is invisible and a peer that has genuinely gone dark loses its
/// chip inside a minute.
const Duration kSyncPathReadingTtl = Duration(seconds: 45);

/// How many blobs one push acknowledgement may ask the initiator to push
/// (slice 24).
///
/// The list is peer input, and every entry costs the initiator more than a map
/// lookup: a hash it did not publish this session falls through to the asset
/// registry (a query) and to a full scan of the local skill directories. Its
/// workspace counterpart is bounded separately, by
/// [kMaxWorkspaceRequestsPerSession] below.
///
/// A list past this is **truncated, not refused**: the entries that fall off
/// stay in the receiver's pending set and are asked for again next session, so
/// the failure mode is a slower convergence rather than a lost blob.
const int kMaxBlobRequestsPerSession = 2048;

/// How many workspace files one push acknowledgement may ask the initiator to
/// push in one session.
///
/// Derived from [kMaxWorkspaceFiles], not written as a round number: the
/// answering side builds its asks from the table the initiator advertised, and
/// one advertised workspace is already capped at that many files, so a longer
/// ask names entries no advertisement could have produced. Unlike the blob
/// list, the cap is a *safety* bound on peer input rather than a cost bound —
/// each entry is one file push, which the initiator bounds per transfer.
///
/// Truncated, not refused, for the same reason as the blob list: the files that
/// fall off keep their unadvanced ledger entries and are asked for again next
/// session.
const int kMaxWorkspaceRequestsPerSession = kMaxWorkspaceFiles;

/// How many pairing requests one listener answers at once.
///
/// The pairing route is the one face that answers before any authentication, so
/// it cannot share the data lanes: a stranger who fills it would otherwise hold
/// the write lane — and pairing is *the* route a user reaches for when the pair
/// is broken. Past this cap the caller is answered 503 `pair_busy`, the same
/// refusal language `ping_busy` uses, because it says the same thing ("this
/// listener is loaded"), which the caller can act on.
///
/// Four, and deliberately a plain number: pairing is bounded by a human
/// standing in front of two devices — one pairing at a time, plus a double-tap
/// and a retry — and tying it to another bound would invent a relationship
/// neither has.
const int kMaxPairRequestsInFlight = 4;

// ---- workspace content ----

// The caps in this section are the **file plane's**, not a workspace's: the
// workspace root kind, the conversation-outputs kind (#1160) and the plugin
// folder kind (protocol 16) are three sources into one plane, so they share one
// per-root cap and one table/ledger budget. A per-kind budget would be a second
// authority over the same table entry, and the two would have to be kept equal
// by hand.

/// How many files one managed workspace may carry into a sync (ADR-0003 slice
/// 18): 2,000 files. A workspace past it is not transferred at all, and the
/// panel says so.
///
/// Files, not bytes, and that is the whole bound: there is no byte cap beside it
/// any more. A workspace's total size is not a reason to refuse it — its files
/// cross one at a time, each staged and renamed, each with its own progress — so
/// a byte cap only ever refused a workspace the transfer could have carried.
const int kMaxWorkspaceFiles = 2000;

/// How many file entries one peer's table may hold — both the ledger in the
/// checkpoint and the table a session advertises.
///
/// The ledger is the "both sides agreed on this" record; an entry it does not
/// hold only ever makes the plan conservative (offer or fetch again, never
/// delete), so what the cap costs past this bound is a re-transfer, not data.
///
/// The *table* is not conservative in the same way, and this number decides
/// both: a shared workspace that does not fit is dropped from the advertisement
/// entirely, and the peer reads its absence as "no opinion" — it plans nothing,
/// nothing transfers, and no report field names it. That is why the drop is
/// counted where the tables are built (`tablesOf`) and why the bound is
/// *computed* from the per-workspace cap rather than written as a round number:
/// the two have to agree, so raising [kMaxWorkspaceFiles] has to raise this, and
/// ten workspaces' worth is the largest table the drop rule is expected to
/// represent.
const int kMaxWorkspaceLedgerEntries = 10 * kMaxWorkspaceFiles;

/// How many files one root's fetch step keeps in flight at once.
///
/// The walk used to await one file at a time, so the cost of a session was the
/// tunnel's round trip rather than the bytes: 212 files over a 48 ms relay is
/// ten seconds of pure latency before anything lands. The peer's read lane
/// already answers concurrent requests, and each transfer here is one HTTP
/// exchange plus one staging write, so a handful in flight hides that RTT
/// without turning the walk into a burst.
///
/// Four, and deliberately a plain number: it is a per-device bound on staged
/// bytes, not a relationship with another constant. Each in-flight transfer
/// holds one staged file while it lands, and this runs on phones — four keeps
/// the peak at four staging writes instead of a whole workspace's worth.
const int kMaxFileTransfersInFlight = 4;

// ---- one push's bytes ----

/// The largest `/sync/*` JSON body this side accepts, counted after
/// decompression (`sync_server.dart`, `_readJson`). A body past it answers 413,
/// and a 413 fails the whole round while the next round rebuilds the same
/// body — so this is the number past which a pair stops converging.
///
/// It lives here rather than beside the server because the client's budget is
/// *derived* from it: the two have to agree, and a cap only the server knows is
/// how a sender ends up building a body the other side refuses.
const int kSyncMaxBodyBytes = 256 * 1024 * 1024;

/// The share of [kSyncMaxBodyBytes] one *page* may use: 5%.
///
/// The rest is headroom, and it is not slack for the page's content — a page is
/// *measured* before it is built (`sync_budget.dart`), so its content cannot
/// exceed the budget. It is what the send path itself needs and no budget can
/// see: the page's row maps, the JSON text, its UTF-8 buffer and the gzip buffer
/// are all alive before a byte reaches the socket, so a page at the cap costs
/// the sender several times that in memory. Five rather than twenty because this
/// runs on phones and because a page is the unit a session pauses at.
///
/// Named for what it holds: the *budget*, not the headroom. A name carrying the
/// other side of the ratio would make "give the send path more headroom" a
/// change that multiplies it.
const int kSyncPageBudgetPercent = 5;

/// How many bytes one page of a transfer may carry: the conversation row, the
/// rows this page packs, and — on a push's first page — the business rows, the
/// asset manifest, the skill hashes and the workspace tables.
///
/// A page is the unit of *any* transfer: a conversation larger than this is sent
/// in several pages rather than omitted, so no conversation is too large to
/// cross and no single body approaches [kSyncMaxBodyBytes]. `sync_budget.dart`
/// measures one page at a time; there is no per-conversation ceiling any more,
/// because a conversation's size no longer bounds what one body carries — it
/// bounds how many pages it takes.
const int kSyncPageBytes = kSyncMaxBodyBytes * kSyncPageBudgetPercent ~/ 100;

/// Merges one peer's ask list into [into], stopping at [limit] entries.
///
/// Truncation rather than refusal, and the same choke point for both ask lists
/// (blobs and workspace files): an entry that falls off is never recorded as
/// landed, so the ledger keeps it owed and the next session asks again. The
/// return value is how many entries were dropped, so a caller that wants to say
/// so can — silence here would be the one failure this face must not have.
///
/// The list is peer input on both sides of a session: the answering side builds
/// it from its own plan, and the initiating side reads it off the wire and then
/// pays for each entry. Bounding it where it is built leaves the sender honest
/// even if a peer of another build never bounds its own.
int mergeCappedRequests<T>(
  Map<String, T> into,
  Map<String, T> requests,
  int limit,
) {
  var dropped = 0;
  for (final entry in requests.entries) {
    // A pair already asked for this session is the same ask, not a second one:
    // the initiator would push the file twice. It is also not "dropped".
    if (into.containsKey(entry.key)) continue;
    if (into.length >= limit) {
      dropped++;
      continue;
    }
    into[entry.key] = entry.value;
  }
  return dropped;
}
