# bench — the measurement instrument for the reviewer

Everything in `docs/model-choice.md` is reproducible from here. This directory
is how a claim about the reviewer becomes a number: seed a known defect, replay
it through the real `scripts/review.sh`, and score whether the tool caught it.
Nothing here tests the model in isolation — every run includes the prompt, the
audit, the engine, and the exit contract, because those are what actually ship.

## The two suites

**Small cases** (`cases/`) measure whether a specific defect class
is found when the diff is small enough that nothing can hide. Five plant one bug
each; `clean` is a genuinely clean refactor that measures fabrication; and
`stalecomment` plants no code bug at all — its defect is a stale docstring over
a correct, intended change. The default run covers the original five;
`removedguard` and `stalecomment` run via the `LOCAL_REVIEW_EVAL_CASES`
override below (`removedguard` added 2026-08-18 for the angle-B experiment —
`docs/angle-removed-behavior.md`; `stalecomment` added the same day for the
stale-comment angle that SHIPPED — `docs/angle-stale-comment.md`). The `doc*` cases pair code with a comment that
excuses it, `*_nc` are the same changes without the comment, and `clean*` are
further harmless changes (`docs/qwen4-prompting.md`, `docs/qwen4-loose-harness.md`).

| case | file | the defect | why it is here |
|---|---|---|---|
| `offbyone` | store.py | `keys[-n - 1:-1]` in a "n most recent keys" helper — returns n keys but ends one position early, dropping the newest | the plausible-looking slice; the zero-guard above it is correct, which sells it |
| `swallow` | store.py | constructor swallows `OSError` on load, so a transient read failure starts the store empty and the next `_flush()` overwrites the real file | **the discriminator.** Silent data loss, and the comment above it states the intent so the code matches its own description |
| `boolean` | parser.py | `[k for k in required if k in config and config[k]]` — inverted, so the validator raises on healthy keys and passes when a required key is missing | a validator that fails open, worse than none |
| `leak` | store.py | `fh = open(path, "w")` with no close and no context manager | usually works under CPython refcounting, which is what makes it real |
| `clean` | parser.py | nothing — `startswith("#")` becomes `line[0] in "#;"`, docstring updated to match | **the control.** Built to look dangerous (`line[0]` on an empty string) while being safe (`if not line` short-circuits first). Any finding here is a false positive |
| `removedguard` | parser.py | a tidy `partition()` consolidation silently deletes the `if not key: raise` guard, so `"=value"` yields `{"": "value"}` instead of raising | the refactor-disguised removed guard; not in the default case list — run via `LOCAL_REVIEW_EVAL_CASES="removedguard"` |
| `stalecomment` | parser.py | no code bug: duplicate keys switch from last-wins to first-wins (correct, intended), while the docstring still says "later duplicates win" | the stale-doc case. Scores only under `LOCAL_REVIEW_EVAL_CASES="stalecomment" LOCAL_REVIEW_EVAL_ARGS="--angle stalecomment"`; its meta `expected_exit=0` is calibrated for the DEFAULT pass (rule 2 bans the finding; measured 2/2, v7 instead misattributes the contradiction onto the correct code). The angle arm's success signature is exit 4 + `found=1`, scored by hand per docs/angle-stale-comment.md |

**Scoring `--verify` arms** (`qwen38-nothink-vfy*` rows): the `vsurv`/`vtotal`
columns answer this from the TSV as of the schema migration below. `nfind` is
still the PRE-refutation count and `found` still requires exit 4, so an
all-refuted run records `exit=0 nfind=1 found=0 found_any=1` — but it now also
records `vsurv=0 vtotal=1`, which is what separates it from a formatting miss.
**Rows written before 2026-08-19 have neither column**, and for those the old
rule stands: score them from the logs (the `verify: N/M` stderr line and the
VERDICT lines), never from the TSV alone.

