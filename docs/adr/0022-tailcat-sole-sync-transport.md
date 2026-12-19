# ADR-0022: tailcat is the only sync transport — the LAN connection layer is deleted

**Status:** Accepted (2026-12), breaking: protocol 12
**Deciders:** cuplivo

## Context

[ADR-0003](0003-lan-sync-architecture.md) built sync as one engine plus one transport: a TLS HTTP
listener on port 9527, a per-device self-signed certificate whose SHA-256 **is** the deviceId, QR/PIN
pairing that pinned that certificate, a learned set of LAN endpoints with parallel probes, a Windows
firewall rule and a dual-stack bind. The sync content — entity-row payload, deterministic symmetric
merge, checkpoints, reports, workspace file plane, blob plane — was designed to be transport-agnostic,
and it is the part that shipped and stayed.

[ADR-0021](0021-remote-sync-over-tailcat.md) then added a *second* transport for the case the LAN one
could not cover: two devices that never share a network. It put a tailcat WireGuard tunnel beneath the
existing TLS listener, relayed tunnelled connections through an ephemeral loopback socket, and kept
every LAN mechanism as the terminus on both ends — the pinned certificate, the endpoint set, the
probe paths, the pairing walk — so that "remote sync" was a second mode beside "LAN sync". It shipped
as an experimental tab in 5.0.

Shipping two transports is what this ADR ends. The remote half answered the product question the LAN
half could not: a phone on cellular and a desktop at home are the normal pair, and a user should not
have to know which mode their network needs. Keeping both then cost two connection layers, two
security models (pinned TLS and WireGuard), two failure languages, two probe paths, two pairing
payloads and two UI surfaces, and every change to the sync engine had to be verified twice. Worse, the
inner TLS layer was **redundant** once the tunnel is the only route: the tailcat address embeds the
server's public node key, the WireGuard handshake authenticates that key, and the relay cannot
decrypt or impersonate the connection. The certificate's job — proving which device is on the other
end — is done by the tunnel itself.

The constraints are unchanged from ADR-0021 and still hold: no Cuplivo account, no control plane, no
server or relay fleet of ours, no root and no system VPN, five platform targets with native artifacts
built by CI, and the sync content exactly as it is.

## Decisions

1. **tailcat is the only sync transport.** Every sync request — pairing, hello, push, fetch, blob,
   workspace file, ping, revoke — crosses a tailcat WireGuard tunnel. A peer is addressed by its
   tailcat address and nothing else: there is no LAN listener, no host:port, no address discovery,
   no second transport and no fallback mode. The LAN connection layer is deleted, not kept behind a
   setting.

2. **The trust model has four layers, and the certificate is not one of them.**

   - **The tunnel protects the channel and pins the dialed device.** A tailcat address carries the
     server's public node key (and its discovery key and relay metadata); the WireGuard handshake
     proves the far end holds the matching private key, so a relay that forwards a connection cannot
     impersonate the responder or read the traffic. In addition, Tailcat mixes a 256-bit symmetric
     WireGuard pre-shared key (PSK) into the Noise IK handshake; because the address is shared
     out-of-band and kept secret as a capability token, this PSK provides post-quantum confidentiality
     against harvest-now-decrypt-later adversaries — as long as the address stays secret, because a
     recorded handshake is decryptable by anyone who holds it. Tailcat v0.8.0's experimental hybrid
     ML-KEM-768 handshake would not depend on address secrecy, but the C ABI shipped with Tailcat
     v0.8.0 (`cmd/libtailcat`) does not expose `Server.Hybrid` and libtailcat 0.8.0 has no field
     for it, so sync uses the address-PSK layer only; enabling hybrid is a future address-format
     and protocol migration, not a pin bump. The tunnel does not learn who the caller
     is — the caller's identity is the per-peer secret's job, checked on every `/sync/*` request.
   - **The address is a capability.** Whoever holds a device's address can reach its listener. The
     address is therefore secret: it is shown only in the pairing dialog (as a QR code or a paste
     field), stored in the peer record as the address a later session dials, kept out of the panel's
     resident display, never logged, and scrubbed by the redaction helpers when an exception or a
     report string could carry it. It is stable across restarts because the device's keys are
     fixed; **Reset key** rotates it.
   - **The pairing PIN is the human authorization.** The responder opens a five-minute, one-shot
     window and shows a six-digit code; showing the code is the consent, and the joiner's half is
     the scan or the typed code. The window closes on success, on expiry, or after five wrong
     guesses.
   - **The per-peer secret authenticates `/sync/*`.** Pairing mints a 32-byte secret, returned in the
     pair answer over the tunnel, stored on both sides, and sent as `X-Cuplivo-Device` +
     `X-Cuplivo-Token` on every sync request; the listener reads the peer record and compares in
     constant time. Pairing and unpairing take effect immediately, with no cached trust set.
     `/pair` is the one route that answers before authentication, so its body is capped and every
     parse failure is a 4xx.

   **The TLS and pinned-certificate layer is deleted as redundant.** It protected the same hop the
   tunnel already protects, and it is the reason the remote transport needed a loopback relay: a
   `SecureSocket` cannot wrap a tunnelled socket, only a loopback one. With it go the certificate
   identity, PKCS#12 handling, `basic_utils`, the pin callbacks and the fingerprint error codes.

