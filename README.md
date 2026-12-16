# local-review

A free, private, offline code reviewer that runs on your own machine. It
drives a local model — anything you can serve on an OpenAI-compatible
endpoint: llama-server, [MTPLX](https://github.com/youssofal/MTPLX), or LM
Studio — through the
[pi](https://github.com/earendil-works/pi) agent harness: it runs `git diff`,
reads your changed files, and reports correctness bugs. The model is local, so
the review itself needs no network.

It is an **advisory pre-pass**, not a replacement for a frontier-model
review: its blind spots are real but *uncorrelated* with the big models',
which is exactly what makes a second opinion worth having. A false
positive costs you a minute of reading; a false negative costs nothing if
a real review still gates your commits.

### Which model

Your choice — declare it in `~/.pi/agent/models.json` and select it with
`--provider` / `--model`. With no flags the script uses Qwen3.8-27B on
llama-server. Three models are measured well enough to recommend for something:

| model | how to select it | time per review | use it for |
|---|---|---|---|
| **Qwen3.8-27B** on llama-server, thinking on (the `nothink` in its id is historical — docs/thinking-off.md) | the built-in default | median about 1.5 to 2.5 min on a small diff, 9 to 15 min on an 18KB one | everything, if you can wait |
| **Qwen4-35B-A3B** on LM Studio, MLX build, Apple Silicon only | `--provider lmstudio --model qwen4-35b-a3b-oq4e-mtp` | about 33 s on a small diff, about 90 s on the 18KB one | a quick review of code you trust, small or large |
| **Qwen3-Coder-30B** on LM Studio | `--provider lmstudio --model qwen/qwen3-coder-30b` | about 5 s on a small diff | small diffs only — it false-cleans large ones |

The times exclude loading the model, which took 8 to 12 s for Qwen4.

**Qwen4 is fast enough to run often, and it gets
[its own prompt](#qwen4-gets-a-looser-prompt).** Measured with that prompt
(`docs/qwen4-findings-first.md`):

- It found the planted bug in all 30 runs on three ordinary cases: an off-by-one,
  an inverted condition and a leaked file handle.
- It found the bug in 24 of 30 runs on three harder cases, where a comment excuses
  code that loses data. With the standard prompt it did so in 6 of 30. On the
  hardest of the three it still reported the data loss in only 5 of 10 runs.
- On the 18KB diff it found about four of the six known bugs per run, and it
  invented none.
- It raised a false alarm in 6 of 50 runs on harmless changes, against 1 of 50
  with the standard prompt. It also takes about four times as long on a small
  diff as it does with the standard prompt.
- It may run the code under review. On macOS those commands run in
  [a sandbox](#the-sandbox).

Those figures do not rank Qwen4 against the other two. The harder cases and most
of the harmless ones were run only on Qwen4. All three models did review the same
18KB diff, but with different prompts: Qwen3.8 found between three and four of its
bugs per run on average and Qwen3-Coder found none. Qwen4 did not replace the
default because it failed a limit set before the test (`docs/qwen4-bakeoff.md`).

`bench/` holds the evidence and is the instrument for scoring any other model you
want to try. The [hard rules](#hard-rules-each-one-was-paid-for) below record what
the rejected candidates scored.

**Requirements:** macOS or Linux, with enough memory to run the model you
choose — RAM on a unified-memory Mac, VRAM (or RAM, slowly) on a Linux box.
The default reviewer weighs ~22 GB, so ~32 GB is the comfortable floor for
it; a smaller model asks for less. Qwen4 peaked at 25.8 GiB of wired memory in a
short check on small diffs. Plus git, Node.js/npm, python3, curl, and
llama.cpp (`brew install llama.cpp`, or build it from source).
[LM Studio](https://lmstudio.ai) only if you want Qwen4 or Qwen3-Coder.

Everything here was *measured* on Apple Silicon. The accuracy numbers are
properties of the model and the prompt and carry over; the timings are not —
expect different wall-clock on different hardware.

---

## Setup — instructions for a coding agent

> If you are a coding agent (Claude Code, etc.) setting this up for your
> user: follow these steps in order. Every step has a verification
> command — do not proceed past a failing check. Total time is ~20
> minutes, dominated by a ~22 GB model download.

### 1. Serve the model

```bash
# Download the default reviewer GGUF (~22 GB, one time) to the path
# scripts/llama_server.sh serves by default (DEFAULT_MODEL)
mkdir -p ~/.lmstudio/models/lmstudio-community/Qwen3.8-27B-GGUF && curl -L \
  -o ~/.lmstudio/models/lmstudio-community/Qwen3.8-27B-GGUF/Qwen3.8-27B-Q6_K.gguf \
  "https://huggingface.co/lmstudio-community/Qwen3.8-27B-GGUF/resolve/main/Qwen3.8-27B-Q6_K.gguf"

# Serve it on :8080. The script serves the default GGUF, defaults context to 49152
# (raise via LLAMA_CTX if that suits your machine -- see Context sizing),
# and passes --reasoning-budget 0 -- which is inert on the measured build, so the
# reviewer thinks (docs/thinking-off.md); that IS the measured configuration.
scripts/llama_server.sh
```

Verify: `curl -s http://localhost:8080/health` returns `{"status":"ok"}`.

Serving a different model instead: pass its path and any flags it needs —
`scripts/llama_server.sh ~/models/your-model.gguf --whatever` — and add a
matching entry to `~/.pi/agent/models.json` (step 2). The script never
substitutes a model silently: with no path it serves the default named in
`DEFAULT_MODEL` (the path step 1 downloads to), and if that file is absent it
falls back to discovery under `~/models` and `~/.lmstudio/models` — which
lists the candidates and stops rather than guess when it finds more than one,
since quants of one model differ in measured accuracy.

Optional: Qwen4 through LM Studio, on an Apple Silicon Mac. The measured build is
[`mlx-community/Qwen4-35B-A3B-oQ4e-mtp`](https://huggingface.co/mlx-community/Qwen4-35B-A3B-oQ4e-mtp),
a ~35 GB download:

```bash
~/.lmstudio/bin/lms get https://huggingface.co/mlx-community/Qwen4-35B-A3B-oQ4e-mtp
~/.lmstudio/bin/lms server start
~/.lmstudio/bin/lms ls     # the id must read qwen4-35b-a3b-oq4e-mtp
```

`models.example.json` has no entry for it, so add this one to the `models` list of
the `lmstudio` provider in step 2. The sampling values are the measured ones:

```json
{
  "id": "qwen4-35b-a3b-oq4e-mtp",
  "name": "Qwen4-35B-A3B (LM Studio MLX, thinking)",
  "reasoning": true,
  "contextWindow": 49152,
  "maxTokens": 12000,
  "samplingParams": { "temperature": 1.0, "top_p": 0.95, "top_k": 20 }
}
```

Then run it, or make it this machine's default:

```bash
scripts/review.sh --provider lmstudio --model qwen4-35b-a3b-oq4e-mtp
export LOCAL_REVIEW_PROVIDER=lmstudio LOCAL_REVIEW_MODEL=qwen4-35b-a3b-oq4e-mtp
```

The script selects Qwen4's prompt by that exact id. Any other build of the model
gets the standard prompt, because no other build was measured.

Optional fast tier (small diffs only), via LM Studio:

```bash
~/.lmstudio/bin/lms get qwen/qwen3-coder-30b
~/.lmstudio/bin/lms server start
# review.sh loads and unloads this model for you when you pass:
#   --provider lmstudio --model qwen/qwen3-coder-30b
```

Optional: the same Qwen3.8-27B through [MTPLX](https://github.com/youssofal/MTPLX)
(MLX with native multi-token-prediction decoding, roughly twice llama-server's
tokens per second on the same machine). Load the
`Youssofal/Qwen3.8-27B-MTPLX-Optimized-Speed` pack in the MTPLX app and press
play, or run `mtplx quickstart --port 8000`; the daemon owns the model, so
review.sh only checks that `:8000/v1/models` answers:

```bash
scripts/review.sh --provider mtplx --model qwen38-mtplx
# or, to make it this machine's default:
export LOCAL_REVIEW_PROVIDER=mtplx LOCAL_REVIEW_MODEL=qwen38-mtplx
```

The `qwen38-mtplx` entry runs thinking ON, like the measured llama-server arm
actually does (`docs/thinking-off.md`); a thinking-off variant reproduced that
experiment's runaway on a large diff. Measured (`docs/mtplx.md`, 3 runs per
seeded case): `offbyone` and `boolean` 3/3, `leak` 2/3, `swallow` 0/3,
`clean` 0 findings 3/3, one finding per catch and never more, 15-33 s a case
against 126-273 s on llama-server. It is faster, but it missed `swallow` every
time and `leak` once, so it is a documented engine option, not the accuracy pick.
The id is
a local alias (MTPLX ignores the request's `model` field) and must not start
with `mtplx-`, which `mtplx start pi` prunes on re-sync.

### 2. Install pi and configure the provider

```bash
npm install -g @earendil-works/pi-coding-agent
pi --version   # expect >= 0.84
mkdir -p ~/.pi/agent
```

Copy [`models.example.json`](models.example.json) from this repo to
`~/.pi/agent/models.json`. If the user already has a `models.json`, merge
the provider blocks into it instead of overwriting. Do not add
JSON comments — they fail silently, and so does a stray paste: pi ignores
an unparseable `models.json` and every custom provider with it, so
check it with `python3 -m json.tool ~/.pi/agent/models.json`.

Any other model gets an entry alongside these, under whichever of the
three providers serves it, and is then selected with `--provider` / `--model`.
The id must match what the server actually answers to (MTPLX is the
exception: it ignores the field, so its id is a local alias): pi forwards an
id its provider never declared without complaining, and the per-model sampling
settings then silently do not apply.

Verify (first call wakes the model and can take ~60s; a repeat should
round-trip in 1–2s):

```bash
pi --provider llamaserver --model qwen38-gguf-nothink \
   --no-session -nc -ns -p "Reply with exactly: OK" </dev/null
```

### 3. Install the skill (Claude Code users)

```bash
mkdir -p ~/.claude/skills/local-review
cp skill/SKILL.md ~/.claude/skills/local-review/SKILL.md
cp -R scripts ~/.claude/skills/local-review/scripts
```

Done. "Run a local review" in any session now triggers it.

### 4. Run one

```bash
cd <any repo with uncommitted changes>
~/.claude/skills/local-review/scripts/review.sh
```

`scripts/review.sh` is the whole interface, for Claude users and everyone
else alike. It checks the preconditions (including that llama-server is
answering — start it with `scripts/llama_server.sh`, which owns the model
for the life of the process), assembles the prompt, runs pi,
and audits the result. Nothing needs assembling by hand. With
`--provider lmstudio` it also manages the model: if yours is not already loaded,
it unloads whatever else LM Studio has loaded, loads yours, and unloads it
afterwards. A model you loaded yourself stays loaded, so load it first when you
plan several reviews.

| flag | what it does |
|---|---|
| `--intent "<sentence>"` | judge the diff against a stated purpose — read the caveat below before using it |
| `--rounds N` | round budget, default 3 — a round is one turn, which may issue several tool calls (prompt v8); raise to 4–5 when the review needs a codebase search pass |
| `--angle stalecomment` | opt-in single-class pass: reports ONLY comments and docstrings the changed code contradicts, quoting the comment line — the one class rule 2 bans from the default pass. It replaces the general review for that run, so run it in addition to the default pass, never instead; its exit 0 says nothing about correctness bugs. Measured fabrication-free (docs/angle-stale-comment.md); mutually exclusive with `--intent` |
| `--verify` | opt-in second stage: each validated finding is adversarially re-checked by a verifier pass; refuted findings are dropped from the verdict but stay printed with the refutation reason. All findings refuted → exit 0 with a loud note. Measured on Qwen3.8 only: 14/14 true findings retained, 8/8 provably-false refuted (docs/verifier-pass.md, docs/verify-flag.md). Costs one generation per finding |
| `--strict` | use the standard budgeted prompt on Qwen4 too. It is faster and finds less, and it does not invite the model to run the code under review. `--intent`, `--angle` and `--rounds` imply it. No effect on other models |
| `--json` | print pi's raw event stream instead of the review; every run is audited either way |
| `--provider NAME` | `llamaserver` (default), `mtplx`, or `lmstudio`. `LOCAL_REVIEW_PROVIDER` in the environment changes the default |
| `--model ID` | model id as declared in `~/.pi/agent/models.json`; required whenever the provider is not `llamaserver`. `LOCAL_REVIEW_MODEL` in the environment changes the default and counts as explicit |

One machine has one resident model, so reviews are serialised: a run holds a
lock for its whole duration, and a second run started while it is held exits
immediately naming the process that holds it.

Verify: in a repo with a deliberate bug, the script reports it as
`FILE: path/to/file.py:LINE / QUOTE: ... / DEFECT: ... / FAILURE: ...`
followed by an audit line reading `audit: N/N tool calls ok, 1 defect(s), … tokens peak`.

### 5. Read the result

A review lists its findings first. Each one names the file and line, quotes the
line, says what is wrong, and gives an input or state that makes it fail. Qwen4
then adds a short summary of what the change does, what it checked, and what it
could not check. This example is shortened from a bench run:

```
FILE: store.py:28
QUOTE: pass
DEFECT: The `except OSError: pass` around `self._flush()` in `delete()` silently discards a failed persistence attempt after the key has already been removed from `self._data`.
FAILURE: With the atomic replace failing, `s.delete("a")` returns without error, and reopening the store yields `s2.get("a") == 1`, resurrecting the deleted key.

Summary: The change makes `Store.delete` swallow `OSError` from `_flush()` instead of propagating it. I read `store.py` in full and reproduced the failure with a script in the scratch directory. I could not find tests or docs stating the intended error semantics.
```

With nothing to report, Qwen4 gives the summary alone and ends with
`No findings.`. The other models are told to answer with that line and nothing
else.

Treat everything in the review as a lead to check against the code, including a
clean result. **Read the summary even when the review is clean:** it can describe
a real defect as if it were harmless. On the hardest bench case, all 10 reviews
mentioned the data loss somewhere, but only 5 reported it as a finding.

---

## How it works

The whole trick is **harness weight**. A local model ingests prompts at a
few hundred tokens/second, and every agent round re-reads the whole
conversation — so the harness's opening prompt dominates wall-clock time:

| Harness | Opening prompt | Result with a local 30B |
|---|---|---|
| pi (`-nc -ns --no-session`) | ~1.6K tokens | works — canary review in 12.7s |
| Codex CLI (`codex exec`) | ~20K tokens | works — same review in 50s |
| Claude Code as the harness | >65K tokens | model emits garbage at that depth |

pi's entire review of a small diff — system prompt, three tool rounds, diff,
verdict — peaks under 9K tokens, leaving ~40K of the 49K context window for a
bigger one. Qwen3.8 peaked between 13.9K and 16.6K on the 18KB fixture. Same
model, same verdict quality; the difference is purely
overhead. (Claude Code *invoking* pi via the skill is fine — pi is the
harness, Claude just launches it.)

The standard prompt carries a hard cap ("at most 3 rounds of tool calls"; a
round is one turn, and a turn may issue several tool calls or one command
that reads every changed file — prompt v8, `docs/prompt-v8-round-semantics.md`)
which is **stability-critical** on LM Studio: its MLX engine
crashes on long single generations (~11K tokens). Capped rounds plus
`maxTokens: 8192` keep every generation under the threshold. llama-server has
not shown the problem, but the cap is the default on every path except Qwen4's,
and every accuracy number here was measured with it in place unless it says it
used Qwen4's own prompt.

### The system prompt is the quality lever

This section describes the standard prompt, which every model except Qwen4 gets.

pi's default system prompt makes a coding assistant, not a reviewer, and
the gap is large. `review.sh` replaces it with a reviewer persona whose
rules were measured, 3 runs per arm, on a fixture holding one planted
off-by-one and one deliberate-looking inconsistency:

| | pi's default prompt | reviewer prompt |
|---|---|---|
| caught the planted bug | 3/3 | 3/3 |
| bit the false-positive trap | 2/3 | 0/3 |
| bogus claims on a docs-only diff | 0, 1, 3 | 0, 0, 0 |

Four personas now ship, each a full system prompt of its own, never a
mode-flag on a shared one:

- **The standard reviewer** (default, and under `--intent`): the measured
  anti-fabrication scaffold below, plus the v7 purpose-anchored Method line
  (docs/evict-gap.md).
- **The stale-comment angle** (`--angle stalecomment`): the same scaffold
  shape with rule 2 inverted — comments and docstrings the changed code
  contradicts become the ONLY reportable class, anchored on the comment line
  (docs/angle-stale-comment.md).
- **The Qwen4 reviewer** (selected by Qwen4's model id): a shorter prompt,
  described [below](#qwen4-gets-a-looser-prompt).
- **The verifier** (`--verify`): given one finding, it must either construct
  a refutation from the code — a quoted line, guard, or language rule — or
  return "real"; unsure keeps the finding. Byte-identical between review.sh
  and the bench, enforced by the test suite (docs/verifier-pass.md).

The two rules doing the work, which Qwen4's prompt keeps word for word: **quote the exact offending line verbatim or
the defect does not exist**, and **prose and documentation cannot contain a
defect**. Drop either and the fabrications come back.

The user prompt adds the **purpose-anchored method** (v7, measured
2026-08-18, `docs/evict-gap.md`): before judging a changed function's lines,
the reviewer first determines what that function is supposed to do, then
judges the lines against that purpose — silently, with its output spent on
the verdict. On an 18KB fixture this turned an inverted-comparator bug from
a 1-in-10 catch into 2-in-5 and lifted mean catches from ~3.3 to ~3.8 of 5,
with clean diffs still at zero findings across every run. Both halves of the
method line are load-bearing: the purpose-first framing is the recall, and
the "silently / spend output on the verdict" clause is what keeps the
analysis out of the thinking channel — an earlier phrasing that asked for
written notes hit the generation cap and produced no verdict at all.

Findings come back structured — `FILE: path/to/file.py:LINE`, `QUOTE:`,
`DEFECT:`, `FAILURE:` — which is what lets the script count them. (A
`| confidence:` tag used to follow the path; nothing read it, and dropping it
held recall — `docs/prompt-v8-round-semantics.md`. The audit still ignores
anything after the path, so older output parses.)

### Qwen4 gets a looser prompt

Qwen4's prompt keeps the two rules above and the finding format. It drops the
other rules, the method line and the round budget. The model is told to look at
the diff and then investigate however it sees fit, including short experiments
outside the repository, and to finish with the summary. Statements in this README
about the round budget and the other prompt rules do not apply to it.

Removing those instructions as a group let it find more; which of them mattered
was not tested. With the standard prompt, its reasoning on one case named the bug
in three of four runs and then dismissed it, because a comment said the behaviour
was intended. `docs/qwen4-prompting.md` and
`docs/qwen4-loose-harness.md` have the measurements. The looser prompt was
measured only on this one build of Qwen4, so no other model gets it.

The model is told to put its experiments in a scratch directory, which the script
deletes afterwards. `--strict`, `--intent`, `--angle` and `--rounds` each switch
Qwen4 back to the standard prompt, and so does a system where the sandbox below
cannot start.

### The sandbox

Every model gets a shell, so on macOS the script runs each command and file read the
model makes through `sandbox-exec`, which is built in. The model can:

- write only to that review's scratch directory, with
  [one small exception](#the-sandbox-exception);
- reach no network, including other services on your machine;
- not read common credential locations such as `~/.ssh`, `~/.aws` and the keychain;
- not see your environment variables, apart from a few such as `PATH`.

<a id="the-sandbox-exception"></a>The exception is files named `sh-thd*` in
`/private/var/tmp`, where macOS's bash keeps the text of a heredoc while a command
runs. Bash removes them itself. A command that creates one with that name on purpose
can leave it behind, because the script does not clean that directory.

`pi` stays outside so it can reach the model server, and it loads without your own
`pi` extensions, because a tool from one of them would not be sandboxed.

Before each review the script checks that the sandbox really blocks a write and a
connection. If it does not, or on Linux, where this is not built yet, the review
still runs, with a warning that it is **NOT sandboxed**.

The limits matter. The sandbox contains accidents and casual malice, but it shares
your system with the code, so use a container or virtual machine for code you believe
is hostile. The credential list is fixed, so a secret stored anywhere else, including
a `.env` in the repo, can be read and could appear in the review. Tests that write into
the repo or open a local port fail inside it. `docs/sandbox-spec.md` has the design and
the measurements.

### Every run is audited

A local model will occasionally return something that reads like a review
without having been one. `review.sh` therefore always runs pi in JSON mode,
counts tool calls and structured defects, and prints them beneath the
review:

```
local-review: audit: 4/4 tool calls ok, 1 defect(s), 8672 tokens peak
```

The exit status carries the verdict, so a caller never has to parse prose:

| status | meaning |
|---|---|
| 0 | clean — the last line was exactly `No findings.`; a summary may sit above it |
| 4 | defects reported, all well-formed |
| 5 | the review finished but is neither clean nor well-formed findings: read it |
| 3 | no usable review happened |
| 1 / 2 | error / usage |

A 3 means there is nothing to read: **no tool call
succeeded** (a tool that merely *started* proves nothing), the message carrying
the verdict **did not finish** — truncated, aborted or errored — or the response
was empty. A 5 means the reviewer said something the script could not sort: plain
prose, a half-emitted finding, a quote that is not in the file, or text after
`No findings.`. Read it, because it may report a defect. Only 0 means clean, and
a 0 covers only what the summary says was checked, so read that too. (One documented exception: a `--verify` run whose findings were ALL refuted by the verifier also exits 0 — the refuted blocks and reasons stay printed as evidence.)

If the model adds `No findings.` underneath real findings, which local models
sometimes do, the findings stand and the status is still 4.

Only assistant messages are read as verdicts: tool results arrive as their own
messages carrying whole file contents, and parsing those would let a source
file be returned as the review.

### The intent frame, and what it costs

When you know what the diff is supposed to do, `--intent "<one sentence>"`
folds it in as a **judging frame** rather than a note — a bolt-on "INTENT:"
preamble gets echoed and then ignored.

The catch: **the frame inherits every error in the intent's source.** It
suppresses false positives by making the intent unfalsifiable, and that
holds just as well when the intent is wrong. Use it only for a change you
made yourself and a sentence you are confident in, and skip it entirely for
someone else's stated intent.

---

## What's in the repo

| File | What it is |
|---|---|
| `scripts/review.sh` | **The entry point.** Preconditions, model load/unload, prompt assembly, and the run audit |
| `tests/test_local_review_audit.sh` | The audit, the model lock, and argument validation. The code under test is extracted from `review.sh` at run time, so the tests cannot pass against a stale copy. Run with `bash tests/test_local_review_audit.sh`. Two drift checks report `SKIP` unless you also have the private repo checked out and point `LOCAL_REVIEW_MIRROR` at it — they compare this copy against its counterpart, which a standalone clone has nothing to compare to. `skipped=` in the footer is the count |
| `tests/test_bench_runners.sh` | The second gate: the bench runners, which produce the evidence behind every model decision here. Runs whole batches against a shell stub, so no model is ever loaded and nothing writes into the real `bench/`. Run with `bash tests/test_bench_runners.sh`; it skips wholesale in a checkout without `bench/` |
| `skill/SKILL.md` | The Claude Code skill — invocation, the intent caveat, hard limits |
| `models.example.json` | pi provider config for llama-server (:8080), MTPLX (:8000) and LM Studio (:1234); the template for adding your own model. It has no Qwen4 entry; step 1 above gives one |
| `bench/` | The measurement instrument: seeded-defect cases, an 18KB big-diff fixture, frontier-model transcripts to score against, and the runners: `run_eval.sh` and `run_bigdiff.sh` replay the fixtures through the real `review.sh`, `run_ctx_tiers.sh` drives those two across context sizes, and `run_verify.sh` probes the verifier prompt through pi directly. This is how you check whether a different model holds up; `bench/README.md` explains the rows, and `bench/arms/` keeps the prompt variants that were tried on Qwen4 |
| `docs/model-choice.md` | Decision record: why these models, the prompts, the settings, the harness |
| `docs/evict-gap.md` | How the purpose-anchored prompt (v7) was measured, and what it moved |
| `docs/angle-removed-behavior.md` | The removed-guard experiment behind the `removedguard` bench case |
| `docs/experiment-loop.md` | the codified loop every reviewer change goes through: pre-registered hypothesis and decision rule, bench, ship or revert |
| `docs/angle-stale-comment.md` | the stale-comment angle experiment: pre-registration, measured results, ship verdict |
| `docs/angle-stale-removal.md` | removal-shaped staleness: the shipped angle covers it 3/3; the default pass reproduces the motivating miss |
| `docs/prompt-v8-round-semantics.md` | prompt v8: a round is one turn, and the unread `confidence:` tag is gone — measured, shipped |
| `docs/sampling-noise-floor.md` | how much run-to-run noise a 2-run arm carries at the shipped sampling settings, and the discovery that `--reasoning-budget 0` is inert |
| `docs/thinking-off.md` | thinking genuinely off: NO SHIP — six of eight runs produced no verdict at all; the reviewer must think |
| `docs/quant-swap.md` | the lmstudio-community Q6_K as default over Unsloth's: pre-registered rule, arms not yet run |
| `docs/bench-hardening-spec.md` | the consensus spec behind the bench row schema, provenance columns, and resume semantics |
| `docs/verifier-pass.md` | the verifier capability probe: 14/14 retention, 8/8 refutation on a 13-item corpus |
| `docs/verify-flag.md` | the `--verify` wiring: design, decision rule, post-ship hardening, measured results |
| `docs/qwen4-bakeoff.md` | Qwen4 with the standard prompt, tested as a replacement for the default: it did not qualify |
| `docs/qwen4-prompting.md` | why Qwen4 missed documented bugs, the prompt variants tried, and the correction to how the `swallow` case was scored |
| `docs/qwen4-loose-harness.md`, `docs/qwen4-prompt-shipped.md`, `docs/qwen4-summary-verdict.md`, `docs/qwen4-findings-first.md` | the looser prompt for Qwen4: the first measurement, two versions that were rejected, and the one that ships |
| `docs/sandbox-spec.md` | the sandbox around the model's commands: design, limits, what was tested |
| `docs/rounds-experiment.md` | `--rounds 6` on the big diff: no ship — the 3-round cap stands on merit |
| `docs/bold-finder-experiment.md` | relaxing unsure-omit under `--verify`: no ship (a trade), and the discovered `rename_prefix` bug |
| `docs/mtplx.md` | MTPLX as a served engine: every probe, the thinking-off runaway that forced a thinking-on entry, the bench arms and decision rule |
| `scripts/llama_server.sh` | Serves a GGUF via llama-server on :8080 — the measured default reviewer when called bare, or any model you pass a path and flags for |
| `scripts/local_review.py` | Legacy diff-pipe: posts a diff straight to the API, no agent loop. Only useful with *thinking* models, which review diffs well but are too slow to finish agentically. Do NOT use the coder model with it — diff-blind, it fabricates findings |
| `scripts/test_local_review_scope.py` | Regression tests for the diff-pipe's review scope (untracked files, empty repos) |

## Hard rules (each one was paid for)

- **The model is a recommendation; these are the scores behind it.** Nothing
  in the script enforces a model — the default and the fast tier are simply the
  two that survived the August 2026 measurement, and `bench/` will score whatever you swap in. The
  bench/ seeded-defect eval (2026-08-18, both engines) scored Qwen3-Coder
  6/8 trusted catches (zero false positives under the shipped prompt; two mid-iteration prompt variants did produce clean-diff fabrications) at ~5s a review; it reliably
  misses the hardest case (a swallowed error path causing silent data loss).
  **Qwen3.8-27B** caught 31/32 with zero false positives. That count is
  generous on the hardest case: a catch was credited whenever the planted line was
  quoted, and the line also carries a lesser bug. Of the 15 credited runs that
  still have a transcript, one describes the data loss
  (`docs/qwen4-prompting.md`), so do not read 31/32 as proof that it finds that
  class of bug. It stays that
  accurate on llama-server served with `--reasoning-budget 0` — a flag that is
  inert on the measured build, so the reviewer thinks and must keep thinking
  (`docs/thinking-off.md`: genuinely off, it re-issues one command until the
  watchdog and loses every catch) — ~100s a review. Big-diff validated (18KB fixture, 2026-08-18):
  Qwen3.8 completes in 9-15 min with real findings and zero fabrications,
  while Qwen3-Coder false-cleaned the same diff twice in ~20s — do not
  use Qwen3-Coder for anything beyond a small diff. **Devstral Small 2 24B**: 5/8 strict, same
  hard-case blindness plus intermittent leak misses; its 2512 GGUFs do not
  load on llama.cpp stable 10450. **GLM-4.7-Flash** fabricates
  plausibly-quoted findings and wedged the MLX engine; disqualified. A 9B
  produces slop.
- **Thinking cannot be limited through LM Studio.** Probed against its OpenAI
  endpoint: `chat_template_kwargs.enable_thinking`, a top-level
  `enable_thinking`, and `reasoning_effort` are all accepted and all ignored.
  pi does not send a level either unless the provider declares a
  `thinkingFormat` or `supportsReasoningEffort: true`. Seeing thinking blocks
  in the event stream proves thinking happened, not that a level was honoured.
  Qwen4 behaved the same way when probed (`docs/qwen4-prompting.md`).
- **MTPLX does honour the request-level thinking switch**, which is why the
  `qwen38-mtplx` entry leaves it ON: pinning it off reproduced the
  thinking-off collapse on a large diff. Probes and rows: `docs/mtplx.md`.
- **Leave LM Studio guardrails on Strict.**
- **Review diffs, not whole files.** Pointed at committed files with no
  diff anchor, the reviewer fabricated 7/7 findings. If you must audit
  whole files, supply a component map + behavioral contract in the prompt
  and ask it to judge against that contract.
- **pi has no sandbox of its own.** The script adds [one](#the-sandbox) on macOS. If
  a review says it is NOT sandboxed, its bash tool can write anywhere you can, and
  `--exclude-tools edit,write` does not change that. Review only diffs you wrote that
  way, or use `codex exec --sandbox read-only`.
- **A prompt is not a barrier.** Before the sandbox, Qwen4 was told to keep its
  experiments in a scratch directory, and 3 of 160 runs still changed the repository
  being reviewed (`docs/qwen4-findings-first.md`).
- **Never download large models while a server holds weights** —
  page-cache eviction cut prompt ingestion from 380 to 8 tok/s.
- **After a reboot**, the model may load while the API server stays down:
  `lms server status` / `lms server start`. A dead server shows up in pi
  as a bare "Connection error."

## Trying a different model

Serve it, declare it, run the bench against it:

```bash
scripts/llama_server.sh ~/models/your-model.gguf        # or load it in LM Studio / MTPLX
# add a matching entry to ~/.pi/agent/models.json, then:
scripts/review.sh --provider llamaserver --model your-model-id   # or --provider mtplx / lmstudio

# score it: PROVIDER MODEL RUNS LABEL
bench/run_eval.sh    llamaserver your-model-id 2 yourmodel   # four one-bug diffs and one clean one
bench/run_bigdiff.sh llamaserver your-model-id 2 yourmodel   # the 18KB fixture
```

Results append to `bench/results.tsv` and `bench/results-bigdiff.tsv`, with the
full transcripts under `bench/logs/`. Read `bench/README.md` before judging the
numbers — the `clean` case measures fabrication, and the big-diff run is the
one that separates a model that reviews from a model that agrees.

Two things to hold onto whatever you serve: `--parallel 1` (pi is a single
client, and parallel slots split the context N ways), and the standard prompt's
round cap, which is a stability guard rather than a speed knob. Your model gets
the standard prompt; only the measured Qwen4 build gets the looser one.

## Context sizing — a suggestion, not a rule

49152 is the default because it is the size nearly every accuracy number here
was measured at — use whatever works on your machine. Raising it is safe on
llama-server with Qwen3.8 but has not helped: runs at 49152, 65536 and 98304
each caught 7 of 8 on the small cases and three or four bugs per run on the 18KB
diff, and none came close to filling even the smallest window
(`docs/model-choice.md`). At 96K, memory peaked at 31.5 to 32.6 GB wired on a
48 GB Mac (`LLAMA_CTX=98304 scripts/llama_server.sh`, plus a matching
`contextWindow` in `~/.pi/agent/models.json`), and prefill on a full 96K window
runs ~8 minutes. A diff large enough to fill the window is untested. On MLX/LM
Studio our one 96K attempt wired ~35 GB and kernel-panicked the machine,
so we keep MLX at 49152 ourselves.

## License

MIT — see [LICENSE](LICENSE).
