# DEV-FLOW — user-POV testing loop (dev-flow upgrade, t_e19738fc)

Owner AFK reflection 2026-12-03: a live end-to-end run (Core address → 25k sats → mempool
push → graduation → exactly-once) was spec-green at every layer (logs, DB, tip) while the
owner, watching the screen, caught the one defect no generated check saw — the sync
progress bar never cleared after graduation (t_c38a2872). Diagnosis: our live tests verify
SPEC COMPLIANCE; nobody plays the user. This file codifies the adopted dev-flow upgrade.
Execution order: P4 + P3 (contracts, zero-code) → P2 (miner unit) → P1 (journey scripts,
real work) → P5 (loop integration). Sections below are ordered by status (ADOPTED first).

## P2 (ADOPTED) — persistent miner unit, kill the silent freeze

`mine.sh` died with its ssh session (2026-12-03: tip frozen ~70 min, discovered only when
asked). The regtest miner now runs as a `systemctl --user` unit so the chain always flows:

`~/.config/systemd/user/bitcoind-miner-regtest.service` on the code host:

```ini
[Unit]
Description=Regtest miner: one block every 20s (frigate rig)
After=default.target bitcoind-regtest.service

[Service]
ExecStart=/home/hermes/regtest-frigate/mine.sh
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
```

Rules and facts:
- `Restart=always`, not `on-failure`: `mine.sh` is never supposed to exit; a clean exit 0
  must also restart it. (`on-failure` would leave a cleanly-exited loop dead — a frozen
  chain with the unit showing `inactive (dead)`.)
- Deliberately NO `PartOf=bitcoind-regtest.service`: a bitcoind restart would then STOP the
  miner with no auto-restart — recreating the freeze this unit exists to kill. With
  `Restart=always` and no tie, the miner rides out a bitcoind restart logging
  `ERROR:` lines every 20 s and resumes mining when bitcoind returns.
- Boot-start is covered: linger is enabled for the host user (`loginctl show-user hermes
  → Linger=yes`, verified 2026-12-03), so `WantedBy=default.target` starts the unit at boot.
- Logs go to the JOURNAL, not `mine.log` (stale since 2026-12-01). Debug the miner with
  `journalctl --user -u bitcoind-miner-regtest.service`. A stale `mine.log` grep proves
  nothing about the unit.
- One-time install: `systemctl --user daemon-reload && systemctl --user enable --now
  bitcoind-miner-regtest.service`. Check liveness with `systemctl --user is-active
  bitcoind-miner-regtest`.
- A frozen-chain test STOPS the unit explicitly (`systemctl --user stop
  bitcoind-miner-regtest`) — a deliberate, recorded freeze, never an accidental death —
  and restarts it after.
- `mine-slow.sh` (1 block / 60s) remains available for slow-cadence scenarios: run it by
  hand only while the unit is stopped, to avoid two miners racing the tip. While it runs,
  "miner alive" means `mine-slow.sh` running, not the unit.
- This touches ONLY the miner. It does not restart or reconfigure `frigate-regtest.service`
  or mainnet `frigate.service`. The lane's frigate lifecycle perimeter (agent-side brief
  `~/.hermes/lanes/frigate-restart/PIPELINE.md`, not in-repo) allows exactly TWO sanctioned
  frigate-regtest restart triggers: (1) a CHAIN NUKE — stop frigate, wipe bitcoind's
  regtest dir AND `~/.frigate-regtest` together, restart bitcoind, start frigate fresh;
  (2) actual frigate FAILURE. Nothing here changes that.

## P3 (ADOPTED) — owner-defect intake contract

When the owner reports ANY screen symptom in chat, the worker performs ONE pass, no
round-trip, in this order:

1. EVIDENCE: capture live logcat + pull the wallet DB + judge which backend layers are
   green (log layer, DB layer, tip equality vs bitcoind). Facts, not opinions.
2. FILE (MANDATORY, not optional): a Finding card with the owner's symptom as the
   AUTHORITATIVE verdict, the green-layer list, B-ID mapping, and rig/fixture state. If
   evidence collection is partial (e.g. DB pull failed), file with what is in hand and
   name the gap — never re-run the capture to complete it, never skip the card.
3. REPLY: card id + what the fix worker must NOT re-debug (the green layers).

The owner never files anything. The agent never disputes the report with DB-green
arguments — "backend green, UI wrong" IS the defect class this contract exists for.

## P4 (ADOPTED) — stage the stimulus before handing out an address

TRIGGER (operational definition): the moment the worker sends or pastes a receive address
to the owner in chat for a live send, the following must ALREADY hold — the check precedes
the handout message, every time:

- Live logcat capture running (capture-start timestamp recorded in the eventual reply —
  this is the evidence trace that the contract was met).
- Chain tip advancing at the active cadence: `systemctl --user is-active
  bitcoind-miner-regtest` = active, OR `mine-slow.sh` running (unit stopped), verified by
  polling `getblockcount` twice ~25 s apart and seeing ≥1 block advance.
- Frigate regtest subscription health probed on the code host: connect to `127.0.0.1:50002`
  and send `server.version` FIRST (wire contract), then `blockchain.headers.subscribe`.

The 2026-12-03 capture started when the owner said "watch the logs"; the send landed ~3 s
later (luck: logcat ring rotates flutter lines in ~20 min).

## P1 (PROPOSED — arbitration pending) — user-journey lane

Standing user-smoke leg triggered whenever a wallet-side fix lands: drive the emulator
through real journeys asserted on USER INTENT, not B-IDs — fresh wallet → receive screen →
payment → pending line visible → mine → confirm + pending line gone → all spinners/bars/
banners back to idle; send flow end-to-end; history coherent; balance arithmetic correct
on screen at every step; idle wallet ≥3 sync cadences with nothing spinning or stale.
Verdicts are Finding cards, not pass/fail. Fix cards gain a mandatory acceptance line:
"user-journey leg green on emulator", distinct from logcat/DB evidence. Tooling:
extend `rust/tests/rig_b81_device_ui.py` (Transact-tab over adb) with journey scripts.
OPEN (owner arbitration): emulator-only or also Pixel 6a?

## P5 (PROPOSED — arbitration pending, depends on P1) — loop integration

When the unified dana-dev-loop tick drains both lanes, run the P1 user-journey soak on the
emulator before emitting JANITOR; findings create cards and re-arm the lane.
OPEN (owner arbitration): soak nightly or per-landed-fix?

## Status

- Adopted and live: P2, P3, P4 (this commit; P2 unit installed and verified mining on the
  code host 2026-12-03).
- Blocked on owner arbitration: P1 scope, P5 cadence.
- External review: dsh pass on this file (session-b8a15768) — accepted: Restart=always,
  After=bitcoind-regtest, journal-logging note, linger fact, inline perimeter triggers,
  P3/P4 operationalization; rejected: PartOf (would recreate the freeze — see P2 rules).
