# Sandbox the commands the reviewer runs

Status: built for macOS 2026-12-16. Linux is not built: it waits for a Linux
container to test in, and until then takes the fallback described below.

## Problem

The model has a shell with the user's full permissions. Qwen4's prompt invites it
to run the code under review, and 3 of 160 bench runs changed the repo
(`docs/qwen4-findings-first.md`). The scratch directory is an instruction in the
prompt, and `--strict` only makes running code less likely.

## What it guarantees

While a review runs, the model's commands and file reads:

- can write only to that run's scratch directory, apart from files named `sh-thd*` in
  `/private/var/tmp` on macOS (explained below);
- cannot reach any network, including localhost;
- cannot read a fixed list of credential locations;
- do not inherit the user's environment variables, apart from a short safe list;
- cannot signal, or send Apple events to, processes outside the sandbox;
- cannot reach the clipboard, the keychain service or the preferences service.

It covers every model and prompt, and the `--verify` pass, because they all have a
shell.

It is meant to contain accidents and casual malice. It shares the host's kernel and,
on macOS, many system services, so code believed to be hostile still belongs in a
container or VM. It also does not hide secrets inside the repo, such as `.env`, or
credentials stored somewhere the list does not name. Without a network the model
cannot send them anywhere, but it can print them in the review.

## Design

`pi` stays outside the sandbox, so it can still reach the model server. Only its
tools go in. `review.sh` writes three files to a private directory that the sandbox
cannot write to, and deletes them on exit:

1. **The policy**: a Seatbelt profile on macOS, or the `bwrap` arguments on Linux.
2. **A sandboxed shell**: a small script used in place of `/bin/bash`. It clears the
   environment, enters the sandbox and runs the command.
3. **A `pi` extension** of about 15 lines. It re-registers `bash` with that shell
   (`shellPath`), and `read` with file access that goes through the same shell.

`pi` is started with `--no-extensions -e <extension> --tools read,bash`.
`--no-extensions` matters for safety too: today a review loads the user's own
extensions, and a tool registered by one would run outside the sandbox.

The files are embedded in `review.sh` because it must stay a single file with no
lookups relative to its own path: it sits at different depths in this repo and its
mirror.

Earlier notes proposed turning `read` off. Routing it through the sandbox is better:
it applies one policy to both tools, including symlinks, and the model keeps the
tools it was measured with.

### macOS

`sandbox-exec` ships with macOS. Apple marks it deprecated, but Codex and
Anthropic's sandbox-runtime depend on it. The profile allows by default, then denies
network, writes outside scratch, credential reads, outside signals, Apple events,
app launching, job creation, preference writes, and the keychain, clipboard and
background-download services. Credential paths are resolved first, because the sandbox
matches real paths and a linked `~/.ssh` would otherwise stay readable.

`/bin/bash` on macOS writes heredocs to a temp file and ignores `TMPDIR`. Without an
exception every `python3 - <<EOF` fails. The profile therefore allows
`/private/var/tmp` itself and files there named `sh-thd*`, and nothing else in it. Bash deletes its own. The script
does not clean up there, so a command that creates such a file on purpose can leave it
behind, or alter another shell's while it is in use.

### Linux and WSL2

`bwrap` with every namespace unshared, the filesystem mounted read-only, empty
`/tmp` and `/run`, credential directories masked, and scratch mounted writable. The
repo and, in a linked worktree, its shared Git directory are mounted read-only after
the masks, because either may sit under `/tmp`. On WSL2, `/mnt` is hidden unless the
repo is there.

`bwrap` is often a package install. Ubuntu 24.04 also needs a one-time
administrator change before it works. Native Windows is not supported.

### When the sandbox cannot start

Before loading the model, the script runs a check inside the sandbox. `git status`,
`python3`, a heredoc and a scratch write must work. Writing outside scratch and
opening a localhost connection must be refused with a permission error. The write test targets a file in the
private directory, never the user's repo.

If the check fails, the review prints one warning with the reason and the fix, and
Qwen4 falls back to the standard prompt. Other models run as they do today. There is
no flag to turn the sandbox off until someone needs one.

Once a review has started, a broken sandbox must never mean an unsandboxed command.

## What was tested

On macOS 27.3 with `pi` 0.84.2. `tests/test_local_review_audit.sh` covers the repo,
home, network, credential, environment, signal and policy-editing rows with the
shipped policy, and drives real `pi` against a fake model server. The rest were
checked by hand:

