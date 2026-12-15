#!/usr/bin/env python3
"""Tests for scripts/pin_control_assertions.py (control-freshness pins).

Run:  python3 scripts/test_pin_control_assertions.py
Pure stdlib (unittest). Fixtures are tiny in-memory repo trees built in a
tempdir; the CLI is driven via subprocess so the exit codes are exercised for
real. The final test runs `check` against the REAL repo when invoked from a
worktree (the pins-match-tip acceptance).
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPTS_DIR)

import pin_control_assertions as pca  # noqa: E402

DOC = """# BEHAVIOR.md

## 10. Out of scope

irrelevant

## 11. B-rule traceability — covering test per rule

| Rule | Covering test (file::name) |
| --- | --- |
| B9.9 | COVERED — device acceptance run `rust/tests/harness.py --stage forcestop` (t_x, PASS) |
| B9.8 | COVERED — `rust/tests/harness.py --stage forcestop` + positively controlled by `--stage forcestop-control` |
| B9.7 | PARTIAL — device run `rust/tests/harness.py --stage control` (control cited, but the row is not COVERED) |
| B9.6 | UNCOVERED — carried contract |

## 12. Next
"""

HARNESS = '''#!/usr/bin/env python3
"""Harness."""
import sys

def require(cond, msg):
    if not cond:
        print(msg)
        sys.exit(1)

def stage_forcestop():
    x = setup()
    require(x >= 10,
            "B9.9: assertion one failed")
    sys.exit(0)

def stage_forcestop_control():
    poison()
    landed = try_write()
    if landed:
        sys.exit(1)
    sys.exit(0)

def stage_control():
    require(False, "must fail")
    sys.exit(0)

def not_a_stage():
    pass
'''


def make_repo(tmp, doc=DOC, harness=HARNESS):
    os.makedirs(os.path.join(tmp, "docs"), exist_ok=True)
    os.makedirs(os.path.join(tmp, "rust", "tests"), exist_ok=True)
    with open(os.path.join(tmp, "docs", "BEHAVIOR.md"), "w") as f:
        f.write(doc)
    with open(os.path.join(tmp, "rust", "tests", "harness.py"), "w") as f:
        f.write(harness)
    return tmp


def script_path():
    return os.path.join(SCRIPTS_DIR, "pin_control_assertions.py")


def run_cli(tmp, *argv):
    return subprocess.run(
        [sys.executable, script_path(), "--repo-root", tmp] + list(argv),
        capture_output=True, text=True)


def read_harness(tmp):
    path = os.path.join(tmp, "rust", "tests", "harness.py")
    with open(path) as f:
        return f.read(), path


class CoveredStagesTest(unittest.TestCase):
    def test_reuses_citation_grammar_covered_rows_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(
                pca.covered_stages(tmp),
                [("rust/tests/harness.py", "forcestop"),
                 ("rust/tests/harness.py", "forcestop-control")])

    def test_bare_stage_citation_inherits_last_cited_file(self):
        # B9.8's `--stage forcestop-control` names no file; it must resolve
        # against the row's last-cited file, exactly like vbc's grammar.
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            pairs = pca.covered_stages(tmp)
            self.assertIn(("rust/tests/harness.py", "forcestop-control"), pairs)


class ExtractStageBlockTest(unittest.TestCase):
    def test_block_bounds(self):
        block = pca.extract_stage_block(HARNESS, "forcestop")
        self.assertTrue(block.startswith("def stage_forcestop():"))
        self.assertIn("require(x >= 10,", block)
        self.assertIn("B9.9: assertion one failed", block)
        self.assertNotIn("def stage_forcestop_control", block)
        self.assertNotIn("def not_a_stage", block)

    def test_control_block_contains_poison_and_exit_ladder(self):
        block = pca.extract_stage_block(HARNESS, "forcestop-control")
        self.assertIn("poison()", block)
        self.assertIn("if landed:", block)
        self.assertIn("sys.exit(1)", block)

    def test_unknown_stage_returns_none(self):
        self.assertIsNone(pca.extract_stage_block(HARNESS, "nope"))

    def test_hash_is_stable_and_sensitive(self):
        a = pca.block_hash(pca.extract_stage_block(HARNESS, "forcestop"))
        b = pca.block_hash(pca.extract_stage_block(HARNESS, "forcestop"))
        self.assertEqual(a, b)
        mutated = HARNESS.replace("x >= 10", "x >= 0")
        c = pca.block_hash(pca.extract_stage_block(mutated, "forcestop"))
        self.assertNotEqual(a, c)


class PinCheckCliTest(unittest.TestCase):
    def test_pin_writes_pins_file_then_check_clean(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            r = run_cli(tmp, "pin")
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            pins_path = os.path.join(tmp, "scripts", "coverage_pins.json")
            self.assertTrue(os.path.isfile(pins_path))
            with open(pins_path) as f:
                data = json.load(f)
            self.assertEqual(
                sorted((p["file"], p["stage"]) for p in data["pins"]),
                [("rust/tests/harness.py", "forcestop"),
                 ("rust/tests/harness.py", "forcestop-control")])
            for p in data["pins"]:
                self.assertTrue(p["block_sha256"])
                self.assertTrue(p["pinned_at_commit"])
                self.assertTrue(p["pinned_at_utc"])
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 0, c.stdout + c.stderr)

    def test_check_bites_on_softened_expected_value(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(run_cli(tmp, "pin").returncode, 0)
            src, path = read_harness(tmp)
            with open(path, "w") as f:
                f.write(src.replace("x >= 10", "x >= -1"))
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 1)
            self.assertIn("forcestop", c.stdout + c.stderr)
            self.assertIn("drift", c.stdout + c.stderr)

    def test_check_bites_on_softened_exit_semantics(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(run_cli(tmp, "pin").returncode, 0)
            src, path = read_harness(tmp)
            # soften the control's bite: poison-landed no longer exits 1
            with open(path, "w") as f:
                f.write(src.replace("""    if landed:
        sys.exit(1)""", """    if landed:
        sys.exit(0)"""))
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 1)
            self.assertIn("forcestop-control", c.stdout + c.stderr)

    def test_check_fails_on_unpinned_covered_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(run_cli(tmp, "pin").returncode, 0)
            doc_path = os.path.join(tmp, "docs", "BEHAVIOR.md")
            with open(doc_path) as f:
                doc = f.read()
            with open(doc_path, "w") as f:
                f.write(doc.replace(
                    "| B9.6 | UNCOVERED — carried contract |",
                    "| B9.6 | COVERED — device run `rust/tests/harness.py --stage control` |"))
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 1)
            self.assertIn("control", c.stdout + c.stderr)
            self.assertIn("unpinned", c.stdout + c.stderr)

    def test_check_fails_on_stale_pin(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(run_cli(tmp, "pin").returncode, 0)
            doc_path = os.path.join(tmp, "docs", "BEHAVIOR.md")
            with open(doc_path) as f:
                doc = f.read()
            with open(doc_path, "w") as f:
                f.write(doc.replace(
                    " + positively controlled by `--stage forcestop-control`", ""))
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 1)
            self.assertIn("stale", c.stdout + c.stderr)

    def test_check_fails_when_pinned_stage_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(run_cli(tmp, "pin").returncode, 0)
            src, path = read_harness(tmp)
            with open(path, "w") as f:
                f.write(src.replace("def stage_forcestop():",
                                    "def stage_forcestop_v2():"))
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 1)
            self.assertIn("forcestop", c.stdout + c.stderr)

    def test_warn_only_downgrades_to_exit_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            self.assertEqual(run_cli(tmp, "pin").returncode, 0)
            src, path = read_harness(tmp)
            with open(path, "w") as f:
                f.write(src.replace("x >= 10", "x >= -1"))
            c = run_cli(tmp, "check", "--warn-only")
            self.assertEqual(c.returncode, 0, c.stdout + c.stderr)
            self.assertIn("WARN", c.stdout + c.stderr)

    def test_check_without_pins_file_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            make_repo(tmp)
            c = run_cli(tmp, "check")
            self.assertEqual(c.returncode, 1)
            self.assertIn("coverage_pins.json", c.stdout + c.stderr)


class RealRepoAcceptance(unittest.TestCase):
    def test_check_clean_on_real_repo_tip(self):
        """The committed pins snapshot must match the real tip (acceptance)."""
        r = subprocess.run([sys.executable, script_path(), "check"],
                           capture_output=True, text=True,
                           cwd=os.path.dirname(SCRIPTS_DIR))
        self.assertEqual(r.returncode, 0,
                         "check failed on the real repo:\n" + r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