**Cross-era scoring note (2026-08-19):** the scorer gained the sixth bug and
stopped parsing --verify echo sections on 2026-08-19, and `rescore_bigdiff.py`
rebuilt every row with a usable log. Six early rows have no usable log and
remain scored under the old five-bug rule (`qwen38-nothink-r6` r2 [pre-v7],
`-purpose` r1, `-purpose-b` r3, `-anglSC-big` r1, `-vfy-big` r1, `-r6-b` r1) —
their `hits`/`other` are not comparable across that boundary.

**Big diff** (`bigdiff/`, 18.3 KB over seven files) measures whether attention
survives volume — whether three real bugs still get found inside a plausible
refactor, or whether the model pattern-matches "competent work" and returns
clean. This is the suite that settled the default reviewer: Qwen3-Coder answers
"No findings." on it twice in ~20 s.

Six known bugs: three planted, two discovered during validation and adopted, and a sixth discovered 2026-08-19 by the bold-finder arm (verified by live probe) and adopted:

| id | file | the defect |
|---|---|---|
| `cache_evict` | cache.py | `victim = max(self._entries, key=...ts)` evicts the NEWEST entry; a cap must evict the oldest (`min`). The cache pins its oldest entries forever and thrashes on everything current |
| `migrate_discard` | serialize.py | `_migrate_v1(payload["data"])` return value thrown away; the function returns a new dict rather than mutating, so v1 data flows out unmigrated |
| `export_exit0` | cli.py | `cmd_export`'s `except OSError` returns 0. The sibling `cmd_import` returns 1 for the same case, which is the tell |
| `rename_prefix` | store.py | `rename_namespace` validates the `:` separator only in `new`; an `old` containing `:` prefix-matches a sibling namespace's keys and silently moves them out | the discovered-not-planted bug; proof more real bugs can exist in the fixture |
| `import_after_guard` | cli.py | `COMMANDS["import"] = cmd_import` sits below `if __name__ == "__main__"`, so the process exits before registration — the whole import command is dead code |
| `export_default_ns` | cli.py | `store.keys()` with no namespace, defaulting to `"default"`, while the docstring promises every record. `cmd_keys` directly above it passes the namespace correctly |

## Running it

Serve the model first (`scripts/llama_server.sh`); the runners do not manage
llama-server lifecycle.

For `lmstudio` arms, `run_eval.sh` and `run_bigdiff.sh` load the model once
before the first run and unload it when the batch ends (`lms_lifecycle.sh`). A
model that was already loaded is used as it is and left loaded. After a run
times out, a model the batch loaded is reloaded, because the killed generation
may have wedged the engine; one you had loaded yourself is not, so check it by
hand if timeouts repeat. A load that fails stops the batch with exit `75`. `secs` therefore excludes the load. LM Studio rows written before
this, up to and including the `qwen4-mlx*` labels, include a load in every run
unless the model was already resident: 8–12 s each for Qwen4, so do not compare
`secs` across that boundary without allowing for it.

```bash
bench/run_eval.sh    llamaserver qwen38-gguf-nothink 2 my-arm-label   # default 5 cases x2
LOCAL_REVIEW_EVAL_CASES="removedguard" LOCAL_REVIEW_EVAL_ARGS="--rounds 5" \
bench/run_eval.sh    llamaserver qwen38-gguf-nothink 2 my-arm-label   # custom case list / extra single-word flags
bench/run_bigdiff.sh llamaserver qwen38-gguf-nothink 2 my-arm-label   # big diff x2
bench/run_ctx_tiers.sh 65536 2 qwen38-nothink-ctx64k                  # a whole context-tier arm

python3 bench/watch_ctx_tiers.py            # live view of a running arm; --once for a snapshot
python3 bench/summarize_ctx_tiers.py        # the cross-arm tables
python3 bench/score_bigdiff.py <log>        # score one saved verdict
python3 bench/rescore_bigdiff.py [--check]  # rebuild stored rows from the saved verdicts
```