3. **No account and no control plane.** Nothing of Cuplivo's sits between two devices: the address is
   the whole rendezvous. The only third party on the path is Tailscale's public DERP relay service,
   and only for a connection that cannot go direct; it sees connection metadata, never sync content.
   A self-hosted in-region relay remains a possible follow-up, not a dependency.

4. **Identity is thin and outlives the transport.** `SyncDeviceIdentity` keeps only `deviceId` (64
   lowercase hex) and the human-readable `name`. New ids are 32 random bytes, hex. An existing
   `identity.json`'s `deviceId` is **preserved** when it is 64 hex and the file is rewritten without
   the old `certPem`/`keyPem`/`p12Base64` fields, so every peer record, checkpoint and merge
   tie-break stays keyed to the same id. The id names the device; the transport authenticates it.

5. **One pairing payload, and it is the tailcat one.** The responder's QR encodes
   `cuplivo-tailcat:v1:` with `{d: deviceId, n: name, a: address, pin}` — unchanged from ADR-0021 —
   and the initiator scans it or pastes the address and the code. The initiator's own listener must
   be up: its `/pair` request carries its own `address`, `deviceId`, `deviceName` and `platform`
   beside the PIN, because the responder will dial it back later. The responder answers with its
   `deviceId`, `deviceName`, `platform` and the minted `secret`, and both sides store the other's
   address. There is no LAN QR, no candidate list in the payload and no second parser; the scheme
   stays distinct so a LAN-era build answers "not a sync code" rather than misreading it.

6. **The listener is plain HTTP inside the tunnel.** `HttpServer.listenOn(tailcatServer.listen(port:
   9527))` — one port constant, every device, no `.bindSecure`, no `SecurityContext`, no dual-stack
   bind, no port fallback and no firewall rule. The tunnel is the encryption boundary; a second
   handshake inside it bought nothing. The listener starts with the app when the fixed key file
   exists (a post-frame `start()` in `main`); a device that has never started stays idle until the
   sync panel or the pairing dialog asks for it, and opening either — or resuming the app — repairs
   a stopped one. `SyncProvider.start()` brings up tailcat first — service start, `listen()`, then
   `engine.start(listener)` — and `engine.localAddress` is the service address pairing needs.

7. **The client is one `HttpClient` per session over a tunnelled `connectionFactory`.** The base URL
   is `http://tailcat:9527`: the factory ignores the surrogate host and dials the peer's address at
   the URI's port, which is what keeps the address out of every URL, log line and exception the HTTP
   stack shapes. No `SecureSocket`, no certificate pin, no proxy; the tunnel is the route.

8. **Presence and path are two different measurements, and both are honest.**
   - `POST /sync/ping` over the tunnel, authenticated like every `/sync/*` route, remains the
     presence probe: a 204 means **reachable *and* still paired**, which is the pair of facts the
     online dot needs, and a 401 `not_paired` is still an answer — the peer is there, it just does
     not recognise this pairing any more, and the refusal is what asks the user to pair again. It
     is cheap enough to run once per peer per tick, and the two-miss hysteresis stays: one miss
     (or one `ping_busy`) is forgiven, the second darkens the dot.
   - `TailcatClient.discoPing()` is the path measurement: direct versus relayed, the relay region
     when relayed, and the latency, measured natively by the tunnel. The provider exposes it as
     `SyncPeerPath {isDirect, relayRegion, latencyMs, measuredAt}` and the peer card shows
     `Direct · 12 ms` / `Relay nyc · 48 ms`. It is not persisted, not an address tile and not a
     health verdict: a relayed peer is online and slower, not broken.
   - A finished session's own verdict still settles the dot, and the source of the last verdict is
     still stated, because "a probe answered" and "a session answered" are different facts.

