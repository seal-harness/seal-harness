---
id: seal-usage
description: How to work inside a Seal Harness session — your cwd is a fresh isolated workspace; prefer it as your default; clone into `.`; operating outside the workdir is fine when the task calls for it but shouldn't be your default mode. Load this at the start of any session before touching files.
created_at: 2026-07-24T00:00:00Z
updated_at: 2026-12-23T00:00:00Z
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

- **Never `find` `/`, `/nix`, `/nix/store`, or any `/nix/store` ancestor.**
  Those trees often hold hundreds of thousands of entries and exceed tool call
  timeouts and fail.  Prefer `SEARCH_FILES` or `rg` on a specific directory.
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

Writing the bare path as the target — `[report.md](/Users/you/work/report.md)`
— is still wrong to write, though it now opens too: a reply drawn in the
web app turns a root-relative link that is not an app address into the Files
page's address for it. Write the `/files?path=` form anyway; it says what
you meant, and it also works where a reply is not drawn (a file's own
Markdown shows links as text).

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

## Large output: `capture_output` and `stdin_file`

`BIN_EXEC` returns its output inline, capped at 50 KB. When a command is
going to print more than you want to read — a build log, `git push`, a test
run — ask for it to be written to a file instead:

```
BIN_EXEC { "binary": "git", "args": ["push"], "capture_output": "stdout" }
→ [stdout → tmp/out-3f9a2b1c.log, 48123 bytes]
  [exit code: 0]
```

`capture_output` takes `"none"` (the default), `"stdout"`, `"stderr"`,
`"both"` (two files, one token so they pair up) or `"combined"` (one file,
both streams interleaved in the command's own write order, like `2>&1`). The
file is never truncated, and the reply states its name and size — plus the
exit code, even on success, because the code matters when the output you
would have read as the success signal is in a file.

Read it back with `FILE_READ`, which paginates:

```
FILE_READ { "path": "tmp/out-3f9a2b1c.log", "offset": 0, "limit": 200 }
```

**On a `machine:` call, pass the same `machine:` to `FILE_READ`.** The file
is on the machine that ran the command, not on yours.

`stdin_file` names a file whose contents become the command's standard input,
so you can feed a commit message or a patch without a heredoc:

```
BIN_EXEC { "binary": "git", "args": ["commit", "-F", "-"], "stdin_file": "tmp/msg.txt" }
```

**When not to use it.** `SHELL_EXEC` already does `> file`, and for anything
needing no credentials that is simpler — it gives you a shell and you choose
the name. Reach for `capture_output` when you need the credentials
`BIN_EXEC` injects (`git`, `gh`): those are the cases where `SHELL_EXEC` gets
no token and fails with an opaque auth error. The file lives in
`<workdir>/tmp/`, is created fresh (a name collision is refused, never an
overwrite), and is never deleted — it is an ordinary workdir file, so treat
anything a command prints as persisting there.

## Tool output logs: reading the whole output

Every tool result starts with a reference line, for example:

```
[output → 000008.log, 4812304 bytes]
```

The named file holds the call's **complete** raw output, on the harness machine
(not on a `machine:` execution host). The model sees what the operator's
transform produced from it — by default, the first 50 KB plus the truncation
marker. The log itself is never truncated.

Read more without re-running the command:

- **Page the text** — `SESSION_MANAGE` with `action: "read_output"` takes the
  six-digit file name, optional `offset` (lines) and `limit`:
  ```
  SESSION_MANAGE { "action": "read_output", "file": "000008.log", "offset": 0, "limit": 500 }
  ```
- **Summarize it** — `action: "summarize_output"` runs `agr` on the log and can
  narrow by `find` (pattern), `kind`, `extract` and `max_items`:
  ```
  SESSION_MANAGE { "action": "summarize_output", "file": "000008.log", "max_items": 20 }
  ```
  `agr` is optional on the host; when it isn't installed, use `read_output`.

The file name is the one in the reference line — never a path. A session's
logs are private to that session; a branch or sub-agent starts with no logs.
The operator configures the inline transform in `[tool_output] transform` in
`config.toml` (default `["truncate"]`; entries can be built-in names or argv
lists for an operator command). With `"agr"`, `agr` runs only when the output
is larger than `max_output_bytes` (from `[tool_timeout]`); smaller outputs
pass through unchanged.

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