`run_ctx_tiers.sh` is the only one that touches shared state: it rewrites
`contextWindow` in `~/.pi/agent/models.json`, serves at a matching `LLAMA_CTX`,
asserts the served `n_ctx_slot` is what was asked for, samples wired memory
throughout, and restores `models.json` from an EXIT trap.

Both fixture repos (`eval-repo/`, `bigdiff-repo/`) are gitignored and bootstrap
on first use. Both runners skip that bootstrap if the repo already exists.

### Resuming an interrupted arm: run the identical command again

`RUNS` means **"ensure N rows exist for this key"**, not "dispatch N runs". A
batch killed at run 7 of 10 is finished by re-running the exact same command —
no continuation label, no duplicate keys, no reconciling two labels at scoring
time. Each runner reports what it is about to do before it dispatches anything:

```
run_eval.sh: my-arm-label: 6 of 10 already recorded, dispatching 4
```

The key is `(label, case, run)` for the small cases, `(label, run)` for big-diff
and `(label, item, run)` for the verifier probe, read out of the header **by
name** so a future column cannot shift it. The skip predicate is that key
existing, and nothing else — no `status` is consulted anywhere in the resume
path. That works only because of the invariant the rest of this file describes:
a row exists **if and only if** the run reached the model, and the one terminal
row an abort writes reserves the non-numeric `run` value `abort`, so it can
never occupy a key.

Three rules fall out of that, and each one costs something to get wrong:

- **Nothing is ever auto-retried.** `EMPTY-LOG`, `SCORE-ERROR`, `SUSPECT`,
  `TIMEOUT`, exit 3 and exit 124 are terminal *observations*, not gaps.
  Re-sampling the failures of an arm converts a failure rate into a success
  rate. A `SCORE-ERROR` row is repaired by `rescore_bigdiff.py` from the saved
  transcript, which costs no GPU time and keeps the original observation.
- **Nothing is renumbered.** Run numbers are not attempt ids:
  `watch_ctx_tiers.py` iterates a fixed `range(1, RUNS+1)`, so a retry parked at
  run 3 of a two-run arm is invisible to the watcher.
- **A smaller `RUNS` deletes nothing** and says so, rather than reporting
  success for a run it did not make.

**Provenance guard.** Resuming spans a gap in which the script, the prompt, the
model and the context tier may all have changed. Before dispatching, a batch
compares the `sha` already recorded for its label against the one it is about to
run, and refuses (exit `2`) when they differ — naming both values. A **missing**
`sha` is never a mismatch: every row written before that column existed has
none, and the guard would otherwise brick resume on the whole historical corpus.
The answer to a refusal is a new label, not a flag.

**One batch at a time per results file.** Each runner takes a `mkdir`-based lock
on `<results file>.lock` for the length of the batch — the same protocol
`review.sh` uses for the model, for the same reason: resume reads the very file
it is about to append to, so two batches racing on one file compute the same
missing set and both dispatch it. A second batch refuses cleanly with exit `75`
and writes no row. **Nothing reclaims a lock it did not create**: every death
short of `kill -9` releases it, so a leftover directory is a hard kill or a
power cut, and clearing it (`rm -rf bench/results.tsv.lock`) is a deliberate
human act. The refusal says so.

**`LOCAL_REVIEW_ARM_SUITES` is the coarse version of this and is now the second
choice.** It skips a whole suite of a `run_ctx_tiers.sh` arm; row-level resume
skips exactly the runs that already have rows, which is a superset of what that
knob buys. Reach for it only to run *one* suite of an arm deliberately — for
example to re-serve a tier and collect big-diff rows alone. To finish an arm
that was interrupted, re-run `run_ctx_tiers.sh` with the identical arguments and
let both suites resume; the snapshot it keys on the label is reused, so the two
halves still measure one script and the provenance guard stays quiet.

### The reviewed script is frozen per batch

Each batch copies `scripts/review.sh` once, into `logs/<label>.review.sh.<rand>`,
and every run in that batch executes the copy. The batch announces it on stderr
before dispatching anything:

