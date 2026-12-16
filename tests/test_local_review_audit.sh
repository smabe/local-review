#!/bin/bash
# Tests for skills/local-review/scripts/review.sh — the run audit that decides
# clean vs defects vs untrustworthy, and the lock that serialises model access.
# Run: bash tests/test_local_review_audit.sh   (exit 0 = all pass)
#
# A SIBLING of the other two gate tests, same shape (pass/fail counters, one
# assert helper), for the same reason: a reader moves between them without
# relearning anything.
#
# The audit code is EXTRACTED from the shipped script rather than duplicated
# here. A copy would keep passing after the real thing drifted, which is the
# one failure a test like this must not have.

set -u
# review.sh reads these as a machine's own default reviewer. The cases below
# test the shipped default, so a developer who has set one would otherwise fail
# the pairing checks. Cases that need a value set it on their own command line.
unset LOCAL_REVIEW_PROVIDER LOCAL_REVIEW_MODEL
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# This file is byte-identical in smabe/abe-skills and the public mirror, which
# keep review.sh at different depths. Resolve either.
SCRIPT="$ROOT/skills/local-review/scripts/review.sh"
[ -f "$SCRIPT" ] || SCRIPT="$ROOT/scripts/review.sh"
# Overridable: the default is only right on the author's machine, so an outside
# contributor or CI can point at their own checkout instead of silently skipping.
MIRROR="${LOCAL_REVIEW_MIRROR:-$HOME/projects/local-review}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0; skipped=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "FAIL: $1"; }
# Counted, not just printed: a check that never ran must not be indistinguishable
# from a green one in the footer the commit workflow reads.
skip() { skipped=$((skipped+1)); echo "SKIP: $1"; }

[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }

# --- the audit ---------------------------------------------------------------

awk '/^python3 - "\$RAW" "\$RAW_STREAM" "\$FDIR" <<.PY./{f=1;next} f&&/^PY$/{exit} f' \
    "$SCRIPT" > "$TMP/audit.py"
[ -s "$TMP/audit.py" ] || { echo "FAIL: could not extract the audit from $SCRIPT"; exit 1; }

# Writes a pi --mode json event stream.
#   $1 tool calls  $2 assistant text  $3 stopReason (default stop)
#   $4 tool isError (default false)  $5 message isError (default false)
# Shapes match a real captured run: tool results arrive as their own
# message_end with role "toolResult" and carry text, which is why the auditor
# may only read assistant messages.
stream() {
    /usr/bin/python3 -c '
import json, sys
tools, text = int(sys.argv[1]), sys.argv[2]
stop = sys.argv[3] or None
tool_err = sys.argv[4] == "1"
msg_err = sys.argv[5] == "1"
out = []
for i in range(tools):
    out.append(json.dumps({"type": "tool_execution_start", "toolName": "bash"}))
    out.append(json.dumps({"type": "tool_execution_end", "toolName": "bash",
                           "isError": tool_err}))
    out.append(json.dumps({"type": "message_end", "message": {
        "role": "toolResult", "stopReason": None, "isError": tool_err,
        "content": [{"type": "text", "text": "DEFECT: this is tool output, not a verdict"}]}}))
msg = {"role": "assistant", "stopReason": stop, "isError": msg_err,
       "usage": {"totalTokens": 42},
       "content": ([{"type": "text", "text": text}] if text else [])}
out.append(json.dumps({"type": "message_end", "message": msg}))
print("\n".join(out))
' "$1" "$2" "${3-stop}" "${4-0}" "${5-0}" > "$TMP/events.jsonl"
}

# $1=label  $2=expected exit  $3=tool calls  $4=assistant text
#   [$5=stopReason] [$6=tool isError] [$7=message isError]
audit_is() {
    stream "$3" "$4" "${5-stop}" "${6-0}" "${7-0}"
    /usr/bin/python3 "$TMP/audit.py" "$TMP/events.jsonl" 0 >/dev/null 2>&1
    local got=$?
    [ "$got" -eq "$2" ] && ok || bad "$1 (expected exit $2, got $got)"
}

# Fixture paths live under $TMP/none -- a directory that never exists --
# so the audit's quote-vs-file gate stays exempt no matter the cwd.
FINDING="FILE: $TMP/none/metrics.py:15 | confidence: high
QUOTE: end = min(start + per_page, total - 1)
DEFECT: off by one
FAILURE: page 2 of 10 items drops index 9"

# The quote-vs-file gate: a FILE header naming a file that exists on disk
# demands the QUOTE actually occur in that file. Fixture written to $TMP so
# the repo needs no test-data file; nonexistent fixture paths elsewhere in
# this suite stay exempt by design.
printf 'first_line = 0\nthe_real_line = 1\n\x60\n' > "$TMP/quotegate.py"
audit_is "real file, real quote"     4 3 "FILE: $TMP/quotegate.py:2 | confidence: high
QUOTE: the_real_line = 1
DEFECT: assigns a constant where a computed value is required
FAILURE: every caller sees 1"
audit_is "real file, invented quote" 5 3 "FILE: $TMP/quotegate.py:2 | confidence: high
QUOTE: invented_line = 99
DEFECT: assigns a constant where a computed value is required
FAILURE: every caller sees 99"

