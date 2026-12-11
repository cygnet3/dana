#!/usr/bin/env python3
"""Tests for scripts/verify_behavior_coverage.py (§11 <-> harness sync checker).

Run:  python3 scripts/test_verify_behavior_coverage.py
Pure stdlib (unittest). Fixtures are tiny in-memory repo trees built in a
tempdir, so the checker's parsing/resolution rules are tested in isolation;
the final test runs the checker against the REAL repo when invoked from a
worktree (the tip-clean acceptance).
"""
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPTS_DIR)

import verify_behavior_coverage as vbc  # noqa: E402

DOC = """# BEHAVIOR.md

## 10. Out of scope

irrelevant

## 11. B-rule traceability — covering test per rule

| Rule | Covering test (file::name) |
| --- | --- |
| B9.9 | COVERED — device acceptance run `rust/tests/rig_b81_device_ui.py --stage forcestop` (t_x, PASS) |
| B9.8 | COVERED — `rust/tests/rig_b81_device_ui.py --stage forcestop` + positively controlled by `--stage forcestop-control` |
| B9.7 | `test/services/example_test.dart::does the thing when configured` |
| B9.6 | PARTIAL — `test/services/example_test.dart::leg one exists` |
| B9.5 | UNCOVERED — carried contract |
| B9.4 | COVERED — `test/services/wrapped_test.dart::wake while idle and lastscan stale: the trigger runs a fresh scan cycle` |
| B9.3 | `test/services/grouped_test.dart::FrigateEventHandler — shared sync checkpoint (R14) R14: a Confirmed event advances the checkpoint` |
| B9.2 | `test/repositories/group_test.dart::B6.1/B4.2 — send-availability from confirmed balance only (a)/(b)/(c)` |
| B9.1 | `test/repositories/group_test.dart::B6.1/B4.2 — send-availability from confirmed balance only (a) a pending candidate never joins availability...` |
| B9.0 | COVERED — `rust/tests/rig_b81_acceptance.rs::rig_b81_three_phase_acceptance` |
| B8.9 | `test/services/example_test.dart::does the thing when configured` + `...leg one exists` |
| B8.8 | `test/repositories/group_test.dart::B6.1/B4.2 — send-availability from confirmed balance only (a) a pending candidate never joins availability...` + `(b) after graduation the sats become available` |
"""

DEVICE_UI = '''#!/usr/bin/env python3
"""Rig B8.1 device/UI harness.

Stages (choose with --stage):
  snapshot / control / full / forcestop / forcestop-control
"""
import argparse

def stage_snapshot(): ...
def stage_control(): ...
def stage_full(): ...
def stage_forcestop(): ...
def stage_forcestop_control(): ...

p = argparse.ArgumentParser()
p.add_argument("--stage", choices=["snapshot", "control", "full", "forcestop",
                                   "forcestop-control"])
'''

ACCEPTANCE = """#[cfg(test)]
mod tests {
    #[test]
    #[ignore]
    fn rig_b81_three_phase_acceptance() { assert!(true); }
}
"""

EXAMPLE_TEST = """import 'package:test/test.dart';
void main() {
  test('does the thing when configured', () {});
  test('leg one exists', () {});
}
"""

# Dart test name wrapped across lines via adjacent string-literal concatenation.
WRAPPED_TEST = """import 'package:test/test.dart';
void main() {
  test(
      'wake while idle and lastscan stale: the trigger runs a fresh '
      'scan cycle',
      () {});
}
"""

GROUPED_TEST = """import 'package:test/test.dart';
void main() {
  group('FrigateEventHandler — shared sync checkpoint (R14)', () {
    test('R14: a Confirmed event advances the checkpoint', () {});
  });
}
"""

GROUP_TEST = """import 'package:test/test.dart';
void main() {
  group('B6.1/B4.2 — send-availability from confirmed balance only', () {
    test(
        '(a) a pending candidate never joins availability: confirmed X '
        'stays X, and the candidate outpoint is absent from the spendable set',
        () {});
    test('(b) after graduation the sats become available', () {});
    test('(c) a dropped candidate never affects availability', () {});
  });
}
"""