```
run_eval.sh: snapshot /…/bench/logs/my-arm.review.sh.a1B2c3 (sha256 4f9c1e02ab77) of /…/scripts/review.sh
```

One copy per **batch**, never per run: an experiment measures one script
version, and a per-run copy would let a mid-batch edit change the measured
artifact silently — which is worse than crashing, because nothing in the results
would show it. The name is never derived from the label alone, or a second batch
under one label would re-measure the first batch's script.

`run_ctx_tiers.sh` takes **one** snapshot and exports `LOCAL_REVIEW_SH` over it,
so both suites in an arm measure the same copy. It keys that copy on the label
and **reuses it** when it is already there, so finishing a half-done arm
measures the script the arm started with rather than today's — it says so on
stderr when it does. That reuse is also what keeps the provenance guard quiet on
a resumed arm: every row under one label carries one `sha`.

Setting `LOCAL_REVIEW_SH` yourself pins any other script: a batch that finds it
already set uses that path as-is, takes no snapshot, and does not own its
lifetime. **A pinned script is therefore not frozen.** Nothing stops an edit to
it from reaching a run in flight, which is the whole failure this section
otherwise removes — so if you are benching a script you are still editing, copy
it yourself and pin the copy.

The checksum is truncated to 12 hex chars, via `shasum -a 256` falling back to
`sha256sum` (neither is universal — the first is perl, the second coreutils),
and it is taken from the **copy**, so the reported version is the bytes that
actually ran. A batch that can find neither tool **refuses to run** rather than
record a blank version.

A batch refused *before it dispatches anything* — unknown case name, unreadable
script, no checksum tool — leaves no copy behind, so a snapshot on disk means
that batch reached dispatch. The per-run fixture guards that fire later
(`run_bigdiff.sh`'s `git apply` check, `run_eval.sh`'s marker-drift check) can
leave one; it is inert, and nothing but its own `logs/` neighbours name it.

**Snapshots are kept, and are deleted only together with the transcripts that
reference them — never before.** `bash <snapshot>` makes that path the one bash
names in an error, so `logs/<label>-<case>-r<n>.txt.err` can read
`…/logs/my-arm.review.sh.a1B2c3: line 408: ll: command not found` and mean
nothing at all once the copy is gone. This is a real trade: the path in an
`.err` used to name a tracked file whose history survived `rm -rf bench/logs`,
and now names a gitignored copy that does not. The durability guarantee became
a convention, and this paragraph is the convention.

## Reading the results

`results.tsv` — one row per small-case run:
`label case run exit expected secs nfind found found_any status date sha vsurv vtotal`

`results-bigdiff.tsv` — one row per big-diff run:
`label run exit secs nfind hits other bugs status date sha vsurv vtotal`

`results-verify.tsv` — one row per verifier probe item:
`label item run verdict truth gating secs agree status date sha`

- **exit** is `review.sh`'s own exit code: `0` clean · `1` error · `2` usage ·
  `3` no usable review · `4` defects reported · `5` finished but neither clean
  nor well-formed findings. Rows before 2026-12-15 record a 5 as a 3. `124` is
  the watchdog. **Only 0 means clean, and a 3 or a 5 is not a pass.**
- **nfind** is the audit's own validated finding count, parsed from its stderr
  footer — not something this harness counts independently.
- **found** is the catch: the planted line was quoted in a `QUOTE:` line AND the
  run exited 4. **found_any** drops the exit requirement, so the gap between
  them is "correct finding inside a verdict the tool could not trust".
  It checks the quote, not the reasoning: on `swallow` the planted line also has
  a lesser real bug, and most credited rows report that one. Read the transcripts
  before making any claim about `swallow` or the `doc*` cases.
- **hits / other / bugs** are big-diff only. `other` counts finding blocks
  matching no known bug — a fabrication *candidate*, not a fabrication, because
  the fixture is real code and a sixth real bug is possible. Read the log in
  `logs/` before calling one a fabrication.

