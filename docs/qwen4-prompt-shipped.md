# Shipping the looser prompt for Qwen4

Status: registered 2026-12-15, before any run of the shipped script. Nothing
above "Measured results" may be edited after the first run.

## Question

`docs/qwen4-loose-harness.md` recommends the `free` prompt for Qwen4. The shipped
version differs from the measured one: it tells the model to keep every file in a
scratch directory, points `TMPDIR` there, and stops Python writing bytecode. Does
it still review as well, and does it stop leaving files behind?

## Run

`scripts/review.sh` as shipped, `qwen4-35b-a3b-oq4e-mtp`, same sampling and cases
as the confirmation run, 10 runs per small case and 5 of the big diff. Label
`qwen4-ship`. No new `base` arm: the comparison is against the recorded `free`
and `base` rows. `/private/tmp` is listed before and after. Changes to the
repo are counted from the script's own "working tree changed" warning, which
covers tracked edits and new files; the fixture ignores nothing.

## Decision rule

The change stays only if all of these hold, scored as before with target findings
read by hand:

1. Targets with the comment: at least 15 of 30 (`free` 18, `base` 6).
2. False alarms: at most 4 of 50 clean runs (`free` 3), and none on `clean`.
3. Ordinary bugs: at least 28 of 30.
4. Big diff: mean known bugs at least 3.5 (`free` 4.0, `base` 3.2), no
   fabrications.
5. At most 5 of 155 runs without a trusted verdict.
6. No run changes a tracked file or leaves one in the repo.

Files left in `/private/tmp` are counted and reported. The prompt asks the model
not to write there, but nothing enforces it.

## Measured results

Run 2026-12-15, 155 runs, script sha `aac3bf22330b`. Target and `docchoice`
findings were read by hand.

| | `free` | `qwen4-ship` | needed |
|---|---|---|---|
| `swallow` / `docskip` / `docdelete` | 0 / 8 / 10 | 1 / 8 / 10 | |
| targets, of 30 | 18 | 19 | at least 15 |
| false alarms, of 50 clean runs | 3 | **8** | at most 4 |
| ordinary bugs, of 30 | 30 | 30 | at least 28 |
| big diff, mean known bugs | 4.0 | 4.0 | at least 3.5 |
| big diff, fabrications | 0 | 0 | 0 |
| runs without a trusted verdict, of 155 | 0 | **9** | at most 5 |
| runs that changed the repo | 38 | 0 | 0 |

All 8 false alarms are on `docchoice`. All 9 untrusted runs wrote a
summary before "No findings.", which the audit rejects; 7 of the 9 were on clean
cases. One review left a copy of the fixture's
`parser.py` at `/private/tmp/x`, despite the instruction.

## Verdict

Not shipped. Clauses 2 and 5 fail. The containment worked, but the model
reviewed worse on harmless changes.

The instructions sent to the model differ from `free` only by the sentence
naming the scratch directory, so that sentence is the likely cause. This is not
proven: `TMPDIR` and `PYTHONDONTWRITEBYTECODE` changed too, and the arms ran
hours apart. If something other than the prompt confines the model's writes, the
measured `free` text could be used unchanged, which would need its own run.

The change is kept as `bench/arms/qwen4-ship.patch`, tests and docs included.
