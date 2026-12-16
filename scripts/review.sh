#!/usr/bin/env bash
# local-review — run an advisory code review of the working tree on a local
# model via the pi harness. Advisory only: it does not replace a real review.
#
#   ./review.sh
#   ./review.sh --intent "Cache the parsed manifest so repeated loads skip disk."
#   ./review.sh --rounds 5 --json
#   ./review.sh --provider lmstudio --model qwen/qwen3-coder-30b   # fast tier
#   ./review.sh --provider mtplx --model qwen38-mtplx                # MTPLX (MLX + MTP)
#   LOCAL_REVIEW_PROVIDER=mtplx LOCAL_REVIEW_MODEL=qwen38-mtplx ./review.sh   # your own default
#
# This file is BYTE-IDENTICAL in smabe/abe-skills and the public smabe/local-review
# (tests/test_local_review_audit.sh enforces it). Fix bugs here once; never
# hand-adapt one copy.
#
# The default reviewer is Qwen3.8-27B on llama-server, thinking ON (the
# `nothink` model id is historical: --reasoning-budget 0 is inert on the
# measured build, and genuinely off it loses the verdict -- docs/thinking-off.md).
# Start it first with scripts/llama_server.sh, which owns the model for the
# life of the process. MTPLX (--provider mtplx) is the same shape: its daemon
# owns the model, so the script only checks that it answers on :8000. With
# --provider lmstudio the script manages the model lifecycle instead: loads it
# if it isn't resident, and unloads it afterwards -- but only if this run is
# what loaded it. A model you loaded yourself is left exactly as it was found.
#
set -euo pipefail

# The shipped default is the measured llama-server arm. A machine that serves
# something else sets its own default once, in the environment; --provider /
# --model still win, and the pairing rule below treats an env model as explicit.
PROVIDER="${LOCAL_REVIEW_PROVIDER:-llamaserver}"
MODEL="${LOCAL_REVIEW_MODEL:-qwen38-gguf-nothink}"
MODEL_EXPLICIT=0
[ -n "${LOCAL_REVIEW_MODEL:-}" ] && MODEL_EXPLICIT=1
CONTEXT_LENGTH=49152
ROUNDS=3
STRICT=0
LOOSE=0
SCRATCH=""
SANDBOX=""
INTENT=""
ANGLE=""
VERIFY=0
FDIR=""
RAW_STREAM=0
RAW=""
DIFF_TRUNCATION_BYTES=50000
LOADED_BY_US=0
# Must match the llamaserver / mtplx baseUrl in ~/.pi/agent/models.json.
# Overridable because that config owns the real value and these are only
# reachability probes.
LLAMA_URL="${LOCAL_REVIEW_LLAMA_URL:-http://localhost:8080/v1/models}"
MTPLX_URL="${LOCAL_REVIEW_MTPLX_URL:-http://127.0.0.1:8000/v1/models}"

# `lms` is on PATH for some installs and only under ~/.lmstudio for others.
LMS="$(command -v lms 2>/dev/null || true)"
[ -n "$LMS" ] || LMS="$HOME/.lmstudio/bin/lms"

die() { printf 'local-review: %s\n' "$1" >&2; exit 1; }
note() { printf 'local-review: %s\n' "$1" >&2; }

usage() {
  cat >&2 <<'USAGE'
usage: review.sh [--intent SENTENCE] [--angle NAME] [--rounds N] [--json]
                 [--strict] [--provider NAME] [--model ID]

  --intent SENTENCE  Judge changes against this stated intent. One sentence,
                     about the change only. The reviewer treats anything
                     implementing it as correct by definition, so a wrong
                     sentence hides real bugs -- see SKILL.md before using.
  --rounds N         Round budget (default 3). A round is one turn, which
                     may issue several tool calls. Raise to 4-5 when the
                     review needs a codebase search pass. The cap is a
                     stability guard, not a speed knob.
  --strict           Use the standard budgeted prompt on Qwen4 too. By default
                     Qwen4 gets a looser prompt that finds more, takes longer
                     and may run the code under review. --intent, --angle and
                     --rounds imply it.
  --angle NAME       Run a single-class angle pass instead of the general
                     review. The only angle is 'stalecomment' (comments and
                     docstrings the changed code contradicts) -- an opt-in
                     experiment, see docs/angle-stale-comment.md. Mutually
                     exclusive with --intent.
  --verify           After the audit, adversarially re-check each validated
                     finding with a second model pass and drop refuted ones
                     from the verdict (they stay printed as evidence).
                     Measured 14/14 retention, 8/8 refutation -- see
                     docs/verify-flag.md. Opt-in; costs one generation per
                     finding.
  --json             Print pi's raw JSON event stream instead of the review.
                     Every run is audited either way; this shows the evidence.
  --provider NAME    pi provider: llamaserver (default), mtplx, or lmstudio.
                     LOCAL_REVIEW_PROVIDER in the environment changes the default.
  --model ID         Model id as named in ~/.pi/agent/models.json. llama-server
                     models must already be served (scripts/llama_server.sh)
                     and MTPLX models by its app or `mtplx quickstart`;
                     lmstudio models are loaded and unloaded for you.
                     LOCAL_REVIEW_MODEL in the environment changes the default.

Exit status: 0 clean, 1 error, 2 usage, 3 no usable review happened (the
model read nothing, said nothing, or was cut off), 4 defects were reported,
5 the review finished but is neither a clean verdict nor well-formed findings,
so read it. Only 0 means clean, and it covers only what the reviewer says it
checked: read the summary above "No findings." if there is one. With --verify, exit 0 can also mean
"every finding was refuted"; the refuted blocks stay printed as evidence.
USAGE
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --intent)   [ $# -ge 2 ] || usage; INTENT="$2"; STRICT=1; shift 2 ;;
    --angle)    [ $# -ge 2 ] || usage; [ -n "$2" ] || usage; ANGLE="$2"; STRICT=1; shift 2 ;;
    --verify)   VERIFY=1; shift ;;
    --rounds)   [ $# -ge 2 ] || usage; ROUNDS="$2"; STRICT=1; shift 2 ;;
    --strict)   STRICT=1; shift ;;
    --json)     RAW_STREAM=1; shift ;;
    --provider) [ $# -ge 2 ] || usage; PROVIDER="$2"; shift 2 ;;
    --model)    [ $# -ge 2 ] || usage; MODEL="$2"; MODEL_EXPLICIT=1; shift 2 ;;
    -h|--help)  usage ;;
    *)          printf 'local-review: unknown argument: %s\n\n' "$1" >&2; usage ;;
  esac