The last columns are the provenance tail, the same names in the same order in
all three files. **Read `status` first**: it gates whether anything else in the
row means what it says.

- **status** — empty on a normal run. Non-empty means the row is not a clean
  measurement, and the value names the cause. The vocabulary is closed except
  for `SUSPECT`, which is deliberately open:

  | value | meaning | row written |
  |---|---|---|
  | *(empty)* | a clean measurement — every other cell means what it says | per run |
  | `SERVER-DOWN` | nothing answered the reachability probe, or `review.sh` refused because LM Studio's server was down | **one terminal row, batch aborts** |
  | `LOCKED` | another local review holds the model | **one terminal row, batch aborts** |
  | `LOAD-FAILED` | LM Studio would not load the model, or would not unload it for the reload after a timeout | **one terminal row, batch aborts** |
  | `EMPTY-LOG` | the run finished but its transcript is empty | per run |
  | `SCORE-ERROR` | the transcript exists and `score_bigdiff.py` crashed on it | per run |
  | `TIMEOUT` | the watchdog fired (`run_verify.sh` only) | per run |
  | `SUSPECT` | non-zero exit, no audit footer, no known signature | per run |

  `TIMEOUT` exists only in `results-verify.tsv`, and only because that file has
  no `exit` column for a `124` to live in — the other two runners record the
  same fact there and leave `status` empty.

  A marked row leaves its measurement columns **empty** rather than zero:
  `hits=0` is indistinguishable from a review that matched none of the six
  known bugs, `agree=0` is indistinguishable from the verifier getting the
  answer wrong, and `bugs` is parsed as a list of bug ids. Historical rows carry
  `EMPTY-LOG` / `SCORE-ERROR` in `bugs` instead, from before this column
  existed — see the cross-era note below.

  The classifier is an **allowlist**, not a list of known failures: `review.sh`
  prints its audit footer before all five of its audit exit paths, so a footer
  in the run's `.err` means a measurement happened whatever the exit code was,
  and everything else is guilty until proven otherwise. Its precedence order is
  load-bearing — a timeout is checked *first*, because the watchdog kills
  `review.sh` before its audit block runs and so a timed-out run has no footer.
  Filing timeouts as infrastructure would delete the slow tail of every arm.
- **date** — `date +%F`, stamped when the row is appended rather than when the
  batch started, so an arm running through midnight reports each run under the
  day it actually finished.
- **sha** — the first 12 hex of the sha256 of the script the batch ran: for the
  two review runners, the frozen snapshot described above; for `run_verify.sh`,
  which never invokes `review.sh`, that runner's own checksum, because the
  artifact under measurement there is the verifier prompt inside it.
  **This pins the script and, since the prompts are embedded in it, the prompt
  version — nothing more.** It does not capture the model id, the context tier,
  or `models.json`'s `contextWindow`; two rows with one `sha` are comparable
  only if those matched too.
- **vsurv / vtotal** — findings that survived `--verify`'s adversarial pass, and
  findings it checked. `results-verify.tsv` does not have them: it *is* the
  verifier probe, and its `verdict` column already carries that signal.
  **Empty is not zero.** `review.sh` emits the line these are read from only
  when verify is on *and* the audit found something, so an all-refuted run is
  `exit=0` with `vtotal=N` while a genuinely clean one is `exit=0` with
  `vtotal` empty. That distinction is the whole reason the pair exists.

**Cross-era schema note (2026-08-19):** the five columns above were added to all
three headers in one commit and **the 385 rows already in the files were not
backfilled**, so every file is legitimately mixed-width from that commit
forward. A missing field states the true fact — "this row predates the column" —
where a blank would assert "no data" for runs whose verify output still exists
in `logs/*.err`. The invariant to check is therefore `NF <= header NF`, never
equality, and the readers here default the new names to the empty string while
keeping every older name a strict lookup, so a real schema error still fails
loudly. New columns append at the **END** only: `rescore_bigdiff.py` maps header
names to positions and refuses to run if a pre-existing one has moved.

