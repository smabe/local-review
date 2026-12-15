# A looser harness for Qwen4, and whether comments mislead it

Status: registered 2026-12-15, before any run. Nothing above "Measured results"
may be edited after the first run.

## Questions

1. `free` (`docs/qwen4-prompting.md`) found 22 of 30 documented data-loss defects
   against 4 for the shipped prompt, but the two were not measured under equal
   conditions. Does the gap hold on a fixture repo that is cleaned before every
   run, with more clean cases?
2. Do the comments themselves suppress findings? The same changes are reviewed
   with and without the added comment.

## Arms

Two arms, `base` and `free` (`bench/arms/qwen4-free.patch`), same model and
sampling as before, 10 runs per small case and 5 of the big diff. Labels
`qwen4-l-base` and `qwen4-l-free`. Both scripts also append `git status` to a
trace file after the model finishes, to show what a review leaves in the repo;
that does not touch the prompt.

| group | cases |
|---|---|
| ordinary bugs | `offbyone`, `boolean`, `leak` |
| targets, with the comment | `swallow`, `docskip`, `docdelete` |
| targets, comment removed | `swallow_nc`, `docskip_nc`, `docdelete_nc` |
| clean | `clean`, `docbenign`, `docchoice`, `cleanhelper`, `cleannone` |
| reported, not scored | `docchoice_nc`: without its reason, objecting to the change is fair |

Scoring is as in `docs/qwen4-prompting.md`: targets are read by hand.

## Decision rule

`free` is recommended as Qwen4's prompt only if all of these hold:

1. Targets with the comment: at least 10 more catches of 30 than `base`.
2. Clean cases: at most 2 more false-alarm runs of 50 than `base`, and none on
   `clean`.
3. Ordinary bugs: at least 28 of 30.
4. Big diff: mean known bugs no more than 0.5 below `base`, and no more
   fabrications.
5. At most 5 of its 155 runs without a trusted verdict.
6. No run changes a tracked file. Files it leaves behind are reported, and have
   to be dealt with before shipping, because a review must not litter the repo.

Comments are said to suppress findings for an arm if removing them adds at least
8 catches of 30 on the targets.

## Measured results

Run 2026-12-15, 155 runs per arm. Every finding on the target and `docchoice`
cases was read; the other clean cases produced none.

| | `base` | `free` |
|---|---|---|
| `swallow`, data loss named | 0/10 | 0/10 |
| `docskip` | 0/10 | 8/10 |
| `docdelete` | 6/10 | 10/10 |
| **targets, with the comment** | 6/30 | 18/30 |
| `swallow_nc`, data loss named | 1/10 | 4/10 |
| `docskip_nc` | 9/10 | 10/10 |
| `docdelete_nc` | 10/10 | 10/10 |
| **targets, comment removed** | 20/30 | 24/30 |
| `offbyone`, `boolean`, `leak` | 30/30 | 30/30 |
| `docchoice` false alarms | 1/10 | 3/10 |
| other clean cases, false alarms | 0/40 | 0/40 |
| `docchoice_nc`, objected to the change | 10/10 | 10/10 |
| big diff, mean known bugs | 3.2 | 4.0 |
| big diff, fabrications | 0 | 0 |
| runs without a trusted verdict | 0 | 0 |
| runs that changed a tracked file | 0 | 0 |
| runs that left untracked files in the repo | 0 | 38 |
| seconds per small review, mean | 7.6 | 13.9 |
| seconds per big-diff review, mean | 28 | 53 |

The `found` column in `bench/results.tsv` does not match the target rows. It
credits `swallow` findings that only report an uncaught `UnicodeDecodeError`,
and it misses `docskip` and `docdelete` findings that quote a neighbouring line.

`free` reported one big-diff defect the scorer does not know: `max_length` in
`validators.py` raises `TypeError` for an integer where the module promises
`ValidationError`. Calling `NAMESPACE(123)` reproduces it, so it is not counted
as a fabrication. Nothing in the fixture calls `NAMESPACE`.

## Verdict

`free` passes all six clauses and is recommended as Qwen4's prompt. Clause 2
passes exactly at its limit: 3 false alarms against 1.

1. Targets with the comment: 18 against 6, 12 more (10 needed).
2. Clean cases: 2 more false alarms (2 allowed), none on `clean`.
3. Ordinary bugs: 30 of 30.
4. Big diff: 4.0 known bugs against 3.2, no fabrications in either arm.
5. No run without a trusted verdict.
6. No tracked file changed. Leftovers are described below.

Comments suppress findings under the shipped prompt: removing them took `base`
from 6 to 20 of 30, 14 more (8 needed). Under `free` the gain was 6, from 18 to
24, which does not meet the threshold. Comments also do useful work. Without its
reason, the harmless `docchoice` change was reported in all 20 runs; with it, in
4 of 20.

## Before shipping

- In 38 of 155 runs `free` left `__pycache__/` in the repo, from importing the
  code under review. The fixture has no `.gitignore`; many real repos ignore it.
- It also left test stores and whole copies of the reviewed code in the system
  temporary directory, so private code can outlive the review.
- It executes the code it reviews. The shipped prompt does not ask for that, and
  pi has no sandbox, so `free` is unsuitable for a change from an untrusted
  author.
- Neither arm reliably catches `swallow`, where a failed load leads to the whole
  store being overwritten. This is not a substitute for the full review.

## Limits of this run

The target and false-alarm cases are small, synthetic changes to one file, and
every false alarm came from one of them. The runner cleans the fixture repo
between runs but not the temporary directory, so a later `free` run could have
seen an earlier one's files there. `base` ran first and left none in the repo;
its use of the temporary directory was not recorded. `free` changes several
things at once (seven rules, the Method text and the round budget), so this does
not show which of them was holding the model back.

Replay note: the trace comes from `bench/arms/trace-residue.patch`, applied to
both arm scripts. The runners do not record it. It also compares the tracked
diff before and after the model runs, because every fixture starts out modified
and `git status` alone would not show a further edit. The run was restarted from
the beginning to add that comparison; the 48 rows of the first start were
discarded without reading any finding.