9. **The reverse dial is one address, and the push is still the fallback.** When the responder needs
   the initiator's files or blobs, it dials the initiator's **stored tailcat address** directly —
   one address, no candidate walk. Opening a session is lazy, so a single authenticated ping is what
   proves the dial (a session object is not evidence the peer is there); there is no separate probe
   round and no address ranking. A failed dial is not an error: the responder asks for what it could
   not land in its push acknowledgement and the initiator pushes it over the connection it already
   holds. The blob plane rides the same fallback.

10. **The hello carries less and the protocol moves to 12.** `SyncHello` loses `listenPort` and
    `candidateHosts`; everything else in hello is unchanged. `kSyncProtocolVersion` is 12, still
    enforced by strict equality at the hello handler. A protocol bump is the honest way to say that
    a build on either side of this change cannot sync with the other.

11. **The peer record is address-shaped.** `SyncPeerRecord` is `{deviceId, secret, name, platform,
    address, customName?, lastSyncedAt, lastReport}`. `address` is required; a record without one is
    skipped by the store, because only the LAN transport could create such a record. The endpoint
    class, the endpoint cap, the tiles, the rename/edit/repair APIs and the per-endpoint probe
    statistics are deleted.

12. **Reset key unpairs everyone.** "Reset key" stops the service, deletes `tailcat-identity.json`,
    starts it again (minting a new address) and deletes **every** local peer record, because every
    pairing is tailcat-only now and none of them can reach the new address. The copy says paired
    devices must pair again. The reset fails loudly rather than pretending: if the key file cannot be
    removed or the address did not change, the old capability is still live and reporting success
    would be a lie.

13. **No new dependency, one fewer.** `libtailcat` stays. `basic_utils` is removed from
    `pubspec.yaml`; it existed only to build and parse the sync certificate.

14. **The sync directory is private to the user's account.** Every secret sync keeps on disk — the
    per-peer bearer secret in `peers/<deviceId>.json`, the tailcat private key and pre-shared key in
    `tailcat-identity.json`, the checkpoints, the device id — lives under the app's `sync/`
    directory, which is device-local and outside the backup face. `dart:io` writes them at the
    process umask (0644 files in a 0755 directory; 0664/0775 under umask 002), so on a shared POSIX
    host any other local account could read the key that is the device's address and a secret that
    authenticates every `/sync/*` request. `PrivateFileModes` is now the one chokepoint: directories
    are 0700, files 0600, the temporary file is made 0600 **before** the rename so the final name
    never exists at a default mode, and `SyncStore.ensureDirectories` repairs the files an earlier
    build left behind. A volume that refuses `chmod` (a root-owned tree, a CIFS mount, an exFAT
    card) is *not* a reason to fail: every sync writer treats the mode as best effort — logged at
    debug — because a standing write that throws there would disable sync instead of narrowing one
    exposure, while a real I/O failure still reaches the caller. The restore path keeps the strict
    variant, because a restore promises the permissions it lands. Windows has no mode bits and a
    path under Application Support already inherits the user's ACL, so the primitive is a
    documented no-op there. `flutter_secure_storage` was not adopted now: the tailcat keys *are* the
    address, so a key-store entry that a reinstall or an OS migration drops would mint a new
    address and kill every pairing, with no recovery story — while the mode boundary is the
    guarantee this threat model actually asks for (another local account, not the user's own
    account).

## What is removed

The whole LAN connection layer, and the remote layer that wrapped it:

- the self-signed certificate identity, PEM/PKCS#12 fields, `SecurityContext` and the certificate
  pin (`badCertificateCallback`, fingerprint mismatch errors);
- LAN address enumeration, candidate filtering and subnet preference (`sync_local_addresses.dart`);
- the `(device, network)` endpoint set, its cap, tiles, detail view, add/edit/delete/rename/repair
  gestures, probe statistics and promotion order;
- parallel endpoint probes, the device-wide probe pool and the probe-concurrency derivation
  (`sync_endpoint_prober.dart`);
- pairing probers and the LAN pairing walk (`sync_pairing_prober.dart`), the LAN QR payload and
  parser (`sync_pair_qr.dart`);
- the dual-stack listener, preferred-port fallback and the Windows firewall rule
  (`windows_firewall.dart`);
- the loopback relay, the `x-cuplivo-remote` request marker and the `tcat:` endpoint token;
- `listenPort` / `candidateHosts` on the hello, `no_endpoint` in the failure taxonomy, the LAN
  connect/hello/ping budgets, `sync_mode_panel.dart` / `tailcat_remote_panel.dart` and the
  LAN/remote segmented control;
- the experimental label: this is sync, not a tab.

