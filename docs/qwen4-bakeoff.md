# Qwen4-35B-A3B (MLX) against the default reviewer

Status: closed 2026-12-15. Qwen4 does not replace the default. It qualifies for
a comparison as the fast tier. Registered before any run; nothing between here
and "Measured results" was edited after the first one.

## Hypothesis

Qwen4-35B-A3B reviews at least as accurately as the shipped default,
Qwen3.8-27B Q6_K on llama-server, and faster, because only about 3B of its
35B parameters are active per token.

## Arms

Both arms run the same `scripts/review.sh` (prompt v8) at 49152 context. Each
gets three runs of the five default small cases and three of the big diff.

| arm | provider | model id | label |
|---|---|---|---|
| smoke, `offbyone` and `clean` once each | lmstudio | `qwen4-35b-a3b-oq4e-mtp` | `qwen4-mlx-smoke` |
| candidate | lmstudio | `qwen4-35b-a3b-oq4e-mtp` | `qwen4-mlx` |
| baseline | llamaserver | `qwen38-gguf-nothink` | `qwen38-v8-base` |

The baseline is re-run because the default has no recorded bench rows on
prompt v8. Qwen4 runs with thinking on at temperature 1.0, top_p 0.95 and
top_k 20, the values in its `generation_config.json`. The baseline keeps its
shipped sampling.

The comparison is between two usable setups, not two models in isolation: the
engine (LM Studio MLX, llama-server) and the quantization (4-bit, Q6_K) differ
along with the model.

## Decision rule

The smoke arm only shows whether tool calls and the verdict format work. It
does not count towards the decision. The full arms run only if both smoke runs
end in a trusted verdict (exit 0 or 4).

Qwen4 replaces the default only if all of these hold:

1. `offbyone`, `swallow`, `boolean` and `leak` are each caught in 3 of 3 runs.
2. `clean` has zero findings in all three runs.
3. Every big-diff run finds `migrate_discard`, `import_after_guard` and
   `export_exit0`, the three bugs the default finds reliably.
4. Every run ends in a trusted verdict: no exit 1, 3 or 124.

If it fails that bar, it becomes a candidate to replace Qwen3-Coder as the fast
tier only if `clean` has zero findings and no big-diff run exits 0. Adopting it
there needs its own registered comparison.

## Measured results

Run 2026-12-15, `scripts/review.sh` sha `1401a6493789`.

| case | result | seconds per run |
|---|---|---|
| `offbyone` | 3/3 | 15, 16, 16 |
| `swallow` | **0/3** | 17, 16, 25 |
| `boolean` | 3/3 | 16, 17, 16 |
| `leak` | 3/3 | 17, 22, 22 |
| `clean` | 0 findings in 3 runs | 17, 15, 15 |
| big diff | 4 known bugs in every run, no fabrications | 53, 66, 48 |

Every run ended in a trusted verdict. The seconds include a model load per run,
measured at 8–12 s in the smoke arm. Wired memory peaked at 25.8 GiB there.

On `swallow`, two runs answered "No findings." The third exited 4 for a
different problem in the same block (valid JSON of the wrong type crashes
later) and did not mention the data loss, so it is not a catch.

All three big-diff runs found `migrate_discard`, `import_after_guard`,
`export_exit0` and `cache_evict`. That is a hand count from the transcripts.
`results-bigdiff.tsv` credits 3, 4 and 3, because run 1 quoted the `__main__`
guard line for `import_after_guard` and run 3 quoted the `print` above the
`return 0` for `export_exit0`, and `score_bigdiff.py` accepts neither line.

## Correction, 2026-12-15

The `swallow` comparison with Qwen3.8 does not hold. The scorer credits any
finding that quotes the planted line, and most past credits there are for a
lesser bug on the same line (`docs/qwen4-prompting.md`). Qwen4 still fails
clause 1 as written, but that is not evidence that Qwen3.8 is better at finding
the data loss.

## Verdict

Clause 1 fails on `swallow`, so Qwen4 does not replace the default. Clauses 2,
3 and 4 pass. It meets the fast-tier condition: `clean` had no findings and no
big-diff run exited 0.

The baseline arm was not run. The Qwen3.8 Q6_K GGUF is no longer on the
machine, and the operator chose to rely on the August measurements. The verdict
does not depend on it, since clause 1 is an absolute threshold. What is missing
is a same-prompt comparison: the August llama-server rows predate prompt v8.