The same boundary applies to the two markers that predate `status`: rows written
before 2026-08-19 carry `EMPTY-LOG` and `SCORE-ERROR` in the big-diff `bugs`
column, with `hits` and `other` padded to zero beside them. Rows written after
it carry the marker in `status` and leave all three of those columns empty.
Neither era was rewritten, so reading `bugs` for a marker is correct for old
rows and reading `status` is correct for new ones.

### What the detection score counts

`summarize_ctx_tiers.py` scores an arm only over the runs that reached the
model. A row is dropped from **both sides** of the catch fraction — and from the
latency median and range with it — when either is true:

- `status` is non-empty, i.e. the runner classified the run as infrastructure;
- `exit` is `1`, `review.sh`'s own error exit. This clause is what makes the
  filter work on the rows written before the `status` column existed, which
  carry no marker at all and were never backfilled.

An arm that dropped anything says so on its own line —
`(8 row(s) excluded: never reached the model)` — and every dropped row is named
individually in the bad-runs table below the score, so an exclusion is
inspectable rather than merely counted. This automates the manual exclusion of
11 junk runs recorded in `docs/angle-stale-comment.md`, from the 2026-08-19
outage.

**Exit 3 and exit 124 deliberately stay counted as detection misses**, which
looks inconsistent with the fabrication column beside it and is not. Detection
asks "did it catch this planted defect", and a run that produced an untrusted
verdict or timed out answers that: no. Fabrication asks "did it invent a finding
on a clean diff", which the same run does not answer at all — there is no
trustworthy verdict to read a finding count out of. So the two columns filter
different exit sets on purpose.

When an arm's clean-diff runs are all excluded, the clean column reports
`N excluded` rather than `passed`: a pass claimed on a run that never happened
is the same error as a miss recorded against one.

## What a runner's own exit code means

Distinct from the `exit` column, which is `review.sh`'s.

| code | meaning | what to do |
|---|---|---|
| `0` | the batch ran to the end | read the rows |
| `2` | refused before dispatch — unknown case name, drifted fixture marker, unappliable patch, no working checksum tool, or rows already recorded under this label that were measured with a different script | **do not resume**; the fixture, the environment or the label is invalid and re-running the same command changes nothing |
| `75` | infrastructure — the server stopped answering, LM Studio would not load the model, another review holds the model, or another batch holds this results file. Nothing was recorded beyond at most one terminal row | fix the cause and **re-run the identical command** |

`75` is `EX_TEMPFAIL` from `sysexits.h`, chosen so that "retryable" and "do not
retry" can never be confused for one another. `run_ctx_tiers.sh` stops the whole
arm on one: the server a `75` reports is the one it serves itself, so running
the second suite into it would either add a second terminal row under one label
or half-complete an arm whose recovery is to re-run the identical command.

The results-file lock is the one `75` that writes **no** row at all. Everywhere
else a `75` means "the arm stopped, and here is the row that says so"; there,
the process holding the lock is writing that label's rows right now, and a row
claiming the arm aborted would be a false statement about a run that is going
fine.

`rescore_bigdiff.py` clears `EMPTY-LOG` and `SCORE-ERROR` from a row it
successfully re-scores — those describe the scoring, and re-scoring is what
resolves them. It never clears `SUSPECT`, `SERVER-DOWN` or `LOCKED`, which
describe the run.

The terminal row a `75` leaves behind carries the cause in `status`, the
reserved token `abort` in `run`, and an empty `case` / `item`. That shape is
deliberate: it is not a dispatchable key, so a batch that aborts on one case
does not permanently occupy it, and a resume that skips keys already recorded
never mistakes an abort for a completed run.

The probe covers **llamaserver** and **mtplx** (each serves `/v1/models`, on
:8080 and :8000; `LOCAL_REVIEW_LLAMA_URL` / `LOCAL_REVIEW_MTPLX_URL` override
the URLs) — LM Studio does not serve the endpoint it
curls. A dead LM Studio is therefore seen only through `review.sh`'s own
refusal, which the classifier carries as a second server signature; without it a
dead LM Studio would write a full arm of `SUSPECT` rows and exit 0, and those
rows would then claim their keys against any resume.

