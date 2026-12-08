#!/usr/bin/env python3
"""Subjective-criteria user-test checklist checker (fail-closed) — ut-enforcement, t_34cdfe66.

Follow-up to the evidence-bundle verifier (t_399bab77): some user-test criteria
are genuinely subjective (UX readability, confirmation-gate clarity, ...) and
cannot be asserted in the device harness. Until now they were closed on the
tester's prose alone. The two-pass rule: a subjective criterion gets a recorded
checklist PLUS an adversarial second look; no checklist file, no closure.

This checker validates a FILLED copy of docs/user-test-checklist.template.md:

  1. every criterion row carries a verdict from {PASS, FAIL, NA};
  2. a PASS requires a non-empty evidence pointer (screencap filename or log
     line ref from the card's evidence bundle);
  3. a FAIL row requires a note;
  4. no template placeholder text (<like this>) remains outside the Convention
     section;
  5. at least one criterion row exists (an unfilled/restructured checklist is
     a failure, not a pass).

Any violation = exit 1 with a per-row report naming the row. --warn-only
downgrades every violation to a WARN line + exit 0 (trial runs only — a
closure gate must never pass through it by default).

Card-closure convention: the tester fills one checklist per subjective-criteria
card and commits it into the evidence bundle; the review-contract gate runs
this checker and reads its output, not the tester's summary.

Self-test (fixture mode, no rig, wired into the justfile review-gate recipe
behind one marked line):
    python3 scripts/check_user_test_checklist.py --self-test
drives this CLI through its real interface against the repo fixtures in
tests/user-test-checklist/ (one valid fixture; one invalid fixture per failure
mode) plus the pristine template, asserting exit codes and named rows.

Rollback = `git revert` this card's single commit (or delete the marked
justfile line plus docs/user-test-checklist.template.md,
scripts/check_user_test_checklist.py and tests/user-test-checklist/).
Pure stdlib; no network, no git history assumptions, deterministic.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import unittest

VERDICTS = ("PASS", "FAIL", "NA")
PLACEHOLDER_RE = re.compile(r"<[^<>]*>")
SEPARATOR_CELL_RE = re.compile(r"^:?-+:?$")  # GFM separator cell: optional
# alignment colons around one or more dashes (|---|, |:---:|, |:-:|, |---:|).
HEADING_RE = re.compile(r"^#{1,6}\s")

TEMPLATE_REL = os.path.join("docs", "user-test-checklist.template.md")
FIXTURE_DIR_REL = os.path.join("tests", "user-test-checklist")


def repo_root() -> str:
    return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def split_row(line: str) -> list[str]:
    """Split a markdown table row on UNESCAPED pipes into stripped cells."""
    body = line.strip()
    if body.startswith("|"):
        body = body[1:]
    if body.endswith("|"):
        body = body[:-1]
    cells = [c.strip() for c in re.split(r"(?<!\\)\|", body)]
    return [c.replace("\\|", "|") for c in cells]


def is_separator_row(cells: list[str]) -> bool:
    return bool(cells) and all(
        (not c) or SEPARATOR_CELL_RE.match(c) for c in cells
    )


def validate_lines(lines: list[str]) -> tuple[list[tuple[int, str, str]], int]:
    """Validate checklist text lines.

    Returns (problems, n_rows) where each problem is
    (lineno, row_label, message) and row_label is e.g. 'row 3'.
    """
    problems: list[tuple[int, str, str]] = []
    n_rows = 0
    in_convention = False
    for lineno, raw in enumerate(lines, 1):
        line = raw.rstrip("\n")
        stripped = line.strip()

        if HEADING_RE.match(stripped):
            in_convention = (
                stripped.lstrip("#").strip().lower().startswith("convention"))
            continue

        # Placeholder scan: whole file EXCEPT the Convention section, whose
        # prose legitimately quotes template shapes. HTML comments carry no
        # unfilled data and are ignored.
        if not in_convention:
            scan_line = re.sub(r"<!--.*?-->", "", line)
            for m in PLACEHOLDER_RE.finditer(scan_line):
                problems.append(
                    (lineno, "", f"leftover placeholder text: '{m.group(0)}'"))

        if not stripped.startswith("|"):
            continue

        cells = split_row(stripped)
        if not cells or not any(cells):
            continue
        if is_separator_row(cells):
            continue
        if cells[0] == "#":  # table header row
            continue

        n_rows += 1
        while len(cells) < 5:
            cells.append("")
        num, criterion, verdict, evidence, note = (c.strip() for c in cells[:5])
        if len(cells) > 5:
            problems.append((lineno, f"row {num or lineno}",
                             "malformed row: more than 5 cells (escape literal "
                             "pipes in text as \\|)"))
            continue
        label = f"row {num}" if re.fullmatch(r"\d+", num) else f"row {num or '?'}"
        if not criterion:
            problems.append((lineno, label, "empty criterion text"))

        v = verdict.upper()
        if not v:
            problems.append((lineno, label, "empty verdict"))
        elif v not in VERDICTS:
            problems.append((lineno, label,
                             f"invalid verdict '{verdict}' "
                             f"(expected PASS/FAIL/NA)"))
        else:
            if v == "PASS" and not evidence:
                problems.append((lineno, label, "PASS without evidence pointer"))
            if v == "FAIL" and not note:
                problems.append((lineno, label, "FAIL without note"))

    if n_rows == 0:
        problems.append(
            (1, "", "no criterion rows found — checklist is unfilled or "
                    "restructured"))
    return problems, n_rows


def format_report(path: str, problems: list[tuple[int, str, str]]) -> str:
    out = []
    for lineno, label, msg in problems:
        out.append(f"FAIL {path}: {label} (line {lineno}): {msg}")
    return "\n".join(out)


def check_file(path: str) -> tuple[int, str]:
    """Run the full check on one file. Returns (exit_code, report_text)."""
    if not os.path.isfile(path):
        return 1, f"FAIL {path}: file not found"
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.readlines()
    except OSError as exc:
        return 1, f"FAIL {path}: unreadable ({exc})"
    problems, _n_rows = validate_lines(lines)
    report = format_report(path, problems)
    return (1 if problems else 0), report


def run_self_test() -> int:
    """Run the embedded fixture-mode unittest suite; exit with its status."""
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(CheckerSelfTest)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


class CheckerSelfTest(unittest.TestCase):
    """Fixture-mode self-test: drives the real CLI against repo fixtures."""

    @classmethod
    def fixture(cls, name: str) -> str:
        return os.path.join(repo_root(), FIXTURE_DIR_REL, name)

    def run_cli(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, os.path.abspath(__file__), *args],
            capture_output=True, text=True, timeout=60,
        )

    # --- positive control -------------------------------------------------

    def test_valid_fixture_passes(self):
        proc = self.run_cli("--file", self.fixture("valid.md"))
        self.assertEqual(
            proc.returncode, 0,
            f"valid fixture rejected:\n{proc.stdout}\n{proc.stderr}")
        self.assertNotIn("FAIL", proc.stdout)

    # --- the pristine template itself is an unfilled checklist -------------

    def test_template_fails_with_leftover_placeholder(self):
        template = os.path.join(repo_root(), TEMPLATE_REL)
        proc = self.run_cli("--file", template)
        self.assertEqual(proc.returncode, 1, f"template accepted:\n{proc.stdout}")
        self.assertIn("leftover placeholder", proc.stdout)

    # --- one invalid fixture per failure mode, each naming the row ---------

    def test_empty_verdict_fixture_fails_naming_row(self):
        proc = self.run_cli("--file", self.fixture("invalid-empty-verdict.md"))
        self.assertEqual(proc.returncode, 1, f"accepted:\n{proc.stdout}")
        self.assertIn("empty verdict", proc.stdout)
        self.assertIn("row 2", proc.stdout)

    def test_pass_without_pointer_fixture_fails_naming_row(self):
        proc = self.run_cli("--file", self.fixture("invalid-pass-no-pointer.md"))
        self.assertEqual(proc.returncode, 1, f"accepted:\n{proc.stdout}")
        self.assertIn("PASS without evidence pointer", proc.stdout)
        self.assertIn("row 2", proc.stdout)

    def test_leftover_placeholder_fixture_fails(self):
        proc = self.run_cli("--file", self.fixture("invalid-leftover-placeholder.md"))
        self.assertEqual(proc.returncode, 1, f"accepted:\n{proc.stdout}")
        self.assertIn("leftover placeholder", proc.stdout)

    def test_fail_without_note_fixture_fails_naming_row(self):
        proc = self.run_cli("--file", self.fixture("invalid-fail-without-note.md"))
        self.assertEqual(proc.returncode, 1, f"accepted:\n{proc.stdout}")
        self.assertIn("FAIL without note", proc.stdout)
        self.assertIn("row 3", proc.stdout)

    def test_unfilled_checklist_fails(self):
        proc = self.run_cli("--file", self.fixture("invalid-no-rows.md"))
        self.assertEqual(proc.returncode, 1, f"accepted:\n{proc.stdout}")
        self.assertIn("no criterion rows", proc.stdout)

    # --- warn-only downgrade ------------------------------------------------

    def test_warn_only_downgrades_to_exit_zero(self):
        proc = self.run_cli("--warn-only", "--file",
                            self.fixture("invalid-pass-no-pointer.md"))
        self.assertEqual(proc.returncode, 0, f"warn-only still failed:\n{proc.stdout}")
        self.assertIn("WARN", proc.stdout)
        self.assertIn("PASS without evidence pointer", proc.stdout)

    # --- dsh-review regression: GFM alignment separator rows ---------------
    # (dsh session-8757b9f4, finding 1: ^:?-{2,}:?$ misclassified separator
    # rows carrying alignment colons — e.g. |---|:-:|---| — as criterion rows)

    def test_gfm_alignment_separator_is_not_a_criterion_row(self):
        lines = [
            "## Criteria",
            "| # | C | V | E | N |",
            "|---|:-:|---|---|---|",
            "| 1 | readable | PASS | sc.png | |",
        ]
        problems, n_rows = validate_lines(lines)
        self.assertEqual(problems, [], f"false positives: {problems}")
        self.assertEqual(n_rows, 1)

    def test_single_dash_separator_is_not_a_criterion_row(self):
        lines = [
            "## Criteria",
            "| # | C | V | E | N |",
            "| - | - | - | - | - |",
            "| 1 | readable | PASS | sc.png | |",
        ]
        problems, n_rows = validate_lines(lines)
        self.assertEqual(problems, [], f"false positives: {problems}")
        self.assertEqual(n_rows, 1)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Validate a filled user-test checklist (ut-enforcement).")
    parser.add_argument("--file", metavar="FILLED.md",
                        help="the filled checklist to validate")
    parser.add_argument("--warn-only", action="store_true",
                        help="downgrade violations to WARN lines, exit 0")
    parser.add_argument("--self-test", action="store_true",
                        help="run the fixture-mode self-test suite and exit")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()
    if not args.file:
        parser.error("--file FILLED.md is required (or use --self-test)")

    code, report = check_file(args.file)
    if report:
        for line in report.splitlines():
            prefix = "WARN" if args.warn_only else line.split(" ", 1)[0]
            print(f"{prefix} {line.split(' ', 1)[1]}" if args.warn_only else line)
    if code == 0:
        print(f"OK {args.file}: checklist valid")
    return 0 if args.warn_only else code


if __name__ == "__main__":
    sys.exit(main())
