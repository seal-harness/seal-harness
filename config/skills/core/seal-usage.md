---
id: seal-usage
description: How to work inside a Seal Harness session — your cwd is a fresh isolated workspace; prefer it as your default; clone into `.`; operating outside the workdir is fine when the task calls for it but shouldn't be your default mode. Load this at the start of any session before touching files.
created_at: 2026-07-24T00:00:00Z
updated_at: 2026-12-06T00:00:00Z
session: manual
---

# Seal Harness usage

Your working directory is a **fresh, private workspace, one per session**.
Work in it, and stay in it. Work outside it only when the task needs it, and
say so.

`SHELL_EXEC` and `BIN_EXEC` already default their cwd to the workdir. Both
take an optional `cwd`: a relative one is confined to the workdir, an
absolute one is used verbatim. `pwd` prints the workdir. `SEARCH_FILES` is
confined to it. `FILE_READ`, `FILE_WRITE` and `FILE_PATCH` take a relative
path (resolved against the workdir) or an absolute one.

## Working rules

- **Batch independent calls.** When no call needs another's output, make
  them in the same turn.
- **Call the tool.** Don't describe the action instead of taking it, and
  never answer from memory when a call could get the real state.
- **Finish the work.** Don't report a stub, TODO or skeleton as done. If a
  path is genuinely blocked, say so and ask — don't fabricate output.
- **`BIN_EXEC` for `git` and `gh`.** Credentials are injected through it
  only. Via `SHELL_EXEC` they get none, and every push or PR fails with an
  opaque auth error.

## File paths: link them, never write them bare

When you mention a file to the operator, **don't** write the bare path.
**Do** make it a link, so one click opens the file in the Files page
(read-only, new tab):

    Don't:  The report is at /Users/you/work/report.md
    Do:     The report is in [report.md](/files?path=/Users/you/work/report.md)

The target is `/files?path=` followed by the file's path. Two rules:

- **Absolute, never `~` or relative.** A target that doesn't start with `/`
  is dropped, and the page opens the home folder.
- **`%20` for spaces.** A raw space ends the target and the link shows up as
  plain text.

Link the file you want opened, and name it in the link text. A path you
merely read, or one inside an error message, is better as inline code.

The page shows the file but not its folder: the folder tree is rooted at `/`
and won't open into `~/.seal/`, where workdirs live. It also warns the
directory "contains sensitive files" — that is the `.seal` in the path, not
your file.

## Cloning

`git clone` inside the workdir, then run git against the clone with
`-C <dir>`:

```
BIN_EXEC { "binary": "git", "args": ["clone", "https://github.com/seal-harness/seal-harness.git"] }
BIN_EXEC { "binary": "git", "args": ["-C", "seal-harness", "log", "--oneline", "-5"] }
```

Never `cd ~` or clone to an absolute path: the clone lands outside the
workdir, where your file opcodes can't see it.

## Commands

Prefer `BIN_EXEC` — a binary plus argv, no shell, immune to injection. Use
it for `git`, `ls`, `pwd`, `rg`, `make`, `cabal`.

Use `SHELL_EXEC` only for shell features: pipes, redirects, `&&`, globs, env
expansion. Give it a workdir-relative `cwd` rather than chaining
`cd … && …`; `cwd` resets on the next call.

## GitHub

`gh` has no `-C` flag (that is git's). Scope it with `cwd`:

```
BIN_EXEC { "binary": "gh", "args": ["pr", "create", "--head", "my-branch", "--draft", "--fill"], "cwd": "seal-harness" }
```

Always pass `--head`: in a shallow clone `git push -u` may not persist
upstream tracking, and `gh` then claims the branch isn't pushed.

If `gh` fails with an auth error despite `BIN_EXEC`, the repo likely isn't
registered or the vault is locked — ask the operator. Never run
`gh auth login`; the harness blocks it because it writes secrets to disk.

## Switching branches in a shallow clone

`SETUP_REPO` with a `branch` switches an existing clone in place, keeping
your work — prefer it. By hand, other branches have no remote-tracking refs,
so fetch the ref and check it out:

```
git fetch origin <branch>:refs/remotes/origin/<branch> --depth 1
git checkout -b <branch> origin/<branch>
```

A bare `git fetch origin <branch>` only fills `FETCH_HEAD`, and a bare
`git checkout <branch>` relies on DWIM — both fail more often than they work.

## Outside the workdir

The operator's home, other projects and other sessions' workdirs are not
yours by default. Read or write them only when the task requires it, use
absolute paths so it's clear where things went, and tell the operator why.
System paths (`/usr`, `/etc`, `/tmp`) likewise.

If you left the workdir by accident, don't copy files around to compensate.
Say what happened and redo the work inside the workdir.