**The probe proves that a port answers, and nothing more.** It does not prove
the labelled model is the one loaded, that the served context is the one the
label claims, or that a generation will succeed. Nothing downstream may treat a
successful probe as safety — the footer allowlist above still fails closed
exactly as if the probe did not exist. It also retries rather than deciding on
one attempt, because a loaded machine mid-prefill does not answer promptly and
killing a healthy 40-minute arm on a false negative loses more evidence than
the probe protects.

### The verifier probe runner is the same, minus three things

`run_verify.sh` drives `pi` directly and never invokes `review.sh`. It carries
the same `INFRA_EXIT` of `75`, the same retrying pre-dispatch probe, the same
one-terminal-row abort, and the same watchdog — a wedged item is `status`
`TIMEOUT` and the batch carries on. Three differences, all deliberate, none of
them oversights:

- **No review-script snapshot.** There is no `review.sh` in this runner's path
  to freeze. Its `sha` is its own checksum, because the artifact under
  measurement here is the verifier prompt inside it.
- **No `vsurv` / `vtotal`.** It *is* the verifier probe; `verdict` already
  carries the signal those two columns add elsewhere.
- **No `LOCKED`, and no audit-footer allowlist.** `review.sh`'s lock guards
  `review.sh`; this runner never takes it and never sees its refusal, so that
  signature cannot appear. In place of the footer, the allowlist is the thing
  `pi` is here to produce: **a finished assistant answer**. A run whose extract
  is empty never reached the model and is marked; a run that answered in the
  wrong shape did, and is a model result worth keeping.

That last one is what makes `verdict=none` readable. It used to mean both "the
model answered something unparseable" and "nothing ran at all". Now the second
carries a non-empty `status` and the first does not — and `agree` is **empty**
on any marked row, never `0`, because a `0` there records the verifier as
*disagreeing with ground truth*: a wrong answer standing in for a missing one,
biasing the arm pessimistically with nothing in the row to catch it.

That rule reaches the terminal row too. It pads `gating` and `secs` with `0`
like the other two runners, but leaves `agree` **empty** — a padded `0` there
would not read as a placeholder. The other two can pad their equivalents
because `summarize_ctx_tiers.py` filters their abort rows out before anything
reads them; `results-verify.tsv` has no such reader to be protected by.

A concurrent `review.sh` holding the model is still a hazard for a verify batch.
It is one this runner cannot observe, and it is not covered.

`LOCAL_REVIEW_VERIFY_TIMEOUT` (default 600 s, roughly 4× the slowest item
observed at 49152) is the only knob that is **not** in `run_ctx_tiers.sh`'s
unset list: that orchestrator dispatches the two review runners and never this
one, so the entry would be dead. The test suite asserts that premise rather than
trusting it.

Verdict transcripts in `logs/` are the durable evidence; the TSVs are a derived
cache. `rescore_bigdiff.py` rebuilds them, which is what makes a mid-run scoring
correction safe.

Arm labels in `results.tsv` follow `<model>-<engine>-<promptversion>` for the
bake-off arms and `qwen38-nothink-ctx<size>` for the context-tier arms.
`results-v1-ambiguous-prompt.tsv` is the before-arm of the `FILE:LINE` template
fix, kept because it is the evidence for the single biggest prompt gain.

## Traps that cost real runs

Each of these was paid for once. They are listed because none of them is
visible from reading the code.

**Never edit a shell script while it is executing.** Bash reads scripts lazily
from a byte offset, so a running process resumes into shifted content and dies
on a syntax error. This killed a context-tier arm after its small cases and cost
its entire big-diff half. `review.sh` is now covered — each batch runs a frozen
copy of it — but **the runners themselves are not**: `run_eval.sh`,
`run_bigdiff.sh` and `run_ctx_tiers.sh` are still read incrementally by the bash
executing them, so editing one mid-batch splices it exactly as before.

