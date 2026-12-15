#!/usr/bin/env python3
"""User-test evidence-bundle verifier (fail-closed) — ut-enforcement, t_399bab77.

USER-TEST / device-acceptance cards must not close on the worker's self-report
alone: that is the circular self-evaluation loop the frigate-v3 lane incident
came from. This tool is the machine-checkable counterpart. It validates an
evidence bundle directory written by the device harness (the rig_b81 drivers
already write --evidence-dir: a jsonl run log, uiautomator dumps, screencaps)
and answers one question: does the bundle PROVE a passing run of the claimed
stage, or not?

Checks (each reported individually; any FAIL = exit 1):
  1. evidence dir exists;
  2. dir-name convention: a `ut-<task>-evidence`-shaped dir must carry the
     claimed --task id (a dir not following the convention is a WARN, custom
     dirs stay allowed);
  3. a jsonl run log exists and parses (every line a JSON object; the
     canonical name is `ui_leg.jsonl`, exactly one other *.jsonl is accepted
     and named);
  4. a start record (`"kind": "start"`) is present;
  5. a terminal record (`"kind"` in {end, terminal}) is present;
  6. every record's `ts` is ISO-8601 UTC (explicit zero offset — a naive ISO
     string is a failure, fail-closed) or epoch seconds (the float form the
     harness' `time.time()` writes; interpreted as UTC);
  7. every timestamp is within --max-age-h (default 72) of now, and none is
     in the future (> 5 min skew — fabricated/clock-skewed evidence fails);
  8. at least one non-empty screencap (*.png/*.jpg) exists;
  9. the last terminal record carries `"exit": 0` matching the claimed
     --stage, and `"serial"` equal to --serial when --serial is given.

Exit 0 = bundle valid; exit 1 = fail-closed with a per-check report naming
each failure (missing file, stale timestamp, exit mismatch, unparsable log,
...). --warn-only downgrades every failure to a WARN line + exit 0 (trial
runs only — a closure gate must never pass through it by default).

Card-closure convention: future USER-TEST / device-acceptance cards state
their evidence-dir at creation; the review-contract gate runs THIS verifier
against that dir and reads its exit status and per-check report — not the
worker's summary text. A card closes on `exit 0` from a bundle whose terminal
record matches the card's stage/serial, and a FAIL here is a finding against
the card, exactly as if the run itself had failed. Adoption is card-by-card
at creation: this tool modifies no existing card, gate or harness file.

Self-test (fixture mode, no rig, wired into the justfile review-gate recipe
behind one marked line):
    python3 scripts/verify_user_test_evidence.py --self-test
runs scripts/test_verify_user_test_evidence.py (unittest, tempdir fixtures
covering every failure mode plus the two positive controls) and exits with
its status.

Rollback = `git revert` this card's single commit (or delete the marked
justfile lines and the two scripts). Pure stdlib; no network, no git history
assumptions, deterministic.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone

LOG_NAME = "ui_leg.jsonl"
START_KINDS = {"start"}
TERMINAL_KINDS = {"end", "terminal"}
IMAGE_EXTS = (".png", ".jpg", ".jpeg")
DIR_CONVENTION_RE = re.compile(r"^ut-(.+?)-evidence$")
FUTURE_SKEW_S = 300  # tolerate small clock skew, fail on future-dated evidence
DEFAULT_MAX_AGE_H = 72.0


def parse_ts(value):
    """Return an aware UTC datetime for an ISO-UTC string or epoch number,
    else None (unparsable / naive ISO / non-UTC offset are all rejected)."""
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        try:
            return datetime.fromtimestamp(value, tz=timezone.utc)
        except (OverflowError, OSError, ValueError):
            return None
    if isinstance(value, str):
        s = value.strip()
        if s.endswith(("Z", "z")):
            s = s[:-1] + "+00:00"
        try:
            dt = datetime.fromisoformat(s)
        except ValueError:
            return None
        if dt.tzinfo is None:
            return None  # naive ISO is not ISO-UTC — fail-closed
        if dt.utcoffset().total_seconds() != 0:
            return None  # ISO-UTC means offset zero, not "any offset"
        return dt.astimezone(timezone.utc)
    return None


class Report:
    def __init__(self, warn_only=False):
        self.warn_only = warn_only
        self.lines = []

    def fail(self, name, detail):
        self.lines.append(("WARN" if self.warn_only else "FAIL", name, detail))

    def warn(self, name, detail):
        self.lines.append(("WARN", name, detail))

    def ok(self, name, detail=""):
        self.lines.append(("PASS", name, detail))

    @property
    def failed(self):
        return any(s == "FAIL" for s, _, _ in self.lines)

    def render(self, verdict):
        for status, name, detail in self.lines:
            suffix = f": {detail}" if detail else ""
            print(f"{status} {name}{suffix}")
        n_fail = sum(1 for s, _, _ in self.lines if s == "FAIL")
        n_warn = sum(1 for s, _, _ in self.lines if s == "WARN")
        print(f"evidence bundle: {verdict} ({n_fail} fail, {n_warn} warn)")
        return 0 if verdict == "VALID" else 1


def locate_log(entries):
    """Pick the jsonl run log: canonical name first, else exactly one other
    .jsonl; ambiguous (multiple) or absent -> (None, reason)."""
    if LOG_NAME in entries:
        return LOG_NAME, None
    others = sorted(e for e in entries
                    if e.endswith(".jsonl") and not e.startswith("."))
    if not others:
        return None, f"missing jsonl log ({LOG_NAME}) in bundle"
    if len(others) > 1:
        return None, ("missing jsonl log: ambiguous — no %s and multiple "
                      "candidates: %s" % (LOG_NAME, ", ".join(others)))
    return others[0], None


def verify(evidence_dir, task, stage, serial=None, max_age_h=DEFAULT_MAX_AGE_H,
           warn_only=False):
    rep = Report(warn_only=warn_only)
    now = datetime.now(timezone.utc)

    if not os.path.isdir(evidence_dir):
        rep.fail("evidence-dir", f"not a directory: {evidence_dir}")
        return rep
    rep.ok("evidence-dir", evidence_dir)

    base = os.path.basename(os.path.normpath(evidence_dir))
    m = DIR_CONVENTION_RE.match(base)
    if m and m.group(1) != task:
        rep.fail("dir-convention",
                 f"task-id mismatch: dir names '{m.group(1)}' but --task is "
                 f"'{task}'")
    elif not m:
        rep.warn("dir-convention",
                 f"dir '{base}' does not follow the ut-<task>-evidence "
                 f"convention; task convention not machine-checkable")
    else:
        rep.ok("dir-convention", base)

    try:
        entries = sorted(os.listdir(evidence_dir))
    except OSError as e:
        rep.fail("evidence-dir", f"unreadable: {e}")
        return rep

    log_name, err = locate_log(entries)
    if err:
        rep.fail("log", err)
        return rep
    rep.ok("log", log_name)

    records = []
    parse_errors = []
    with open(os.path.join(evidence_dir, log_name), encoding="utf-8") as f:
        for lineno, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError as e:
                parse_errors.append(f"line {lineno}: {e.msg}")
                continue
            if not isinstance(obj, dict):
                parse_errors.append(f"line {lineno}: not a JSON object")
                continue
            records.append(obj)
    if parse_errors:
        rep.fail("log-parse",
                 "unparsable log (%s): %s" % (log_name, "; ".join(parse_errors[:5])))
    if not records:
        rep.fail("log-empty", f"{log_name} has no records")
        return rep
    rep.ok("log-parse", f"{len(records)} records")

    starts = [r for r in records if r.get("kind") in START_KINDS]
    if not starts:
        rep.fail("start-record", "missing start record (kind=start)")
    else:
        rep.ok("start-record", f"line {records.index(starts[0]) + 1}")

    terminals = [r for r in records if r.get("kind") in TERMINAL_KINDS]
    if not terminals:
        rep.fail("terminal-record",
                 "missing terminal record (kind in end/terminal)")
    else:
        if len(terminals) > 1:
            rep.warn("terminal-record",
                     f"{len(terminals)} terminal records; validating the last")
        rep.ok("terminal-record", "present")

    # timestamps: parseable + within max-age + not future-dated
    ts_failures = []
    stale_failures = []
    for i, rec in enumerate(records, 1):
        if "ts" not in rec:
            ts_failures.append(f"line {i}: record has no ts")
            continue
        dt = parse_ts(rec["ts"])
        if dt is None:
            ts_failures.append(
                f"line {i}: ts {rec['ts']!r} is not ISO-UTC nor epoch seconds")
            continue
        age_h = (now - dt).total_seconds() / 3600.0
        if age_h > max_age_h:
            stale_failures.append(
                f"line {i}: stale timestamp {dt.isoformat()} "
                f"(age {age_h:.1f}h > max-age {max_age_h:g}h)")
        elif age_h < -FUTURE_SKEW_S / 3600.0:
            stale_failures.append(
                f"line {i}: timestamp in the future {dt.isoformat()} "
                f"(> {FUTURE_SKEW_S}s skew)")
    if ts_failures:
        rep.fail("timestamps", "; ".join(ts_failures[:5]))
    else:
        rep.ok("timestamps", "all records ISO-UTC or epoch")
    if stale_failures:
        rep.fail("timestamp-age", "; ".join(stale_failures[:5]))
    else:
        rep.ok("timestamp-age", f"all within {max_age_h:g}h")

    screencaps = [e for e in entries if e.lower().endswith(IMAGE_EXTS)]
    non_empty = [e for e in screencaps
                 if os.path.getsize(os.path.join(evidence_dir, e)) > 0]
    if not non_empty:
        detail = ("no non-empty screencap file" if not screencaps else
                  "no non-empty screencap file — present but empty: "
                  + ", ".join(screencaps))
        rep.fail("screencap", detail)
    else:
        rep.ok("screencap", f"{len(non_empty)} non-empty "
                            f"(e.g. {non_empty[0]})")

    if terminals:
        term = terminals[-1]
        exit_val = term.get("exit")
        if not isinstance(exit_val, int) or isinstance(exit_val, bool):
            rep.fail("terminal-exit",
                     f"terminal record has no integer exit (got "
                     f"{exit_val!r})")
        elif exit_val != 0:
            rep.fail("terminal-exit",
                     f"exit mismatch: terminal record exit={exit_val} "
                     f"(claimed stage must have exited 0)")
        else:
            rep.ok("terminal-exit", "0")
        term_stage = term.get("stage")
        if term_stage != stage:
            rep.fail("terminal-stage",
                     f"stage mismatch: terminal record stage={term_stage!r} "
                     f"but --stage is {stage!r}")
        else:
            rep.ok("terminal-stage", stage)
        if serial is not None:
            term_serial = term.get("serial")
            if term_serial != serial:
                rep.fail("terminal-serial",
                         f"serial mismatch: terminal record serial="
                         f"{term_serial!r} but --serial is {serial!r}")
            else:
                rep.ok("terminal-serial", serial)
    return rep


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="User-test evidence-bundle verifier (fail-closed).")
    ap.add_argument("--evidence-dir", help="evidence bundle directory")
    ap.add_argument("--task", help="card id the bundle must belong to")
    ap.add_argument("--stage", help="harness stage the run must have passed")
    ap.add_argument("--serial", default=None,
                    help="device serial the terminal record must carry")
    ap.add_argument("--max-age-h", type=float, default=DEFAULT_MAX_AGE_H,
                    help="max age of timestamps in hours (default 72)")
    ap.add_argument("--warn-only", action="store_true",
                    help="downgrade failures to WARN + exit 0 (trial runs)")
    ap.add_argument("--self-test", action="store_true",
                    help="run the unittest fixture suite and exit with its "
                         "status (no rig, no live run)")
    args = ap.parse_args(argv)

    if args.self_test:
        test_file = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "test_verify_user_test_evidence.py")
        r = subprocess.run([sys.executable, test_file])
        return r.returncode

    missing = [f for f, v in (("--evidence-dir", args.evidence_dir),
                              ("--task", args.task),
                              ("--stage", args.stage)) if not v]
    if missing:
        ap.error("required: " + ", ".join(missing))

    rep = verify(evidence_dir=args.evidence_dir, task=args.task,
                 stage=args.stage, serial=args.serial,
                 max_age_h=args.max_age_h, warn_only=args.warn_only)
    verdict = "VALID" if not rep.failed else "INVALID"
    return rep.render(verdict)


if __name__ == "__main__":
    sys.exit(main())
