# User-test checklist — t_ut_example

## Convention

This checklist covers the SUBJECTIVE criteria of a user-testing card — the ones
(UX readability, confirmation-gate clarity, ...) that cannot be asserted in the
device harness and would otherwise be closed on the tester's prose alone. The
two-pass rule (owner directive, 2026-12-06 follow-up to t_153dce14):

1. The tester fills one checklist per subjective-criteria card — one row per
   criterion, with the criterion text copied VERBATIM from the card — and
   commits the filled file into the card's evidence bundle
   (`ut-<task>-evidence/`).
2. The review-contract gate runs `scripts/check_user_test_checklist.py`
   against the committed file and reads its output — not the tester's summary.
   An unfilled or uncommitted checklist blocks closure.

Rules the checker enforces: every criterion row carries a verdict from the set
PASS / FAIL / NA; a PASS requires a non-empty evidence pointer (a screencap
filename or a log line ref inside the evidence bundle); a FAIL row requires a
note; no placeholder text from this template may remain anywhere outside the
Convention section. Escape any literal pipe character in criterion text as
`\|` so the table stays parseable.

## Criteria

| # | Criterion (verbatim from the card) | Verdict (PASS/FAIL/NA) | Evidence pointer | Note |
|---|------------------------------------|------------------------|------------------|------|
| 1 | The send-confirmation dialog text is readable at arm's length | PASS | sc-03-confirm-dialog.png | |
| 2 | The confirmation gate clearly distinguishes cancel from confirm | FAIL | sc-04-gate.png | Buttons have equal visual weight; tester could not tell which action is destructive without reading the labels twice. |
| 3 | Feedback after fee selection is understandable without documentation | NA | | Fee-picker flow out of scope for this card; not exercised. |