def build_tree(root, doc=DOC, device_ui=DEVICE_UI):
    os.makedirs(os.path.join(root, "docs"), exist_ok=True)
    with open(os.path.join(root, "docs", "BEHAVIOR.md"), "w") as f:
        f.write(doc)
    os.makedirs(os.path.join(root, "rust", "tests"), exist_ok=True)
    with open(os.path.join(root, "rust", "tests", "rig_b81_device_ui.py"), "w") as f:
        f.write(device_ui)
    with open(os.path.join(root, "rust", "tests", "rig_b81_acceptance.rs"), "w") as f:
        f.write(ACCEPTANCE)
    for rel, body in [
        ("test/services/example_test.dart", EXAMPLE_TEST),
        ("test/services/wrapped_test.dart", WRAPPED_TEST),
        ("test/services/grouped_test.dart", GROUPED_TEST),
        ("test/repositories/group_test.dart", GROUP_TEST),
    ]:
        path = os.path.join(root, *rel.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(body)


def failures_for(root):
    report = vbc.check(root)
    return report.failures


class BehaviorCoverageCheckerTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = self._tmp.name
        build_tree(self.root)

    def tearDown(self):
        self._tmp.cleanup()

    def test_clean_fixture_passes(self):
        self.assertEqual(failures_for(self.root), [])

    def test_section_extraction_scopes_to_11(self):
        text = open(os.path.join(self.root, "docs", "BEHAVIOR.md")).read()
        section = vbc.extract_section(text)
        self.assertIn("B9.9", section)
        self.assertNotIn("## 10.", section)

    def test_covered_row_without_citation_fails(self):
        doc = DOC.replace(
            "| B9.5 | UNCOVERED — carried contract |",
            "| B9.5 | COVERED — carried contract |",
        )
        with open(os.path.join(self.root, "docs", "BEHAVIOR.md"), "w") as f:
            f.write(doc)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B9.5" for f in fails), fails)

    def test_renamed_stage_fails(self):
        harness = os.path.join(self.root, "rust", "tests", "rig_b81_device_ui.py")
        body = open(harness).read().replace("forcestopx", "NEVER").replace(
            "forcestop", "forcestopx")
        open(harness, "w").write(body)
        fails = failures_for(self.root)
        rules = {f.rule for f in fails}
        self.assertIn("B9.9", rules)
        self.assertIn("B9.8", rules)

    def test_missing_harness_file_fails(self):
        os.remove(os.path.join(self.root, "rust", "tests", "rig_b81_device_ui.py"))
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B9.9" and "missing file" in f.reason
                            for f in fails), fails)

    def test_shorthand_stage_span_inherits_row_file(self):
        # B9.8 cites the file once, then `--stage forcestop-control` bare;
        # the shorthand span must resolve against the row's file.
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B9.8"], [])
        harness = os.path.join(self.root, "rust", "tests", "rig_b81_device_ui.py")
        body = open(harness).read().replace("forcestop-control", "forcestop-zontrol")
        open(harness, "w").write(body)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B9.8" for f in fails), fails)

    def test_dart_quote_join_resolution(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B9.4"], [])

    def test_group_plus_leg_join_resolution(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B9.3"], [])

    def test_shorthand_paren_legs_resolution(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B9.2"], [])

    def test_prefix_ellipsis_resolution(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B9.1"], [])

    def test_renamed_dart_test_fails(self):
        path = os.path.join(self.root, "test", "services", "example_test.dart")
        body = open(path).read().replace("does the thing when configured",
                                         "does something else")
        open(path, "w").write(body)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B9.7" for f in fails), fails)

    def test_partial_and_uncovered_rows_need_no_citation(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule in ("B9.6", "B9.5")], [])

    def test_continuation_ellipsis_leg_is_checked(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B8.9"], [])
        path = os.path.join(self.root, "test", "services", "example_test.dart")
        with open(path) as f:
            body = f.read()
        body = body.replace("leg one exists", "leg one renamed")
        with open(path, "w") as f:
            f.write(body)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B8.9" for f in fails), fails)

    def test_bare_leg_marker_continuation_is_checked(self):
        fails = failures_for(self.root)
        self.assertEqual([f for f in fails if f.rule == "B8.8"], [])
        path = os.path.join(self.root, "test", "repositories", "group_test.dart")
        with open(path) as f:
            body = f.read()
        body = body.replace("(b) after graduation the sats become available",
                            "(b) after graduation the sats vanish")
        with open(path, "w") as f:
            f.write(body)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B8.8" for f in fails), fails)

    def test_bare_stage_span_without_file_fails(self):
        doc = DOC.replace(
            "| B9.5 | UNCOVERED — carried contract |",
            "| B9.5 | UNCOVERED — controlled by `--stage nonexistent-stage` |",
        )
        with open(os.path.join(self.root, "docs", "BEHAVIOR.md"), "w") as f:
            f.write(doc)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B9.5" and "names no file" in f.reason
                            for f in fails), fails)

    def test_hard_wrapped_row_is_detected_not_skipped(self):
        doc = DOC.replace(
            "| B9.7 | `test/services/example_test.dart::does the thing when configured` |",
            "| B9.7 | `test/services/example_test.dart::does the thing\nwhen configured` |",
        )
        with open(os.path.join(self.root, "docs", "BEHAVIOR.md"), "w") as f:
            f.write(doc)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "<unparsed-row>" for f in fails), fails)

    def test_short_prefix_is_not_a_match(self):
        doc = DOC.replace(
            "| B9.5 | UNCOVERED — carried contract |",
            "| B9.5 | UNCOVERED — `test/services/example_test.dart::does...` |",
        )
        with open(os.path.join(self.root, "docs", "BEHAVIOR.md"), "w") as f:
            f.write(doc)
        fails = failures_for(self.root)
        self.assertTrue(any(f.rule == "B9.5" and "missing test/group name" in f.reason
                            for f in fails), fails)

    def test_exit_2_when_section_missing(self):
        doc = DOC.split("## 11.")[0]
        with open(os.path.join(self.root, "docs", "BEHAVIOR.md"), "w") as f:
            f.write(doc)
        self.assertEqual(vbc.main(["--repo-root", self.root]), 2)

    def test_main_exit_codes(self):
        rc_pass = vbc.main(["--repo-root", self.root])
        self.assertEqual(rc_pass, 0)
        broken = tempfile.mkdtemp()
        build_tree(broken, device_ui=DEVICE_UI.replace("forcestop", "forcestopx"))
        rc_fail = vbc.main(["--repo-root", broken])
        self.assertEqual(rc_fail, 1)

    def test_real_repo_tip_clean(self):
        """Acceptance: the checker passes clean on the current tip."""
        repo = os.path.dirname(SCRIPTS_DIR)
        doc = os.path.join(repo, "docs", "BEHAVIOR.md")
        if not os.path.exists(doc):
            self.skipTest("not run from the repo tree")
        self.assertEqual(failures_for(repo), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
