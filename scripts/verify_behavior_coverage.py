#!/usr/bin/env python3
"""§11 <-> harness sync checker for docs/BEHAVIOR.md.

Verifies, at the current tip (grep-level, no git history assumptions):

1. Every §11 row marked COVERED cites at least one covering citation — a row
   claiming harness-backed coverage while citing nothing fails.
2. Every citation in a §11 row resolves against the cited file:
   - `path::name`          → file exists AND `name` appears in it
     (Dart test/group names wrapped across source lines via adjacent
     string-literal concatenation are joined before matching; a citation of
     the form `group name + inner test name` resolves when both parts exist;
     a trailing `...` matches as a floored, word-bounded prefix; trailing
     `(a)/(b)/(c)` shorthand legs are trimmed before matching);
   - `path --stage NAME`   → file exists AND stage NAME appears verbatim
     (word-boundary matched);
   - `...name` / `(b) name` → continuation leg inheriting the row's
     last-cited file; a bare `--stage NAME` naming no file is a failure;
   - other bare backticked prose in a row is NOT a citation and is ignored.
   Known lenient heuristics (by design, grep-level): a trailing `...` cannot
   detect renames past the truncation point; the `(a)/(b)/(c)` shorthand
   verifies the base group/test name, not each leg; a group+leg join
   verifies both parts exist but not their nesting.
3. Any dangling citation (missing file, missing stage, missing test name) is
   reported per row and the process exits 1.

Usage:
    python3 scripts/verify_behavior_coverage.py [--repo-root PATH]

Wire into the gates via the justfile `check-behavior-coverage` recipe.
Pure stdlib; no network, no git history, deterministic.
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from dataclasses import dataclass, field

SECTION_HEADING = "## 11."
ROW_RE = re.compile(r"^\|\s*(B\d+\.\d+[a-z]?)\s*\|(.*?)\|\s*$", re.DOTALL)
STATUS_RE = re.compile(r"^(COVERED|PARTIAL|UNCOVERED)\b")
SPAN_RE = re.compile(r"`([^`]+)`")
PATH = r"[\w][\w./-]*\.(?:py|rs|dart|md)"
CITE_TEST_RE = re.compile(rf"^({PATH})::(.+)$", re.DOTALL)
CITE_STAGE_RE = re.compile(rf"^({PATH})\s+--stage\s+(\S+)$")
CITE_STAGE_BARE_RE = re.compile(r"^--stage\s+(\S+)$")
# Continuation shorthand: `...R14: <leg>` inherits the row's last-cited file;
# `(b) <leg>`-style leg markers likewise. Narrow on purpose — other bare
# backticked prose (e.g. `owned_outputs`, `WalletState._updateWalletState`)
# is NOT a citation and must stay ignored.
CONT_ELLIPSIS_RE = re.compile(r"^\.\.\.(.+)$", re.DOTALL)
CONT_LEG_RE = re.compile(r"^\([a-z]\)\s+(.+)$", re.DOTALL)

# A Dart test/group name may be wrapped across source lines as adjacent
# single-quoted string literals: 'abc '\n  'def'.  Join those before matching.
_DART_QUOTE_JOIN_RE = re.compile(r"'\s*\n\s*'")
_WS_RE = re.compile(r"\s+")
# Trailing shorthand legs like "(a)/(b)/(c)" or "(B3.5/O2)" appended to a
# group/test name in the doc.
_TRAILING_PAREN_RE = re.compile(r"\s*/\s*\([^)]*\)\s*$|\s*\([^)]*\)\s*$")


@dataclass
class Citation:
    file: str
    target: str  # test/group name, or stage name
    kind: str    # "test" | "stage"


@dataclass
class Failure:
    rule: str
    reason: str


@dataclass
class Row:
    rule: str
    status: str | None
    cell: str
    citations: list = field(default_factory=list)


@dataclass
class Report:
    rows: list = field(default_factory=list)
    failures: list = field(default_factory=list)


def extract_section(doc_text: str) -> str:
    """Return the §11 section body (from its heading to the next `## `)."""
    idx = doc_text.find(SECTION_HEADING)
    if idx < 0:
        raise ValueError(f"docs/BEHAVIOR.md has no {SECTION_HEADING!r} section")
    rest = doc_text[idx + len(SECTION_HEADING):]
    nxt = re.search(r"\n## ", rest)
    return rest[: nxt.start()] if nxt else rest


def parse_rows(section: str):
    """Return (rows, skipped): skipped = lines that look like rows but do not
    parse (e.g. hard-wrapped table rows) — they fail the check, never skip."""
    rows, skipped = [], []
    for line in section.splitlines():
        stripped = line.strip()
        if not stripped.startswith("| B"):
            continue
        m = ROW_RE.match(stripped)
        if not m:
            skipped.append(stripped)
            continue
        cell = m.group(2).strip()
        status_m = STATUS_RE.match(cell)
        status = status_m.group(1) if status_m else None
        rows.append(Row(rule=m.group(1), status=status, cell=cell))
    return rows, skipped


def extract_citations(row: Row) -> list:
    """Fill row.citations from the backticked spans of the row cell.
    Returns parse errors (citations that cannot be attributed to a file)."""
    errors = []
    last_file = None
    for span in SPAN_RE.findall(row.cell):
        s = span.strip()
        m = CITE_TEST_RE.match(s)
        if m:
            row.citations.append(Citation(m.group(1), m.group(2).strip(), "test"))
            last_file = m.group(1)
            continue
        m = CITE_STAGE_RE.match(s)
        if m:
            row.citations.append(Citation(m.group(1), m.group(2), "stage"))
            last_file = m.group(1)
            continue
        m = CITE_STAGE_BARE_RE.match(s)
        if m:
            if last_file:
                row.citations.append(Citation(last_file, m.group(1), "stage"))
            else:
                errors.append(f"bare stage citation `{s}` names no file")
            continue
        m = CONT_ELLIPSIS_RE.match(s)
        if m and last_file:
            row.citations.append(Citation(last_file, m.group(1).strip(), "test"))
            continue
        m = CONT_LEG_RE.match(s)
        if m and last_file:
            row.citations.append(Citation(last_file, s, "test"))
            continue
    return errors


def normalize_source(body: str) -> str:
    body = _DART_QUOTE_JOIN_RE.sub("", body)
    return _WS_RE.sub(" ", body)


def extract_group_names(body: str) -> list:
    return re.findall(r"group\('([^']*)'", body)


def _match_name(name: str, body: str, groups: list) -> str | None:
    """Return how `name` matched, or None. `name` is whitespace-normalized."""
    if name in body:
        return "exact"
    if name.endswith("..."):
        core = name[:-3].strip()
        # lenient truncation match, floored and word-bounded: a 2-3 char
        # prefix or a mid-word hit must never count as a citation match
        if len(core) >= 8 and re.search(
                rf"(?<![A-Za-z0-9_-]){re.escape(core)}", body):
            return "prefix(...)"
    trimmed = name
    while True:
        t = _TRAILING_PAREN_RE.sub("", trimmed).strip()
        if t == trimmed or not t:
            break
        trimmed = t
    if trimmed != name and trimmed in body:
        return "trim-shorthand-legs"
    # doc convention: a citation may be `group name + inner test name`
    for g in groups:
        if name.startswith(g) and len(name) > len(g):
            rest = name[len(g):].strip()
            if _match_name(rest, body, []) is not None:
                return f"group+leg({rest[:40]!r})"
    return None


class Resolver:
    def __init__(self, repo_root: str):
        self.repo_root = repo_root
        self._cache: dict = {}

    def _body(self, rel: str) -> str:
        if rel not in self._cache:
            with open(os.path.join(self.repo_root, *rel.split("/")),
                      encoding="utf-8") as f:
                self._cache[rel] = normalize_source(f.read())
        return self._cache[rel]

    def resolve(self, cite: Citation) -> str | None:
        """Return how the citation resolved, or None if dangling."""
        path = os.path.join(self.repo_root, *cite.file.split("/"))
        if not os.path.isfile(path):
            return None
        body = self._body(cite.file)
        if cite.kind == "stage":
            tok = re.escape(cite.target)
            hit = re.search(rf"(?<![A-Za-z0-9_-]){tok}(?![A-Za-z0-9_-])", body)
            return "stage" if hit else None
        name = _WS_RE.sub(" ", cite.target).strip()
        return _match_name(name, body, extract_group_names(body))


def check(repo_root: str) -> Report:
    report = Report()
    doc_path = os.path.join(repo_root, "docs", "BEHAVIOR.md")
    with open(doc_path, encoding="utf-8") as f:
        section = extract_section(f.read())
    resolver = Resolver(repo_root)
    rows, skipped = parse_rows(section)
    if not rows:
        raise ValueError("§11 table parsed 0 rows — table structure changed?")
    for s in skipped:
        report.failures.append(Failure(
            "<unparsed-row>",
            f"§11 table line failed to parse (hard-wrapped row?): {s[:90]}"))
    for row in rows:
        for err in extract_citations(row):
            report.failures.append(Failure(row.rule, err))
        report.rows.append(row)
        if row.status == "COVERED" and not row.citations:
            report.failures.append(Failure(
                row.rule,
                "COVERED row claims harness-backed coverage but cites nothing",
            ))
            continue
        for cite in row.citations:
            how = resolver.resolve(cite)
            if how is None:
                path = os.path.join(repo_root, *cite.file.split("/"))
                if cite.kind == "test":
                    if not os.path.isfile(path):
                        reason = f"missing file: {cite.file} (cited as `{cite.file}::{cite.target}`)"
                    else:
                        reason = (f"missing test/group name: `{cite.target}` "
                                  f"not found in {cite.file}")
                else:
                    if not os.path.isfile(path):
                        reason = f"missing file: {cite.file} (cited for --stage {cite.target})"
                    else:
                        reason = (f"missing stage: `{cite.target}` not found in "
                                  f"{cite.file}")
                report.failures.append(Failure(row.rule, reason))
    return report


def main(argv: list) -> int:
    parser = argparse.ArgumentParser(
        description="Verify every docs/BEHAVIOR.md §11 citation resolves at tip.")
    parser.add_argument("--repo-root", default=os.path.dirname(
        os.path.dirname(os.path.abspath(__file__))),
        help="repo root (default: the tree this script lives in)")
    args = parser.parse_args(argv)
    try:
        report = check(args.repo_root)
    except (OSError, ValueError) as exc:
        print(f"FAIL: {exc}")
        return 2
    print(f"§11 rows parsed: {len(report.rows)} "
          f"(COVERED: {sum(1 for r in report.rows if r.status == 'COVERED')})")
    for row in report.rows:
        cites = ", ".join(
            (f"{c.file}::{c.target}" if c.kind == "test"
             else f"{c.file} --stage {c.target}")
            for c in row.citations) or "(no citations)"
        print(f"  {row.rule} [{row.status or 'covered-by-default'}]: {cites}")
    if report.failures:
        print(f"\nFAIL — {len(report.failures)} dangling citation(s):")
        for f in report.failures:
            print(f"  {f.rule}: {f.reason}")
        return 1
    print("\nOK — every §11 citation resolves at the current tip.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