What stays exactly as it was: the sync engine, the wire bodies, the paged transfer and its cursor,
the deterministic symmetric merge, checkpoints, the data epoch, the workspace file plane and its
ledger, the blob plane and its push fallback, skill records and bodies, the report counters, the
schema-version gate, the foreground trigger and the manual round. ADR-0003's content half stands;
this ADR replaces its transport half (decision 5 and the slice-1b amendment's TLS/pinning model) and
all of ADR-0021.

## Considered options

| option | why not chosen |
|---|---|
| Keep TLS inside the tunnel and delete only the LAN transport | the tunnel already encrypts the hop and authenticates the server node key; the inner TLS proves the same device a second time, and it forces the loopback relay back (libtailcat cannot TLS-wrap a tunnelled socket). It keeps the certificate identity, PKCS#12 and `basic_utils` for zero added security |
| Keep the LAN transport as a fallback beside tailcat | this is the two-transport state the ADR ends: two security models, two pairing payloads, two probe paths, dual-stack bind, firewall, address enumeration and a mode selector; the LAN path only covers a network the tunnel also covers, and every sync change would be verified twice |
| Keep the LAN listener but drop TLS (plain HTTP on the LAN) | no encryption and no peer authentication for a channel that carries API keys and full conversations; the per-peer secret authorizes a route, not a listener, and a passive sniffer reads the content |
| Derive the deviceId from the tailcat node key | a key rotation (Reset key) would change the device's identity, not just its address — every peer record, checkpoint and merge tie-break would re-key with it. The deviceId has to outlive the transport |
| Reuse the LAN QR scheme as `cuplivo-pair:v2:` for the only transport | changes the LAN parser and its error behaviour; the separate `cuplivo-tailcat:v1:` scheme is what lets a LAN-era build answer "not a sync code" instead of misreading a payload it cannot act on |
| Keep the loopback relay so the sync client can keep doing `SecureSocket` | an extra socket pair, an extra hop and a local port on every request, kept alive for a TLS layer that is redundant; the HTTP client speaks plain HTTP over the tunnelled socket instead |
| User installs Tailscale (or any system VPN) and pairs over it | an account and a system-wide tunnel outside the app; mobile users cannot run it in the app's permission model; two products to keep configured |
| A Cuplivo account, hub device or relay fleet | changes the product's privacy story and adds an operational commitment this project does not have; the sync face carries API keys and full conversations |
| Consume community libtailcat as published | the pin and the Android interface overlay are ADR-0021 decision 2's; that decision stands unchanged |

## Breaking consequences

- **Protocol 12, both ends upgrade.** The hello handler refuses any other version, and there is no
  compatibility layer and no LAN fallback: an old build and a new build cannot sync. The user-facing
  copy is "update both devices", never "the newer one wins".
- **Every existing pairing must be made again.** A LAN-era peer record has no tailcat address, so the
  store skips it, and the old LAN QR is not a sync code any more. Pairing is the upgrade step, not a
  retry.
- **Endpoint memories are gone.** The addresses a pair had learned, their names, their measurements
  and their history do not migrate: the tailcat address is the only address, and the peer record
  stores exactly one.
- **Reset key unpairs all devices.** The device's address changes, so every pairing has to be made
  again; the old address is dead. A device that reset is not "the same peer with a new address" until
  the pair is redone.
- **No LAN-only path.** A network that cannot reach the public relay infrastructure cannot make first
  contact, even with both devices on the same LAN: the address carries the node key and the relay
  region, not a LAN endpoint. This is the one case the deleted transport covered and the tunnel does
  not; it is accepted for a single transport that works between networks.
- **The remote experimental label is gone** with the mode selector: there is one sync feature and it
  is the default.

## Consequences

**Positive**

- One transport, one security model, one failure language, one pairing path and one panel. A change
  to sync is verified once, against the transport it ships on.
- Two devices sync wherever they are, with no account, no port forwarding, no hub device and no
  service Cuplivo runs; a direct peer-to-peer path is used when NAT traversal succeeds and a relayed
  path otherwise.
- The trust argument is shorter and stronger: the tunnel authenticates the peer by the node key
  embedded in the address, the per-peer secret proves the pairing, and the PIN is the human
  authorization. The relay cannot decrypt or impersonate.
- The certificate lifecycle, the firewall rule, the port, the address enumeration and one dependency
  are gone. The device's address is stable across restarts (fixed keys) while clients stay ephemeral.
- Presence is honest: an authenticated ping answers "reachable and still paired", and the path chip
  answers "direct or relayed, at what latency" — two questions with two measurements, neither
  pretending to be the other.

**Negative / accepted**

- The breaking upgrade above: protocol 12, re-pair, endpoint memories gone, reset unpairs everyone.
- Every user pays the native library's size, about 6 MB compressed / 14–17 MB uncompressed per
  shipped architecture, whether or not they sync; ADR-0021 decision 13's cost analysis is unchanged
  and now applies to the only transport instead of an experimental tab.
- Reachability is a foreground property: iOS suspends the app and the tunnel with it, and a paired
  device can be "away" until the app is opened. There is no background daemon.
- The public DERP path is rate-limited, has no SLA and may be geographically distant (for example
  Tokyo from mainland China); a direct path is not guaranteed. The relay map is Tailscale's, not
  ours.
- The address is a long-lived capability: the reset is the revocation path, redaction is the guard,
  and a screenshot of the pairing dialog is as good as the address it shows.
- Windows builds are x64 only, and macOS 13 / iOS 15 / Android API 24 / glibc 2.28 floors are
  unchanged from ADR-0021.
- A pin bump remains an audited action, and one Go runtime per process remains a constraint on future
  native dependencies.

## Risks and mitigations

| risk | why it can happen | what the design does |
|---|---|---|
| DERP rate limits / no SLA | the public relays are free and shared | direct P2P is preferred and normally wins; relayed sessions are slower but protocol-identical; failures are ordinary session errors |
| Relay outage / bootstrap dependency | first contact needs the relay infrastructure to exchange endpoints; the relay map is fetched or embedded | failures surface as `unreachable`; no LAN fallback by design; the public map and embedded regions are both used |
| Isolated LAN (no internet) | the address carries a node key and relay region, not a LAN endpoint | accepted loss: the deleted transport covered it, the tunnel cannot; documented rather than promised away |
| Mainland China latency | the nearest public DERP region may be distant and CGNAT blocks the direct path | recorded here and in the release notes; the About copy states the relay fallback and the encryption; a compliant in-region DERP is open for contribution |
| iOS background suspension | every app is suspended after a short background window | no background promise; foreground rounds and manual sync are the triggers; the card reports the peer as away, not as broken |
| Address leak | logs, crash reports, screenshots, a forwarded pairing code | the address never enters a URL (surrogate host), is redacted from exception and report text, is shown only in the pairing dialog, and Reset key revokes it |
| Reset confusion | Reset key now unpairs every device | the copy says so explicitly and the reset fails loudly instead of claiming success |
| Windows on Arm | no native artifact for that architecture | shipped builds are x64 only; an unsupported-architecture build fails at the build hook; there is no disabled mode to fall back to |
| Pin drift | upstream tailcat moves faster than the audit | ADR-0021 decision 2's pinned, CI-built fork and decision 14's audited bump procedure still apply unchanged |
| Mixed-version pair | a protocol bump with no compatibility layer | hello refuses strict mismatch; the panel says update both devices; there is no LAN path left that could half-work |

## Supersession map

- **ADR-0003**: superseded in part. The entity-row payload, deterministic symmetric merge, schema
  gate, preferences classifier, skills-as-blob, apply-without-restart and foreground trigger stand.
  Decision 5's keypair/QR/pinned-certificate model and the slice-1b amendment's TLS/pinning
  mechanism do not.
- **ADR-0021**: superseded in full. Its second-transport premise, TLS terminus, loopback relay,
  endpoint token, reset-keeps-LAN semantics and experimental positioning are gone; its pinned
  libtailcat decision, platform floors, size cost, DERP stance and pin-bump procedure stand and are
  inherited here.
- **ADR-0020**: the paged protocol stands; the version number it moved to is now 12.
- **ADR-0015**: the rule that hiding the window must not stop the listener still holds, for the
  tailcat listener instead of TCP 9527.
- **CONTEXT.md** "Sync (设备同步)" is the binding domain language; this ADR records the decision, not
  the rules.

## Follow-ups

- Delete the dead modules and the `basic_utils` dependency; no compatibility shim, no migration for
  LAN-era peer records.
- Update the release notes and both changelogs with the re-pair requirement, and keep the in-app
  "update both devices" copy.
- Re-check redaction on logs, crash reports and report text before the next release.
- Revisit a self-hosted in-region DERP only if the public relay proves to be the blocker for real
  users, with an operator willing to run it (ADR-0021's follow-up, inherited).
- Revisit Windows arm64 when the native release publishes an artifact; until then shipped Windows
  artifacts stay x64.
- Keep the pin current with ADR-0021 decision 14's audit checklist; drop the Android overlay when
  upstream lands the equivalent fallback.
