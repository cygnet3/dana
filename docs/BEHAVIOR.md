# Dana Wallet — Frigate Backend Behavior Specification

**Status: v1.6 (2026-12-06) — B1.7: one sync host, one scanner. A settings save of either
backend is one apply command to the host that holds the writer lease. The Blindbit tip poller
does not run while Frigate occupies the slot. Earlier status: v1.5 (2026-12-02) — OWNER RULING
R15: wallet wipe resets the chain-backend config
surface to the factory default. Verbatim ruling (2026-12-02): "wiping the wallet must reset the
chain backend setting to default" — owner clarification the same day confirms the FULL clear as
the safe default: reset clears the committed backend selection, the frigate URL, the
public/private declaration AND the `frigateelectrumurl` override together with the wallet, so
the R13 derivation cannot silently re-select frigate for the NEW wallet from a surviving URL (a
URL declared public would re-doxx the fresh wallet to the same instance with zero user-visible
setup steps). Post-reset the app is back at the B1.1 blindbit default and the next sync start
resolves it without an app restart; any frigate backend requires deliberate re-setup
(B5.1-B5.2). The B8.4 disclosure record still survives reset by design (privacy ledger, never
cleared). B1.1 amended below. Earlier status: v1.4 (2026-11-26) — OWNER RULING R14: ONE shared
sync checkpoint. Verbatim ruling:
"we should assume that whatever height is synced with one is ok with the other." B1.4/B1.5
amended, B1.6 added: the frigate path ADVANCES the shared `lastscan` checkpoint monotonically
(Confirmed blkheights; CaughtUp → last seen Tip) — a backend switch never rewinds it.
Earlier status: v1.3 (2026-11-25) — OWNER RULING R13: B3.6 default electrum endpoint amended — the
frigate backend URL itself (an electrum endpoint; B5.1 probe proves the protocol on the same
host:port), `frigateelectrumurl` overrides, dedicated endpoint UI deferred to R7. Earlier
status: v1.2 (2026-11-18) — OWNER RULING R11: saving a frigate backend starts the subscription
immediately — no app restart (B5.2 amended; verbatim ruling: "modifying the settings to a frigate
backend should trigger the subscription immediately, without having to restart the app."). Earlier
status: v1.1 (2026-11-18) — OWNER RULING R12: the public warning gates the SAVE (no-save on
'No'), not the first sync. B5.2/B5.3/B5.4/B8.4 rewritten (verbatim ruling: "the warning window
should be triggered by trying to save the frigate url with a 'public' setting. In case user says
'no' the settings shouldn't be changed. That's a gate to prevent user doing something he will
regret later."). Earlier status: v1.0 (2026-11-14) — RATIFIED. The five drafted open-item lines
(B2.7, B2.8, B3.7, B3.8, B8.5) were ruled by the owner in chat on 2026-11-14 ('Yes to all');
former [DRAFT-OWNER-REVIEW] flags stripped. Earlier still: DRAFT v0.2 (2026-11-13) — first
deliverable of the spec-first restart (decision D13).
Normative basis: "Frigate Dana restart decision record (2026-11-13)" (Obsidian vault) and the
2026-11-09 decision record it supersedes. Owner sign-off of this file is a HARD GATE: no
implementation starts until Sosthene has approved it (decision D2). Owner corrections are
authoritative and REPLACE the drafted line in full.**

This document defines what the frigate sync backend in Dana is supposed to do. It replaces
`docs/BEHAVIOR.md` DRAFT v0.1 from the `feat/frigate-v2` line, which was drafted alongside the
old implementation and is consulted only as input (decision D7). The old implementation
(feat/frigate-sync, feat/frigate-v2, PR #511 line) is discarded; this spec starts from a clean
branch cut from `dev`.

## How this document is used

1. **Authoritative for implementation and testing.** Every acceptance case cites behavior IDs
   (`B<n>.<m>`). A case PASSes when observed behavior matches the cited lines. No case may
   assert behavior not written here — a missing rule gets added here first.
2. **Honest about gaps.** Lines marked `[OPEN]` describe behavior not yet implemented. They
   convert to plain contract lines when implemented and verified.
3. **Pinned, not floating.** Test verdicts are always "PASS against spec @ <sha>".
4. **Not weakenable to go green.** This file changes only via owner correction or a
   landed-and-verified fix — never in the same commit as a change that was failing a case.

## 0. Conventions and rig facts

- Regtest rig (must be healthy before any acceptance run): bitcoind v30.3 regtest :18443,
  electrs 0.11.1 :60401, frigate regtest :50002, sp-pay funding helper. Regtest address hrp is
  `sprt1` (BIP-352 v0, bech32m).
- **Rig quirks that are facts, not bugs** (production code may rely on them; tests must
  account for them): frigate indexes mempool ONLY at process start — a payment entering the
  mempool of a running frigate is delivered to NEW subscriptions in the subscribe response
  (height ≤ 0), never pushed to a held subscription. `block_height()` is eventually consistent
  (~35 s poll); the authoritative tip for assertions is bitcoind RPC.
- Frigate 1.4.1 wire facts: `server.version` must be the first message; subscribe response
  carries `{subscription, progress, history}`; history entries are `{height, tx_hash,
  tweak_key}`; mempool entries carry height ≤ 0.
- The spdk frigate scanner (`feat/frigate-backend`, event-driven `FrigateScanner` →
  `FrigateEvent::{Tip, Confirmed, Unconfirmed, CaughtUp, Spent, Disconnected}`) is a FIXED
  given. Its API, wire handling, and PR are out of scope for this document.

## 1. Sync architecture — two backends, two shapes

- **B1.1** Blindbit remains the default backend. Its wake-cycle one-shot scan
  (`lastscan` vs tip, batch history) is blindbit's shape and is unchanged by this restart.
  (Owner ruling R15, 2026-12-02: the R13 derivation — "frigate URL configured, backend never
  committed: the default resolves to the frigate backend" — is WALLET-SCOPED config that the
  wallet wipe resets: reset clears the committed selection, the frigate URL, the public/private
  declaration and the `frigateelectrumurl` override, so post-reset fresh state has no frigate
  URL, the derivation cannot re-select frigate, and the default is blindbit again. A surviving
  URL must never silently re-attach a NEW wallet to a frigate instance — for a publicly
  declared URL that is a silent re-doxx. The B8.4 disclosure record is not part of this surface
  and survives reset by design.)
- **B1.2** The frigate backend is **subscription-driven end to end**. There is NO Dana-initiated
  batch scan on the frigate path: no wake probe, no `lastscan`-vs-tip comparison, no
  scan-range loop. One held subscription with `start_height` = the wallet's committed
  checkpoint delivers BOTH the historic leg (server-side history replay) and the live leg
  (mempool entries, height ≤ 0) through the same key-bearing subscription.
- **B1.3** The frigate "wake" action reduces to: ensure the subscription is alive (re-subscribe
  if dropped). A wake on an already-caught-up wallet with a healthy subscription does nothing
  observable.
- **B1.4** Both backends write the same confirmed-state layer (`owned_outputs` +
  `tx_spent_outpoints`); balance semantics are backend-independent. The blindbit checkpoint
  (`lastscan`) is never written by the frigate path — except as a MONOTONIC advance
  (R14, B1.6): the frigate path never scans a range, it only pushes the shared checkpoint
  forward to heights the frigate backend has actually delivered state for.
- **B1.5** Switching frigate → blindbit: blindbit scans from the wallet's last confirmed
  height. Switching blindbit → frigate: the fresh subscription's `start_height` is the same
  committed height. No wallet state is rebuilt or lost across switches. (R14: with B1.6 the
  "last confirmed height" is the shared checkpoint — a switch after frigate synced to H does
  NOT rescan the gap blindbit last touched.)
- **B1.6** (R14) The `lastscan` checkpoint is SHARED and advanced by whichever backend synced:
  "whatever height is synced with one is ok with the other." The frigate path advances it
  monotonically — never rewinds an existing value — at two points: (a) every `Confirmed`
  event, to the event's `blkheight` (discovery leg); (b) on `CaughtUp`, to the last seen
  `Tip` height (quiet blocks: the spdk frigate scanner emits `Confirmed` only on discovery,
  so Tip→CaughtUp is the only quiet-chain source of the synced-through height). Mempool
  (`Unconfirmed`) events never touch the checkpoint.
- **B1.7** One sync host holds one scanner. Startup reads the committed backend
  once and starts that scanner only; the other is not constructed. A settings
  save of either backend is one `applyBackend` command to the host that holds
  the writer lease (extends R11, which was Frigate-only): the host stops the
  occupant, including awaiting an in-flight Blindbit scan, then starts the
  other scanner, and does not release the lease across the swap. The Blindbit
  tip poller runs only while Blindbit occupies the slot and does not wake the
  Frigate scanner. The writer lease is the isolate handoff (service vs app).
  It does not select the backend.

## 2. Frigate subscription lifecycle — foreground service

- **B2.1** The frigate subscription lives inside the Android **foreground service** (the same
  pattern blindbit uses). It starts when the wallet starts, holds the subscription while the
  device is up, and survives main-app process death.
- **B2.2** The service consumes `FrigateEvent`s and **writes state directly to the DB**:
  confirmed receipts → `owned_outputs` (via the existing graduation path, §3); mempool
  discoveries → `frigate_candidates` (§3). The main app on reopen READS what is already
  there; it does not rescan.
- **B2.3** Single-writer rule: while the service is alive it is the SOLE writer of sync state.
  The app process takes over writing only after it confirms the service is down (probe
  mechanism specified in the implementation; a required sub-task of the spec pass — see
  §9-O4). Concurrent writers of the same table are a spec violation. The writer lease is
  that isolate handoff. Which backend is active is the host's scanner slot (B1.7), not
  the lease.
- **B2.4** On any `Disconnected`: the service re-subscribes automatically. History replays from
  `start_height` (already-confirmed outputs are re-reported and deduped, never double-counted);
  the current mempool snapshot re-arrives in the subscribe response. There is no separate
  gap-detection protocol and no data-loss window: anything confirmed during the outage is in
  the replayed history; anything mempool-resident is in the re-delivered snapshot.
- **B2.5** Service death (Android reclaims it) is not a correctness event: on next service
  start the subscription is re-established from the committed checkpoint (B2.4 semantics).
  No receipt is ever lost to monitor downtime.
- **B2.6** `CaughtUp` is reported to the UI; after it, the service stays subscribed (mempool
  leg continues). Dropping the subscription at CaughtUp is a violation — it would break the
  mempool phase.

- **B2.7** FFI split for service-side scanning (drafts §9-O3): the Rust
  side is exactly the fixed spdk scanner surface — wire protocol, subscription lifecycle, and
  `FrigateEvent` emission over the existing flutter_rust_bridge stream. No new Rust surface in
  v1: no DB access from Rust, no candidate/graduation logic in Rust. ALL `FrigateEvent`
  handling that touches state lives in Dart inside the foreground service: candidate registry
  writes (§3), graduation into `owned_outputs` (B3.3), dedupe (B3.4), the phase-3 electrum
  monitor (§3), and the writer lease (B2.8). Rationale: the confirmed-state layer and the
  graduation path are Dart/sqflite; a single Dart writer keeps the B2.3 single-writer rule
  enforceable in one place.
- **B2.8** Single-writer handoff probe (drafts §9-O4; precision of
  B2.3): writer exclusion is a DB **writer lease** — one lease row (writer identity +
  last-heartbeat timestamp) in the wallet state store. The live writer (the service, or the
  app after takeover) renews it every 5 s. A process may take over writing only after it
  observes the lease stale for ≥ 10 s (two missed heartbeats); that staleness observation IS
  the confirmation that the previous writer (the foreground service) is down. A best-effort
  bind probe to the service MAY be used as a fast path but never replaces the staleness
  check. The lease check sits inside the sync-state write path, so concurrent writers are
  structurally prevented, not merely discouraged.

## 3. Receipt pipeline and the candidate registry

- **B3.1** Unconfirmed (mempool, height ≤ 0) receipts are a state class that exists ONLY on
  the frigate path. They are stored in a dedicated `frigate_candidates` sqflite table
  (one new migration; the confirmed-state schema is untouched):
  identity = outpoint `(txid, vout)`; fields include tweak_key/script material, first_seen,
  source, status (`pending` | `confirmed` | `dropped`).
- **B3.2** A mempool entry NEVER advances any checkpoint, never enters `owned_outputs`, and is
  NEVER spendable.
- **B3.3** **Graduation = electrum confirmation alone.** When the phase-3 electrum server
  notifies that a candidate's transaction is confirmed in a block, the candidate graduates:
  the output is derived and written into `owned_outputs` (normal confirmed-state path), and
  the candidate row is marked `confirmed`. The scanner's later `Confirmed` re-report of the
  same output (history replay) is a DEDUPE input — it must not create state a second time.
  (Founder correction, binding: frigate does not re-notify on mining; that is why phase 3
  exists.)
- **B3.4** Deduplication invariant: across subscription reconnects, service restarts, and
  app restarts, a given outpoint is counted into balance exactly once. Dedupe key is the
  outpoint.
- **B3.5** A mempool tx that vanishes (evicted/replaced, detected via the phase-3 electrum
  path) marks the candidate `dropped`; a dropped candidate leaves no trace in balance. The
  concrete eviction-detection rule is an open spec item (§9-O2).
- **B3.6** Phase-3 confirmation tracking registers the scripthashes of DERIVED candidate
  outputs with the electrum server (default, amended R13 2026-11-25: the frigate backend URL
  itself — the frigate endpoint IS an electrum endpoint, the B5.1 probe handshakes
  `server.version` against the same host:port, so the derived endpoint tracks whatever port
  the backend runs on; settings key `frigateelectrumurl` overrides, dedicated endpoint UI is
  R7). The earlier default (a blindbit electrum-compatible API) matched the blindbit-rs
  built-in electrum server, which the deployed blindbit v2 does not expose — frigate is the
  only electrum endpoint in the regular stack. With neither the override nor a frigate URL
  configured the monitor does not start (logged) — candidates stay pending. The electrum
  connection carries no scan key and reveals only outputs the frigate operator already saw.

- **B3.7** Phase-3 scripthash subscribe strategy (drafts §9-O1;
  precision of B3.6): on candidate creation the monitor subscribes the electrum scripthash of
  that candidate's own output script (one subscription per candidate; each derived candidate
  output carries its own tweak key and therefore its own script, so per-candidate is the
  granularity). Only `pending` candidates are subscribed; on graduation (`confirmed`) or drop
  (`dropped`) the scripthash is unsubscribed — the live subscription set is exactly the
  pending candidate set. There is no address-gap lookahead on this path (BIP-352 outputs are
  derived from observed tweak keys, not from an address chain); the bound is a hard cap of
  1024 concurrent subscriptions, with candidates beyond the cap falling back to per-block
  `blockchain.scripthash.get_history` polling until a slot frees. The candidate table is the
  source of truth: on any electrum connect or reconnect the subscription set is rebuilt from
  `frigate_candidates WHERE status = 'pending'`, never from in-memory state.
- **B3.8** Eviction detection (drafts §9-O2; precision of B3.5): the
  primary signal is the electrum negative read — on any subscribed scripthash status change,
  fetch `blockchain.scripthash.get_history`; a `pending` candidate whose txid appears in
  NEITHER the confirmed history NOR the mempool entries of its scripthash is evicted → status
  `dropped` (B3.5 status transition). An RBF replacement that pays the wallet creates a NEW
  candidate (new outpoint); the replaced tx's candidate is dropped. Fallback for missed
  notifications (timeout path): on every new electrum block, and at least every 10 minutes,
  every `pending` candidate older than 10 minutes is reconciled through the same
  get_history read. A candidate is NEVER dropped while its txid is present in any history
  response, and a re-delivered mempool entry for a dropped outpoint reactivates the row to
  `pending` (the registry mirrors current observation; balance is unaffected either way —
  candidates never count until graduation, B3.2/B4.2). `dropped` with no re-delivery is
  terminal.

## 4. Balances and UI

- **B4.1** The main screen shows the confirmed balance as today (sum of unspent
  `owned_outputs`), and, on the frigate path when candidates exist, an **unconfirmed balance**
  line directly below it, derived from `frigate_candidates`. The line is absent (not zero)
  when there are no candidates.
- **B4.2** The unconfirmed balance is informational only: it is never spendable, never included
  in send-availability checks, and transitions into the confirmed balance at graduation
  without user action.
- **B4.3** Progress bar (frigate path): tracks subscription catch-up only — indeterminate
  until the first `Tip`, determinate from scanner-reported progress, hidden at `CaughtUp`.
  Never interpolated; mempool events never touch it; no separate "live" indicator in v1.
- **B4.4** While the backend is unreachable: explicit banner ("Frigate unreachable — will
  retry"), no crash, no data loss, no silent fallback; the banner clears on the next
  successful interaction. All user-visible errors are human-readable (no `AnyhowException`,
  no os error N).
- **B4.5** The home-screen chain tip tracks the selected backend's LIVE tip: on the
  frigate path the fg-service isolate forwards every well-formed scanner `Tip` height to
  the main isolate (typed `bgKeyChainTip` message; the in-process writer applies it
  directly) and ChainState adopts it WITHOUT an app restart. The periodic blindbit poll
  never regresses the displayed tip below the last forwarded scanner tip (its source may
  lag the scanner). A wrong-typed or non-positive tip payload is dropped, never
  misinterpreted (the RefreshKind typed-contract pattern).

## 5. Backend configuration and privacy

- **B5.1** Configuring a frigate URL: the URL is probed (parse + reachability probe, never a
  subscribe handshake — a probe must not burn the scan key) before saving. On probe failure
  the dialog stays open with a persistent inline field error; the typed URL is preserved.
- **B5.2** The user declares each frigate URL **public or private**; default selection is
  private. Public is always opt-in — a deliberate user act, never a default or a promotion.
  Declaring PUBLIC is the warning TRIGGER: the first public save on a wallet fires the two-harms
  warning (B5.3) before the save commits. (Owner ruling R12, 2026-11-18: "the warning window
  should be triggered by trying to save the frigate url with a 'public' setting.")
  The declaration takes effect IMMEDIATELY ON SAVE: a successful save (any declaration, private
  or public) is an `applyBackend` to the host that holds the writer lease (B1.7) — the saved
  URL/declaration apply to the subscription started by that save, without an app restart. A
  successful Blindbit save is the same command in the other direction. With no wallet configured
  the start no-ops ("frigate: no wallet, subscription not started"); writer-lease rules are
  untouched — while the foreground service holds the lease the app isolate stays read-only and
  does not start a scanner (B2.2/B2.3).
  (Owner ruling R11, 2026-11-18: "modifying the settings to a frigate backend should trigger the
  subscription immediately, without having to restart the app.")
- **B5.3** The one-time public warning **gates the SAVE**: on save with declaration = public,
  the B5.1 probe runs first (failure → persistent inline error, nothing saved — unchanged);
  with the probe passed and the wallet not yet acked, the blocking two-harms warning
  (historical: the scan key links outputs permanently; ongoing: the operator observes every
  future sync live, surviving key rotation; mitigation line: "create a new wallet") fires
  BEFORE the save commits. "No" aborts: the old URL/declaration/ack state is fully intact, the
  screen stays open, nothing is persisted. (R12: "In case user says 'no' the settings shouldn't
  be changed. That's a gate to prevent user doing something he will regret later.")
- **B5.4** The warning fires exactly ONCE per wallet, at the first public SAVE, across all
  URLs — an already-acked wallet saving another public URL never re-fires, and relaunching
  never re-fires. "Yes" persists the per-wallet ack AND writes the public URL + date
  permanently into the per-wallet disclosure record AT SAVE TIME (J2: the record timing moved
  from first-successful-public-subscription to ack-at-save; the record survives the wallet and
  is never cleared by resetAll). Because the save is probe-gated (B5.1), an unreachable public
  URL can no longer exist in settings; for installs whose public unacked URL predates this
  ruling, the warning still fires at subscription start before the first public sync (both the
  app isolate and the foreground-service path, B2.2 snapshot flag) — that ack records the
  pending URL at ack time.
- **B5.5** While a custom backend URL is configured, the app talks to that endpoint only — no
  silent fallback to defaults. The chain tip comes ONLY from the selected backend's session;
  foreign tips are rejected (carried from v0.1 B5.1-B5.2). While Frigate is the scanner the
  Blindbit tip poller does not run, and a missing Frigate tip stays unknown — it is not filled
  from a Blindbit height. Fee quotes and broadcast stay on their existing chain-data endpoints.

## 6. Send / spend (unchanged by the restart; carried as contract)

- **B6.1** Send requires sufficient CONFIRMED balance; unconfirmed candidates never fund a
  send. Attempting more shows an inline error and broadcasts nothing.
- **B6.2** The built transaction: sender secret = sum of eligible input private keys (BIP-352);
  SP output = valid tweaked P2TR for the destination; change returns to the wallet.
- **B6.3** Broadcast goes through the selected backend; success means the tx is in the
  regtest mempool (verifiable via `getrawmempool`). Balance decreases by amount + fee; fee
  shown before confirmation. A failed broadcast leaves balance/history unchanged.

## 7. Resilience and recovery (frigate path summary)

- **B7.1** Disconnect → auto re-subscribe (B2.4). Service death → re-establish on next start
  (B2.5). Backend outage → banner + retry (B4.4). In all three cases: no lost receipts
  (§3 invariant), no duplicate state, no manual intervention.
- **B7.2** Forced main-app kill while the service holds the subscription: the service keeps
  consuming events and updating the DB; on reopen the app shows the current state including
  anything received during the kill window. This is the D6 device acceptance scenario.

## 8. Definition of done (v1)

- **B8.1** Full three-phase flow passes on the regtest rig: subscribe with start_height →
  history replayed into confirmed state; mempool payment (frigate restarted per rig quirk) →
  candidate + unconfirmed balance; mined → electrum notification → graduation into
  `owned_outputs`, exactly once, confirmed balance updated, unconfirmed line gone.
- **B8.2** Phase 3 (electrum confirmation tracking) is a HARD GATE: the monitor without the
  electrum path does not ship (it would recreate the old breach: receipts found only after
  restart).
- **B8.3** One device run of B7.2 passes: main app force-killed, payment sent during the kill
  window, wallet opened later shows the receipt confirmed — without app interaction beyond
  opening.
- **B8.4** The one-time public warning fires at the first public SAVE and never again —
  exactly once per wallet, across all URLs (R12): "No" leaves the settings fully intact,
  "Yes" saves and writes the disclosure record at save time; relaunching never re-fires.

- **B8.5** Regtest acceptance script outline (drafts §9-O5; the
  execution contract for B8.1 and B8.3 on the rig of §0):
  1. Preflight: bitcoind RPC `getblockchaininfo` answers; electrs listens on :60401; frigate
     :50002 handshake — `server.version` sent FIRST, then `blockchain.headers.subscribe`.
  2. Fresh wallet onboarded; frigate URL configured private (B5.1 probe, never a subscribe
     handshake); subscribe with `start_height` = the wallet's committed checkpoint (0 on a
     fresh wallet).
  3. History leg: fund via sp-pay, MINE the payment, restart frigate (rig quirk: indexed at
     process start), subscribe → history replay → output in `owned_outputs`, confirmed
     balance updated, counted exactly once (B3.4).
  4. Mempool leg: with the subscription HELD, sp-pay a second payment → assert NO push (rig
     quirk: never pushed to a held subscription); restart frigate, re-subscribe → the
     subscribe response carries the mempool entry (height ≤ 0) → candidate row + unconfirmed
     balance line (B4.1), never spendable (B6.1).
  5. Tip consistency: the authoritative tip for every height assertion is bitcoind RPC; wait
     for frigate's `block_height` to agree, budget ~35 s (eventual consistency); timeout
     without agreement = FAIL.
  6. Graduation: mine one block, wait for electrs to index → electrum notification →
     candidate `confirmed`, output in `owned_outputs` exactly once, confirmed balance
     updated, unconfirmed line gone (B3.3/B4.2).
  7. B8.3 leg: force-stop the main app (`adb shell am force-stop`) while the service holds
     the subscription; during the kill window repeat steps 4-6 (payment, frigate restart per
     quirk, mine); reopen the app → confirmed receipt visible without interaction; the app's
     write takeover follows the B2.8 lease (no concurrent writers observed).
  Every verdict is recorded "PASS against spec @ <sha>".

## 9. Open items (spec pass, blocking implementation)

RATIFIED 2026-11-14 (owner ruling via R0b, chat: "Yes to all" on the five drafts): every
former open item below is now a ratified normative line (B2.7, B2.8, B3.7, B3.8, B8.5). No
undrafted or unratified items remain; section 9 is retained as a ratification record.

- **O1** Scripthash subscribe strategy for phase 3: which candidate scripthashes get
  subscribed, lookahead/gap limit, unsubscription on graduation/drop.
  → Drafted as **B3.7**: per-candidate subscription, no address-gap
  lookahead, 1024-subscription cap with per-block polling fallback, unsubscribe on
  graduation/drop, table-driven rebuild on reconnect.
- **O2** Candidate eviction-detection rule (electrum negative signal vs timeout).
  → Drafted as **B3.8**: electrum negative read is primary,
  block/10-minute reconciliation is the fallback, never drop while the txid is present,
  reactivation on re-delivery, terminal otherwise.
- **O3** FFI surface for service-side scanning: which FrigateEvent handling lives in Rust vs
  Dart inside the service context.
  → Drafted as **B2.7**: Rust = fixed scanner surface only; all
  state-touching handling in Dart inside the service.
- **O4** Single-writer handoff probe: how the app process confirms the foreground service is
  down before taking over writes (B2.3).
  → Drafted as **B2.8**: DB writer lease, 5 s heartbeat, takeover after
  10 s staleness; bind probe as fast path only.
- **O5** Regtest acceptance script for B8.1/B8.3 (frigate restart quirk handling, ~35 s
  block_height consistency budget).
  → Drafted as **B8.5**: seven-step outline; the frigate-restart quirk
  and the ~35 s block_height budget are normative inside it.

## 10. Out of scope (v1)

Coin control; multi-backend simultaneous operation; Tor; frigate 1.6 / dual-shape subscribe
response handling (spdk follow-up PR territory); incoming-payment push notifications (the
unconfirmed balance line covers v1 visibility).


## 11. B-rule traceability — covering test per rule

**Convention (binding):** a NEW or AMENDED B-rule must cite its covering test
(`file::test name`) in the SAME change that adds or amends it — a rule that ships without a
covering citation is an incomplete change. The periodic audit pass re-walks this table and
flags every rule whose row is UNCOVERED or whose cited test no longer exists; uncovered rules
are filed as follow-up cards, never silently accepted. Rules whose cover is an acceptance run
or the rig harness cite those instead of a unit test. A rule row may cite several tests when
the rule has independently testable legs; a leg with no cover is noted in the row as PARTIAL
(a PARTIAL row is treated as UNCOVERED for the uncovered leg).

**Wiring-bypass PARTIAL convention (amended 2026-12-01, test-discipline card t_75e29f24):**
a citation whose test drives the covered component's API directly — through injected state or
a private seam, bypassing the production caller (the composition root) — is NOT coverage of
the wiring: the row must be marked PARTIAL with the uncovered composition leg NAMED, and a
follow-up card filed for the composition-root contract test. A test whose outcome oracle can
be satisfied through a recovery path (restart, re-subscribe, history replay) likewise does not
cover the live path: the live-path acceptance legs (payment while foregrounded, graduation
WITHOUT restart, zero re-subscribe, absolute tip equality against the rig bitcoind tip) are
required sections in device-testing cards. Citations existing is not coverage of the wiring.

Every backticked citation below is fully qualified as `path::test-name` and is checked for
existence by the audit pass.

| Rule | Covering test (file::name) |
| --- | --- |
| B1.1 | `test/services/sync_engine_backend_gate_test.dart::blindbit committed (positive control): the heartbeat scans` (blindbit wake-cycle scan shape unchanged) + `test/services/sync_engine_backend_gate_test.dart::nothing configured: the default resolves to blindbit and the heartbeat walks the blindbit wake-cycle scan` (backend-default selection leg: fresh state with no committed backend selects and commits blindbit) + `test/services/sync_engine_backend_gate_test.dart::frigate URL configured, backend never committed: the default resolves to the frigate backend (R13: the frigate URL is the electrum-compatible backend)` (default derivation keeps a configured frigate URL active for the LIVE wallet; wallet-scoped since R15 — a wipe clears the URL, see next leg) + `test/services/wallet_reset_backend_config_test.dart::wallet wipe clears the chain-backend config surface (R15): committed selection, frigate URL, declaration, electrum override` (R15: resetAll clears the whole chain-backend config surface) + `test/services/wallet_reset_backend_config_test.dart::post-reset fresh state with no URL derives blindbit — mirror of the B1.1 gate leg against the R13 frigate derivation` (post-reset default selection: blindbit) |
| B1.2 | `test/services/sync_engine_backend_gate_test.dart::frigate committed: one heartbeat does no blindbit work` |
| B1.3 | `test/services/sync_task_handler_wake_test.dart::wake while idle and lastscan stale: the trigger runs a fresh scan cycle` (fresh-work branch: the wake runs a scan cycle and ships the lifecycle to the main isolate) + `test/services/sync_task_handler_wake_test.dart::wake on an already-current tip: the cycle no-ops, no rescan` (no-op branch) + `test/services/sync_task_handler_wake_test.dart::wake while a sync is in flight: progress state re-sent, no rescan` + `test/services/sync_task_handler_wake_test.dart::frigate backend committed: a wake does no blindbit work (B1.2/B1.3)` |
| B1.4 | PARTIAL — `test/services/sync_engine_backend_gate_test.dart::frigate committed: one heartbeat does no blindbit work` (no scan-range/DB write on the frigate heartbeat path; R14 amended: the frigate path's ONLY checkpoint write is the monotonic advance, covered by B1.6) + `test/repositories/frigate_candidates_test.dart::candidate rows never appear in owned_outputs` |
| B1.5 | `test/services/sync_engine_backend_gate_test.dart::blindbit committed (positive control): the heartbeat scans` (frigate -> blindbit switch-back: the blindbit engine resumes untouched) + `test/services/sync_engine_backend_gate_test.dart::a committed blindbit wallet flips to frigate: no blindbit work after the flip and the fresh subscription starts from the same committed height` (blindbit -> frigate start_height leg: start_height = the committed height, no blindbit work after the flip, no wallet state rebuilt). R14: the height both legs share is the B1.6 checkpoint |
| B1.6 | `test/services/frigate_event_handler_test.dart::FrigateEventHandler — shared sync checkpoint (R14) R14: a Confirmed event advances the shared lastscan checkpoint to its blkheight` (discovery leg) + `...R14: the checkpoint never rewinds (a lower height is ignored)` (monotonic guard; mutation-checked: a plain-set advanceLastSync makes it red) + `...R14: CaughtUp advances the checkpoint to the last seen Tip height` (quiet-block leg) + `...R14: CaughtUp without a Tip never moves the checkpoint` + `...R14: Unconfirmed (mempool) events never touch the checkpoint` |
| B1.7 | `test/services/sync_host_test.dart::startup constructs only the committed scanner` + `test/services/sync_host_test.dart::applyBackend stops the occupant before starting the other and does not release the lease` + `test/services/sync_host_test.dart::a live service lease keeps the app host from starting a scanner` + `test/services/sync_host_test.dart::a Blindbit write throws when a foreign lease is fresh` + `test/services/active_chain_tip_test.dart::frigate tip is used and a missing one is not filled from blindbit` + `test/services/active_chain_tip_test.dart::the blindbit offline banner is hidden while frigate is selected` + `test/services/sync_host_service_takeover_test.dart::the service host starting under a live app host eventually takes over; the app host stands down and never overlaps the service` (B1.7 startup/apply/takeover legs: one scanner, lease held across the swap and across a service restart) + `test/services/sync_engine_backend_gate_test.dart::frigate committed: one heartbeat does no blindbit work` (the host, not the engine, is the gate) |
| B2.1 | PARTIAL — start legs covered at the service-lifecycle seam (started/attached counters on the injected `ForegroundServiceAdapter`, not log text): `test/services/foreground_service_lifecycle_test.dart::wallet start starts the foreground service exactly once` + `test/services/foreground_service_lifecycle_test.dart::re-entry/navigation: a second wallet start while running never re-starts` + `test/services/foreground_service_lifecycle_test.dart::service already live (isolate restart, service survives): the fresh wallet start re-attaches, never re-starts` + `test/services/foreground_service_lifecycle_test.dart::service layer: startForeground onto a live service re-attaches without a second start request`; the survives-main-app-death leg is device-level and rides the B8.3 acceptance run |
| B2.2 | `test/services/frigate_event_handler_test.dart::R3: a Confirmed history event writes the receipt into owned_outputs` + `test/services/frigate_event_handler_test.dart::B3.1: an Unconfirmed event creates pending candidate rows` + `test/services/sync_service_refresh_contract_test.dart::graduation message (bgKeyRefresh: full) triggers a full DB re-read` (the app READS, does not rescan) |
| B2.3 | `test/services/writer_lease_test.dart::a live foreign writer holds the lease — the caller stays read-only` |
| B2.4 | `test/services/frigate_event_handler_test.dart::B3.4: a re-delivered Confirmed event (history replay / re-subscribe) counts exactly once` + `test/services/frigate_event_handler_test.dart::B3.4: a re-delivered mempool snapshot (re-subscribe) does not double-count`; the Disconnected trigger is exercised at the wire level by `rust/tests/rig_b81_acceptance.rs::rig_b81_three_phase_acceptance` (held subscription observes Disconnected after frigate restart) |
| B2.5 | COVERED — device acceptance run `rust/tests/rig_b81_device_ui.py --stage forcestop` (B8.3 run, t_99f8cc8d, 2026-11-26, PASS against spec @ 521abb2): `am force-stop` kills app AND service; on relaunch the subscription re-establishes (logcat-subscribe evidence, history replay delivery) and the writer lease is re-acquired fresh (B2.8) |
| B2.6 | PARTIAL — `test/states/frigate_state_test.dart::hidden at CaughtUp, and the value is reset (never stale)` (CaughtUp reported to the UI); "stays subscribed / mempool leg continues" is exercised by `rust/tests/rig_b81_acceptance.rs::rig_b81_three_phase_acceptance` (held subscription live during the graduation window) but has no dedicated Dart test |
| B2.7 | `rust/tests/surface_golden_test.rs::b27_rust_surface_matches_the_golden_manifest_exactly` + `test/services/rust_surface_golden_test.dart::B2.7: the Rust bridge surface matches the golden manifest exactly` (golden manifests pin the fixed scanner surface two ways: the source-level `pub fn` surface under `rust/src/api/**` and the full FRB-generated `debugName` set — incl. FRB-derived auto-accessors/Default impls that never appear as source items; surface growth fails naming the unexpected item, forcing a deliberate, reviewed manifest update) |
| B2.8 | `test/services/writer_lease_test.dart::stale foreign lease (>= 10 s, two missed heartbeats) is taken over` + `test/services/writer_lease_test.dart::staleness boundary: 9.9 s is fresh, 10 s is stale` + `test/services/writer_lease_test.dart::renew refreshes our own heartbeat only` + `test/services/writer_lease_test.dart::a foreign holder cannot renew a lease it does not own` + `test/services/writer_lease_test.dart::an Unconfirmed event is written after taking over a stale lease` |
| B3.1 | `test/services/frigate_event_handler_test.dart::B3.1: an Unconfirmed event creates pending candidate rows` + `test/repositories/frigate_candidates_test.dart::frigate_candidates table exists with the B3.1 fields` |
| B3.2 | `test/repositories/frigate_candidates_test.dart::candidate rows never appear in owned_outputs` + `test/services/frigate_confirmation_monitor_test.dart::txid in a mempool entry (height <= 0) stays pending` |
| B3.3 | `test/services/frigate_confirmation_monitor_test.dart::txid in a confirmed entry graduates` + `test/services/frigate_confirmation_monitor_test.dart::confirmation notification graduates into owned_outputs exactly once (B3.3/B3.4)` + `test/services/sync_service_refresh_contract_test.dart::graduation message (bgKeyRefresh: full) triggers a full DB re-read` |
| B3.4 | `test/services/frigate_event_handler_test.dart::B3.4: a re-delivered mempool snapshot (re-subscribe) does not double-count` + `test/services/frigate_event_handler_test.dart::B3.4: a re-delivered Confirmed event (history replay / re-subscribe) counts exactly once` + `test/repositories/frigate_candidates_test.dart::re-upserting the same outpoint keeps a single row` |
| B3.5 | `test/services/frigate_confirmation_monitor_test.dart::evicted txid drops the candidate, no state is created (B3.5/O2)` + `test/repositories/frigate_candidates_test.dart::pending -> dropped` |
| B3.6 | `test/services/frigate_confirmation_monitor_test.dart::no configured electrum endpoint falls back to the frigate URL ` + `test/services/frigate_confirmation_monitor_test.dart::an explicit frigateelectrumurl wins over the frigate URL fallback` (R13 default + override) + `test/services/frigate_confirmation_monitor_test.dart::no electrum endpoint configured: start() throws, phase 3 does not run (B3.6 soft leg at the wiring, B8.2 hard gate at the API)` (neither configured -> monitor does not run, no client built, candidates stay pending; at the monitor API the attempt is the B8.2 hard gate) |
| B3.7 | `test/services/frigate_confirmation_monitor_test.dart::subscribes the scripthash of every pending candidate on start (B3.7)` + `test/services/frigate_confirmation_monitor_test.dart::never subscribes confirmed or dropped candidates` + `test/services/frigate_confirmation_monitor_test.dart::reconnect rebuilds the subscription set from the registry (B3.7)` + `test/services/frigate_confirmation_monitor_test.dart::subscription cap: over-cap candidates poll get_history, never silently dropped (B3.7)` (cap enforced, over-cap falls back to per-block polling, none dropped) + `test/services/frigate_confirmation_monitor_test.dart::candidate recorded AFTER monitor start subscribes within one event-loop turn and graduates through the real handler (B3.7/B3.3)` (candidate created after start subscribes through the real handler wiring and graduates FK-ordered) + `test/services/frigate_confirmation_monitor_test.dart::candidate recorded while the client is down triggers a connect and subscribes without waiting for the sweep (B3.7)` (the register call triggers the connect; the sweep stays fallback, never the path) |
| B3.8 | `test/services/frigate_confirmation_monitor_test.dart::evicted txid drops the candidate, no state is created (B3.5/O2)` + `test/repositories/frigate_candidates_test.dart::re-delivered mempool entry reactivates a dropped outpoint` + `test/services/frigate_confirmation_monitor_test.dart::RBF replacement: replaced candidate drops, replacement stays pending — no zombie (B3.8)` + `test/services/frigate_confirmation_monitor_test.dart::block/10-minute reconciliation: stale pending is reconciled on a new block, fresh pending is not (B3.8)` + `test/services/frigate_confirmation_monitor_test.dart::a wedged sweep tick is reset after one sweep interval — the sweep never strands silently (B3.8 sweep liveness)` (a tick in flight longer than one interval is wedged: the in-flight guard resets loudly and a fresh tick reconciles — the zero-lines-forever strand shape) |
| B4.1 | `test/states/frigate_state_test.dart::B4.1: with no candidates the unconfirmed balance is absent (null)` + `test/states/frigate_state_test.dart::B4.1: pending candidates sum into the unconfirmed balance` + `test/widgets/unconfirmed_balance_line_test.dart::B4.1: with no pending candidates the line is absent (not zero)` + `test/widgets/unconfirmed_balance_line_test.dart::B4.1: renders the pending amount with an unconfirmed label` |
| B4.2 | `test/states/frigate_state_test.dart::B4.2/B3.2: only pending candidates count; confirmed/dropped never` + `test/repositories/send_availability_test.dart::B6.1/B4.2 — send-availability from confirmed balance only (a)/(b)/(c)` — the "never included in send-availability checks" leg: `lib/repositories/owned_outputs_repository.dart::getUnspentBalance`/`getUnspentOutputs` (the send path's availability surface) read `owned_outputs` only; pending candidates never join it, graduation moves the sats in, dropped/re-pended never do |
| B4.3 | `test/states/frigate_state_test.dart::indeterminate until the first progress report; Tip shows the bar` + `test/states/frigate_state_test.dart::determinate from scanner-reported heights (Confirmed vs Tip)` + `test/states/frigate_state_test.dart::hidden at CaughtUp, and the value is reset (never stale)` + `test/states/frigate_state_test.dart::mempool (Unconfirmed) and Spent events never touch the bar` |
| B4.4 | `test/states/frigate_state_test.dart::a Disconnected event shows the banner` + `test/states/frigate_state_test.dart::the banner clears on the next successful interaction (Tip)` + `test/states/frigate_state_test.dart::a failed start marks the backend unreachable` + `test/services/frigate_url_probe_test.dart::server rejecting server.version: human-readable probe error` (human-readable errors) |
| B4.5 | `test/services/chain_tip_delivery_contract_test.dart::a scanner Tip event through the real SynchronizationTaskHandler wiring reaches the main isolate as {chainTip: <height>}` (writer leg: the fg-service wiring ships every well-formed scanner Tip over IPC) + `test/services/chain_tip_delivery_contract_test.dart::the forwarded tip message advances ChainState past the stale blindbit poll without a restart` (consumer leg: the real SyncService handler applies the tip) + `test/services/chain_tip_delivery_contract_test.dart::the blindbit poll never regresses the tip below the forwarded scanner tip` (poll-vs-scanner floor) + `test/services/chain_tip_delivery_contract_test.dart::a lower scanner tip never regresses the displayed tip` (monotonic adoption) + `test/services/chain_tip_delivery_contract_test.dart::malformed or wrong-typed tip payloads are dropped, never misinterpreted` (typed contract; mutation-checked: flipping the sender key or payload type lands these red) |
| B5.1 | `test/services/frigate_url_probe_test.dart::reachable server: completes, handshake is server.version FIRST` + `test/services/frigate_url_probe_test.dart::malformed URLs fail as parse errors (B5.1)` + `test/services/frigate_url_probe_test.dart::unreachable port: probe error, message is human-readable` + `test/widgets/frigate_backend_screen_test.dart::B5.1 regression: a probe failure on a public save shows the inline error and saves nothing (no warning either)` |
| B5.2 | `test/services/frigate_warning_gate_test.dart::private declaration (B5.2 default): proceed` + `test/repositories/frigate_disclosure_test.dart::default is PRIVATE — public is always opt-in` + `test/widgets/frigate_backend_screen_test.dart::B5.2 (R11): a successful Frigate save applies the backend in-session — the post-ack trigger needs no restart` |
| B5.3 | `test/widgets/frigate_backend_screen_test.dart::B5.3 (R12): public save fires the warning AT SAVE; "No" aborts with the old settings fully intact` + `test/services/frigate_warning_gate_test.dart::public, unacked (pre-ruling state): warning fires once, held` |
| B5.4 | `test/widgets/frigate_backend_screen_test.dart::B5.4/B8.4 (R12): "Yes" at save persists ack + URL + declaration and writes the disclosure record AT SAVE TIME` + `test/widgets/frigate_backend_screen_test.dart::B5.4/J1 (R12): an already-acked wallet saves another public URL without ever re-firing the warning` + `test/services/frigate_warning_gate_test.dart::public, already acked: proceed, no warning (B5.4 never again)` + `test/repositories/frigate_disclosure_test.dart::ack persists` |
| B5.5 | `test/states/frigate_tip_source_test.dart::positive control: a well-formed session tip is adopted` + `test/states/frigate_tip_source_test.dart::B5.5 (a): malformed tip payload (non-hex block hash) is rejected — never adopted as the tip` + `test/states/frigate_tip_source_test.dart::B5.5 (a): non-positive tip height is rejected` + `test/states/frigate_tip_source_test.dart::B5.5 (b): rejection never silently falls back — bar, progress and reachability banner stay exactly as they were` + `test/states/frigate_tip_source_test.dart::B5.5 (c): the rejection is surfaced on the caller/UI path, not swallowed` + `test/states/frigate_tip_source_test.dart::B5.5 (c): the rejection flag never goes stale — the next accepted tip clears it` (guard: `lib/states/frigate_state.dart::validateTip`; a tip from a foreign ORIGIN cannot reach the adopter structurally — the Rust side holds a single subscription sink, B1.3 — so the guard pins the payload surface, the no-fallback state legs and the observable rejection) |
| B6.1 | PARTIAL — send-availability from confirmed balance only: `test/repositories/send_availability_test.dart::B6.1/B4.2 — send-availability from confirmed balance only (a) a pending candidate never joins availability...` + `(b) after graduation the sats become available (B3.3/B4.2)` + `(c) a dropped candidate never affects availability (B3.5/B4.2)` (the send path funds from `owned_outputs` exclusively — `WalletState._updateWalletState` caches `getUnspentBalance`/`getUnspentOutputs` into `proposeCoinSelection`/`_isDrainPayment`); the inline-error-on-insufficient-funds UI leg remains carried contract |
| B6.2 | UNCOVERED — carried contract, not covered by this suite |
| B6.3 | UNCOVERED — carried contract, not covered by this suite |
| B7.1 | COVERED — component-wise (the B2.4 and B4.4 rows above) + the service-death leg now device-covered: the B8.3 force-stop run (`rust/tests/rig_b81_device_ui.py --stage forcestop`, t_99f8cc8d, 2026-11-26, PASS @ 521abb2) shows no lost receipts across the kill window (pre-kill receipts intact at the UI and in the DB, kill-window payment delivered via history replay) |
| B7.2 | COVERED — `test/services/writer_lease_test.dart::a fresh APP lease does not count as a service claim` (write takeover never races the service) + the forced-kill device leg: the B8.3 run (`rust/tests/rig_b81_device_ui.py --stage forcestop`, t_99f8cc8d, 2026-11-26, PASS @ 521abb2) observes a fresh `foreground-service` lease after relaunch and clean write takeover (no stale-lease block: receipts written post-kill); the B2.8 gate is positively controlled by `--stage forcestop-control` (poisoned writer_lease stalls the write path) |
| B8.1 | `rust/tests/rig_b81_acceptance.rs::rig_b81_three_phase_acceptance` — B8.5 steps 1-6 end to end at the wire level (ignored-by-default rig test, run with cargo test --test rig_b81_acceptance -- --ignored; evidence at /tmp/r10a-evidence/rig_events.jsonl) |
| B8.2 | `test/services/frigate_confirmation_monitor_test.dart::start() without any resolvable electrum endpoint throws — the monitor never runs without the electrum path (B8.2)` + `test/services/frigate_confirmation_monitor_test.dart::an explicit empty endpoint throws too — the gate is not bypassable via start(endpoint: ...)` + `test/services/frigate_confirmation_monitor_test.dart::after the throw the monitor is inert — registerCandidates never reaches a running monitor (B8.2)` (hard failure at the API boundary: start() throws without a resolved electrum path, no client built, candidates stay pending; implementation changed from logged-skip to throw) |
| B8.3 | COVERED — device acceptance run recorded 2026-11-26 (t_99f8cc8d), PASS against spec @ 521abb2: `rust/tests/rig_b81_device_ui.py --stage forcestop` on the rig (emulator-5556) — force-stop kill window, payment mined inside the window + frigate restarted per the rig quirk (B8.5 step 7), relaunch shows the receipt without interaction, post-relaunch payment graduates; positive control `--stage forcestop-control` (poisoned writer_lease row) proves the assertions bite; evidence /tmp/ut-t99f8cc8d-evidence |
| B8.4 | `test/widgets/frigate_backend_screen_test.dart::B5.4/B8.4 (R12): "Yes" at save persists ack + URL + declaration and writes the disclosure record AT SAVE TIME` + `test/services/frigate_warning_gate_test.dart::public, already acked: proceed, no warning (B5.4 never again)` + `test/repositories/frigate_disclosure_test.dart::entries survive wallet reset (permanent record)` |
| B8.5 | `rust/tests/rig_b81_acceptance.rs::rig_b81_three_phase_acceptance` executes steps 1-6; step 7 (the B8.3 force-stop leg) executes in the device run `rust/tests/rig_b81_device_ui.py --stage forcestop` (t_99f8cc8d, 2026-11-26, PASS @ 521abb2) |

Uncovered/PARTIAL rows at the time of writing: B1.4 (shared-layer
leg), B2.6 (stays-subscribed leg),
B6.2, B6.3.
(B2.1 is PARTIAL too, but its only uncovered leg — survives main-app
death — is delegated to the B8.3 device acceptance run, not a follow-up
unit-test card.)
These are follow-up card candidates, not gaps to fill in this change.
