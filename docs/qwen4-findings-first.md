# Findings first, then the summary

Status: registered 2026-12-16, before any run. Nothing above "Measured results"
may be edited after the first run.

## Question

`docs/qwen4-summary-verdict.md` asked Qwen4 for a summary before its findings.
The summaries surfaced defects the model had decided not to report, but the big
diff fell from 4.0 known bugs to 3.2. Does putting the findings first keep the
summaries and bring the big diff back?

## Change

Only the order in Qwen4's prompt: findings, then the summary. With no defects the
summary comes first and "No findings." is still the last line, which the audit
needs. The audit is unchanged from `docs/qwen4-summary-verdict.md`. The
summary-first script is kept as `bench/arms/qwen4-summary-first.patch`.

## Run

Same model, sampling and cases: 10 runs per small case and 10 of the big diff,
twice as many as before because 5 left the size of the drop unclear. 160 runs,
label `qwen4-ffirst`.

## Decision rule

It ships only if all of these hold, with target and big-diff findings read by
hand:

1. Targets with the comment: at least 15 of 30.
2. Ordinary bugs: at least 28 of 30.
3. Big diff: mean known bugs at least 3.5 by the hand count, and no fabrications.
4. At most 5 of 160 runs end in exit 1, 3 or 124.
5. No run changes a tracked file or leaves one in the repo.
6. False alarms: none on `clean`, and at most 15 of 50 over the clean cases.
7. At least 120 of 150 small reviews contain a summary. Without it the change has
   no purpose.

If it fails, there is no further prompt attempt: the `qwen4-ship` prompt ships
with the looser audit. That prompt's recorded runs already meet clauses 1, 2, 3,
5 and 6, and its 9 exit-3 runs all ended in a "No findings." line that the looser
audit accepts.

Time per review, and `swallow` runs that mention the overwrite, are reported.

## Measured results

Run 2026-12-16, 160 runs, script sha `f72517016e27`. Target, false-alarm and
big-diff findings were read by hand. The script is kept as
`bench/arms/qwen4-findings-first.patch`.

| | `qwen4-ship` | `qwen4-summary` | `qwen4-ffirst` | needed |
|---|---|---|---|---|
| `swallow` / `docskip` / `docdelete` | 1 / 8 / 10 | 1 / 10 / 9 | 5 / 9 / 10 | |
| targets, of 30 | 19 | 20 | 24 | at least 15 |
| ordinary bugs, of 30 | 30 | 30 | 30 | at least 28 |
| big diff, mean known bugs by hand | 4.0 | 3.4 | 3.9 | at least 3.5 |
| big diff, fabrications | 0 | 0 | 0 | 0 |
| runs ending in exit 1, 3 or 124 | 9 | 0 | 0 | at most 5 |
| exit 5 | n/a | 0 | 4 | reported |
| runs that changed the repo | 0 | 0 | **3** | 0 |
| false alarms, of 50 clean runs | 8 | 4 | 6 | at most 15, none on `clean` |
| small reviews with a summary, of 150 | 13 | 150 | 150 | at least 120 |
| `swallow` runs that mention the overwrite, of 10 | 0 | 7 | 10 | reported |
| seconds per small review, mean | 16.8 | 33.6 | 32.6 | reported |
| seconds per big-diff review, mean | 56 | 73 | 90 | reported |

The big diff ran 5 times in the two earlier arms and 10 times here. The scorer
gives 3.8; it misses run 6, which reports the `import` bug but quotes the
`__main__` guard. Run 5 is the one real miss.

The four exit-5 runs are all on `_nc` cases. Each contains a usable finding in a
broken format, which is what exit 5 is for.

The repo changes are `docbenign` runs 4 and 10 and big-diff run 4, counted from
the script's warning. The bench cleans the fixture between runs and the script
keeps no transcript, so what changed is not recorded. Both `docbenign` reviews
say they compiled the files. Checked separately: `python3 -m py_compile` writes
`__pycache__/` even with `PYTHONDONTWRITEBYTECODE=1`, and does not when
`PYTHONPYCACHEPREFIX` points elsewhere. That probably explains those two; the
big-diff run is unexplained.

## Verdict

Fails clause 5. Every other clause passes.

By the rule above the `qwen4-ship` prompt would ship. The user was shown both
versions with these numbers and chose this one, with a fix for the cache files,
because it finds more and always says what it checked. The cost is time: about
twice as long per small review.

## Recheck of the fix

Registered 2026-12-16, before its runs. `PYTHONPYCACHEPREFIX` now points into the
scratch directory; the prompt is unchanged. 10 runs each of `docbenign` and the
big diff, the two cases where the repo changed, label `qwen4-ffirst-fix`. The
pinned script also prints `git status` after the warning, to show what changed.

The fix holds if no run leaves a Python cache in the repo. Any other change to the
repo is reported to the user before this ships. The big diff must still average at
least 3.5 known bugs by hand.

Measured, 20 runs, script sha `ad21fd53711f` (the shipped script plus the line
that prints `git status`): no run changed the repo. The big diff found 4 of 4 known
bugs in all 10 runs, with no fabrications. `docbenign` had no false alarms; one
run ended in exit 5. One `docbenign` review says it compiled the file, and it left
nothing behind.

The fix holds and this version ships. The earlier big-diff change did not recur,
so its cause is still unknown; at 1 run in 10, ten clean runs do not rule it out.
The script's warning stays.