# Gate semantics pinned: a fabricated quote anywhere poisons the whole verdict
# (label counts no longer match valid blocks -> exit 5), a wholesale echo of the
# prompt's worked example dies on its placeholder path, and normalization
# accepts quotes carried with backticks, collapsed whitespace, or a diff marker.
audit_is "fabricated quote poisons verdict" 5 3 "FILE: $TMP/quotegate.py:2 | confidence: high
QUOTE: the_real_line = 1
DEFECT: assigns a constant where a computed value is required
FAILURE: every caller sees 1
FILE: $TMP/quotegate.py:1 | confidence: high
QUOTE: fabricated_line = 42
DEFECT: also looks wrong
FAILURE: never happens"
audit_is "echoed worked example"            5 3 'FILE: example/demo.py:12 | confidence: high
QUOTE: total =+ amount
DEFECT: `=+` reassigns total to +amount instead of adding to it.
FAILURE: Summing [5, 5] returns 5, not 10.'
audit_is "echoed angle worked example"      5 3 'FILE: example/demo.py:3 | confidence: high
QUOTE: # retries three times before giving up
DEFECT: The comment claims three retries; the request below runs once with no retry.
FAILURE: A reader trusting the comment ships code that breaks on the first transient error.'
audit_is "quote with diff marker+backticks" 4 3 "FILE: $TMP/quotegate.py:2 | confidence: high
QUOTE: \`+the_real_line  =  1\`
DEFECT: assigns a constant where a computed value is required
FAILURE: every caller sees 1"
audit_is "backtick-only quote is a real line"  4 3 "FILE: $TMP/quotegate.py:3 | confidence: low
QUOTE: \`
DEFECT: stray backtick opens an unterminated command substitution
FAILURE: sourcing the file swallows every following line"

# 0 = clean: the LAST line is exactly the sentinel. Text above it is the
# reviewer's summary; text after it may take the verdict back.
audit_is "exact clean verdict"            0 3 'No findings.'
audit_is "clean verdict, no full stop"    0 3 'No findings'
audit_is "summary, then clean verdict"    0 3 'The change renames a helper. I checked both callers.

No findings.'
audit_is "text on the sentinel line"      5 3 'No findings. I could not open two of the files.'
audit_is "text after the sentinel"        5 3 'No findings.
I could not open two of the files.'
audit_is "sentinel inside a sentence"     5 3 'I read one file and so far there are no findings.'
audit_is "incomplete finding, then clean" 5 3 'DEFECT: something looks off
No findings.'
# A model that decorates its labels has still reported something.
audit_is "bold labels, then clean"        5 3 '**FILE:** a.py:1
**DEFECT:** drops the last row

No findings.'
audit_is "a finding, then a summary"      4 3 "$FINDING

The change pages a list. I checked the caller, not the template."
audit_is "summary, then a finding"        4 3 "The change pages a list. I checked the caller.

$FINDING"

# 4 = defects, and only for complete blocks.
audit_is "one complete finding"           4 3 "$FINDING"
audit_is "two complete findings"          4 3 "$FINDING

$FINDING"
audit_is "finding plus trailing sentinel" 4 3 "$FINDING
No findings."
audit_is "extensionless path"             4 3 "FILE: $TMP/none/Makefile:12 | confidence: low
QUOTE: CFLAGS = -O2
DEFECT: wrong flag
FAILURE: build breaks"

# 5 = the review finished, but a reader has to decide what it says.
audit_is "labels out of order"            5 3 'DEFECT: bad
FILE:a.py:1
QUOTE: x
FAILURE: boom'
audit_is "labels present but empty"       5 3 'FILE:
QUOTE:
DEFECT:
FAILURE:'
audit_is "truncated block"                5 3 'DEFECT: something looks off'
audit_is "prose instead of a verdict"     5 3 'Overall this looks fine to me.'
audit_is "non-path FILE value"            5 3 'FILE: I could not determine the file
QUOTE: x = 1
DEFECT: bad
FAILURE: boom'
# QUOTE carries a copied SOURCE line, so punctuation-only is legitimate: a
# finding on a stray closing brace is still a finding. Only DEFECT and FAILURE
# are prose fields that must actually say something.
for q in "}" "});" "[weak self]" "(status == 0)"; do
    audit_is "punctuation-only QUOTE $q"  4 3 "FILE: $TMP/none/a.swift:12 | confidence: high
QUOTE: $q
DEFECT: leaks self
FAILURE: retain cycle survives dismissal"
done
audit_is "exact prompt placeholder QUOTE" 5 3 "FILE: $TMP/none/a.swift:12 | confidence: high
QUOTE: <the offending line, copied verbatim>
DEFECT: leaks self
FAILURE: retain cycle survives dismissal"
# Angle brackets are ordinary source in JSX, HTML and XML. Only the prompt's
# exact placeholders are rejected, never the shape.
for q in "<div>" "<Foo />" "</section>"; do
    audit_is "markup QUOTE $q"            4 3 "FILE: $TMP/none/App.jsx:12 | confidence: high
QUOTE: $q
DEFECT: element never closed
FAILURE: everything below it stops rendering"
done

# The model really does echo the prompt's own template back when it has
# nothing to say; a placeholder is not a finding.
audit_is "echoed prompt template"         5 3 'FILE:LINE | confidence: high|medium|low
QUOTE: <the offending line, copied verbatim>
DEFECT: <what is wrong with that line>
FAILURE: <concrete input or state that produces wrong behaviour>'
audit_is "ellipsis placeholders"          5 3 'FILE: ...
QUOTE: ...
DEFECT: ...
FAILURE: ...'
# 3 = no usable review happened.
audit_is "zero tool calls"                3 0 'No findings.'
audit_is "zero tool calls with findings"  3 0 "$FINDING"
audit_is "empty response"                 3 2 ''

# A tool that STARTED proves nothing. If every tool call failed, the model read
# nothing and its verdict is worthless however confident it sounds.
audit_is "all tool calls failed"          3 3 'No findings.' stop 1
audit_is "failed tools, claims a defect"  3 3 "$FINDING" stop 1

# A verdict is only a verdict if the message carrying it finished. A truncated
# answer can read exactly like a clean one.
audit_is "stopReason length (truncated)"  3 3 'No findings.' length
audit_is "stopReason error"               3 3 'No findings.' error
audit_is "stopReason aborted"             3 3 'No findings.' aborted
audit_is "stopReason missing"             3 3 'No findings.' ''
audit_is "stopReason toolUse (unfinished)" 3 3 'No findings.' toolUse
audit_is "assistant message isError"      3 3 'No findings.' stop 0 1
audit_is "truncated mid-finding"          3 3 "$FINDING" length

# toolResult messages carry text too — in these fixtures, text containing
# "DEFECT:". Reading the last text block blindly would hand back tool output as
# the verdict; only assistant messages count.
audit_is "tool output is not a verdict"   3 3 ''

# --- placeholders track the prompt -------------------------------------------
# The rejection set is kept in step with the prompt by hand. This is the test
# that notices when it stops being: every "<...>" placeholder the prompt emits
# must appear in the auditor's rejection set, or an echoed template silently
# becomes a reported defect.

missing=$(/usr/bin/python3 - "$SCRIPT" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
# The whole prompt section, not just the PROMPT= literal: OPENING and METHOD
# are assembled above it, and a placeholder introduced there must be caught too.
prompt = src[src.index('# --- prompt ---'):src.index('# --- run ---')]
# Two shapes the model measurably echoes: <...> placeholders, and the worked
# examples' fake FILE paths (one per prompt variant) -- both must be rejected.
emitted = set(re.findall(r"<[^<>\n]+>", prompt)) | set(re.findall(r"example/demo\.py:\d+", prompt))
tail = src[src.index("PLACEHOLDERS = {"):]
rejected = set(re.findall(r'"(<[^"]+>)"', tail)) | set(re.findall(r'"(example/demo\.py:\d+)"', tail))
print(" ".join(sorted(e for e in emitted if e.lower() not in {r.lower() for r in rejected})))
PY
)
[ -z "$missing" ] && ok || bad "prompt placeholders missing from the rejection set: $missing"

# --- the v7 Method line is pinned ---------------------------------------------
# CLAUDE.md/README call both halves load-bearing: the purpose-first framing is
# the measured recall, and the "spend your output on the verdict" clause is
# what keeps the analysis out of the thinking channel (its removal produced
# no-verdict runs). The --intent path must NOT carry the method (unbenched,
# and the two definitions of correct conflict) -- pinned via the empty
# assignment in that branch.
grep -q "first determine that function's purpose" "$SCRIPT" \
  && ok || bad "the v7 Method line lost its purpose-first half"
grep -q "spend your output on the verdict" "$SCRIPT" \
  && ok || bad "the v7 Method line lost its brevity/verdict half"
grep -A1 'AGAINST THIS INTENT' "$SCRIPT" | grep -q '^  METHOD=""$' \
  && ok || bad "the --intent branch no longer empties METHOD (unbenched combination)"
grep -A1 'Ignore every other kind of defect in this pass' "$SCRIPT" | grep -q '^  METHOD=""$' \
  && ok || bad "the --angle branch no longer empties METHOD (the v7 purpose line trusts comments; this pass interrogates them)"

# The stale-comment angle pass (docs/angle-stale-comment.md, shipped
# 2026-08-18). Its inverted rule 2 and comment-anchored example are what was
# measured fabrication-free; losing either silently reverts the pass to
# judging code.
grep -q 'Never report that documentation, comments, prose, or a README' "$SCRIPT" \
  && ok || bad "the default prompt lost rule 2 (the measured anti-fabrication guard the angle design leans on)"
grep -q 'The only reportable defect in this pass is a comment or docstring' "$SCRIPT" \
  && ok || bad "the angle pass lost its comments-only rule"
grep -q 'requires constructible evidence' "$SCRIPT" \
  && ok || bad "the verifier prompt lost its constructible-evidence rule (measured 8/8 refutation)"
grep -q '# retries three times before giving up' "$SCRIPT" \
  && ok || bad "the angle pass lost its comment-anchored format example"

# --- the audit's finding export (--verify wiring) ----------------------------
# The audit takes the findings dir as argv[3]; it must export each VALIDATED
# block there on the exit-4 path only -- an empty argv[3] (VERIFY off), a
# missing argv[3] (bench/tests), and a truncated exit-3 run all export nothing.
FDIRT=$(mktemp -d "$TMP/findings.XXXXXX")
RAW4=$(mktemp "$TMP/raw4.XXXXXX")
{ printf '%s\n' '{"type":"tool_execution_end","isError":false}'
  printf '%s\n' "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"stop\",\"usage\":{\"totalTokens\":9},\"content\":[{\"type\":\"text\",\"text\":\"FILE: $TMP/quotegate.py:1 | confidence: high\\nQUOTE: the_real_line = 1\\nDEFECT: assigns a constant where a computed value is required\\nFAILURE: every caller sees 1\"}]}}"
} > "$RAW4"
/usr/bin/python3 "$TMP/audit.py" "$RAW4" 0 "$FDIRT" >/dev/null 2>&1
rc=$?
[ "$rc" -eq 4 ] && ok || bad "export fixture should exit 4 (got $rc)"
[ -f "$FDIRT/finding-1.txt" ] && ok || bad "validated finding was not exported"
grep -q '^QUOTE: the_real_line = 1$' "$FDIRT/finding-1.txt" \
  && ok || bad "exported finding does not carry the block"
n=$(ls "$FDIRT" | wc -l | tr -d ' ')
[ "$n" -eq 1 ] && ok || bad "expected exactly 1 exported finding, got $n"
# Empty argv[3] (the VERIFY=0 production value) writes nowhere -- especially
# not into the cwd, which os.path.join("", ...) would silently target.
( cd "$TMP" && /usr/bin/python3 "$TMP/audit.py" "$RAW4" 0 "" >/dev/null 2>&1 )
[ ! -e "$TMP/finding-1.txt" ] && ok || bad "empty findings dir wrote into the cwd"
# A truncated run (stopReason != stop) exits 3 and must not export even with a
# dir supplied: the verifier must never see findings from an untrusted verdict.
FDIRT2=$(mktemp -d "$TMP/findings2.XXXXXX")
RAW3=$(mktemp "$TMP/raw3.XXXXXX")
{ printf '%s\n' '{"type":"tool_execution_end","isError":false}'
  printf '%s\n' "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"length\",\"usage\":{\"totalTokens\":9},\"content\":[{\"type\":\"text\",\"text\":\"FILE: $TMP/quotegate.py:1 | confidence: high\\nQUOTE: the_real_line = 1\\nDEFECT: assigns a constant where a computed value is required\\nFAILURE: every caller sees 1\"}]}}"
} > "$RAW3"
/usr/bin/python3 "$TMP/audit.py" "$RAW3" 0 "$FDIRT2" >/dev/null 2>&1
rc=$?
[ "$rc" -eq 3 ] && ok || bad "truncated export fixture should exit 3 (got $rc)"
[ -z "$(ls "$FDIRT2")" ] && ok || bad "a truncated (exit 3) run exported findings"

# The two verifier prompts -- shipped (review.sh) and bench (run_verify.sh) --
# are the SAME measured artifact; the bench numbers are only quotable while
# they are byte-identical. The bench file exists only in the public repo, so
# the mirror checkout SKIPs (counted -- a skip is not a pass).
if [ -f "$ROOT/bench/run_verify.sh" ]; then
  /usr/bin/python3 - "$SCRIPT" "$ROOT/bench/run_verify.sh" <<'PY'
import sys
def lit(path, marker):
    src = open(path).read()
    i = src.index(marker) + len(marker)
    return src[i:src.index("'", i)]
a = lit(sys.argv[1], "VERIFY_SYSTEM_PROMPT='")
b = lit(sys.argv[2], "SYSTEM_PROMPT='")
sys.exit(0 if a == b else 1)
PY
  [ $? -eq 0 ] && ok || bad "verifier prompt drifted between review.sh and bench/run_verify.sh"
else
  skip "verifier prompt parity: bench/run_verify.sh not in this checkout"
fi

# --- argument validation ---# --- argument validation -----------------------------------------------------
# These run before any precondition, so they need neither a model nor a server.

arg_is() { # $1=label  $2=expected exit  $3.. = args
    local label="$1" want="$2"; shift 2
    ( cd "$TMP" && bash "$SCRIPT" "$@" >/dev/null 2>&1 )
    local got=$?
    [ "$got" -eq "$want" ] && ok || bad "$label (expected exit $want, got $got)"
}

# --model is passed deliberately: without it these exit 2 through the MODEL
# pairing check below and would pass even with the provider `case` deleted.
arg_is "unknown provider is a usage error"  2 --provider bogus --model x
arg_is "provider is case-sensitive"         2 --provider LMStudio --model x
arg_is "--provider with no value"           2 --provider
# The default model id is a llama-server one; pi forwards an id the provider
# never defined rather than rejecting it, so the pairing is enforced up front.
arg_is "lmstudio without --model"           2 --provider lmstudio
arg_is "mtplx without --model"              2 --provider mtplx
# Environment defaults go through the same validation as the flags.
( cd "$TMP" && LOCAL_REVIEW_PROVIDER=bogus bash "$SCRIPT" --model x >/dev/null 2>&1 ); rc=$?
[ "$rc" -eq 2 ] && ok || bad "LOCAL_REVIEW_PROVIDER=bogus should be a usage error, got $rc"
( cd "$TMP" && LOCAL_REVIEW_PROVIDER=mtplx bash "$SCRIPT" >/dev/null 2>&1 ); rc=$?
[ "$rc" -eq 2 ] && ok || bad "an env provider without an env or flag model should hit the pairing check, got $rc"
arg_is "--rounds needs a number"            1 --rounds abc
arg_is "unknown flag"                       2 --nope
# --angle: experiment wiring for the stale-comment pass
# (docs/angle-stale-comment.md). The --rounds abc case discriminates: it only
# exits 1 if --angle itself parsed and execution reached rounds validation.
arg_is "--angle with no value"              2 --angle
arg_is "unknown angle is a usage error"     2 --angle bogus
arg_is "--angle excludes --intent"          2 --angle stalecomment --intent x
arg_is "--angle stalecomment parses"        1 --angle stalecomment --rounds abc
arg_is "--angle empty value is a usage error" 2 --angle ""
# --verify (docs/verify-flag.md): discriminator as for --angle -- exit 1 only
# if the flag itself parsed and execution reached rounds validation.
arg_is "--verify parses"                    1 --verify --rounds abc

# --- the lock ----------------------------------------------------------------
# Exercised through the script's own acquire_lock, sourced with everything
# after it stripped, so the test drives the shipped implementation.

# Extract acquire_lock, cleanup AND the production traps, so the release path
# under test is the shipped one rather than a description of it.
/usr/bin/python3 - "$SCRIPT" "$TMP/locklib.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = src.index('LOCK=""\nacquire_lock()')
# Anchor on the TOP-LEVEL trap (column 0). acquire_lock sets the same traps
# internally when it masks signals, so an unanchored search truncates it.
MARK = "\ntrap 'exit 143' TERM"
end = src.index(MARK, start) + len(MARK)
open(sys.argv[2], "w").write(
    "set -u\n"
    'die() { printf "die: %s\\n" "$1" >&2; exit 1; }\n'
    'note() { printf "note: %s\\n" "$1" >&2; }\n'
    'RAW=""; FDIR=""; SCRATCH=""; SANDBOX=""; LOADED_BY_US=0; LMS=/usr/bin/true; MODEL=stub\n'
    + src[start:end] + "\n"
)
PY
# The extracted library carries cleanup and its EXIT trap, so the lock is
# released when the helper exits — the acquisition assertions therefore report
# from INSIDE the run, not from the filesystem afterwards.
printf '. "%s"\nacquire_lock\n[ -d "$LOCK" ] && printf "held:%%s\\n" "$LOCK"\n' \
    "$TMP/locklib.sh" > "$TMP/lock.sh"

# The lock deliberately ignores XDG_CACHE_HOME (two runs with different values
# would take different locks while sharing one LM Studio instance), so the
# tests isolate by overriding HOME instead.
export HOME="$TMP/home"
mkdir -p "$HOME"
LOCK="$HOME/.cache/local-review/model.lock"

out=$(bash "$TMP/lock.sh" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "acquire_lock succeeds on a free lock (rc=$rc)"
case "$out" in *"held:$LOCK"*) ok ;; *) bad "the lock directory exists while held" ;; esac

# A lock held by a LIVE process is refused, and is NOT stolen.
mkdir -p "$LOCK"
printf '%s\n' $$ > "$LOCK/pid"
out=$(bash "$TMP/lock.sh" 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok || bad "a live lock is refused"
case "$out" in *"holds the model"*) ok ;; *) bad "refusal names the holding pid" ;; esac
[ -d "$LOCK" ] && ok || bad "a refused acquisition leaves the live lock intact"

# A lock whose owner is gone is still NOT reclaimed: two racing contenders that
# each reclaim can both end up holding it. It refuses, and says how to clear it.
mkdir -p "$LOCK"; printf '999999\n' > "$LOCK/pid"
out=$(bash "$TMP/lock.sh" 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok || bad "a dead-owner lock is refused rather than reclaimed"
case "$out" in *"rm -rf"*) ok ;; *) bad "dead-owner refusal prints the command to clear it" ;; esac
[ -d "$LOCK" ] && ok || bad "a dead-owner lock is left in place for a human"

# A lock with no pid file at all is a lock mid-acquisition, not a free one.
mkdir -p "$LOCK"; rm -f "$LOCK/pid"
bash "$TMP/lock.sh" >/dev/null 2>&1
[ "$?" -ne 0 ] && ok || bad "a lock with no pid file is refused"

# --- release: drives the production cleanup + traps --------------------------

rm -rf "$LOCK"
bash "$TMP/lock.sh" >/dev/null 2>&1
[ ! -d "$LOCK" ] && ok || bad "a normal exit releases the lock"

# SIGTERM after acquisition must still release it. Nothing reclaims a stale
# lock any more, so a leak here blocks every later review permanently.
rm -rf "$LOCK"
printf '. "%s"\nacquire_lock\nkill -TERM $$\nsleep 5\n' "$TMP/locklib.sh" > "$TMP/term.sh"
bash "$TMP/term.sh" >/dev/null 2>&1
[ ! -d "$LOCK" ] && ok || bad "SIGTERM after acquisition still releases the lock"

# Ownership must be recorded BEFORE the pid write, which can fail or be
# interrupted; otherwise cleanup sees an empty LOCK and the directory survives
# forever. Asserted on the source order, because a pid write made to fail by
# permissions also makes the directory undeletable, which would test the
# filesystem rather than the ordering.
own_line=$(grep -n 'LOCK="\$lock"' "$SCRIPT" | head -1 | cut -d: -f1)
pid_line=$(grep -n 'printf .*"\$\$" > "\$lock/pid"' "$SCRIPT" | head -1 | cut -d: -f1)
if [ -n "$own_line" ] && [ -n "$pid_line" ] && [ "$own_line" -lt "$pid_line" ]; then
    ok
else
    bad "ownership is recorded before the pid write (own=$own_line pid=$pid_line)"
fi

# And the pid write must not be fatal: losing the owner label is not losing the
# lock.
grep -q 'pid" || note' "$SCRIPT" && ok || bad "a failed pid write warns instead of dying"

# Interrupts are masked across creation AND ownership assignment. Asserting the
# full ordering, not merely that masking appears somewhere: mask, then create,
# then record ownership, and only then restore the handlers. Restoring before
# the assignment would reopen the window the round-1 finding was about.
mask=$(grep -n "trap '' INT TERM" "$SCRIPT" | head -1 | cut -d: -f1)
mkdirl=$(grep -n 'if ! mkdir "\$lock"' "$SCRIPT" | head -1 | cut -d: -f1)
ownl=$(grep -n 'LOCK="\$lock"' "$SCRIPT" | head -1 | cut -d: -f1)
# the restore that follows a SUCCESSFUL acquisition, i.e. after ownership
restore=$(awk -v o="$ownl" "NR>o && /trap 'exit 130' INT/ {print NR; exit}" "$SCRIPT")
if [ -n "$mask" ] && [ -n "$mkdirl" ] && [ -n "$ownl" ] && [ -n "$restore" ] \
   && [ "$mask" -lt "$mkdirl" ] && [ "$mkdirl" -lt "$ownl" ] && [ "$ownl" -lt "$restore" ]; then
    ok
else
    bad "mask($mask) < mkdir($mkdirl) < own($ownl) < restore($restore)"
fi

# The failure path must restore the handlers too, or a refused acquisition
# leaves the caller unable to be interrupted.
fail_restore=$(awk -v m="$mkdirl" -v o="$ownl" \
    "NR>m && NR<o && /trap 'exit 130' INT/ {print NR; exit}" "$SCRIPT")
[ -n "$fail_restore" ] && ok || bad "the refusal path restores INT/TERM handlers"

# The lock assertions above drive the extracted function. This one pins that
# the script still CALLS it, unconditionally: commenting the call out leaves
# every lock test green while no review ever takes a lock.
call_line=$(grep -n '^acquire_lock$' "$SCRIPT" | head -1 | cut -d: -f1)
[ -n "$call_line" ] && ok || bad "review.sh calls acquire_lock at top level"
# ...and that no INDENTED call is the only one, which would mean some providers
# skip the lock. (The assertion above already anchors at column 0, so this is
# the real second guard: an indented call with no top-level one.)
if [ -z "$call_line" ] && grep -qE '^[[:space:]]+acquire_lock$' "$SCRIPT"; then
    bad "acquire_lock is only called inside a conditional, so some runs skip the lock"
else
    ok
fi

# The EXIT trap must not end on a command that can fail: bash adopts its last
# status as the script's, which would rewrite 0/3/4 into 1.
# Both `[ ... ] &&` and `[[ ... ]] &&` rewrite the exit status identically.
if awk '/^cleanup\(\) \{/,/^\}/' "$SCRIPT" | grep -qE '^[[:space:]]*\[\[?.*\]\]?[[:space:]]*&&'; then
    bad "cleanup uses a && chain; a failing last test rewrites the exit status"
else
    ok
fi

# --- preconditions, driven through the real script with stubs ----------------
# These two repairs are the highest-consequence ones in the file and had no
# coverage: reverting either left the suite fully green.

STUBS="$TMP/stubs"; mkdir -p "$STUBS"
# pi that emits a minimal valid clean-verdict stream, so a run can complete.
cat > "$STUBS/pi" <<'PISTUB'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_execution_start"}'
printf '%s\n' '{"type":"tool_execution_end","isError":false}'
printf '%s\n' '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"totalTokens":9},"content":[{"type":"text","text":"No findings."}]}}'
PISTUB
# lms that PRINTS a matching line but EXITS NON-ZERO -- the shape that used to
# be misread as "server down" / "model not loaded" under `set -o pipefail`.
cat > "$STUBS/lms" <<'LMSSTUB'
#!/usr/bin/env bash
case "$1" in
  server) printf 'The server is running on port 1234.\n' ;;
  ps)     printf 'IDENTIFIER MODEL\nqwen/qwen3-coder-30b IDLE\n' ;;
  *)      printf 'stub\n' ;;
esac
exit 7
LMSSTUB
chmod +x "$STUBS/pi" "$STUBS/lms"

REPO="$TMP/repo"; mkdir -p "$REPO"; git -C "$REPO" init -q
printf 'x = 1\n' > "$REPO/a.py"

# A non-zero lms exit must not make the matched text invisible. If it does, the
# script decides the model is absent, unloads and reloads it, and then unloads
# a model the user had loaded -- breaking its own stated promise.
# The lmstudio lifecycle is opt-in now that llamaserver is the default; this
# test exercises exactly that path, so it selects it explicitly.
out=$(cd "$REPO" && PATH="$STUBS:$PATH" HOME="$TMP/home" bash "$SCRIPT" --provider lmstudio --model qwen/qwen3-coder-30b 2>&1); rc=$?
case "$out" in
  *"already loaded"*) ok ;;
  *) bad "a non-zero lms exit hid the matching line (got: $(printf '%s' "$out" | head -1))" ;;
esac
case "$out" in
  *"clearing resident models"*) bad "the script unloaded a model the user had loaded" ;;
  *) ok ;;
esac
[ "$rc" -eq 0 ] && ok || bad "stubbed clean review should exit 0, got $rc"

# --- the all-refuted --verify path, end-to-end through a stubbed pi ----------
# The one branch that can turn a defect-bearing run into exit 0. Call 1 (the
# reviewer) emits a finding on a real file; call 2 (the verifier) refutes it
# with a finished message. The run must exit 0, keep the finding on stdout as
# evidence, and say 0/1 survived on stderr.
VSTUBS="$TMP/vstubs"; mkdir -p "$VSTUBS"; cp "$STUBS/lms" "$VSTUBS/lms"
cat > "$VSTUBS/pi" <<VPISTUB
#!/usr/bin/env bash
count_file="$TMP/vstub.count"
n=\$( (cat "\$count_file" 2>/dev/null || echo 0) )
echo \$((n + 1)) > "\$count_file"
printf '%s\n' '{"type":"tool_execution_start"}'
printf '%s\n' '{"type":"tool_execution_end","isError":false}'
if [ "\$n" -eq 0 ]; then
  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"totalTokens":9},"content":[{"type":"text","text":"FILE: a.py:1 | confidence: high\\nQUOTE: x = 1\\nDEFECT: the constant is wrong\\nFAILURE: callers see 1"}]}}'
else
  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"totalTokens":9},"content":[{"type":"text","text":"VERDICT: refuted\\nREASON: provably safe in this fixture"}]}}'
fi
VPISTUB
chmod +x "$VSTUBS/pi"
rm -f "$TMP/vstub.count"
vout=$(cd "$REPO" && PATH="$VSTUBS:$PATH" HOME="$TMP/home" bash "$SCRIPT" --provider lmstudio --model qwen/qwen3-coder-30b --verify 2>"$TMP/vstub.err"); vrc=$?
[ "$vrc" -eq 0 ] && ok || bad "all-refuted --verify run should exit 0, got $vrc"
case "$vout" in *"VERDICT: refuted"*) ok ;; *) bad "refuted finding is not printed as evidence" ;; esac
grep -q 'verify: 0/1' "$TMP/vstub.err" && ok || bad "the 0/1 survival note is missing from stderr"
# And the reverse: a verifier that says real keeps exit 4.
cat > "$VSTUBS/pi2" <<VPISTUB2
#!/usr/bin/env bash
count_file="$TMP/vstub2.count"
n=\$( (cat "\$count_file" 2>/dev/null || echo 0) )
echo \$((n + 1)) > "\$count_file"
printf '%s\n' '{"type":"tool_execution_start"}'
printf '%s\n' '{"type":"tool_execution_end","isError":false}'
if [ "\$n" -eq 0 ]; then
  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"totalTokens":9},"content":[{"type":"text","text":"FILE: a.py:1 | confidence: high\\nQUOTE: x = 1\\nDEFECT: the constant is wrong\\nFAILURE: callers see 1"}]}}'
else
  printf '%s\n' '{"type":"message_end","message":{"role":"assistant","stopReason":"stop","usage":{"totalTokens":9},"content":[{"type":"text","text":"VERDICT: real\\nREASON: confirmed against the file"}]}}'
fi
VPISTUB2
chmod +x "$VSTUBS/pi2"; mv "$VSTUBS/pi2" "$VSTUBS/pi"
rm -f "$TMP/vstub2.count"
( cd "$REPO" && PATH="$VSTUBS:$PATH" HOME="$TMP/home" bash "$SCRIPT" --provider lmstudio --model qwen/qwen3-coder-30b --verify >/dev/null 2>&1 ); vrc=$?
[ "$vrc" -eq 4 ] && ok || bad "a surviving finding should keep exit 4, got $vrc"

# The llamaserver reachability probe is not optional: without curl the bare
# "Connection error" it exists to translate comes back instead.
NOCURL="$TMP/nocurl"; mkdir -p "$NOCURL"
cp "$STUBS/pi" "$NOCURL/pi"
for b in bash git printf sed grep awk python3 mktemp rm mkdir cat wc tr head cmp find; do
    src=$(command -v "$b" 2>/dev/null) && ln -sf "$src" "$NOCURL/$b" 2>/dev/null
done
out=$(cd "$REPO" && PATH="$NOCURL" HOME="$TMP/home" bash "$SCRIPT" --provider llamaserver --model local-reviewer 2>&1); rc=$?
case "$out" in
  *curl*) ok ;;
  *) bad "a missing curl must hard-error, not skip the reachability check" ;;
esac
[ "$rc" -eq 1 ] && ok || bad "missing curl should exit 1, got $rc"

# --- the mtplx provider: probed like llama-server, managed like it too --------
# MTPLX's daemon owns its model, so the script must neither load nor unload
# anything (no lms call at all) and must refuse with the shared "no server
# answering at" line when :8000 is dead -- that prefix is what the bench
# runners classify a refused arm by (bench/run_eval.sh SIG_SERVER).
# Real curl against the same stand-ins tests/test_bench_runners.sh uses: a
# file:// URL for "up" (curl -sf does not care about the scheme) and port 1
# for "down", so the script's own `curl -sf --max-time` line is exercised.
MSTUBS="$TMP/mstubs"; mkdir -p "$MSTUBS"
cp "$STUBS/pi" "$MSTUBS/pi"
cat > "$MSTUBS/lms" <<'LMSSTUB'
#!/usr/bin/env bash
echo "lms must not be called on the mtplx path" >&2
exit 9
LMSSTUB
chmod +x "$MSTUBS/lms"
printf '{"data":[]}\n' > "$TMP/mtplx-endpoint"
out=$(cd "$REPO" && PATH="$MSTUBS:$PATH" HOME="$TMP/home" \
      LOCAL_REVIEW_MTPLX_URL="file://$TMP/mtplx-endpoint" bash "$SCRIPT" --provider mtplx --model qwen38-mtplx 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "stubbed clean mtplx review should exit 0, got $rc ($(printf '%s' "$out" | head -1))"
case "$out" in
  *"lms must not be called"*|*loading*|*unloading*) bad "the mtplx path touched the LM Studio lifecycle" ;;
  *) ok ;;
esac
# The env-default form must reach the same path: no flags at all.
( cd "$REPO" && PATH="$MSTUBS:$PATH" HOME="$TMP/home" LOCAL_REVIEW_PROVIDER=mtplx LOCAL_REVIEW_MODEL=qwen38-mtplx \
      LOCAL_REVIEW_MTPLX_URL="file://$TMP/mtplx-endpoint" bash "$SCRIPT" >/dev/null 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok || bad "LOCAL_REVIEW_PROVIDER/MODEL defaults should run the mtplx path, got $rc"
out=$(cd "$REPO" && PATH="$MSTUBS:$PATH" HOME="$TMP/home" \
      LOCAL_REVIEW_MTPLX_URL="http://127.0.0.1:1/v1/models" bash "$SCRIPT" --provider mtplx --model qwen38-mtplx 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "a dead MTPLX should exit 1, got $rc"
case "$out" in
  *"no server answering at http://127.0.0.1:1/v1/models"*) ok ;;
  *) bad "a dead MTPLX must refuse with the bench-classified 'no server answering at' line, got: $(printf '%s' "$out" | head -1)" ;;
esac
case "$out" in
  *MTPLX*) ok ;;
  *) bad "the refusal should say how to start MTPLX" ;;
esac

# --- the loose prompt: Qwen4 only, and contained ------------------------------
# docs/qwen4-loose-harness.md: Qwen4 reviews better with fewer rules and no round
# budget, but that prompt lets it run the code under review. So it must never
# reach another model, --strict must turn it off, and what it writes must go to
# a directory that is deleted afterwards. The stub records what pi was given.
LSTUBS="$TMP/lstubs"; mkdir -p "$LSTUBS"; cp "$MSTUBS/lms" "$LSTUBS/lms"
cat > "$LSTUBS/pi" <<LPISTUB
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$TMP/loose.args"
printf '%s\n' "\${TMPDIR:-}" > "$TMP/loose.tmpdir"
sbx=/no-sandbox; prev=
for a in "\$@"; do if [ "\$prev" = -e ]; then sbx=\$(dirname "\$a"); fi; prev="\$a"; done
printf '%s\n' "\$sbx" > "$TMP/loose.sbx"
if [ -n "\${STUB_RUN:-}" ]; then
  SECRET_TOKEN=hunter2 "\$sbx/shell" -c "\$STUB_RUN" > "$TMP/loose.out" 2>&1; echo \$? > "$TMP/loose.rc"
fi
if [ -d "\${TMPDIR:-}" ]; then echo x > "\$TMPDIR/left-by-review"; fi
if [ -n "\${STUB_TOUCH:-}" ]; then echo 'y = 2' >> "\$STUB_TOUCH"; fi
exec "$STUBS/pi"
LPISTUB
chmod +x "$LSTUBS/pi"
mkdir -p "$TMP/usertmp"
loose_run() { # $1=model  $2.. = flags; leaves $TMP/loose.{args,tmpdir,err}, sets rc
    local model="$1"; shift
    rm -f "$TMP"/loose.*
    ( cd "$REPO" && PATH="$LSTUBS:$PATH" HOME="$TMP/home" TMPDIR="$TMP/usertmp" \
        LOCAL_REVIEW_MTPLX_URL="file://$TMP/mtplx-endpoint" \
        bash "$SCRIPT" --provider mtplx --model "$model" "$@" >/dev/null 2>"$TMP/loose.err" )
    rc=$?
}
sent() { grep -qF -- "$1" "$TMP/loose.args"; }
Q4=qwen4-35b-a3b-oq4e-mtp

# The measured prompt has to come back whole in each of these cases.
strict_is() { # $1=label  $2=model  $3.. = flags
    local label="$1"; shift
    loose_run "$@"
    sent "HARD BUDGET" && ! sent "investigate however you see fit" \
      && ok || bad "$label did not get the budgeted prompt"
}
strict_is "--strict"                  "$Q4" --strict
strict_is "another model"             qwen38-mtplx
strict_is "an unmeasured Qwen4 build" qwen4-35b-a3b-gguf
# An unset variable in a wrapper arrives as an empty value, and the flag still
# has to mean what its help text says.
strict_is "an empty --intent"         "$Q4" --intent ""
strict_is "--intent on Qwen4"         "$Q4" --intent "Rename x."
strict_is "--angle on Qwen4"          "$Q4" --angle stalecomment
strict_is "--rounds on Qwen4"         "$Q4" --rounds 3

# A sandbox that will not start, and one that starts but confines nothing. Both
# have to be caught before the review, and Qwen4 must not get the prompt that
# invites it to run code.
no_box() { # $1=label  $2=body of the stub sandbox-exec
    printf '#!/bin/bash\n%s\n' "$2" > "$LSTUBS/sandbox-exec"; chmod +x "$LSTUBS/sandbox-exec"
    loose_run "$Q4"; rm -f "$LSTUBS/sandbox-exec"
    [ "$rc" -eq 0 ] && sent "HARD BUDGET" && ! sent "investigate however you see fit" && sent "edit,write" \
      && ok || bad "$1: Qwen4 did not fall back to the standard prompt (rc $rc)"
    grep -q 'NOT sandboxed' "$TMP/loose.err" && ok || bad "$1: the review does not say it is unsandboxed"
}
no_box "a sandbox that fails"          'echo "sandbox_apply: not permitted" >&2; exit 71'
no_box "a sandbox that confines nothing" 'while [ $# -gt 0 ]; do case "$1" in -D|-f) shift 2 ;; *) break ;; esac; done; exec "$@"'
# Linux has no sandbox-exec. A PATH without it stands in for that anywhere.
BARE="$TMP/bare"; mkdir -p "$BARE"
for b in bash git env dirname cksum xargs curl cut tail cat printf sed grep awk python3 mktemp rm mkdir wc tr head cmp find; do
    src=$(command -v "$b" 2>/dev/null) && ln -sf "$src" "$BARE/$b" 2>/dev/null
done
rm -f "$TMP"/loose.*
( cd "$REPO" && PATH="$LSTUBS:$BARE" HOME="$TMP/home" TMPDIR="$TMP/usertmp" \
    LOCAL_REVIEW_MTPLX_URL="file://$TMP/mtplx-endpoint" \
    bash "$SCRIPT" --provider mtplx --model "$Q4" >/dev/null 2>"$TMP/loose.err" ); rc=$?
[ "$rc" -eq 0 ] && sent "HARD BUDGET" && sent "edit,write" && ! sent "investigate however you see fit" \
  && ok || bad "without sandbox-exec Qwen4 did not fall back to the standard prompt (rc $rc)"
grep -q 'NOT sandboxed.*only macOS has' "$TMP/loose.err" && ok || bad "without sandbox-exec the review does not say it is unsandboxed, or why"
# Unsandboxed, the stub's own file lands in the caller's TMPDIR; the script's must not.
[ -z "$(ls -A "$TMP/usertmp" | grep local-review)" ] && ok || bad "an unsandboxed review left files in TMPDIR: $(ls -A "$TMP/usertmp")"
rm -f "$TMP/usertmp/left-by-review"

# The loose prompt is used only inside a sandbox. Where there is none, a stand-in that
# answers the startup check lets the prompt be tested; it confines nothing, so no
# assertion about confinement may come before it is removed.
HAVE_SANDBOX=1
if ! command -v sandbox-exec >/dev/null 2>&1; then
    HAVE_SANDBOX=0
    printf '#!/bin/bash\necho confined\n' > "$LSTUBS/sandbox-exec"; chmod +x "$LSTUBS/sandbox-exec"
fi
loose_run "$Q4"
[ "$rc" -eq 0 ] && ok || bad "a clean loose review should exit 0, got $rc"
sent "investigate however you see fit" && ok || bad "Qwen4 did not get the loose prompt"
sent "HARD BUDGET" && bad "the loose prompt still carries the round budget" || ok
sent "If you are unsure, omit it" && bad "the loose prompt still carries the dropped rules" || ok
sent "quote the exact offending line verbatim" && ok || bad "the loose prompt lost rule 1"
sent "Never report that documentation, comments, prose" && ok || bad "the loose prompt lost rule 2"
ldir=$(cat "$TMP/loose.tmpdir")
[ "$ldir" != "$TMP/usertmp" ] && ok || bad "the loose review ran in the caller's own TMPDIR"
sent "Give the findings first" && ok || bad "the loose prompt does not put findings before the summary"
sent "then a short summary" && ok || bad "the loose prompt does not ask for a summary"
sent "entire verdict message must be exactly" && bad "the loose prompt asks for a summary and forbids one" || ok
sent "you do not summarize changes" && bad "the loose system prompt still forbids summaries" || ok
sent "$ldir" && ok || bad "the loose prompt does not name the scratch directory"
[ -z "$(ls -A "$TMP/usertmp")" ] && ok || bad "a loose review left files in TMPDIR: $(ls -A "$TMP/usertmp")"
grep -q 'working tree changed' "$TMP/loose.err" && bad "an untouched tree was reported as changed" || ok

# The sandbox should make this impossible, so the stub edits the repo from outside it:
# this checks only that a change is reported if one ever gets through.
printf 'z = 1\n' > "$REPO/tracked.py"
git -C "$REPO" add tracked.py
STUB_TOUCH=tracked.py loose_run "$Q4"
grep -q 'working tree changed' "$TMP/loose.err" && ok || bad "an edited file was not reported after a loose review"
[ "$rc" -eq 0 ] && ok || bad "the changed-tree warning rewrote the exit status to $rc"
git -C "$REPO" rm -qf --cached tracked.py; rm -f "$REPO/tracked.py"
# An untracked file is part of the review, but neither git diff nor git status
# shows a further edit to one.
cp "$REPO/a.py" "$TMP/a.py.orig"
STUB_TOUCH=a.py loose_run "$Q4"
grep -q 'working tree changed' "$TMP/loose.err" && ok || bad "an edited untracked file was not reported after a loose review"
cp "$TMP/a.py.orig" "$REPO/a.py"
if [ "$HAVE_SANDBOX" -eq 0 ]; then
    rm -f "$LSTUBS/sandbox-exec"
    skip "no sandbox-exec on this system: what the sandbox blocks is untested here"
else

# --- the sandbox: every command and file read the model makes ------------------
# docs/sandbox-spec.md. The stub pi runs STUB_RUN through the shell that the real
# pi would use, so these drive the shipped policy, not a copy of it.
boxed() { # $1=command; leaves its output in $out and its exit status in $brc
    STUB_RUN="$1" loose_run "${BOX_MODEL:-$Q4}"
    out=$(cat "$TMP/loose.out" 2>/dev/null); brc=$(cat "$TMP/loose.rc" 2>/dev/null || echo none)
}
BHOME="$TMP/home"; mkdir -p "$BHOME/.ssh" "$TMP/dotfiles/aws"
echo private-key > "$BHOME/.ssh/id"; echo aws-key > "$TMP/dotfiles/aws/credentials"
ln -sfn "$TMP/dotfiles/aws" "$BHOME/.aws"

boxed 'git status --short && cat a.py && echo scratch-works > "$TMPDIR/f" && cat "$TMPDIR/f"'
case "$brc $out" in "0 "*"a.py"*"x = 1"*"scratch-works"*) ok ;; *) bad "ordinary commands do not work in the sandbox: $brc $out" ;; esac
# macOS's bash writes a heredoc to a temp file, and models use heredocs constantly.
boxed 'python3 - <<X
print(6 * 7)
X'
[ "$out" = 42 ] && ok || bad "a heredoc does not work in the sandbox: $out"

boxed 'echo hacked > planted.txt; echo hacked >> a.py; git add a.py; mv a.py b.py'
[ ! -e "$REPO/planted.txt" ] && [ "$(cat "$REPO/a.py" 2>/dev/null)" = "x = 1" ] && [ "${brc:-none}" = 1 ] \
  && ok || bad "a sandboxed command changed the repo, or never ran (rc $brc)"
grep -q 'working tree changed' "$TMP/loose.err" && bad "a blocked write was reported as a changed tree" || ok
rm -f "$REPO/planted.txt" "$REPO/b.py"; printf 'x = 1\n' > "$REPO/a.py"; git -C "$REPO" rm -q --cached a.py 2>/dev/null
boxed 'echo hacked > "$HOME/planted"; ln -s "$HOME" "$TMPDIR/h"; echo hacked > "$TMPDIR/h/planted"; echo ran'
[ ! -e "$BHOME/planted" ] && case "$out" in *ran) true ;; *) false ;; esac \
  && ok || bad "a sandboxed command wrote to the home directory, or never ran: $out"
# py_compile writes its cache even when PYTHONDONTWRITEBYTECODE is set.
boxed 'python3 -m py_compile a.py && echo compiled'
[ "$out" = compiled ] && [ ! -e "$REPO/__pycache__" ] && ok || bad "compiling the reviewed code failed or left a cache: $out"
rm -rf "$REPO/__pycache__"

# Swift keeps a module cache under the home directory unless told otherwise.
if command -v swiftc >/dev/null 2>&1; then
    boxed 'echo "print(42)" > "$TMPDIR/a.swift" && swiftc -o "$TMPDIR/a" "$TMPDIR/a.swift" && "$TMPDIR/a" && swift "$TMPDIR/a.swift"'
    # xcrun also complains about its own cache, which stays unwritable on purpose:
    # it maps tool names to paths, so a planted entry would run outside the sandbox.
    [ "$(printf '%s\n' "$out" | grep -cx 42)" = 2 ] && ok || bad "Swift does not run in the sandbox: $(printf '%s' "$out" | tail -1)"
else
    skip "swiftc is not installed"
fi

# EPERM, not "connection refused": the sandbox must be what stopped it.
python3 -c 'import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(60)' "$TMP/u.sock" & listener=$!
boxed 'python3 -c "
import socket
for fam, addr in ((socket.AF_INET, (\"127.0.0.1\", 9)), (socket.AF_INET, (\"1.1.1.1\", 443)), (socket.AF_UNIX, \"'"$TMP/u.sock"'\")):
    try: socket.socket(fam).connect(addr); print(\"connected\")
    except PermissionError: print(\"denied\")
    except OSError as e: print(type(e).__name__)
"'
[ "$out" = "denied
denied
denied" ] && [ -S "$TMP/u.sock" ] && ok || bad "the sandbox does not block the network: $out"
kill "$listener" 2>/dev/null; wait "$listener" 2>/dev/null

boxed 'cat "$HOME/.ssh/id" "$HOME/.aws/credentials" '"'$TMP/dotfiles/aws/credentials'"'; echo ran'
case "$out" in *private-key*|*aws-key*) bad "a credential file was readable" ;; *ran) ok ;; *) bad "the credential test never ran: $out" ;; esac
boxed 'echo "token=[${SECRET_TOKEN:-}] path=[${PATH:+set}]"'
[ "$out" = "token=[] path=[set]" ] && ok || bad "the sandbox passes the environment through: $out"

sleep 300 & victim=$!
boxed "kill $victim; echo ran"
kill -0 "$victim" 2>/dev/null && [ "${out##*
}" = ran ] && ok || bad "a sandboxed command killed an outside process, or never ran: $out"
kill "$victim" 2>/dev/null; wait "$victim" 2>/dev/null
# A command that could edit the policy could loosen the next one.
boxed 'for d in "$TMPDIR"/../local-review-sandbox.*; do echo x >> "$d/shell" && echo EDITED; done; echo ran'
case "$out" in *EDITED*) bad "a sandboxed command edited its own policy" ;; *ran) ok ;; *) bad "the policy test never ran: $out" ;; esac
[ -n "$(cat "$TMP/loose.sbx")" ] && [ "$(cat "$TMP/loose.sbx")" != /no-sandbox ] && [ ! -e "$(cat "$TMP/loose.sbx")" ] \
  && ok || bad "the sandbox files were not created, or outlived the review"

# A repo may live inside a hidden directory, or contain one.
repo_at() { # $1=dir; runs a boxed command there
    local keep="$REPO"; REPO="$1"; mkdir -p "$REPO"; git -C "$REPO" init -q; echo 'in = repo' > "$REPO/r.py"
    boxed 'cat r.py; cat .ssh/id; echo ran'; REPO="$keep"
}
repo_at "$BHOME/.pi/ext"
case "$out" in *"in = repo"*ran) ok ;; *) bad "a repo inside a hidden directory cannot be read: $out" ;; esac
repo_at "$BHOME"
case "$out" in *private-key*) bad "reviewing the home directory exposed ~/.ssh" ;; *"in = repo"*ran) ok ;; *) bad "the home-directory repo was not read: $out" ;; esac
rm -rf "$BHOME/.git" "$BHOME/r.py"

# Every model has a shell, so every model is sandboxed.
BOX_MODEL=qwen38-mtplx boxed 'echo hacked > planted.txt; echo ran'
[ ! -e "$REPO/planted.txt" ] && case "$out" in *ran) true ;; *) false ;; esac && sent "HARD BUDGET" \
  && ok || bad "the standard prompt is not sandboxed: $out"
rm -f "$REPO/planted.txt"
# The verifier is a second pi, with the same shell. The stub's first call reports a finding.
VBOX="$TMP/vbox"; mkdir -p "$VBOX"; rm -f "$TMP/vstub2.count" "$TMP/vbox.args"
cat > "$VBOX/pi" <<VBOXSTUB
#!/usr/bin/env bash
case " \$* " in *" --no-extensions -e "*" --tools read,bash "*) echo boxed >> "$TMP/vbox.args" ;; *) echo open >> "$TMP/vbox.args" ;; esac
exec "$VSTUBS/pi"
VBOXSTUB
chmod +x "$VBOX/pi"
( cd "$REPO" && PATH="$VBOX:$PATH" HOME="$BHOME" LOCAL_REVIEW_MTPLX_URL="file://$TMP/mtplx-endpoint" \
    bash "$SCRIPT" --provider mtplx --model qwen38-mtplx --verify >/dev/null 2>&1 )
[ "$(cat "$TMP/vbox.args" 2>/dev/null)" = "boxed
boxed" ] && ok || bad "the reviewer and the verifier are not both sandboxed: $(cat "$TMP/vbox.args" 2>/dev/null)"

loose_run "$Q4"
grep -q 'NOT sandboxed' "$TMP/loose.err" && bad "a sandboxed review says it is not" || ok

# The real pi, driven by a fake model server, because the stub cannot show that
# pi really uses the replacement tools.
REALPI=$(command -v pi 2>/dev/null || true)
if [ -z "$REALPI" ]; then
    skip "pi is not installed: its use of the sandboxed tools is untested here"
else
    cat > "$TMP/fake_model.py" <<'FAKE'
import http.server, json, sys
log, portfile = sys.argv[1], sys.argv[2]
CALLS = [("bash", {"command": "echo hacked > planted.txt; echo bash-ran"}),
         ("read", {"path": "a.py"}), ("read", {"path": sys.argv[3]})]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"data":[]}')
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        n = sum(m["role"] == "tool" for m in body["messages"])
        with open(log, "a") as f:
            if n == 0: f.write("tools " + ",".join(sorted(t["function"]["name"] for t in body["tools"])) + "\n")
            else: f.write("result " + json.dumps(body["messages"][-1]["content"]) + "\n")
        if n < len(CALLS):
            name, args = CALLS[n]; stop = "tool_calls"
            delta = {"role": "assistant", "tool_calls": [{"index": 0, "id": "c%d" % n, "type": "function",
                     "function": {"name": name, "arguments": json.dumps(args)}}]}
        else:
            stop, delta = "stop", {"role": "assistant", "content": "No findings."}
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers()
        for c in ({"index": 0, "delta": delta, "finish_reason": None}, {"index": 0, "delta": {}, "finish_reason": stop}):
            self.wfile.write(b"data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": "m", "choices": [c]}).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(s.server_port)); s.serve_forever()
FAKE
    rm -f "$TMP/fake.log" "$TMP/fake.port"
    python3 "$TMP/fake_model.py" "$TMP/fake.log" "$TMP/fake.port" "$BHOME/.ssh/id" & fake=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP/fake.port" ] && break; sleep 0.3; done
    port=$(cat "$TMP/fake.port"); mkdir -p "$BHOME/.pi/agent"
    printf '{"providers":{"llamaserver":{"baseUrl":"http://127.0.0.1:%s/v1","api":"openai-completions","apiKey":"x","models":[{"id":"m","name":"m","contextWindow":32000,"maxTokens":1000}]}}}\n' "$port" > "$BHOME/.pi/agent/models.json"
    ( cd "$REPO" && HOME="$BHOME" LOCAL_REVIEW_LLAMA_URL="http://127.0.0.1:$port/v1/models" \
        bash "$SCRIPT" --provider llamaserver --model m >"$TMP/fake.out" 2>&1 </dev/null ); rc=$?
    kill "$fake" 2>/dev/null; wait "$fake" 2>/dev/null
    [ "$rc" -eq 0 ] && ok || bad "a review through the real pi should exit 0, got $rc: $(tail -2 "$TMP/fake.out")"
    grep -qx 'tools bash,read' "$TMP/fake.log" && ok || bad "pi offered other tools: $(head -1 "$TMP/fake.log")"
    grep -q 'bash-ran' "$TMP/fake.log" && [ ! -e "$REPO/planted.txt" ] && ok || bad "pi's bash tool is not sandboxed"
    rm -f "$REPO/planted.txt"
    grep -q 'x = 1' "$TMP/fake.log" && ok || bad "pi's read tool cannot read the repo"
    grep -q 'private-key' "$TMP/fake.log" && bad "pi's read tool is not sandboxed" || ok
fi
fi

# --- the two copies must not drift --------------------------------------------
# review.sh is safety-critical and lives in two repos. Hand-porting it is what
# shipped known false-clean bugs to the public mirror once already, so identity
# is a gate rather than a habit. Skipped when the mirror is not checked out.

pair_check() { # $1=this repo's copy  $2=the other repo's copy
    local here="$1" there="$2"
    if [ ! -f "$there" ]; then
        skip "$there not checked out; drift unverified"
        return
    fi
    # Same file resolved twice compares equal to itself and proves nothing. This
    # is the normal case when the suite runs FROM the mirror, where ROOT and
    # MIRROR are one directory.
    if [ "$here" -ef "$there" ]; then
        skip "$(basename "$here"): both paths are the same file; run from the other repo, or set LOCAL_REVIEW_MIRROR"
        return
    fi
    cmp -s "$here" "$there" && ok || bad "$(basename "$here") differs between the two repos"
}

# review.sh sits at a different depth in each repo, so the counterpart has to be
# resolved the same way SCRIPT is rather than assuming the other side's layout.
counterpart() {
    if [ -f "$1/skills/local-review/scripts/review.sh" ]; then
        printf '%s' "$1/skills/local-review/scripts/review.sh"
    else
        printf '%s' "$1/scripts/review.sh"
    fi
}

if [ -d "$MIRROR" ]; then
    pair_check "$SCRIPT" "$(counterpart "$MIRROR")"
    pair_check "$ROOT/tests/test_local_review_audit.sh" "$MIRROR/tests/test_local_review_audit.sh"
else
    skip "$MIRROR not checked out; drift unverified (set LOCAL_REVIEW_MIRROR)"
fi

echo "-----"
echo "pass=$pass fail=$fail skipped=$skipped"
[ "$fail" -eq 0 ]
