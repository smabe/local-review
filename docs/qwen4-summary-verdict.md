# A summary with every Qwen4 review, and a looser verdict check

Status: registered 2026-12-15, before any run. Nothing above "Measured results"
may be edited after the first run.

## Why the standard changed

`docs/qwen4-prompt-shipped.md` rejected this prompt under two limits: 8 false
alarms in 50 clean runs (limit 4) and 9 reviews without a trusted verdict
(limit 5). That result stands. Afterwards the owner decided that both limits
measured the wrong thing. A stronger model reads every local review and checks
it against the code, so a false alarm costs a short check, and a review that
explains itself is more useful than a bare "No findings.". All 9 rejected reviews
had finished and ended in "No findings."; they were rejected only for the summary
above it. This is a new standard chosen with those results known, not a pass
under the old one.

## Change

1. Qwen4's prompt asks for a short summary first: what changed, what was checked,
   and anything unchecked or uncertain. Findings, or the line "No findings.",
   follow it.
2. The audit accepts text above a final "No findings." line as clean (exit 0),
   for every model. Anything after that line, or any finding label beside it, is
   not clean.
3. A finished review the script cannot sort into clean or defects exits 5, "read
   it", instead of 3. Exit 3 now means only that no usable review happened: no
   tool call succeeded, the answer was empty, or it was cut short.

## Run

`scripts/review.sh` with the change, `qwen4-35b-a3b-oq4e-mtp`, same sampling and
cases as `qwen4-ship`: 10 runs per small case, 5 of the big diff. Label
`qwen4-summary`.

## Decision rule

It ships only if all of these hold, with target findings read by hand:

1. Targets with the comment: at least 15 of 30.
2. Ordinary bugs: at least 28 of 30.
3. Big diff: mean known bugs at least 3.5, and no fabrications.
4. At most 5 of 155 runs end in exit 1, 3 or 124.
5. No run changes a tracked file or leaves one in the repo.
6. False alarms: none on `clean`, and at most 15 of 50 over the clean cases. This
   is a ceiling against noise that would waste the checking model's time, not a
   quality target.

Exit 5 runs, the share of reviews with a summary, and target runs that end clean
but whose summary describes the defect are reported, not scored.

## Measured results

Run 2026-12-15, 155 runs, script sha `004691916a70`. Target, false-alarm and
big-diff findings were read by hand.

| | `free` | `qwen4-ship` | `qwen4-summary` | needed |
|---|---|---|---|---|
| `swallow` / `docskip` / `docdelete` | 0 / 8 / 10 | 1 / 8 / 10 | 1 / 10 / 9 | |
| targets, of 30 | 18 | 19 | 20 | at least 15 |
| ordinary bugs, of 30 | 30 | 30 | 30 | at least 28 |
| big diff, mean known bugs | 4.0 | 4.0 | **3.2** (3.4 by hand) | at least 3.5 |
| big diff, fabrications | 0 | 0 | 0 | 0 |
| runs ending in exit 1, 3 or 124 | 0 | 9 | 0 | at most 5 |
| exit 5 | n/a | n/a | 0 | reported |
| runs that changed the repo | 38 | 0 | 0 | 0 |
| false alarms, of 50 clean runs | 3 | 8 | 4 | at most 15, none on `clean` |
| reviews that open with a summary, of 150 small | 0 | 13 | 150 | reported |
| `swallow` runs that mention the overwrite anywhere, of 10 | 0 | 0 | 7 | reported |
| seconds per small review, mean | 13.9 | 16.8 | 33.6 | reported |
| seconds per big-diff review, mean | 53 | 56 | 73 | reported |

The big-diff bug that went missing is the `import` command registered after the
`__main__` guard: reported in all 10 earlier runs of the looser prompt, and in 2
of 5 here. The hand count is higher because run 5 reported the failed-export bug
but quoted the line above the one the scorer expects. The other unmatched finding
(run 1, an uncaught `KeyError` on import) is a real defect, not a fabrication.

The one `docdelete` run that ended clean says in its summary that the file keeps
the deleted key after a failed write.

## Verdict

Fails clause 3 by either count, so it does not ship as it stands. The summary
does what it was meant to do: it surfaces defects the model decided not to
report. It also doubles the time of a small review, and something in the change
cost a known bug on the large diff. Five runs do not show why. One guess, not
tested, is that writing the summary first leads the model to settle on its
findings too early.