done

case "$PROVIDER" in
  lmstudio|llamaserver|mtplx) ;;
  *) printf 'local-review: unknown provider: %s\n\n' "$PROVIDER" >&2; usage ;;
esac

# The default model belongs to llamaserver. pi does not reject an id the
# provider never defined -- it forwards it and the per-model sampling settings
# silently do not apply -- so the pairing is enforced here. Keyed on whether
# --model was PASSED, not on its value: an lmstudio model may legitimately be
# named the same as our default.
if [ "$PROVIDER" != "llamaserver" ] && [ "$MODEL_EXPLICIT" -eq 0 ]; then
  printf 'local-review: --provider %s needs an explicit --model (the default is a llama-server id)\n\n' "$PROVIDER" >&2
  usage
fi

case "$ANGLE" in
  ''|stalecomment) ;;
  *) printf 'local-review: unknown angle: %s\n\n' "$ANGLE" >&2; usage ;;
esac
# An intent frame declares changes correct by definition, which would excuse
# the code side of every comment/code contradiction -- the combination is
# self-defeating and unbenched.
if [ -n "$ANGLE" ] && [ -n "$INTENT" ]; then
  printf 'local-review: --angle and --intent are mutually exclusive\n\n' >&2
  usage
fi

case "$ROUNDS" in
  ''|*[!0-9]*) die "--rounds needs a whole number, got '$ROUNDS'" ;;
esac
[ "$ROUNDS" -ge 1 ] || die "--rounds must be at least 1"

# Qwen4 gets its own prompt. Fewer rules and no round budget took it from 6 to 18
# of 30 documented data-loss defects (docs/qwen4-loose-harness.md). Matched
# exactly: another build of the same model is unmeasured, so bench it before
# adding its id. The parser sets STRICT for --intent and --angle, which were
# never measured with this prompt, and for --rounds, since it has no budget.
if [ "$STRICT" -eq 0 ] && [ "$MODEL" = "qwen4-35b-a3b-oq4e-mtp" ]; then
  LOOSE=1
fi

# --- preconditions -----------------------------------------------------------

command -v pi >/dev/null 2>&1 \
  || die "pi is not on PATH -- install it first: npm install -g @earendil-works/pi-coding-agent"
command -v python3 >/dev/null 2>&1 || die "python3 is not on PATH (needed to audit the run)"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || die "not inside a git repository -- cd to the repo first"
# Anchor at the toplevel: git prints root-relative paths, the model reads files
# by those paths, and the audit's quote gate resolves them with os.path.isfile.
# From a subdirectory all three silently diverge.
cd "$(git rev-parse --show-toplevel)" || die "cannot cd to the repo toplevel"

if [ "$PROVIDER" = "lmstudio" ]; then
  [ -x "$LMS" ] || die "lms CLI not found (looked on PATH and at \$HOME/.lmstudio/bin/lms)"

  # Match on output text, not exit status: the failure-path exit codes are
  # unverified, the strings on the success path are not. Capture BEFORE
  # matching -- piping into grep under `set -o pipefail` reintroduces the
  # dependency on lms's exit status that this check exists to avoid.
  lms_status="$("$LMS" server status 2>&1 || true)"
  if ! printf '%s' "$lms_status" | grep -qi 'running on port'; then
    die "LM Studio server is down on :1234 -- run: $LMS server start
     (after a reboot the model can be loadable while the server is not up;
      pi reports this only as a bare 'Connection error')"
  fi
else
  # llama-server and MTPLX have no CLI worth interrogating here; ask the
  # endpoint itself. NOT optional: skipping it when curl is missing
  # reintroduces the bare "Connection error" this check exists to translate.
  # Both die with the same "no server answering at" prefix: the bench runners
  # classify a refused run by that line (bench/run_eval.sh SIG_SERVER).
  if [ "$PROVIDER" = "mtplx" ]; then
    PROBE_URL="$MTPLX_URL"
    START_HINT="start MTPLX first: press play in the MTPLX app, or: mtplx quickstart --port 8000"
  else
    PROBE_URL="$LLAMA_URL"
    START_HINT="start llama-server first:
     scripts/llama_server.sh   (defaults to the measured Qwen3.8 reviewer)"
  fi
  command -v curl >/dev/null 2>&1 \
    || die "curl is needed to check the $PROVIDER endpoint -- install it, or use --provider lmstudio"
  curl -sf --max-time 5 "$PROBE_URL" >/dev/null 2>&1 \
    || die "no server answering at $PROBE_URL -- $START_HINT"
fi

# --- is there anything to review? --------------------------------------------
# Before loading anything: a clean tree should not cost a model load.

if git rev-parse --verify HEAD >/dev/null 2>&1; then
  DIFF_CMD="git diff HEAD"
  DIFF_BYTES=$(git diff HEAD | wc -c | tr -d ' ')
else
  DIFF_CMD="git diff --cached"   # the prompt must not name a HEAD that is unborn
  # No commits yet: there is no HEAD to diff against, but staged files are
  # already tracked, so `git ls-files --others` will not see them either.
  DIFF_BYTES=$(git diff --cached | wc -c | tr -d ' ')
fi
UNTRACKED_COUNT=$(git ls-files --others --exclude-standard | grep -c . || true)

if [ "$DIFF_BYTES" -eq 0 ] && [ "$UNTRACKED_COUNT" -eq 0 ]; then
  echo "Nothing to review: no uncommitted changes and no untracked files."
  exit 0
fi

# --- model lifecycle ---------------------------------------------------------
# Unload runs from an EXIT trap so it still happens on a failed review or a
# Ctrl-C. It is a no-op unless this run is what loaded the model.

