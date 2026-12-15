# lms_lifecycle.sh — keep one LM Studio model resident for a whole batch.
# Sourced by run_eval.sh and run_bigdiff.sh; not runnable on its own. Expects
# PROVIDER, MODEL and REVIEW_RUN from the runner.
#
# review.sh unloads a model it loaded itself and leaves one that was already
# resident alone. Left to manage the model per run, it reloads the weights for
# every run of a batch (8-12 s each for a 33 GiB model, measured 2026-12-15)
# and that load lands in the row's `secs`. Loading here, outside the timed
# region, removes both.
#
# The unload on exit belongs to review.sh's one-shot use, where giving the
# memory back is the point, so the batch case is handled here and not there.

LMS="$(command -v lms 2>/dev/null || true)"
if [ -z "$LMS" ]; then LMS="$HOME/.lmstudio/bin/lms"; fi
BATCH_MODEL_OURS=""    # set only while a model THIS batch loaded is resident
BATCH_MODEL_RESET=""   # set when that model must be reloaded before its next run
BATCH_MODEL_LOCK=""

# The same lock directory review.sh takes for each run (acquire_lock there). It
# is held here only around a load or an unload, never across a run, or every
# review in the batch would be refused. Without it, the `unload --all` below
# could evict the model from under a review running in another terminal.
take_model_lock() {
  _mdir="$HOME/.cache/local-review"
  mkdir -p "$_mdir" 2>/dev/null || return 1
  # No signal may land between creating the lock and recording that we own it.
  trap '' INT TERM
  if mkdir "$_mdir/model.lock" 2>/dev/null; then
    BATCH_MODEL_LOCK="$_mdir/model.lock"
    printf '%s\n' "$$" > "$BATCH_MODEL_LOCK/pid" 2>/dev/null
  fi
  trap 'exit 130' INT; trap 'exit 143' TERM
  [ -n "$BATCH_MODEL_LOCK" ]
}
drop_model_lock() {
  if [ -n "$BATCH_MODEL_LOCK" ]; then rm -rf "$BATCH_MODEL_LOCK"; BATCH_MODEL_LOCK=""; fi
}

# Whole-identifier match on the first column: one model's id can be a prefix of
# another's (qwen4-35b-a3b, qwen4-35b-a3b-oq4e-mtp).
batch_model_resident() {
  _ps="$("$LMS" ps 2>/dev/null || true)"
  printf '%s\n' "$_ps" | awk -v m="$MODEL" '$1 == m { f = 1 } END { exit !f }'
}

# ensure_batch_model — call before each dispatched run, outside its timing. A
# no-op while the model is resident; loads it on the first run, again if it was
# evicted since, and again after a timeout (reset_batch_model).
#
# Returns 1 when the model could not be freshly loaded. The runner must then
# stop the batch: going on would write one SUSPECT row per run for a model that
# was never reached, and resume treats those keys as measured for good.
ensure_batch_model() {
  if [ "$PROVIDER" != "lmstudio" ] || [ ! -x "$LMS" ]; then return 0; fi
  # Read from the script under test so a batch cannot load at one context while
  # review.sh documents another. A script without the line manages its own model.
  _ctx=$(sed -n 's/^CONTEXT_LENGTH=\([0-9][0-9]*\).*/\1/p' "$REVIEW_RUN" | head -1)
  if [ -z "$_ctx" ]; then return 0; fi
  if [ -z "$BATCH_MODEL_RESET" ] && batch_model_resident; then return 0; fi
  if ! take_model_lock; then return 0; fi   # review.sh refuses, and names the holder
  echo "bench: loading $MODEL at $_ctx context for the whole batch" >&2
  # Evict first: LM Studio's memory guardrail sizes a new model on top of any
  # resident one and refuses the load.
  "$LMS" unload --all >/dev/null 2>&1 || true
  if batch_model_resident; then
    echo "bench: could not unload $MODEL to reset it after a timeout -- unload it by hand" >&2
    drop_model_lock
    return 1
  fi
  # Claimed before the load, so an interrupt during it still unloads on exit.
  BATCH_MODEL_OURS=1
  # stdout only: lms's own error is the one thing that explains a refusal.
  if ! "$LMS" load "$MODEL" --yes --context-length "$_ctx" --parallel 1 >/dev/null; then
    echo "bench: could not load $MODEL" >&2
    BATCH_MODEL_OURS=""
    drop_model_lock
    return 1
  fi
  BATCH_MODEL_RESET=""
  drop_model_lock
}

# reset_batch_model — call after a timed-out run. A generation killed mid-flight
# can leave LM Studio's MLX engine wedged, so the next ensure_batch_model must
# reload. Only for a model this batch loaded: one the operator had resident may
# be in use elsewhere, at settings this batch does not know.
reset_batch_model() { BATCH_MODEL_RESET="$BATCH_MODEL_OURS"; }

# release_batch_model — unload, only if this batch loaded it. Called from the
# runners' EXIT trap.
release_batch_model() {
  if [ -n "$BATCH_MODEL_OURS" ]; then
    if [ -n "$BATCH_MODEL_LOCK" ] || take_model_lock; then
      "$LMS" unload "$MODEL" >/dev/null 2>&1 \
        || echo "bench: unload of $MODEL failed -- 'lms ps' to check" >&2
      BATCH_MODEL_OURS=""
    else
      echo "bench: another review holds the model -- leaving $MODEL loaded" >&2
    fi
  fi
  drop_model_lock
}
