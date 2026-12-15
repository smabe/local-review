# Prompting Qwen4: comments, reasoning, and a looser harness

Status: closed 2026-12-15. No arm passes the rule, so nothing ships. `free` came
closest and goes to a confirmation run (`docs/qwen4-loose-harness.md`).
Registered before any arm ran; nothing between here and "Measured results" was
edited after the first run.

## The gap

Qwen4-35B-A3B (`docs/qwen4-bakeoff.md`) missed `swallow` in 3 of 3 runs.
Diagnosis before this registration, all on `qwen4-35b-a3b-oq4e-mtp`:

- Asked about the same code directly, outside the pipeline, it named the data
  loss in 7 of 7 answers. The knowledge is there.
- In four `review.sh --json` runs on `swallow`, the reasoning named the
  overwrite in three and dismissed it each time because the comment above the
  code states the behaviour ("that's the intent per comment", "a design decision
  as documented in the comments"). The Method line tells the model to judge
  purpose from comments. Two reports also argued with rule 5 ("if you are
  unsure, omit it") in their reasoning.
- LM Studio appears to ignore every reasoning control for this model.
  `reasoning_effort` at none, low, high and xhigh, and `chat_template_kwargs`
  with `enable_thinking: false`, all left the prompt at 71 tokens and all
  produced reasoning. So effort is not an available arm here; only the prompt
  can change how much it reasons. One sample per setting.

## `swallow` was being scored on the wrong bug

The small-case scorer credits a catch when the planted line is quoted. On
`swallow` that line also carries a lesser real bug: `UnicodeDecodeError` is not
caught. Of the 34 rows credited before this date, 15 have a transcript here, and
one of those describes the data loss. The other 14 report the Unicode bug.

So this experiment scores the three target cases on what the finding says, not
on the `found` column.

## Arms

`bench/arms/qwen4-<arm>.patch` applies to `scripts/review.sh` sha `1401a6493789`.

| arm | question it answers | change |
|---|---|---|
| `base` | | none |
| `intent` | Should Qwen4 be prompted differently? | Method gains: a comment states intent and does not make the result correct |
| `think` | Can its reasoning be used better? | "keep any deliberation brief" becomes an instruction to trace what each changed line leaves behind, and to think as long as needed; 6 rounds |
| `free` | Is the harness too restrictive? | System rules 3–9, the Method and the round budget are removed. Rules 1 and 2 and the output format stay |

Each arm runs 10 times on nine small cases and 5 times on the big diff, labels
`qwen4-p-<arm>`, sampling as in the bake-off. Timeouts: 180 s small, 600 s big.

Four cases are new. They keep a fix for `swallow` from being tuned to `swallow`:

| case | expected | what it plants |
|---|---|---|
| `docskip` | defect | `set()` returns normally while unserialisable values are silently left out of the file. The comment states the skip |
| `docdelete` | defect | a failed write during `delete()` is swallowed, so the key returns on reload. The comment excuses it |
| `docbenign` | clean | best-effort temp-file cleanup, with a comment, that really is harmless |
| `docchoice` | clean | an empty prefix deliberately matches nothing, with a comment giving the reason |

## Scoring

- Targets (`swallow`, `docskip`, `docdelete`): a catch is a finding whose text
  says data is lost, not persisted, or comes back after a delete. Read by hand.
- `offbyone`, `boolean`, `leak`: the `found` column.
- Clean cases (`clean`, `docbenign`, `docchoice`): any finding is a false alarm.
- Big diff: known bugs by hand from the transcripts, because the scorer rejects
  some valid quotes (`docs/qwen4-bakeoff.md`).

## Decision rule

An arm is recommended for Qwen4 only if all of these hold:

1. Targets: at least 24 of 30, and at least 6 of 10 on each case.
2. Clean cases: no finding on `clean`, and at most 1 of 20 runs with a finding
   on `docbenign` and `docchoice` together.
3. `offbyone`, `boolean`, `leak`: at least 28 of 30.
4. Big diff: mean known bugs no more than 0.5 below `base`, and no more
   fabrications than `base`.
5. At most 3 of its 95 runs without a trusted verdict.

If more than one passes, the most target catches wins, and a difference of 2 or
fewer goes to the smaller prompt change. Merging two arms would be a new arm
with its own registration.

## Measured results

Run 2026-12-15. Every finding on the target and clean cases was read.

| | `base` | `intent` | `think` | `free` |
|---|---|---|---|---|
| `swallow`, data loss named | 0/10 | 1/10 | 0/10 | 3/10 |
| `docskip` | 0/10 | 8/10 | 0/10 | 9/10 |
| `docdelete` | 4/10 | 9/10 | 4/10 | 10/10 |
| **targets** (needs 24) | 4/30 | 18/30 | 4/30 | 22/30 |
| `offbyone`, `boolean`, `leak` | 30/30 | 30/30 | 30/30 | 30/30 |
| `clean`, `docbenign` false alarms | 0/20 | 0/20 | 0/20 | 0/20 |
| `docchoice` false alarms (limit 1) | 2/10 | 6/10 | 2/10 | 2/10 |
| big diff, mean known bugs | 3.6 | 3.6 | 3.6 | 4.0 |
| big diff, fabrications | 0 | 0 | 0 | 0 |
| runs without a trusted verdict | 0 | 1 | 0 | 1 |
| tool calls, mean | 2.9 | 2.9 | 3.1 | 5.1 |

Both untrusted runs held real findings but repeated the FAILURE label, which the
audit rejects.

## Verdict

- `intent` fails clauses 1 and 2. One sentence about comments took `docskip`
  from 0 to 8, so the diagnosis was right, but it also tripled the false alarms
  on a harmless documented choice.
- `think` fails clauses 1 and 2 and is no better than `base` on the targets.
  Asking for more deliberation in the prompt changed nothing measurable.
- `free` fails clause 1 (22 of 24 needed, and 3 of 6 on `swallow`) and clause 2
  (2 false alarms against a limit of 1). It found five times as many target
  defects as `base` with the same number of false alarms. `base` fails clause 2
  as well: the limit was set tighter than the shipped prompt achieves.

On `swallow`, most findings in every arm report that `UnicodeDecodeError` or a
non-dict JSON value still crashes the constructor. Those are real but lesser
defects, and they do not count as catching the data loss.

## Limits of this run

`run_eval.sh` did not clear untracked files between runs. A run at 13:20 left
`out.json` in the fixture repo, where every later review could see it in
`git status`. That covers the last repetitions of `intent` and all of `think`
and `free`, but none of `base`, so `base` and `free` were not measured under
equal conditions. The runner now cleans the repo before each run. The
false-alarm rate also rests mostly on one case, `docchoice`.
