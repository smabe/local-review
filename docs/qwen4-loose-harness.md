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

None yet.

Replay note: the trace comes from `bench/arms/trace-residue.patch`, applied to
both arm scripts. The runners do not record it. It also compares the tracked
diff before and after the model runs, because every fixture starts out modified
and `git status` alone would not show a further edit. The run was restarted from
the beginning to add that comparison; the 48 rows of the first start were
discarded without reading any finding.
