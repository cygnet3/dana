#!/usr/bin/env python3
"""Control-freshness pins for the §11-cited harness stages (t_c5e353d9).

The §11 rows of docs/BEHAVIOR.md cite rig-harness stages (e.g.
`rust/tests/rig_b81_device_ui.py --stage forcestop`) as COVERED evidence, and
the positive-control stages prove those assertions bite — but only on their
run day. Nothing pinned the assertion content: a later edit that softens an
assertion leaves the §11 row citing a stale control run as if it still proved
something. This tool pins every harness stage cited by a COVERED §11 row into
scripts/coverage_pins.json and re-checks each pin at the current tip.

Subcommands:
    pin        compute + write scripts/coverage_pins.json at the current tip
               (file, stage, sha256 of the stage's block, pinned-at commit,
               UTC date).
    check      recompute the same hashes at the current tip; exit 1 naming any
               stage whose block drifted from its pin while the row still
               claims coverage; also fails on unpinned COVERED stages, stale
               pins and pins whose stage vanished from the harness file.
               --warn-only downgrades every failure to a WARN line + exit 0
               (trial runs).

What is pinned — deliberately fail-closed: the block is the ENTIRE stage
function source (from its `def stage_<stage>` line to the next top-level
definition), hashed verbatim with sha256. The assertion block (the
require/sys.exit ladder, the UI-assertion predicates, and in the control
stages the poison/restore flow the assertions depend on) lives inside it. Any
edit to the stage — including setup changes or the removal of a poison call —
invalidates the pin and forces a conscious re-pin. Under-capture would be
fail-open; this is fail-closed by design.

Reuse: the COVERED-stage set comes from the §11 citation grammar of
verify_behavior_coverage.py — imported, not mirrored — so the two checkers can
never disagree about what a citation means.

Wire-in: one marked line appended to the justfile `check-behavior-coverage`
recipe (the t_153dce14 entry point):
    # [ut-enforcement: control-freshness — delete to roll back]
    python3 scripts/pin_control_assertions.py check
Rollback = revert this card's single commit (or delete the marked lines and
the two scripts). BEHAVIOR.md and the harness files are untouched by this
tool: pins live in scripts/coverage_pins.json only.

Pure stdlib; no network, no git history assumptions, deterministic.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPTS_DIR)

import verify_behavior_coverage as vbc  # noqa: E402

PIN_FILENAME = "coverage_pins.json"
SCHEMA = 1
_TOPLEVEL_RE = re.compile(r"^\S")
_STAGE_DEF_RE = re.compile(r"^def\s+stage_([A-Za-z0-9_]+)\s*\(")


def covered_stages(repo_root: str) -> list:
    """Sorted (file, stage) pairs cited by COVERED §11 rows.

    Uses the exact citation grammar of verify_behavior_coverage.py: a
    `path --stage NAME` citation, and a bare `--stage NAME` inheriting the
    row's last-cited file. Stages cited by PARTIAL/UNCOVERED rows are not
    pinned — only COVERED rows claim harness-backed evidence.
    """
    doc_path = os.path.join(repo_root, "docs", "BEHAVIOR.md")
    with open(doc_path, encoding="utf-8") as f:
        section = vbc.extract_section(f.read())
    rows, _skipped = vbc.parse_rows(section)
    pairs = set()
    for row in rows:
        if row.status != "COVERED":
            continue
        vbc.extract_citations(row)
        for cite in row.citations:
            if cite.kind == "stage":
                pairs.add((cite.file, cite.target))
    return sorted(pairs)


def extract_stage_block(source: str, stage: str) -> str | None:
    """Verbatim source of `def stage_<stage>` up to the next top-level
    statement (trailing blank lines trimmed), or None if absent.

    Doc-level stage names use hyphens (`--stage forcestop-control`); the
    harness functions use underscores (`def stage_forcestop_control`), so the
    name is normalized the same way the harness dispatches it.
    """
    target = stage.replace("-", "_")
    lines = source.splitlines()
    start = None
    for i, ln in enumerate(lines):
        m = _STAGE_DEF_RE.match(ln)
        if m and m.group(1) == target:
            start = i
            break
    if start is None:
        return None
    end = len(lines)
    for j in range(start + 1, len(lines)):
        if lines[j].strip() and _TOPLEVEL_RE.match(lines[j]):
            end = j
            break
    while end - 1 > start and not lines[end - 1].strip():
        end -= 1
    return "\n".join(lines[start:end]) + "\n"


def block_hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def head_commit(repo_root: str) -> str:
    """Provenance metadata only — `check` never compares against it."""
    try:
        out = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo_root,
                             capture_output=True, text=True, check=True)
        return out.stdout.strip()
    except Exception:
        return "unknown"


def _read_block(repo_root: str, rel: str, stage: str) -> str | None:
    path = os.path.join(repo_root, *rel.split("/"))
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as f:
        return extract_stage_block(f.read(), stage)


def pin(repo_root: str) -> dict:
    """Compute + write the pins snapshot; returns the written data."""
    pairs = covered_stages(repo_root)
    if not pairs:
        raise SystemExit("pin: no COVERED §11 stage citations found — nothing to pin")
    pins = []
    for rel, stage in pairs:
        block = _read_block(repo_root, rel, stage)
        if block is None:
            raise SystemExit(f"pin: stage `{stage}` not found in {rel}")
        pins.append({
            "file": rel,
            "stage": stage,
            "block_sha256": block_hash(block),
            "pinned_at_commit": head_commit(repo_root),
            "pinned_at_utc": datetime.now(timezone.utc).strftime(
                "%Y-%m-%dT%H:%M:%SZ"),
        })
    data = {"schema": SCHEMA, "pins": pins}
    out_path = os.path.join(repo_root, "scripts", PIN_FILENAME)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, sort_keys=True)
        f.write("\n")
    return data


def check(repo_root: str) -> list:
    """Recompute hashes at the current tip; return failure lines (empty=clean)."""
    pins_path = os.path.join(repo_root, "scripts", PIN_FILENAME)
    if not os.path.isfile(pins_path):
        return [f"missing pins file: scripts/{PIN_FILENAME} — run `pin` first"]
    with open(pins_path, encoding="utf-8") as f:
        data = json.load(f)
    pins = {(p["file"], p["stage"]): p for p in data.get("pins", [])}
    covered = set(covered_stages(repo_root))
    failures = []
    for rel, stage in sorted(set(pins) & covered):
        block = _read_block(repo_root, rel, stage)
        if block is None:
            failures.append(
                f"missing: pinned stage `{stage}` no longer present in {rel} "
                f"while §11 still claims coverage")
            continue
        now = block_hash(block)
        old = pins[(rel, stage)]["block_sha256"]
        if now != old:
            failures.append(
                f"drift: {rel} --stage {stage} assertion block drifted from "
                f"its pin ({old[:12]} != {now[:12]}) while §11 still claims "
                f"coverage — the cited control evidence is stale; re-verify "
                f"on the rig, then re-run `pin` deliberately")
    for rel, stage in sorted(covered - set(pins)):
        failures.append(
            f"unpinned: {rel} --stage {stage} is cited by a COVERED §11 row "
            f"but has no pin — run `pin`")
    for rel, stage in sorted(set(pins) - covered):
        failures.append(
            f"stale: pin for {rel} --stage {stage} is no longer cited by any "
            f"COVERED §11 row — run `pin` to refresh the snapshot")
    return failures


def main(argv: list) -> int:
    parser = argparse.ArgumentParser(
        description="Control-freshness pins for §11-cited harness stages")
    parser.add_argument("--repo-root", default=os.path.dirname(SCRIPTS_DIR),
                        help="repo root (default: the worktree this script lives in)")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("pin", help="write scripts/coverage_pins.json at the current tip")
    chk = sub.add_parser("check", help="verify pins against the current tip")
    chk.add_argument("--warn-only", action="store_true",
                     help="downgrade failures to warnings, always exit 0")
    args = parser.parse_args(argv)
    if args.cmd == "pin":
        data = pin(args.repo_root)
        for p in data["pins"]:
            print(f"pinned {p['file']} --stage {p['stage']} "
                  f"sha256={p['block_sha256'][:12]}")
        return 0
    failures = check(args.repo_root)
    if not failures:
        print("control-freshness: all §11-cited stage pins match the tip")
        return 0
    for line in failures:
        print(("WARN: " if args.warn_only else "FAIL: ") + line)
    return 0 if args.warn_only else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