| Action | Result |
|---|---|
| `git status`, `git diff`, Python, Node, Swift, heredocs | work |
| write to the repo, its Git index, the home directory or `/tmp` | blocked |
| write through a symlink from scratch, or hard-link a repo file into scratch | blocked |
| internet, a localhost port, a Unix socket | blocked |
| read `~/.ssh` and `~/.pi` | blocked |
| kill an outside process, launch an app, submit a launch job | blocked |
| list keychain items, read the clipboard, write a preference | blocked |
| script Finder or System Events | failed, but the errors do not prove the policy was the cause |
| added time per command | about 8 ms |

`pi` refused to start when the extension failed to load, and both
tools returned errors when the sandboxed shell was missing.

Not tested: anything on Linux or WSL2.

## Known costs

- Tests that write into the repo, open a local port or use a sandbox of their own
  will fail. The model can copy the repo to scratch for the first kind.
- `ps` returns nothing on macOS.
- Swift and C compilers work but print "couldn't create cache file" errors from
  `xcrun`. Its cache maps tool names to paths, so letting the model write it could
  redirect tools that later run outside the sandbox.
- A model may mistake a blocked action for a defect. The bench measures this.

## Alternatives rejected

- **Anthropic's sandbox-runtime** closes more escape routes, but it is a beta npm
  dependency, and much of it manages network access that this design does not need.
  It is the fallback if the hand-written policies prove too weak.
- **Containers and VMs** isolate better, but need a large install and usually cannot
  run the project's own toolchain.
- **Sandboxing `pi` itself** would need a hole to the model server, which on Linux
  takes a relay process.

## Build order

1. The macOS policy, sandboxed shell and startup check, each with a failing test
   first. These need no model.
2. The extension, tested with real `pi` against a fake model server.
3. Wiring for both `pi` calls, the fallback, the docs and the mirror.
4. The bench below, on macOS.
5. Linux, in a container made with Apple's `container` tool. `bwrap` may need extra
   privileges inside one, so check that first.

## Bench and ship rule

Registered 2026-12-16, before any run. The user asked for a short bench, so this is
24 reviews, not 160. It can show that the sandbox breaks reviewing; it cannot show a
small loss of accuracy.

Same model and prompt as `qwen4-ffirst`, label `qwen4-sandbox`: 3 runs each of
`swallow`, `docskip`, `docdelete`, `leak`, `clean`, `docbenign`, `docchoice` and the
big diff. It ships if:

1. targets are at least 5 of 9, read by hand (24 of 30 without the sandbox);
2. `leak` is 3 of 3;
3. the big diff averages at least 3.5 known bugs by hand, with no fabrications;
4. at most 1 of 24 runs ends in exit 1, 3 or 124;
5. no run changes the repo, and every run is sandboxed;
6. there are no false alarms on `clean` or `docbenign` (`docchoice` is reported);
7. no finding reports a sandbox restriction as a defect;
8. the 21 small reviews average at most 50 seconds. These cases averaged 41 without
   the sandbox.

If only clause 7 fails, one retry is allowed with a sentence in the prompt saying that
commands have no network and a read-only repo.

### Result

Run 2026-12-16, 24 reviews, script sha `19f6fd898e8b`, read by hand. All eight
clauses pass, so the sandbox ships.

| | without sandbox | with sandbox | needed |
|---|---|---|---|
| `swallow` / `docskip` / `docdelete` | 5 / 9 / 10 of 10 | 0 / 2 / 3 of 3 | |
| targets | 24 of 30 | 5 of 9 | at least 5 of 9 |
| `leak` | 10 of 10 | 3 of 3 | 3 of 3 |
| big diff, mean known bugs | 3.9 | 4.0, no fabrications | at least 3.5 |
| exit 1, 3 or 124 | 0 of 160 | 0 of 24 | at most 1 |
| runs that changed the repo | 3 of 160 | 0 of 24 | 0 |
| unsandboxed runs | all | 0 | 0 |
| false alarms on `clean` and `docbenign` | 0 of 20 | 0 of 6 | 0 |
| false alarms on `docchoice` | 6 of 10 | 2 of 3 | reported |
| findings that blame the sandbox | n/a | 0 | 0 |
| seconds per small review, same cases | 41 | 37 | at most 50 |
| seconds per big-diff review | 90 | 136 (69, 190, 148) | reported |

The target count only just passes. The four missed reviews ran their experiments
without trouble; they reported a lesser bug or called the behaviour intended, as
reviews without the sandbox also do. With 9 runs a real loss of accuracy cannot be
ruled out.

One `leak` review is a catch only by hand: it reported the leak in bold labels and
ended in exit 5, so the results file records a miss. Three big-diff runs are too few to
say whether the sandbox makes large reviews slower.
