#!/usr/bin/env python3
"""Tests for scripts/verify_user_test_evidence.py (ut-enforcement evidence verifier).

Run:  python3 scripts/test_verify_user_test_evidence.py
Pure stdlib (unittest). Each test builds a fixture evidence bundle in a
tempdir (jsonl log + screencap, in the shape the rig_b81 drivers write) and
drives the verifier through its real CLI, asserting exit codes and the
named-failure tokens of its per-check report. The two positive-control tests
corrupt exactly one field of a valid fixture (flip exit 0 -> 1, backdate a
timestamp) and require the verifier to exit 1 naming the corruption.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPTS_DIR)

SCRIPT = os.path.join(SCRIPTS_DIR, "verify_user_test_evidence.py")
PNG_MAGIC = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32

SERIAL = "emulator-5556"
STAGE = "forcestop"
TASK = "t_ut_case1"


def iso(dt):
    return dt.astimezone(timezone.utc).isoformat()


def make_bundle(d, records, screencaps=1, log_name="ui_leg.jsonl",
                empty_screencap=False, extra_files=()):
    os.makedirs(d, exist_ok=True)
    if records is not None:
        with open(os.path.join(d, log_name), "w") as f:
            for r in records:
                f.write(json.dumps(r) + "\n")
    for i in range(screencaps):
        name = os.path.join(d, f"sc-{i}.png")
        with open(name, "wb") as f:
            f.write(b"" if empty_screencap else PNG_MAGIC)
    for name, data in extra_files:
        with open(os.path.join(d, name), "w") as f:
            f.write(data)
    return d


def valid_records(now=None):
    now = now if now is not None else time.time()
    return [
        {"ts": now, "kind": "start", "stage": STAGE, "serial": SERIAL},
        {"ts": now, "kind": "info", "detail": "screencap balance"},
        {"ts": now, "kind": "end", "stage": STAGE, "exit": 0, "serial": SERIAL},
    ]


def run_verifier(d, extra=()):
    cmd = [sys.executable, SCRIPT, "--evidence-dir", d,
           "--task", TASK, "--stage", STAGE] + list(extra)
    return subprocess.run(cmd, capture_output=True, text=True)


class EvidenceVerifierTests(unittest.TestCase):
    def bundle(self, name):
        return os.path.join(self.tmp.name, name)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    # --- positive path -----------------------------------------------------
    def test_valid_bundle_passes(self):
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), valid_records())
        r = run_verifier(d)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("VALID", r.stdout)

    def test_iso_utc_timestamps_accepted(self):
        now = datetime.now(timezone.utc)
        recs = [
            {"ts": iso(now), "kind": "start", "stage": STAGE, "serial": SERIAL},
            {"ts": iso(now), "kind": "end", "stage": STAGE, "exit": 0,
             "serial": SERIAL},
        ]
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_serial_check_skipped_when_not_given(self):
        recs = [
            {"ts": time.time(), "kind": "start", "stage": STAGE},
            {"ts": time.time(), "kind": "end", "stage": STAGE, "exit": 0},
        ]
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # --- per-check failure modes -------------------------------------------
    def test_missing_log_fails(self):
        d = self.bundle("ut-%s-evidence" % TASK)
        os.makedirs(d)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("missing jsonl log", r.stdout)

    def test_unparsable_log_fails(self):
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), None,
                        extra_files=[("ui_leg.jsonl", "{not json\n")])
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("unparsable", r.stdout)

    def test_missing_start_record_fails(self):
        recs = valid_records()[1:]
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("missing start record", r.stdout)

    def test_missing_terminal_record_fails(self):
        recs = valid_records()[:-1]
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("missing terminal record", r.stdout)

    def test_no_screencap_fails(self):
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), valid_records(),
                        screencaps=0)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("no non-empty screencap", r.stdout)

    def test_empty_screencap_fails(self):
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), valid_records(),
                        empty_screencap=True)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("no non-empty screencap", r.stdout)

    def test_stale_timestamp_fails(self):
        old = time.time() - 73 * 3600  # beyond default --max-age-h 72
        recs = valid_records(now=old)
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("stale", r.stdout)

    def test_future_timestamp_fails(self):
        recs = valid_records(now=time.time() + 3600)
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("future", r.stdout)

    def test_naive_iso_timestamp_fails(self):
        # ISO without timezone is not ISO-UTC — fail-closed.
        naive = datetime.now(timezone.utc).replace(tzinfo=None).isoformat()
        recs = [
            {"ts": naive, "kind": "start", "stage": STAGE, "serial": SERIAL},
            {"ts": naive, "kind": "end", "stage": STAGE, "exit": 0,
             "serial": SERIAL},
        ]
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("timestamp", r.stdout)

    def test_exit_mismatch_fails(self):
        recs = valid_records()
        recs[-1]["exit"] = 1
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("exit mismatch", r.stdout)

    def test_stage_mismatch_fails(self):
        recs = valid_records()
        recs[-1]["stage"] = "full"
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("stage mismatch", r.stdout)

    def test_serial_mismatch_fails(self):
        recs = valid_records()
        recs[-1]["serial"] = "emulator-9999"
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d, extra=["--serial", SERIAL])
        self.assertEqual(r.returncode, 1)
        self.assertIn("serial mismatch", r.stdout)

    def test_task_dir_convention_mismatch_fails(self):
        d = make_bundle(self.bundle("ut-t_other-evidence"), valid_records())
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("task-id mismatch", r.stdout)

    def test_nonconventional_dir_warns_only(self):
        d = make_bundle(self.bundle("custom-evidence"), valid_records())
        r = run_verifier(d)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("WARN", r.stdout)

    # --- warn-only downgrade ------------------------------------------------
    def test_warn_only_downgrades_failures_to_exit0(self):
        recs = valid_records()
        recs[-1]["exit"] = 1
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d, extra=["--warn-only"])
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("WARN", r.stdout)
        self.assertIn("exit mismatch", r.stdout)

    # --- positive controls (card requirement) --------------------------------
    def test_positive_control_exit_flip(self):
        recs = valid_records()
        recs[-1]["exit"] = 1  # corrupt exactly one field
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("exit mismatch", r.stdout)
        self.assertIn("exit=1", r.stdout)

    def test_positive_control_backdate(self):
        old = time.time() - 100 * 3600  # backdate every timestamp
        recs = valid_records(now=old)
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK), recs)
        r = run_verifier(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("stale", r.stdout)

    # --- max-age override -----------------------------------------------------
    def test_max_age_override_accepts_old_bundle(self):
        old = time.time() - 100 * 3600
        d = make_bundle(self.bundle("ut-%s-evidence" % TASK),
                        valid_records(now=old))
        r = run_verifier(d, extra=["--max-age-h", "200"])
        self.assertEqual(r.returncode, 0, r.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
