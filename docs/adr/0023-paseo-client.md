# ADR-0023: Paseo as a native client, one host one assistant — the daemon is reused, never forked

**Status:** Accepted (2026-12). Daemon generation pinned to Paseo 0.20.2 (§3.3 of the design).
**Deciders:** cuplivo

## Context

Cuplivo is a chat client for LLM providers it talks to directly. Driving a
coding agent on another machine — Claude Code, Codex, Copilot, OpenCode, Pi,
the ACP family — means speaking to that agent's own protocol, one per agent,
plus a process lifecycle, a permission model and a timeline that rewinds.
That surface already exists on the user's machine: the Paseo daemon
([`ref/paseo`](https://github.com/getpaseo/paseo), Apache-2.0) owns the agent
processes and speaks one WebSocket protocol to its clients. Re-implementing
the agent side inside Cuplivo would duplicate the daemon's hardest parts —
provider adapters, epoch/seq timeline replication, permission routing — for
every agent, on five platforms, forever.

The design record is
[`docs/design/cupaseo/plan.md`](../design/cupaseo/plan.md); this ADR fixes its
decisions so that overturning one means editing this file first. The P0
evidence behind it lives in `docs/design/cupaseo/`: the crypto spike
(`p0-spike.md`), the parity matrix freeze in plan §7, the 47-site
`isDeepSeekHarness` classification (`p0-callsite-table.md`), the Kelivo
disposition (`p0-kelivo-disposition.md`) and the real-daemon CI design
(`p0-daemon-integration.md`).

## Decisions

1. **Cuplivo is a client of the Paseo daemon, nothing more.** The daemon runs
   unmodified on the user's machine; Cuplivo implements only the client side
   of its wire protocol in pure Dart (`lib/core/services/paseo_client/` — no
   `package:flutter` import, unit-testable without a widget binding). No
   agent protocol (ACP, Claude SDK, Codex app-server, …) is implemented here;
   the daemon absorbs all of them. The TypeScript client is not reused —
   Flutter targets cannot embed Node — what is reused is the daemon and the
   protocol contract.

2. **One host is one assistant.** A paired Paseo host is stored as a new
   `AssistantKind.codingAgentHost` value inside the existing `assistants_v1`
   payload, carrying one nested `CodingAgentHost` value object (serverId,
   daemon public key, transports, security pin). The guards mirror the
   DeepSeek Harness assistant exactly — excluded from `chatAssistants`, never
   `currentAssistant`, refused by `setCurrentAssistant` /
   `resolveConversationAssistant`, sorted as an owner row. The unified
   predicate is `isRemoteAgentHost` (harness ∪ codingAgentHost); the 47
   existing `isDeepSeekHarness` sites were classified in P0 (15 unified, 23
   harness-only, 9 routed by kind), and that table is the checklist P2
   implements. Paseo's own daemon-to-daemon routing (`hosts.route.*`) is not
   exposed: adding another assistant is how the user adds another host.

3. **No schema, no new entity kind, no compatibility layer.** The database
   schema is upstream Kelivo's (version 8) and the fork adds no table, column
   or index — host state is rows inside `assistant_rows.payload`, the same
   place the harness fields already live. The new enum value travels inside
   `assistants_v1`, which the Kelivo v1.3.8 vocabulary already reads; an old
   reader degrades the row to a plain local assistant (the harness precedent,
   pinned by test), so no `unreadableKindDispositions` entry and no vocabulary
   change. The daemon generation is pinned (0.20.2); a host below the
   required `server_info.features` set reports "needs upgrade" — there is no
   downgrade path, matching Paseo's own feature contract and this repo's
   no-compatibility-layer rule.

4. **The timeline never enters Cuplivo's chat tables.** The daemon's own
   store is authoritative; mirroring it into `conversation_rows` /
   `message_rows` would trigger sync and backup, collide with the daemon's
   epoch/rewind/replacement semantics, and need a new extension kind. The
   client keeps an in-memory replica per agent (epoch/seq cursors, owned
   subscriptions), and any on-disk cache is a device-local file outside the
   database, backup and sync (a P7 optimisation, not P3).

5. **Relay E2EE is protected-mode only, over `cryptography`'s X25519.** The
   relay `protected` mode is Noise_NK_25519_ChaChaPoly_SHA256 (rev 34,
   prologue `paseo-relay-e2ee/1`); legacy NaCl-box mode is not implemented.
   Once a host has completed a protected handshake, the pin is permanent:
   a legacy ready, or a daemon advertising
   `features.relayProtectedSecurity` behind a legacy negotiation, closes with
   4002 before any credential is sent, and 4002 never reconnects. The P0
   spike (`p0-spike.md`) settled the primitive question: pointycastle 4.0.0
   ships the AEAD and the hashes but Weierstrass curves only, so X25519 comes
   from the `cryptography` package's pure-Dart backend (`DartX25519`,
   synchronous `sharedSecretSync`), added to the lock in the same commit.
   Hand-written curve arithmetic is spike-only and never ships.

6. **Credentials split by lifetime (D2).** The daemon password is an owner
   credential: it lives only in a device-local file
   (`<support>/coding_agent/host-secrets.json`, `0600` on POSIX), never in the
   assistant payload, never synced, never backed up — guarded by tests. What
   travels with the assistant row is addressing and trust anchors (serverId,
   daemon public key, transport endpoints, security pin) plus a
   `passwordRequired` flag; a fresh device that lacks the local password
   prompts once and validates before storing. Pairing offers and QR codes are
   capabilities: shown only inside the pairing dialog, never resident, never
   logged, and the connection pane warns when a relay host has no daemon
   password set.

7. **The workbench is a routed page, not a chat surface (D1).** Opening a
   coding-agent host pushes `CodingAgentWorkbenchPage` from
   `HomePage._handleOpenOwner` (the harness precedent: dismiss the drawer,
   then push) on both form factors; desktop uses `DesktopAdaptivePanes`
   three-pane inside the page. Folding it into `DesktopHomePage` as a
   top-level tab is a P7 judgement made with real use, not a P2 commitment.
   Agent sessions bypass `currentConversation`, the group-chat machinery and
   the chat backdrop entirely.

8. **Plugins: management complete, declarative contributions only (D5).**
   Catalog, registry, install, enable/disable, logs, settings and `plugin.rpc.*`
   (including the binary payload) are fully supported. Contributions that are
   pure data (attachment sources, themes, button/badge descriptors) render
   with Cuplivo widgets; contributions that are React components or callbacks
   (`Component`, `run`, `onSubmit`, …) cannot execute in Flutter and show an
   explicit "view in the Paseo app" line instead of vanishing. The `plugin`
   timeline item renders as a generic card (name, kind, collapsible `data`
   JSON). Provider icons follow D6: letter avatars derived from the provider
   id until a vendor's brand guidelines are checked per icon.

9. **No push channel; attention is foreground-only (D4).** `register_push_token`
   is not implemented — it depends on Paseo's own push service. While the app
   lives, `agent_attention_required` becomes a local notification
   (`agent-attention:<assistantId>:<agentId>` payload) that deep-links to the
   agent; on foreground, missed attention is summarised. An Android
   foreground-service keepalive is a P7 opt-in, default off; iOS does not get
   one.

10. **The local daemon is connected to, never bundled (D3).** Desktop detects
    an already-running local daemon (`$PASEO_HOME/paseo.pid` + local
    credential); starting one (P6) shells out to the user's `paseo` CLI as an
    independent process, and stopping/restarting it requires a confirmation
    that names how many agents it will kill. Cuplivo neither bundles a Node
    daemon nor installs the CLI for the user.

11. **Verification runs where the daemon runs.** Protocol correctness is
    proven against the real daemon in CI: `@getpaseo/cli@0.20.2` under a
    temporary `PASEO_HOME`, driven by a fake ACP provider (`extends: "acp"`
    external process — the published CLI cannot inject the in-process fake),
    exercising pairing → list → create → message → permission → terminal. The
    job is its own workflow with a path filter, not part of the required
    `pr-check.yml` gate, until it has earned its place (see
    `p0-daemon-integration.md`).

## Consequences

- The fork's upstream-touching surface for this feature is small and named:
  `assistant.dart`, the two assistant-list menus, the `_handleOpenOwner`
  branch, `main.dart` provider wiring, ARB. The rebase runbook records these
  as the feature's replay unit (plan §12).
- New UI preferences default to in-memory; persisting one later means a
  `BusinessKeyRegistry` row with its tests, not a silent key.
- Every Paseo release costs a protocol-diff audit (plan §12): features,
  capabilities and fixtures in `server_requirements.dart` move together, or
  the host reports "needs upgrade".
- Relay-protected is a hard floor: a pre-Noise daemon on a relay path is
  refused by design, and the refusal path must stay credential-free.