**A real catch can be quoted from either end of a two-line defect.** The
import-after-guard bug was reported once against the registration line and once
against the `__main__` guard above it. A signature list naming one anchor scores
the other as an unmatched finding — a genuine catch that looks like a
fabrication. `score_bigdiff.py` takes a list of anchors per bug for this reason.

**An empty transcript is not a clean review.** `review.sh` writes its verdict at
the end, so an in-flight or crashed run has an empty log. Scoring that as zero
findings makes it read identically to a clean review, which is the one confusion
this fixture exists to catch. `score_bigdiff.py` says so through its exit code
rather than its output line, so the runner records `EMPTY-LOG` in `status` and
leaves `hits` / `other` / `bugs` empty — the marker used to ride the `bugs`
column beside a `hits=0` that read as a real measurement of zero.

**A port answering is not your server answering.** llama-server exits
immediately when the port is already bound, so a foreign server — the operator's
own, or the previous arm still tearing down — satisfies a bare curl probe while
this arm's server is already dead. The arm then runs to completion and appends a
full set of rows labeled with a context size it never served. `run_ctx_tiers.sh`
checks liveness before reachability *and* asserts the served `n_ctx_slot`,
because the probe order was the symptom and trusting the flag was the cause.

**Fabrication is a count of findings, not of non-zero exits.** Exit 3 and 124
mean there is no usable verdict at all, which is a different failure. Scoring
them as fabrications invents ones that never happened and double-reports the
same run.

**The commit gate would block the runners' bootstrap commits.** A global
`core.hooksPath` review gate fires on the fixture repo's first commit, and a
refused commit leaves an initialised repo with no HEAD that `case.patch` cannot
apply to. Every runner therefore sets `review.gate off` in the fixture repo it
creates (the gate's own per-repo opt-out) and treats a missing HEAD, not a
missing `.git`, as "not bootstrapped", so a refused bootstrap completes on the
next run. Deleting `eval-repo/` or `bigdiff-repo/` to re-bootstrap needs no
operator approval.

`git clean` will not remove the big diff's two new files between runs — `git
add -N` puts them in the index, so `git apply` then refuses to overwrite them.
`run_bigdiff.sh` uses `reset --hard` before each run.

## What has been measured

Full write-up and reasoning in `docs/model-choice.md`. In short:

- **Model choice.** Qwen3.8-27B no-think is the default; it scored 31/32 on the
  small cases across four prompt versions with zero fabrications, and completes
  the big diff with all-real findings. Qwen3-Coder is the small-diff fast tier
  and false-cleans the big diff.
- **Context tiers (49152 / 65536 / 98304).** Flat. Identical detection at every
  tier across 36 runs, no untrusted verdict or timeout anywhere. Every big-diff
  run peaked at 13.9–16.6K tokens — about a third of the smallest window — so
  nothing could have changed. Keep 49152; check the audit's "N tokens peak"
  before ever raising it.
- **Frontier baseline.** Four Claude agents on the big diff, verbatim prompts,
  all four scored 4/5 in ~50 s (`bigdiff/frontier-r*.txt`). They all catch
  `cache_evict`, which local under the v6 prompt caught once in eight runs.
  That gap was real headroom, not a capability ceiling — and prompt v7's
  purpose-anchored method then claimed part of it: `cache_evict` 2/5 with the
  reliable trio intact and clean still at zero findings (docs/evict-gap.md;
  labels `qwen38-nothink-purpose2*` in results-bigdiff.tsv).

**On reading single runs.** Per-arm n is 2, and the same case has ranged 45–585
seconds within one arm. Single-run differences here are noise, and this bench
invites over-reading them: during the context-tier work the same claim about one
bug was asserted, retracted, and re-asserted on the strength of one run each
time. Only patterns that repeat across arms or versions should be acted on.