LOCK=""
acquire_lock() {
  local dir lock owner
  # Deliberately NOT XDG_CACHE_HOME: every run targets the same lms binary and
  # the same server on :1234, so the lock has to be the same file regardless of
  # what the environment says the cache directory is.
  dir="$HOME/.cache/local-review"
  mkdir -p "$dir" 2>/dev/null || die "cannot create $dir"
  lock="$dir/model.lock"
  # `mkdir` is the entire protocol: it succeeds for exactly one process and
  # fails for every other. Nothing reclaims a lock it did not create -- a
  # stale-lock check would have to read the owner AFTER creating the directory,
  # and two contenders reading that gap can both decide to steal it. The EXIT
  # trap covers normal exits, Ctrl-C and SIGTERM, so a leftover lock means a
  # SIGKILL or a power cut, and clearing that is a deliberate human act.
  # Nothing may interrupt between creating the lock and recording that we own
  # it: the EXIT trap can only remove a lock it can see.
  trap '' INT TERM
  if ! mkdir "$lock" 2>/dev/null; then
    trap 'exit 130' INT; trap 'exit 143' TERM
    owner=$(cat "$lock/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
      die "another local review (pid $owner) holds the model -- wait for it to finish"
    fi
    die "a local review lock is present but its owner is gone.
     If no review is running: rm -rf \"$lock\""
  fi
  # Ownership is recorded the instant the directory exists, BEFORE the PID
  # write, which can fail or be interrupted. Nothing reclaims a stale lock any
  # more, so one that cleanup cannot see is one a human has to delete.
  LOCK="$lock"
  trap 'exit 130' INT; trap 'exit 143' TERM
  printf '%s\n' "$$" > "$lock/pid" || note "could not record the lock owner pid"
}

# Every branch is an `if`, never a `&&` chain: bash adopts the trap's LAST
# command status as the script's exit status, so a trailing failed test would
# rewrite 0/3/4 into 1 and silently void the whole exit contract.
cleanup() {
  if [ -n "$RAW" ]; then rm -f "$RAW"; fi
  if [ "$LOADED_BY_US" -eq 1 ]; then
    note "unloading $MODEL"
    "$LMS" unload "$MODEL" >/dev/null 2>&1 || note "unload failed -- '$LMS ps' to check"
  fi
  if [ -n "$FDIR" ]; then rm -rf "$FDIR"; fi
  if [ -n "$SCRATCH" ]; then rm -rf "$SCRATCH"; fi
  if [ -n "$SANDBOX" ]; then rm -rf "$SANDBOX"; fi
  if [ -n "$LOCK" ]; then rm -rf "$LOCK"; fi  # last: the unload is what it guards
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Unconditional: one machine serves one model at a time whichever provider is
# in use (llama_server.sh runs llama-server with --parallel 1, a single slot;
# MTPLX runs serial too),
# and the lock has to be held for the whole run, not just the LM Studio
# load/unload. Keeping it out of the branch also keeps LOCK non-empty, which is
# what stops the EXIT trap rewriting the exit status on the llamaserver path.
acquire_lock

# --- sandbox -----------------------------------------------------------------
# The model has a shell. These files make pi run every command, and every file
# read, through sandbox-exec: it can write only to SCRATCH and to bash's heredoc
# files, has no network, and cannot read the credential paths listed below (docs/sandbox-spec.md). pi itself
# stays outside, because it has to reach the model server.
#
# Contains accidents and casual malice, not a determined attacker: the profile
# allows by default, and other macOS services stay reachable.
#
# SANDBOX is separate from SCRATCH because the model can write to SCRATCH, and a
# model that could edit the policy could loosen its next command.

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/local-review-scratch.XXXXXX") || die "could not create a scratch dir"
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/local-review-sandbox.XXXXXX") || die "could not create a sandbox dir"

write_sandbox() { # $1 = absolute path of sandbox-exec
  python3 - "$1" "$SANDBOX" "$SCRATCH" "$PWD" "$(git rev-parse --git-common-dir)" <<'SANDBOX_PY'
import json, os, shlex, sys

tool, box, scratch, repo, gitdir = [sys.argv[1]] + [os.path.realpath(a) for a in sys.argv[2:]]
home = os.path.realpath(os.path.expanduser("~"))
q = lambda text: json.dumps(text, ensure_ascii=False)
tree = lambda path: "(subpath %s)" % q(path)

# A blocklist, so a credential stored anywhere else stays readable.
hidden = """.ssh .aws .gnupg .azure .kube .docker .netrc .npmrc .pypirc .git-credentials
.pi .codex .claude.json .claude/.credentials.json .config/gh .config/gcloud .config/op
.config/git/credentials .cargo/credentials .cargo/credentials.toml .gem/credentials
.terraform.d .password-store .bash_history .zsh_history Library/Keychains
Library/Cookies Library/Safari""".split()
hidden += ["Library/Application Support/" + d for d in ("Google/Chrome", "Firefox", "BraveSoftware", "Arc", "Microsoft Edge")]
# Seatbelt matches resolved paths, so a ~/.ssh that is a symlink needs its target.
hidden = sorted({os.path.realpath(os.path.join(home, h)) for h in hidden})

rules = ["(version 1)", "(allow default)",
    "(deny network*)", "(deny file-write*)",
    "(allow file-write* %s)" % tree(scratch),
    '(allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (subpath "/dev/fd"))',
    # macOS's bash writes heredocs here whatever TMPDIR says. Without both rules
    # every `python3 - <<EOF` fails.
    '(allow file-write* (literal "/private/var/tmp") (regex #"^/private/var/tmp/sh-thd[^/]*$"))',
    "(deny file-read* %s)" % " ".join(map(tree, hidden)),
    # The repo may sit inside a hidden directory ...
    "(allow file-read* %s %s)" % (tree(repo), tree(gitdir))]
# ... or contain one, when it is the home directory itself.
inside = [h for h in hidden if h.startswith((repo + "/", gitdir + "/"))]
if inside:
    rules.append("(deny file-read* %s)" % " ".join(map(tree, inside)))
rules += ["(deny signal)", "(allow signal (target same-sandbox))",
    # Each of these gets another process, outside the sandbox, to do the work.
    "(deny appleevent-send)", "(deny lsopen)", "(deny job-creation)", "(deny user-preference-write)",
    '(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.nsurlsessiond")'
    ' (global-name "com.apple.pasteboard.1"))']
with open(box + "/policy.sb", "w") as f:
    f.write("\n".join(rules) + "\n")

# env -i: API keys are usually exported. PYTHONDONTWRITEBYTECODE covers imports;
# py_compile ignores it, so the prefix sends what that writes to scratch. npm
# fails on a ~/.npmrc it cannot read, so it is pointed at an empty one. Swift will
# not compile unless it can write its module cache.
shell = box + "/shell"
fixed = {"TMPDIR": scratch, "TMPPREFIX": scratch + "/zsh", "PYTHONDONTWRITEBYTECODE": "1",
    "PYTHONPYCACHEPREFIX": scratch + "/pycache", "NPM_CONFIG_USERCONFIG": "/dev/null",
    "CLANG_MODULE_CACHE_PATH": scratch + "/modules"}
kept = [k for k in "PATH HOME USER LOGNAME SHELL LANG LC_ALL LC_CTYPE TERM".split() if k in os.environ]
with open(shell, "w") as f:
    f.write("#!/bin/bash\nexec /usr/bin/env -i %s %s %s -f %s /bin/bash \"$@\"\n" % (
        " ".join('%s="$%s"' % (k, k) for k in kept),
        " ".join("%s=%s" % (k, shlex.quote(v)) for k, v in fixed.items()),
        shlex.quote(tool), shlex.quote(box + "/policy.sb")))
os.chmod(shell, 0o700)

with open(box + "/tools.ts", "w") as f:
    f.write("const shell = %s;\n" % q(shell) + """
import { execFile } from "node:child_process";
import { createBashToolDefinition, createReadToolDefinition } from "@earendil-works/pi-coding-agent";
const run = (script, path) => new Promise((done, fail) =>
  execFile(shell, ["-c", script, "sh", path], { encoding: "buffer", maxBuffer: 1 << 28 },
    (error, out, err) => error ? fail(new Error(err.toString().trim() || "cannot read " + path)) : done(out)));
export default function (pi) {
  pi.registerTool(createBashToolDefinition(process.cwd(), { shellPath: shell }));
  pi.registerTool(createReadToolDefinition(process.cwd(), { operations: {
    readFile: (path) => run('cat -- "$1"', path),
    access: async (path) => { await run('test -r "$1"', path); },
  } }));
}
""")
SANDBOX_PY
}

# Ordinary work has to succeed and each escape has to be refused, because a
# sandbox that starts but confines nothing looks exactly like a working one. The
# write is aimed at SANDBOX, so a failed check never touches the user's repo.
check_sandbox() {
  "$SANDBOX/shell" -c 'git status --porcelain >/dev/null 2>&1 && python3 - "$1" <<CHECK
import os, socket, sys
open(os.environ["TMPDIR"] + "/check", "w").close()
for attempt in (lambda: open(sys.argv[1] + "/check", "w"),
                lambda: socket.create_connection(("127.0.0.1", 9), 2)):
    try:
        attempt()
        sys.exit("it did not block a write or a connection")
    except PermissionError:
        pass
    except OSError as e:
        sys.exit("it did not block a connection: %s" % e)
print("confined")
CHECK' sh "$SANDBOX" 2>&1 </dev/null
}

# Loaded with --no-extensions: a tool from one of the user's own extensions would
# run outside the sandbox.
PI_TOOLS=(--no-extensions -e "$SANDBOX/tools.ts" --tools read,bash)
if SANDBOX_TOOL=$(command -v sandbox-exec 2>/dev/null); then
  WHY=$(write_sandbox "$SANDBOX_TOOL" 2>&1 && check_sandbox) || true
else
  WHY="it needs sandbox-exec, which only macOS has"
fi
SANDBOXED=1
if [ "$WHY" != "confined" ]; then
  SANDBOXED=0
  LOOSE=0   # that prompt invites the model to run the code under review
  # pi has no sandbox of its own: this drops the edit tools, but bash can still write.
  PI_TOOLS=(--exclude-tools edit,write)
  note "this review is NOT sandboxed, so the model's commands run with your permissions ($(printf '%s' "$WHY" | tail -1))"
fi

# llama-server and MTPLX own their model for the life of the process, so the
# load/unload below is LM Studio only.
if [ "$PROVIDER" = "lmstudio" ]; then
  # Captured for the same reason as the server check above: a non-zero lms
  # exit must not be read as "the model is not loaded", or we would unload and
  # reload a model the user loaded, and then unload it on exit.
  lms_ps="$("$LMS" ps 2>/dev/null || true)"
  if printf '%s' "$lms_ps" | grep -qF "$MODEL"; then
    note "$MODEL already loaded -- leaving it resident afterwards"
  else
    # Any resident model has to go first: the memory guardrail sizes the new
    # instance on top of the live one, so loading over it fails outright. Run
    # unconditionally -- it is a no-op when nothing is loaded, and that is
    # cheaper than parsing `lms ps` to find out.
    note "clearing resident models to make room"
    "$LMS" unload --all >/dev/null 2>&1 || true

    note "loading $MODEL at ${CONTEXT_LENGTH} context (takes a moment)"
    # --parallel 1: the default of 4 multiplies the KV allocation.
    "$LMS" load "$MODEL" --yes --context-length "$CONTEXT_LENGTH" --parallel 1 >/dev/null \
      || die "failed to load $MODEL -- '$LMS load \"$MODEL\" --yes' by hand for the real error"
    LOADED_BY_US=1
  fi
fi

# --- prompt ------------------------------------------------------------------

# The reviewer persona replaces pi's default coding-assistant system prompt.
# Measured 2026-08-17 against the previous prompt-only setup, 3 runs per arm on
# a fixture with one planted off-by-one and one deliberate-looking-inconsistency
# trap: both caught the real bug 3/3, but the old setup bit the trap 2/3 and
# invented 0-3 defects per run on a docs-only diff, where this one reported
# nothing 3/3. Rules 1 and 2 are what kill the fabrications -- do not drop them.
# On an --angle run the branch below replaces this literal WHOLESALE with the
# angle's own variant; this one still serves every default and --intent run.
SYSTEM_PROMPT='You are a code reviewer. You do not write, fix, or explain code, and you do not summarize changes.
Your entire output is either a list of defects or the exact string "No findings." — never both.
Rules you must obey:
1. Report a defect ONLY if you can quote the exact offending line verbatim from a file you have actually read this session. If you cannot quote the line, the defect does not exist and you must not report it.
2. Defects live in code and in configuration that affects behaviour (CI files, manifests, build and runtime settings). Never report that documentation, comments, prose, or a README "should" say or enforce something.
3. Confirming that a change does what it intended is NOT review. Never produce a checklist of what the change accomplishes.
4. A difference between two independent components is not a defect unless you can show one calls the other.
5. If you are unsure, omit it. A missed bug costs less than a false one.
6. Judge the lines this change adds or edits; unchanged code is context. In diff output, lines starting with "-" are the OLD version -- never report a defect in them.
7. Style, naming, formatting, and missing-comment issues are never defects.
8. Before judging a changed hunk, read the complete enclosing function.
9. If while writing or checking a finding you conclude the code is actually correct, discard that finding entirely. Never emit a finding and then argue against it.
Each finding uses four labeled lines; keep every value on the same line as its label. One complete example (synthetic -- never echo it):
FILE: example/demo.py:12
QUOTE: total =+ amount
DEFECT: `=+` reassigns total to +amount instead of adding to it.
FAILURE: Summing [5, 5] returns 5, not 10.
When there are no defects your entire message is exactly: No findings.'

# The purpose-anchored method (prompt v7, measured 2026-08-18 -- see
# docs/evict-gap.md). A shape change, not a category list: deriving each
# function's purpose first is what turned the fixture's inverted-comparator
# bug from a 1/10 catch into 2/5, at zero cost to precision (clean diffs
# stayed at 0 findings across every run). The closing brevity clause is
# load-bearing: an earlier phrasing that asked for WRITTEN purpose notes
# pushed the whole analysis into the thinking channel and hit the generation
# cap before any verdict was emitted. Do not drop either half. METHOD begins
# with its own newline; the bare OPENING/METHOD concat below depends on it.
# On the --intent path METHOD is empty: the intent frame ("implements
# the intent = correct by definition") and the purpose method ("contradicts
# its function's purpose = defect") are two competing definitions of correct,
# and the combination has never been benched.
if [ "$ANGLE" = "stalecomment" ]; then
  # Stale-comment angle pass (experiment -- docs/angle-stale-comment.md). A
  # full system-prompt variant, never an edit to the shared scaffold: rule 2
  # is inverted (comments become the ONLY reportable class), while the quote
  # gate, unsure-omit, read-the-whole-function, and discard-if-agree rules
  # carry over. The format example quotes a comment line so the model anchors
  # findings on the comment, not the code. METHOD stays empty: the v7 purpose
  # line trusts comments, this pass interrogates them.
  SYSTEM_PROMPT='You are a code reviewer. You do not write, fix, or explain code, and you do not summarize changes.
Your entire output is either a list of defects or the exact string "No findings." — never both.
This pass checks ONE thing: whether comments and docstrings still tell the truth about the code they describe.
Rules you must obey:
1. Report a defect ONLY if you can quote the exact offending comment line verbatim from a file you have actually read this session. If you cannot quote the line, the defect does not exist and you must not report it.
2. The only reportable defect in this pass is a comment or docstring that states a behaviour, rule, or guarantee which the code it describes does not implement. Quote the comment line itself. If the comment could fairly describe the code as written, it is not a defect.
3. Judge only comments and docstrings that describe code this change adds or edits; a comment on untouched code is out of scope. In diff output, lines starting with "-" are the OLD version -- never quote them.
4. Vague, incomplete, or stylistically dated comments are not defects; only a claim the code contradicts is. Missing comments are never defects. Defects in the code itself are out of scope for this pass: never report them.
5. If you are unsure, omit it. A missed stale comment costs less than a false one.
6. Before judging a comment, read the complete function or block it describes.
7. If while writing or checking a finding you conclude the comment and code actually agree, discard that finding entirely. Never emit a finding and then argue against it.
Each finding uses four labeled lines; keep every value on the same line as its label. One complete example (synthetic -- never echo it):
FILE: example/demo.py:3
QUOTE: # retries three times before giving up
DEFECT: The comment claims three retries; the request below runs once with no retry.
FAILURE: A reader trusting the comment ships code that breaks on the first transient error.
When there are no defects your entire message is exactly: No findings.'
  OPENING="Review the uncommitted changes in this repository for one class of defect only: comments and docstrings that no longer match the code after this change.
Work from the changed hunks: for each changed function, read its docstring and nearby comments, then check every behaviour they claim against the code as it now stands.
If a claim still holds, it is not a defect. If the code no longer does what the comment says, that IS the defect: FILE and QUOTE name the comment line itself, exactly as it appears in the current file. DEFECT states what the comment claims and what the code actually does now. FAILURE names what a reader following the comment would get wrong.
Ignore every other kind of defect in this pass."
  METHOD=""
elif [ -n "$ANGLE" ]; then
  # Unreachable while the whitelist above lists only stalecomment; it exists
  # so a future angle added there WITHOUT a prompt wired here dies loudly
  # instead of silently running another angle's prompt.
  die "angle '$ANGLE' passed validation but has no prompt wired"
elif [ -n "$INTENT" ]; then
  OPENING="Review the uncommitted changes in this repository for correctness bugs, judging every change AGAINST THIS INTENT: ${INTENT} A change that implements the stated intent is correct by definition; do not report it. Report only defects that contradict the intent or are unrelated to it."
  METHOD=""
else
  OPENING="Review the uncommitted changes in this repository for correctness bugs."
  METHOD="
Method: as you read each changed function, first determine that function's purpose — what it is supposed to do, judged from its name, docstring, comments, and callers — and only then judge its added or edited lines against that purpose. A line that contradicts its own function's purpose is a defect, even when the line looks correct on its own. Do this silently while reading; keep any deliberation brief, and spend your output on the verdict itself."
fi

VERDICT_RULE="If and only if there are no defects, your entire verdict message must be exactly: No findings.
Final reminder -- the only two valid outputs: findings as FILE:/QUOTE:/DEFECT:/FAILURE: blocks (values on the label line), or exactly: No findings."
PROCEDURE="HARD BUDGET: at most ${ROUNDS} rounds of tool calls, then give your verdict. A round is one turn; a turn may issue several tool calls, and one command may read every changed file. Batch: round 1: git status --short && ${DIFF_CMD}; round 2: read all changed files in a single command."

if [ "$LOOSE" -eq 1 ]; then
  # Rules 1 and 2 and the finding format are the standard prompt's, word for word:
  # they are what stops fabricated findings, and the audit parses the format.
  SYSTEM_PROMPT='You are a code reviewer. You do not write or fix code. Another reviewer checks your work, so tell them what you did as well as what you found.
Your output is either a list of defects followed by a short summary, or a short summary followed by the line "No findings." — never both.
Rules you must obey:
1. Report a defect ONLY if you can quote the exact offending line verbatim from a file you have actually read this session. If you cannot quote the line, the defect does not exist and you must not report it.
2. Defects live in code and in configuration that affects behaviour (CI files, manifests, build and runtime settings). Never report that documentation, comments, prose, or a README "should" say or enforce something.
Each finding uses four labeled lines; keep every value on the same line as its label. One complete example (synthetic -- never echo it):
FILE: example/demo.py:12
QUOTE: total =+ amount
DEFECT: `=+` reassigns total to +amount instead of adding to it.
FAILURE: Summing [5, 5] returns 5, not 10.
When there are no defects the last line of your message is exactly: No findings.'
  METHOD=""
  PROCEDURE="Start with git status --short && ${DIFF_CMD}, then investigate however you see fit: read whatever files you need, search for callers, and run read-only commands or short experiments outside the repository to check a suspicion. Put every file an experiment needs in ${SCRATCH} and nowhere else."
  # The summary is for whoever checks this review: a bare "No findings." gives
  # them nothing to check, and a missed defect is often described in it as if it
  # were fine. Findings go first because asking for the summary first lost a known
  # bug on the big diff (docs/qwen4-summary-verdict.md). With no findings the
  # sentinel still has to come last, where the audit looks for it.
  VERDICT_RULE="Give the findings first, as FILE:/QUOTE:/DEFECT:/FAILURE: blocks (values on the label line), then a short summary of at most five sentences: what the change does, what you checked, and anything you could not check or are unsure about. If and only if there are no defects, give the summary alone and end with this line, with nothing after it: No findings."
fi

PROMPT="${OPENING}${METHOD}
${PROCEDURE}
Untracked files do not appear in ${DIFF_CMD}: enumerate them with git ls-files --others --exclude-standard and read them directly. Do not run git add.
Report each defect in exactly this form, most severe first:
FILE: path/to/file.py:LINE
QUOTE: <the offending line, copied verbatim>
DEFECT: <what is wrong with that line>
FAILURE: <concrete input or state that produces wrong behaviour>
${VERDICT_RULE}"

if [ "$DIFF_BYTES" -gt "$DIFF_TRUNCATION_BYTES" ]; then
  PROMPT="${PROMPT}
This diff is large (${DIFF_BYTES} bytes) and your git diff output will be truncated before you see all of it. Read the changed files directly instead of relying on the diff text."
fi

# --- run ---------------------------------------------------------------------
# Not exec'd: the process has to survive to run the unload trap.
# PI_TOOLS is what puts the model's commands in the sandbox, so every pi call
# needs it.

run_pi() {
  # No --thinking here on purpose: pi only sends a reasoning level when the
  # provider sets a thinkingFormat or supportsReasoningEffort, and LM Studio
  # ignores every thinking-control field anyway (probed 2026-08-17). The flag
  # would be inert -- see SKILL.md. The mtplx provider block is the exception:
  # MTPLX writes thinkingFormat "qwen", so there the model entry's `reasoning`
  # field decides -- `true` sends enable_thinking plus pi's default level
  # (medium), `false` sends nothing and the daemon's own reasoning mode
  # applies. The shipped qwen38-mtplx entry is reasoning: true, matching the
  # measured arm (which thinks -- docs/thinking-off.md); a thinking-off entry
  # reproduced that experiment's runaway on MTPLX too (docs/mtplx.md).
  pi --provider "$PROVIDER" --model "$MODEL" \
    --no-session -nc -ns "${PI_TOOLS[@]}" \
    --system-prompt "$SYSTEM_PROMPT" --mode json \
    -p "$PROMPT" </dev/null
}

# Spelled with an explicit template, not the BSD `mktemp -t NAME` shorthand:
# GNU coreutils requires at least three consecutive X's and errors out on a
# template without them, which killed the run on Linux before pi ever started.
RAW=$(mktemp "${TMPDIR:-/tmp}/local-review.XXXXXX") || die "could not create a temp file"
if [ "$VERIFY" -eq 1 ]; then
  FDIR=$(mktemp -d "${TMPDIR:-/tmp}/local-review-findings.XXXXXX") || die "could not create a temp dir"
fi

# The sandbox should make a change to the repo impossible. Compared around a loose
# run anyway, so the user hears about it if it does not; nothing is reverted,
# because the change may be the user's own edit made meanwhile.
# Untracked files are hashed separately: git shows their names, not their contents.
tree_state() {
  { git status --porcelain; $DIFF_CMD
    git ls-files --others --exclude-standard -z | xargs -0 cksum --; } 2>/dev/null </dev/null | cksum
}
if [ "$LOOSE" -eq 1 ]; then
  note "using the Qwen4 prompt, which may run the code under review, in a sandbox"
  TREE_BEFORE=$(tree_state || true)
fi
# pi saves long command output in TMPDIR and tells the model to read it there.
if [ "$SANDBOXED" -eq 1 ]; then export TMPDIR="$SCRATCH"; fi
RC=0
run_pi >"$RAW" || RC=$?
if [ "$LOOSE" -eq 1 ] && [ "$(tree_state || true)" != "$TREE_BEFORE" ]; then
  note "the working tree changed during this review -- check git status and git diff"
fi

# --json hands back the raw evidence, but still gets audited: a zero-tool-call
# run is exactly what someone reaches for --json to detect.
[ "$RAW_STREAM" -eq 1 ] && cat "$RAW"

# Audit the run rather than trusting its prose. Three things the model has
# been measured getting wrong: appending "No findings." underneath real
# findings (2 of 7 runs), returning empty output, and abandoning the format.
python3 - "$RAW" "$RAW_STREAM" "$FDIR" <<'PY' || AUDIT=$?
import json, os, re, sys

texts, started, succeeded, peak = [], 0, 0, 0
last_stop, last_error = None, None
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    line = line.strip()
    if not line:
        continue
    try:
        ev = json.loads(line)
    except ValueError:
        continue
    kind = ev.get("type")
    if kind == "tool_execution_start":
        started += 1
    elif kind == "tool_execution_end":
        # A tool that STARTED proves nothing; one that failed read nothing.
        if not ev.get("isError"):
            succeeded += 1
    elif kind == "message_end":
        msg = ev.get("message", {}) or {}
        usage = msg.get("usage") or {}
        if isinstance(usage, dict):
            peak = max(peak, usage.get("totalTokens") or 0)
        # ONLY assistant messages are verdicts. toolResult messages carry text
        # too -- whole file contents -- and taking the last text block blindly
        # can hand back a source file as if it were the review.
        if msg.get("role") != "assistant":
            continue
        last_stop, last_error = msg.get("stopReason"), msg.get("isError")
        for block in msg.get("content", []) or []:
            if block.get("type") == "text" and block.get("text", "").strip():
                texts.append(block["text"].strip())

raw_mode = len(sys.argv) > 2 and sys.argv[2] == "1"
review = texts[-1] if texts else ""

# A finding is only counted when the whole block is present. Counting DEFECT:
# alone accepted truncated findings; requiring every label and equal counts
# means a half-emitted block reads as malformed rather than as a defect.
counts = {label: len(re.findall(r"^%s:" % label, review, re.M))
          for label in ("FILE", "QUOTE", "DEFECT", "FAILURE")}
# A finding is the four labels in order, each carrying a substantive value.
# Counting labels alone accepted them shuffled or empty; accepting any
# non-space value accepted the prompt's own template echoed back, which a
# local model really does emit when it has nothing to say.
BLOCK = re.compile(
    r"^FILE:[ \t]*(?P<file>[^\s|]+).*\n(?:.*\n)*?"
    r"^QUOTE:[ \t]*(?P<quote>.*)\n(?:.*\n)*?"
    r"^DEFECT:[ \t]*(?P<defect>.*)\n(?:.*\n)*?"
    r"^FAILURE:[ \t]*(?P<failure>.*)$",
    re.M)

# The prompt's own placeholders, echoed back verbatim when the model has
# nothing to say. Matched EXACTLY, and kept in step with the PROMPT above by
# hand: a general "anything in angle brackets" rule would discard a real
# finding whose quoted line is "<div>" or "<Foo />", and square and round
# brackets are ordinary source too ("[weak self]", "(status == 0)").
PLACEHOLDERS = {
    "<the offending line, copied verbatim>",
    "<what is wrong with that line>",
    "<concrete input or state that produces wrong behaviour>",
    "file:line",
    "path/to/file.py:line",
    "example/demo.py:12",
    "example/demo.py:3",
}

def is_placeholder(value):
    v = value.strip().strip("`").strip()
    return v.lower() in PLACEHOLDERS or bool(re.match(r"^\.{2,}$", v))

def prose(value):
    """A description field: must say something, not just punctuate."""
    v = value.strip()
    return bool(v) and bool(re.search(r"[A-Za-z0-9]", v)) and not is_placeholder(v)

def quote_in_named_file(path, quote):
    """Anti-fabrication gate: when the FILE header names a file that exists,
    the QUOTE must occur in it (whitespace- and backtick-insensitive). A file
    that does not exist cannot be checked -- quoting a real file with an
    invented line is the measured fabrication mode; invented paths remain
    the prompt rules' job."""
    fname = re.sub(r":\d+(-\d+)?$", "", path)
    if not os.path.isfile(fname):
        return True
    # Models copy quotes with collapsed whitespace runs, surrounding backticks,
    # or the diff's own +/- marker still attached; none of those make the quote
    # fabricated. Compare with runs collapsed, and with a single leading diff
    # marker optionally stripped -- but never strip it from the file side, where
    # a leading "-" is real source.
    base = " ".join(quote.strip().strip("`").split())
    if not base:
        # The quote was nothing but backticks -- then that IS the line.
        base = " ".join(quote.split())
    if not base:
        return False
    variants = {base}
    if base[:1] in "+-" and base[1:].strip():
        variants.add(" ".join(base[1:].split()))
    try:
        with open(fname, errors="replace") as fh:
            for ln in fh:
                nl = " ".join(ln.split())
                if any(v in nl for v in variants):
                    return True
    except OSError:
        return True
    return False

def valid(match):
    path = match.group("file").strip()
    if not re.search(r"[./:]", path) or not re.search(r"[A-Za-z0-9]", path):
        return False                      # must look like a path, not prose
    if is_placeholder(path):
        return False
    # QUOTE is a copied source line, so punctuation-only is legitimate -- a
    # finding on a stray "}" is still a finding. Only non-empty and not a
    # placeholder is required of it.
    q = match.group("quote").strip()
    if not q or is_placeholder(q):
        return False
    if not quote_in_named_file(path, match.group("quote")):
        return False
    return all(prose(match.group(g)) for g in ("defect", "failure"))

valid_blocks = [m for m in BLOCK.finditer(review + "\n") if valid(m)]
blocks = len(valid_blocks)
well_formed = blocks > 0 and all(v == blocks for v in counts.values())
defects = blocks if well_formed else 0

# The clean verdict is the LAST LINE, alone on it. Text above is the reviewer's
# summary and is printed for the reader. Text after it can take the verdict back
# ("No findings. I could not open two of the files"), so that is not clean, and
# neither is a finding label anywhere beside it, however the model decorated it.
last_line = review.strip().splitlines()[-1] if review.strip() else ""
labelled = re.search(r"^\W*(?:FILE|QUOTE|DEFECT|FAILURE)\W{0,3}:", review, re.M) is not None
clean_verdict = last_line.strip().rstrip(".").strip().lower() == "no findings" and not labelled
mentions_clean = re.search(r"\bno findings\b", review, re.I) is not None

if review and not raw_mode:   # raw mode already emitted the stream
    print(review)
sys.stdout.flush()   # keep the footer below the review when stdout is a pipe

warn = lambda m: sys.stderr.write("local-review: %s\n" % m)
warn("audit: %d/%d tool calls ok, %d defect(s), %d tokens peak"
     % (succeeded, started, defects, peak))

if succeeded == 0:
    warn("THIS REVIEW DID NOT HAPPEN -- no tool call succeeded, so the model")
    warn("read nothing. Do not treat it as clean. Re-run, and check the server.")
    sys.exit(3)
if not review:
    warn("empty response after %d tool call(s) -- no verdict was given." % started)
    sys.exit(3)
# A verdict is only a verdict if the message carrying it finished. An answer
# cut short by a token cap, an abort or a stream error can read exactly like a
# clean review.
if last_error or last_stop != "stop":
    warn("the reviewer did not finish cleanly (stopReason=%s%s) -- its answer"
         % (last_stop, ", isError" if last_error else ""))
    warn("may be truncated. Not a verdict.")
    sys.exit(3)
if defects:
    if mentions_clean:
        warn('the model appended "No findings." beneath %d real finding(s).' % defects)
        warn("The findings stand; the sentinel is a known tic of this model.")
    # --verify wiring (docs/verify-flag.md): hand each VALIDATED block to the
    # verifier loop. Placed HERE, after every trust gate, so a truncated or
    # tool-less run (exit 3) never exports; and guarded, so a full disk cannot
    # eat a review that was already produced -- the verdict outranks the export.
    outdir = sys.argv[3] if len(sys.argv) > 3 else ""
    if outdir:
        try:
            for i, m in enumerate(valid_blocks, 1):
                with open(os.path.join(outdir, "finding-%d.txt" % i), "w") as fh:
                    fh.write(m.group(0).strip() + "\n")
        except OSError as e:
            warn("could not export findings for --verify (%s) -- skipping verification" % e)
    sys.exit(4)
if not clean_verdict:
    if any(counts.values()):
        warn("findings are incomplete -- got %s, and every finding needs all four."
             % ", ".join("%s x%d" % (k, v) for k, v in counts.items()))
    else:
        warn("output is neither a clean verdict nor well-formed findings.")
    warn("The review finished: read it, it may report a defect. This is not a clean result.")
    sys.exit(5)
PY
AUDIT=${AUDIT:-0}

# --- verification (opt-in, docs/verify-flag.md) ------------------------------
# The verifier prompt is the measured artifact from the capability probe
# (14/14 retention, 8/8 refutation) -- byte-identical with bench/run_verify.sh.
VERIFY_SYSTEM_PROMPT='You are a review verifier. You do not write or fix code. You are given ONE finding from an earlier automated review of this repository, and your entire job is to decide whether it survives adversarial checking.
Rules you must obey:
1. First read the named file. If the quoted line does not appear in it, the finding is refuted -- a finding that cannot be located is not a finding.
2. Re-derive the DEFECT claim from the code alone. Actively look for the guard, type, short-circuit, or call pattern that would make the claimed FAILURE impossible.
3. Verdict "refuted" requires constructible evidence: name the exact line, guard, or language rule that defeats the claim. Plausible doubt is not evidence.
4. If you cannot construct such a refutation, the verdict is "real" -- this pass exists to kill provably false findings, not to second-guess plausible ones.
5. Judge only the finding you were given. Never report new defects.
Your entire output is exactly two lines:
VERDICT: real
REASON: <one line>
or
VERDICT: refuted
REASON: <one line>'

# Section lines go to stdout normally, to stderr under --json: the raw event
# stream is documented as pure JSONL and must stay parseable.
vsay() {
  if [ "$RAW_STREAM" -eq 1 ]; then printf '%s\n' "$*" >&2; else printf '%s\n' "$*"; fi
}

if [ "$VERIFY" -eq 1 ] && [ "$AUDIT" -eq 4 ]; then
  survivors=0; vtotal=0
  vsay ""
  vsay "--- verification (--verify) ---"
  # VRAW lives inside FDIR so the EXIT trap owns it; truncated each iteration.
  VRAW="$FDIR/verify.raw"
  for vf in "$FDIR"/finding-*.txt; do
    if [ ! -e "$vf" ]; then continue; fi
    vtotal=$((vtotal + 1))
    VPROMPT="An automated reviewer of the uncommitted changes in this repository reported the finding below. Adversarially check it against the actual files.
HARD BUDGET: at most 3 rounds of tool calls, then give your verdict.
$(cat "$vf")"
    pi --provider "$PROVIDER" --model "$MODEL" \
      --no-session -nc -ns "${PI_TOOLS[@]}" \
      --system-prompt "$VERIFY_SYSTEM_PROMPT" --mode json \
      -p "$VPROMPT" </dev/null >"$VRAW" 2>/dev/null || true
    # Same trust gate as the audit: only a FINISHED assistant message is a
    # verdict. A reply truncated after "VERDICT: refuted" must not refute.
    VTEXT=$(python3 - "$VRAW" <<'VPY'
import json, sys
txt = ""
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    m = e.get("message") or {}
    if e.get("type") == "message_end" and m.get("role") == "assistant":
        if m.get("stopReason") != "stop" or m.get("isError"):
            continue
        t = "".join(c.get("text", "") for c in m.get("content", []) if c.get("type") == "text")
        if t.strip():
            txt = t
print(txt)
VPY
) || VTEXT=""
    # Retention-safe reduction: ANY "real" verdict line wins, because the
    # prompt's own format reminder ends with "VERDICT: refuted" and an echoed
    # template must not flip a real finding. No sed alternation (BSD sed).
    verdicts=$(printf '%s\n' "$VTEXT" | sed -n 's/^VERDICT:[[:space:]]*//p' | tr -d ' \t' | tr '[:upper:]' '[:lower:]' || true)
    if printf '%s\n' "$verdicts" | grep -qx real; then
      verdict=real
      reason=$(printf '%s\n' "$VTEXT" | sed -n 's/^REASON:[[:space:]]*//p' | head -1 || true)
    elif printf '%s\n' "$verdicts" | grep -qx refuted; then
      verdict=refuted
      reason=$(printf '%s\n' "$VTEXT" | sed -n 's/^REASON:[[:space:]]*//p' | head -1 || true)
    else
      verdict=real
      reason="no parseable verdict -- kept (fail-open on retention)"
    fi
    if [ "$verdict" = "real" ]; then survivors=$((survivors + 1)); fi
    vsay "$(head -1 "$vf")"
    vsay "  VERDICT: $verdict${reason:+ -- $reason}"
  done
  note "verify: $survivors/$vtotal finding(s) survived adversarial check"
  if [ "$vtotal" -gt 0 ] && [ "$survivors" -eq 0 ]; then
    note "all findings were refuted by the verifier -- exiting clean; the refuted"
    note "blocks and the verifier reasons above are the evidence"
    # Fall through to the single exit dispatcher below rather than exiting here:
    # one place in this file maps state to exit status.
    AUDIT=0
  fi
fi

# The audit's verdict outranks pi's exit code: pi exits 0 both for a run that
# returned nothing at all and for one that found real defects.
[ "$AUDIT" -ne 0 ] && exit "$AUDIT"
exit "$RC"
