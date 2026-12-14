# `BIN_EXEC` output capture — Design

**Status**: revision 5, for the design review gate.
**Requirements**: `docs/superpowers/requirements/2026-12-14-bin-exec-stdio-redirect-requirements.md`
(approved 2026-12-14, **frozen**).
**Branch**: `exec/bin-exec-stdio-redirect`

> Every decision below is measured against the frozen requirements. A finding
> that contradicts a stated constraint or an out-of-scope item is a
> CONSTRAINT CORRECTION, not a blocker. A finding that would change user-facing
> behaviour is a NEW REQUIREMENT and needs human sign-off; the default is to
> decline it.

**Revision 5 records what five rounds of the gate caught.** Fourteen findings
were reproduced against real shell and Haskell behaviour. Several were places
where a previous revision asserted a property that a one-line experiment
disproves; each fix quotes its reproduction. Two gate claims were themselves
tested and found false, and are recorded with their measurements (§5.3, §5.1)
so they are not re-raised.

The two largest changes in this revision are simplifications forced by the
measurements:

* **The local arm no longer redirects; it streams.** `process` closes a
  `UseHandle` inside `createProcess`, so there is no handle left to size
  (§4.1). Streaming the existing pipes keeps `withManagedProcess`'s signature
  and counts bytes as it copies them.
* **The remote arm makes one SSH call, not up to three.** Status travels on the
  outer stdout while the command's own output is redirected inside, so sizing
  and collision detection are facts from the same shell rather than a second
  round trip's guess (§5.2).

---

## 1. The problem, restated as a type problem

`BIN_EXEC` is `uoRun :: Value -> UIO OpResult`, and `UIO` is a `ReaderT` over
`UntrustedIO`. **An opcode body cannot touch the filesystem at all** — the
invariant the `UIO` newtype enforces (`Seal.Tools.Exec.UIO`'s header; the W6
grep check). So "write the child's stdout to a file and tell me the size"
cannot live in `Bin.hs`. The file must be opened by the executor, and the size
counted by the code that ran the command — on the remote arm the file is on
another machine, so a local `stat` measures the wrong disk.

That drives the whole design: **one new capability argument, not a helper in
the opcode.**

## 2. The shape of the change

```
Bin.hs  ── parses capture_output / stdin_file, validates, renders the failure text
   │
   └─ uioBinExec* (CaptureSpec, …)      ← capability gains one argument
          │
          ├─ local arm  → pipes stream to the O_EXCL file, counting bytes
          │                (combined: ONE pipe, write end dup'd to both streams,
          │                 which needs Proc.hs's Maybe Handle — §4)
          └─ remote arm → ONE ssh call: output redirected inside the verified
                          tmp/, status + size printed on the OUTER stdout
```

Three exec methods each need the new argument:

| method | used by |
|---|---|
| `uioBinExec` | plain binaries, and git/gh paths that fall through |
| `uioBinExecEnv` | PAT injection (git and gh) |
| `uioBinExecGitEnv` | deploy-key injection (git) |

That is the minimum for requirement 12: `git push` is both the case with
verbose output and the case carrying a credential.

### 2.0 Routing is unchanged; only rendering consults the capture mode

**Routing** — which exec method runs — is decided exactly as today: by the
binary (`git`/`gh`) and by whether the cwd resolves to a registered repo with a
usable credential. A `CaptureSpec` is threaded through *whichever* method is
chosen. So `{ binary: "git", args: ["push"], stdin_file: "tmp/msg.txt",
capture_output: "none" }` still reaches `uioBinExecEnv`/`uioBinExecGitEnv` and
**still authenticates**. Neither new argument changes routing.

**Rendering** is decided by `csCapture`. Only `CaptureNone` keeps today's
un-annotated success shape. A call with `stdin_file` but no capture is routed
*and* rendered exactly as today; it merely reads its stdin from a file — the one
case where nothing about the reply changes, which is what requirement 13 asks
for.

### 2.1 The new types

```haskell
-- | Which streams go to a file instead of the reply.
data CaptureOutput = CaptureNone | CaptureStdout | CaptureStderr
                   | CaptureBoth | CaptureBothCombined
  deriving stock (Eq, Show)

-- | The wire form. Refused, never coerced (requirement 9).
parseCaptureOutput :: Maybe Text -> Either Text CaptureOutput
parseCaptureOutput Nothing           = Right CaptureNone
parseCaptureOutput (Just "none")     = Right CaptureNone
parseCaptureOutput (Just "stdout")   = Right CaptureStdout
parseCaptureOutput (Just "stderr")   = Right CaptureStderr
parseCaptureOutput (Just "both")     = Right CaptureBoth
parseCaptureOutput (Just "combined") = Right CaptureBothCombined
parseCaptureOutput (Just other)      =
  Left ("capture_output must be one of none, stdout, stderr, both, combined (got "
        <> other <> ")")

-- | What the opcode asks the executor to do.
data CaptureSpec = CaptureSpec
  { csCapture :: !CaptureOutput      -- ^ CaptureNone ⇒ today's behaviour
  , csStdin   :: !(Maybe RemotePath) -- ^ file whose bytes become stdin
  , csToken   :: !(Maybe Text)       -- ^ 'Just': use this token (test seam).
                                     --   'Nothing': generate one (generateToken 4).
  }
  deriving stock (Eq, Show)

noCapture :: CaptureSpec
noCapture = CaptureSpec CaptureNone Nothing Nothing

-- | The token this call uses: the injected one, or a fresh 4-byte hex token.
-- IO lives in the executor, never in the record, so 'Eq'/'Show' keep working —
-- verified: a record field of type @IO Text@ has no 'Eq' or 'Show' instance, so
-- the earlier @csNewToken :: IO Text@ shape did not compile.
resolveToken :: CaptureSpec -> IO Text
resolveToken cs = maybe (generateToken 4) pure (csToken cs)

-- | The role a capture file plays, which fixes its filename prefix. The
-- scheme is fixed by the requirements, so it lives in one pure function.
data CaptureRole = RoleOut | RoleErr | RoleCombined

captureBaseName :: CaptureRole -> Text -> Text
-- RoleOut      t -> "out-"    <> t <> ".log"
-- RoleErr      t -> "err-"    <> t <> ".log"
-- RoleCombined t -> "output-" <> t <> ".log"

-- | What the executor reports back.
data CaptureResult = CaptureResult
  { crMode :: !CaptureOutput        -- ^ echoed, so the renderer never infers
                                    --   the combined case from equal sizes
  , crOut  :: !(Maybe (Text, Integer))  -- ^ (workdir-relative path, bytes)
  , crErr  :: !(Maybe (Text, Integer))
  }
  deriving stock (Eq, Show)

emptyCaptureResult :: CaptureResult
emptyCaptureResult = CaptureResult CaptureNone Nothing Nothing

-- | What the exec methods return.
data ExecOutput = ExecOutput
  { eoInline  :: !Text          -- ^ final inline text for uncaptured streams
  , eoCapture :: !CaptureResult
  , eoCode    :: !Int           -- ^ the exit code
  }
  deriving stock (Eq, Show)
```

**One layer renders.** The executor owns `eoInline` entirely: for a
non-capturing stream it applies its existing rule (bare stdout on success,
`formatExitResult` on failure); when `csCapture /= CaptureNone` it renders the
capture lines into the captured slots as §6 describes. `eoCode` rides along
because the opcode cannot infer the code from `eoInline`, and requirement 8
demands `[exit code: N]` on a capturing call even when it is 0. Bin.hs decides
`is_error` and prefixes an executor-side pre-flight failure; it never re-renders
a successful reply, so there is no doubled `[exit code: N]`.

**Paths in `CaptureResult` are workdir-relative** — `tmp/out-3f9a2b1c.log`. One
shared pure relativizer, tested directly, with a **defined fallback**: if the
absolute path does not start with the workspace root (a symlinked workdir:
`/var` → `/private/var`), the reply carries the absolute path rather than a
wrong relative one. Silently emitting `tmp/…` for a file that is not at
`<workdir>/tmp/…` would send the model's next `FILE_READ` to the wrong place.

**The token carries no security weight.** Every frozen example shows 8 hex
characters, so it stays `generateToken 4`. That is safe *because the redirect
cannot follow a link and neither arm clobbers* — a predicted or colliding name
produces an error, never an overwrite (§5.3 verifies this against five shells).
The token is a collision-avoidance aid, not a secret.

### 2.2 The tool schema is part of the feature

Requirement 1 says the schema "declares both, enumerating the values". Without
it the feature is invisible to its only user. `binExecSchema` (`Bin.hs:158-182`)
gains `capture_output` (with `"enum"` of the five values) and `stdin_file`;
`uoDesc` gains a clause. The `capture_output` description carries the guidance
the frozen reply has no room for: *read the file with `FILE_READ`, and pass the
same `machine` if you used one*. A schema test asserts both keys and the enum.

## 3. Names: generated, exclusive, `tmp/`-confined

The caller cannot name an output file. The executor, on the machine that writes
it:

1. **Create `tmp/`, then resolve.** `mkSafePathForWriteAllowAbs` canonicalizes
   the *parent* and returns `PathDoesNotExist` when it is missing
   (`Path.hs:323-325`), so resolving `tmp/x` first fails on the first capture in
   a fresh workdir. The order is `writeUploadLocal`'s
   (`UntrustedIO.hs:473-478`): create the directory, `getSymbolicLinkStatus` to
   refuse a planted symlink, *then* resolve the file path.
2. **Generate the basename** from one token shared by the pair:
   `tmp/out-<token>.log`, `tmp/err-<token>.log`, `tmp/output-<token>.log`.
3. **Create exclusively, with no retry.** On `EEXIST` the call fails with the
   collision message (§5.3). With 8 hex characters over 2^32 a collision means
   somebody is guessing or racing; a retry loop would only widen the window in
   which a planted name can be raced, and would make the local and remote arms
   behave differently for the same requirement.
4. **Both arms write `0600`.** Locally that is `O_CREAT`'s mode with
   `O_EXCL|O_NOFOLLOW`; remotely it is `umask 077` (§5.5).

**`CaptureBoth` stays a pair.** Both files are created under one token; if the
second create fails the first is removed, so no *local* failure leaves an
orphan. On the remote arm the in-shell status protocol (§5.2) reports the
collapse before any file is advertised, so the reply never names a
mismatched pair.

**Residual race, stated rather than claimed away.** `O_NOFOLLOW` covers the
final component only and the open is path-based, so an agent-driven process
that swaps `<workdir>/tmp` for a symlink between the `lstat` and the `openFd`
could redirect the create. **This change commits the remedy:** after `openFd`,
compare the *opened descriptor's* identity (`fstat` on the fd) against the
resolved directory entry, so the check is about the object actually written
rather than a name that may have moved; on a mismatch, `unlink` and fail.
`blockedSegment` runs on the **workspace-relative suffix** (`tmp/out-….log`),
never on the absolute path — session workdirs legitimately live under
`~/.seal/cache/workdirs/<id>/` (§8.1), so an absolute-path check would refuse
every capture — and it **fails closed**.

**Note on the local validator.** `mkSafePathAllowAbs` *does* catch a symlink
escape: it canonicalizes the joined path and prefix-checks it against the
canonical root (`Path.hs:249-261`), returning `PathEscapesWorkspace`. The remote
pure validators do not; that asymmetry is §5.4's subject.

## 4. The local arm

**`withManagedProcess` must be generalized — and that was measured, not
assumed.** Two experiments settle it; revision 4 got the first right and
revisions 5-6 got the second wrong.

*First:* `process` closes the caller's `UseHandle` in the parent, so no handle
is left to size. Measured on GHC 9.12.4 / `process-1.6.26.1`:

```console
$ h <- openFile "/tmp/out.txt" WriteMode
$ createProcess (proc "sh" ["-c","echo AAA"]) { std_out = UseHandle h }
$ hIsClosed h
True
$ hFileSize h
*** Exception: hFileSize: illegal operation (handle is closed)
```

So `hFileSize` is not merely "before the close" — the close already happened,
inside `createProcess`.

*Second, and this is the correction to revisions 5-6:* `withManagedProcess`
requires **both** streams to be pipes (`Proc.hs:88-90`), and any `UseHandle`
makes `createProcess` return `Nothing` for that stream. Reproduced against the
real create step:

```console
$ -- one pipe, write end dup'd to both streams (the shape combined needs)
$ createProcess cp { std_out = UseHandle hW, std_err = UseHandle hW2 }
  createProcess returned: mOut=Nothing mErr=Nothing
  => Proc.hs:90 error "pipe creation failed (unreachable)"
```

`CreateProcess` has no `dup2`-style field (fields are
`cmdspec/cwd/env/std_in/std_out/std_err/close_fds/create_group/…`), so a single
shared stream is *necessarily* caller-supplied — which is what `UseHandle`
means. **Combined capture therefore cannot use the current signature.** The
callback becomes

```haskell
  :: (ProcessHandle -> Maybe Handle -> Maybe Handle -> Maybe Handle -> IO a)
```

with `Nothing` = "the caller supplied this stream". Cleanup already treats stdin
that way; stdout and stderr become the same, so `Proc.hs:109-110` — the
unconditional `hClose hOut`/`hClose hErr` — become `Maybe`-aware. Six call sites
(`UntrustedIO.hs:605`, `Local.hs:124`, `Remote.hs:279/337/384`,
`AgentMetaCache.hs:543`); five pattern-match on handles they know are `Just`, and
`Remote.hs:384` (`runRealStream`) needs an adapter because its callback is typed
`Handle -> IO r`.

Verified with the generalized signature: one pipe, write end `hDuplicate`d to
both streams, read end streamed once ⇒ `"A\nB\nC\nD\n"`, `counted=8`, exit 0 —
the child's order, correctly sized, and the process-group bracket intact.

So: **streamed modes change `Proc.hs` not at all** (they keep `CreatePipe`), and
**combined mode needs the `Maybe` generalization**. That is one small,
mechanical change to `Proc.hs`, not the whole-arm redesign revision 4 proposed —
and it is stated here rather than discovered during implementation.

### 4.1 Capture by streaming the pipes, not by redirecting them

The child's streams stay `CreatePipe`, so **`withManagedProcess`'s signature is
unchanged for these modes** — they need no `UseHandle`, so no call site changes.
`runLocalFixedArgvEnv` already reads each pipe with `readBounded`; for a captured
stream it copies the pipe to the `O_EXCL` handle in chunks and counts:

```haskell
streamToFile :: Handle -> Handle -> IO Integer
streamToFile hIn hOut = go 0
  where
    go !n = do
      chunk <- BS.hGetSome hIn 32768
      if BS.null chunk
        then pure n
        else BS.hPut hOut chunk *> go (n + fromIntegral (BS.length chunk))
```

The byte count is then a property the code observed, not a `stat` it hopes
agrees — the strongest available form of requirement 6. There is no 50 KB cap on
this path (the cap lives in `readBounded`, which captured streams do not use),
so a 200 KB build log is written whole, as the requirements demand. Memory stays
at one 32 KB chunk regardless of size. Nothing is measured through a buffered
handle the child wrote to, so the flush-ordering hazard revision 4 wrestled with
does not exist.

**Combined needs a single stream, and gets one PIPE — not a `UseHandle`.** Two
separate pipes cannot preserve interleaving: copying stdout and stderr
independently merges them by *our* read order, not the child's write order.
Opening one file twice is also wrong:

```console
$ sh -c 'exec sh -c "echo A; echo B >&2; echo C; echo D >&2" > s.log 2> s.log'
$ cat s.log
B
D                    # all stdout lost — the second open truncated it
$ sh -c 'exec sh -c "echo A; echo B >&2; echo C; echo D >&2" > c.log 2>&1'
$ cat c.log
A B C D              # interleaved, as requirement 5 demands
```

The fix keeps both properties — one kernel object, so writes are ordered by a
single offset, and pipe-shaped handles, so `withManagedProcess` is untouched.
Create **one** pipe and give its write end to *both* streams via `hDuplicate`:

```haskell
(r, w) <- Posix.createPipe
hR <- fdToHandle r          -- read end: streamed to the O_EXCL file
hW <- fdToHandle w
hW2 <- hDuplicate hW        -- second fd onto the SAME pipe
createProcess cp { std_out = UseHandle hW, std_err = UseHandle hW2 }
hClose hW                   -- the child holds its own dups now
-- 'streamToFile' hR the O_EXCL handle, counting as it copies
```

Verified end to end: `echo A; echo B >&2; echo C; echo D >&2` yields
`"A\nB\nC\nD\n"` in the file — the child's own write order — with
`counted=8` and `on-disk=8`.

**This is why the `Maybe Handle` generalization in §4 is needed** — combined is
the one mode that must hand the child a caller-opened stream, and it keeps the
bracket (therefore `create_group = True` and the process-group kill on the
cancel path, `Timeout.hs:105`) intact for **every** mode. Combined is the only
output-side `UseHandle` in the design; the other is `std_in` for `stdin_file`
(§4.2), where nothing needs sizing afterwards.

### 4.2 `stdin_file` on the local arm

`std_in = UseHandle hIn` is fine here precisely because nothing needs to size
that handle afterwards: the close-inside-`createProcess` behaviour that breaks
sizing is exactly what we want for an input handle. `hIn` is opened read-only,
validated per §4.3, and handed over; the child reads it directly, so no bytes
are buffered in memory even for a large input.

**Timing caveat, both arms.** A backgrounded grandchild (`setsid … &`) can write
after `waitForProcess`, so a `hFileSize`-sized file can lag its eventual
content. The streamed modes are immune (the count is what was copied); combined
mode is not, so it reports the size at exit. Tests background nothing, so the
exact-equality assertion is not racy.

### 4.3 `stdin_file` validation on the local arm

Validated with **`mkSafePathAllowAbs`** (`Path.hs:224`), which canonicalizes and
`doesPathExist`s — not `mkSafePathRemote*`, which is purely lexical
(`Path.hs:192-205`) and cannot report a missing file. The result must also be a
**regular file** (`isRegularFile` on `getFileStatus`), so `/dev/zero`, a FIFO, or
`/dev/fd/N` is refused: an unbounded read is a hazard and `/dev/fd/*` reads
descriptors the agent never opened.

This matters because the failure it replaces is misleading: every launch
`IOException` maps to `ExecNotImplemented` (`UntrustedIO.hs:610-611`), rendered
*"the execution backend is not available (not implemented)"*
(`UntrustedIO.hs:268`). A typo'd `stdin_file` would then tell the model the
machine is broken. Opening stdin is a distinct, named step so it cannot fall
into that catch-all.

## 5. The remote arm

### 5.1 Two quoting boundaries, stated as a recipe

There are **two** shells: the outer command string handed to `ssh`, and the
inner `sh -c` that reads the credential. Both boundaries need quoting, in order:

1. **Inner boundary.** `shellQuote` each argv token and each path
   (`UntrustedIO.hs:1004-1010`) to build the inner command.
2. **Outer boundary.** `escapedCmd` (`UntrustedIO.hs:1137`) the **entire** inner
   payload for the `sh -c '…'` context.

Dropping step 1 is what revision 1 did, and it is fatal:

```console
$ inner="sh -c 'read -r K; export K; exec git status < 'tmp/a b.txt' > 'tmp/out.log''"
$ printf 'ghp_SECRET_PAT_abc123\n' | sh -c "$inner"
sh: unexpected EOF while looking for matching `''
```

`shellQuote`'s own opening quote terminates the outer literal. Balanced to
survive, the same mechanism makes the inner command read the descriptor holding
the credential and print it — into the reply and the transcript. So test 10
asserts the **exact bytes** of the composed string for a hostile path
(`x; $(…)`), not "a dead command and no side effect": a substitution with no
side effect (`$(cat … | base64)`) satisfies the weak assertion while leaking.

Two properties of the composed string, verified: `< <quotedStdin>` binds to
`exec`'s command, so `read -r` still consumes the SSH payload while the command
reads the file (getting this wrong feeds the credential to the command as
input); and redirect order is `> out 2> err`, or `> f 2>&1` for combined. A
negative test asserts the reversed form `2>&1 > f` is never emitted.

**Pin ownership of the composition.** One function is the only producer:
`composed = "cd " <> shellQuote root <> " && " <> escapedCmd inner`, with
`inner` built from token-level pieces and **no hand-built `'…'` anywhere**. Then
the two-boundary risk collapses to a type rather than a convention.

### 5.2 One SSH call: output redirected inside, status on the outer stdout

Revision 4 used up to three calls (a `stdin_file` pre-flight, the exec, and a
`wc -c` sizing call). That mis-reported a genuine case: with a stale name
already present, `set -C` refuses the redirect, the command never runs, and the
sizing call happily measures *the stale file*, so the reply names another call's
output:

```console
$ echo PREEXISTING-OTHER-SESSION-OUTPUT > out-deadbeef.log
$ sh -c 'set -C; exec echo CAPTURED > out-deadbeef.log'; echo $?
1                                   # refused — command never ran
$ wc -c < out-deadbeef.log
33                                  # the stale file, reported as ours
```

So everything happens in **one shell**. The command's streams are redirected
inside the verified `tmp/`, and a machine-readable status line is printed on the
**outer** stdout, which is not redirected:

```sh
cd -- "$ROOT/tmp" && [ "$(pwd -P)" = "$ROOT/tmp" ] && umask 077 && set -C \
  && { [ ! -e <out> ] || { echo 'seal-capture status=collision'; exit 0; }; } \
  && { ( cd -- <cwd> && exec <cmd> ) > <out> 2> <err>; rc=$?; } \
  && { printf 'seal-capture status=ok code=%s out=%s err=%s\n' "$rc" "$o" "$e"; }

`out`/`err` are the counts, with `-1` for a stream that was not captured — so
`CaptureStderr` and `CaptureBoth` report their own sizes (requirements 3 and 4),
not just stdout's. One line, both counts, parsed from the end of the outer
stdout; `-1` cannot be confused with a real size. Where a stream is not
captured its count is `-1` and the inline text comes from the child's pipe as
usual.
```

Verified end to end, including with a credential prologue and `stdin_file`:

```console
$ printf 'ghp_SECRET_PAT_abc123\n' | sh -c "$composed"
seal-capture status=ok code=0 bytes=46
$ cat tmp/out.log
token=ghp_SECRET_PAT_abc123
line-one
line-two
```

and the secret does **not** appear on the outer stdout — the status line is the
only thing there. The stale-file case now reports `status=collision` instead of
measuring the wrong file (verified), and a symlinked `tmp` is refused with
nothing written outside (verified).

This is also cheaper than revision 4: **one round trip** for every mode, not up
to three. Sizing is a same-shell fact rather than a second call's guess. The
`seal-capture` prefix is a harness constant, and a command that prints the same
string cannot confuse the parse because the status line is the *last* thing the
shell emits and is matched from the end.

**The canonical inner-payload prefix, in order** — tests 9 and 10 pin this one
string:

```sh
cd -- "$ROOT" && [ "$(pwd -P)" = "$ROOT" ]              # workdir identity
  && stdin_ok                                           # only with stdin_file
  && cd -- "$ROOT/tmp" && [ "$(pwd -P)" = "$ROOT/tmp" ] # tmp/ identity (§5.5)
  && umask 077                                          # mode parity (§5.5)
  && set -C                                             # noclobber (§5.3)
  && { read -r K; export K; }                          # only on credential arms
  && { ( cd -- <cwd> && exec <cmd> ) > <out> 2> <err>; rc=$?; }
  && { [ -e <out> ] && o=$(wc -c < <out>) || o=-1; [ -e <err> ] && e=$(wc -c < <err>) || e=-1; printf 'seal-capture status=ok code=%s out=%s err=%s\n' "$rc" "$o" "$e"; }
```

`umask` sits before `set -C` because both are per-shell options and the mode must
apply to the file `set -C` then guards. The first `cd` is the workdir root
because `stdin_file` may point anywhere a `cwd` may; `stdin_ok` is
`[ -f <stdinAbs> ] && [ ! -L <stdinAbs> ]` plus the §5.4 `case`, accepting the
root itself as well as a descendant (`case "$d" in "$ROOT"|"$ROOT"/*) …`) so a
`stdin_file` at the workdir root is not mistaken for an escape.

**The command runs in a subshell**, `( cd -- <cwd> && exec <cmd> )`, so it keeps
its own working directory while the redirection stays relative to the verified
`tmp/`. Revision 4's flat form ran the command *in* `tmp/`, silently discarding
`cwd:`:

```console
$ sh -c "cd -- '$ROOT/tmp' && … && exec ls only.txt"        # rc 2, not found
$ sh -c "cd -- '$ROOT/tmp' && … && ( cd -- '$ROOT/sub' && exec ls only.txt )"
only.txt                                                    # correct
```

`<cwd>` defaults to `$ROOT` when the caller omitted `cwd:`.

**`mkdir -p tmp` runs before the `cd`**, since a missing directory is not a
noclobber refusal (`sh -c 'set -C; … > tmp/o.log'` in a tree without `tmp/` exits
1). It is permitted — it is not the pre-create `set -C` forbids.

### 5.3 `set -C` must be in the shell that performs the redirection

Plain `>` truncates and follows a dangling symlink:

```console
$ echo SECRET > existing.log; sh -c 'echo NEW > existing.log'; cat existing.log
NEW
```

`set -C` refuses both, and creates cleanly when the name is fresh:

```console
$ sh -c 'set -C; echo NEW > existing.log'; echo $?   # 1, unchanged
$ ln -s target d.log; sh -c 'set -C; echo NEW > d.log'; echo $?  # 1
$ sh -c 'set -C; echo NEW > fresh.log'; echo $?      # 0
```

**But `set -C` is a per-shell option and does not cross into a nested `sh -c`**,
which is exactly where a credential path once put it:

```console
$ sh -c 'set -C; sh -c "echo NEW > keep.log"'; echo $?; cat keep.log
0
NEW                    # prefixed on the OUTER shell: silently clobbered
$ sh -c 'sh -c "set -C; echo NEW > keep2.log"'; echo $?; cat keep2.log
1
KEEP2                  # set -C INSIDE the redirecting shell: refused
```

So `set -C` is in the **same shell as the redirects** (§5.2's prefix states the
position), and the test asserts the exact composed string rather than a prefix.

**Verified across every shell the harness may plausibly run.** A gate round
claimed `set -C` follows a dangling symlink and therefore lets the redirect
escape `tmp/`. That claim is false:

```console
$ ln -s /tmp/x/victim/nonexistent link
$ sh   -c 'set -C; echo EVIL > /tmp/x/link'   -> rc 1  "cannot overwrite existing file"  target absent
$ bash -c 'set -C; echo EVIL > /tmp/x/link'   -> rc 1  "cannot overwrite existing file"  target absent
$ dash -c 'set -C; echo EVIL > /tmp/x/link'   -> rc 2  "cannot create ... File exists"   target absent
$ zsh  -c 'set -C; echo EVIL > /tmp/x/link'   -> rc 1  "file exists"                     target absent
$ ksh  -c 'set -C; echo EVIL > /tmp/x/link'   -> rc 1  "cannot create [File exists]"    target absent
```

The redirect is therefore structurally incapable of escaping `tmp/` through a
link, and the containment promise does not rest on the token being unguessable
(§2.1).

**`set -C` governs the harness's redirect only.** An allow-listed binary that
opens its own files (`sh -c '… > f'`, `find -exec`) can still overwrite; that is
pre-existing `BIN_EXEC` power (the agent can already `cp`/`dd` inside its
workdir) and outside the guarantee, which is about *generated names*.

### 5.4 `stdin_file` on the remote arm: `test -f` is not a confinement check

`test -f` follows symlinks, so it confirms nothing about location:

```console
$ ln -s ../../outside/secret.txt work/tmp/link.txt
$ cd work && test -f 'tmp/link.txt'; echo $?
0
$ wc -c < tmp/link.txt ; cat tmp/link.txt
14
SECRETOUTSIDE
```

Revision 2 called this "also requires a regular file, matching the local check",
which is false: `mkSafePathAllowAbs` canonicalizes and prefix-checks; `test -f`
does neither, and the remote arm has nothing else, because the pure validators
(`Path.hs:331-345`) are lexical only.

The containment is therefore done **in-shell, on the execution machine**,
before the command runs, as `stdin_ok` in §5.2's prefix:

```sh
d=$(cd -- "$(dirname -- "$p")" && pwd -P) || refuse
case "$d" in "$ROOT"|"$ROOT"/*) ;; *) refuse ;; esac
[ ! -L "$d/$base" ] || refuse
[ -f "$d/$base" ]   || refuse
```

Verified against seven cases: a real file at the root, a real file in a
subdirectory, `./`-prefixed, a symlinked final component (refused), a symlinked
parent directory (refused), a FIFO (refused), a missing file (refused), and
`../../etc/passwd` (refused). Refusing the final symlink means the agent can
feed a real file but not a link it planted. `pwd -P` is used rather than
`realpath -f`, which is GNU-only.

Because the check is inside the same shell that then runs the command, a failure
means the command never ran — genuinely pre-execution, as requirement 7 and
flagged issue 2 demand. The failure is reported locally, not echoed by the
remote shell (revision 1's `echo "<path>" >&2` executed `$(…)` inside double
quotes — verified: `p.stdin_file = '$(touch /tmp/PWNED)'` created the file), and
the path in the message has control characters and newlines stripped so a
crafted name cannot forge a `[exit code: 0]` line.

### 5.5 Remote `tmp/` identity, and mode parity

`mkdir -p` does **not** refuse a symlinked `tmp/`, and `set -C` cannot: the final
component is fresh. So the redirect can escape through the *parent*:

```console
$ ln -s /tmp/x/outside work/tmp
$ mkdir -p work/tmp                       # rc 0 — no refusal
$ sh -c 'set -C; exec sh -c "echo CAPTURED" > work/tmp/out-deadbeef.log'
$ ls /tmp/x/outside/
out-deadbeef.log        # wrote outside the workdir; the reply would have named
                        # <workdir>/tmp/out-deadbeef.log
```

The check and the redirect must therefore happen **in one shell, against a
directory that shell already holds** — not a path check followed by a redirect
that re-traverses the same name, which would check one path and use another.
§5.2's prefix does exactly that: `cd` into `tmp`, confirm `pwd -P` in the same
shell, then redirect **relatively**. Verified: it refuses a symlinked `tmp`
(creating nothing outside) and accepts a real one.

**Both arms write `0600`.** The local arm gets that from `O_CREAT`'s mode; the
remote arm states `umask 077`, because `umask` is per-shell exactly like
`set -C` and must be in the redirecting shell:

```console
$ sh -c 'set -C; exec sh -c "echo hi" > f1.log';            ls -l f1.log  # -rw-r--r--
$ sh -c 'umask 077; set -C; exec sh -c "echo hi" > f2.log'; ls -l f2.log  # -rw-------
```

Without it the one exposure §5.6 records — a child that prints its environment,
persisting the credential — would land in a world-readable file that §8 then
declares is never cleaned up.

### 5.6 What a capture file can contain

A credential-bearing command receives the secret in its **environment**
(`K` is exported by the wrapper). Any allow-listed binary that prints its
environment, or reads `/proc/self/environ`, can therefore persist it into a
capture file. Measured:

```console
$ printf '%s\n' "$payload" | sh -c 'read -r K; export K; exec cat'
                               # child's stdin: (empty — read consumed the payload)
$ printf '%s\n' "$payload" | sh -c 'read -r K; export K; exec sh -c "echo \$K"'
ghp_SECRET_PAT_abc123          # the credential IS in the child's environment
```

This is pre-existing `BIN_EXEC` power — the same binary could already print it
into a 50 KB-capped reply — but capture removes the cap and makes the artifact
durable. Recorded here rather than claimed away; `umask 077` ensures the file is
at least not world-readable, and §8 notes that nothing ever deletes it.
`</dev/null` is emitted on credential arms without `stdin_file` anyway, since it
costs nothing and makes the child's stdin independent of how the wrapper evolves.

## 6. What the opcode renders

**Capture forces the `formatExitResult` shape, even on exit 0.** The success path
returns bare stdout with no annotation (`UntrustedIO.hs:612`, `Local.hs:131`,
`Remote.hs:295`), so without this, requirements 2-5's examples — all ending in
`[exit code: 0]` — are unreachable. Requirement 8 already demands it ("The exit
code is still reported when any stream is captured"): the requirement honoured,
not extended. **The forcing is scoped to `csCapture /= CaptureNone`**, so
`stdin_file` alone keeps today's rendering (requirement 13).

Each capture line **replaces the slot of the stream it stands in for**, inside
`formatExitResult` (`Types.hs:369`):

```haskell
renderCapture :: CaptureResult -> Text -> Text -> Int -> Text
renderCapture cr inlineOut inlineErr code =
  formatExitResult code
    (slot "stdout" (crOut cr) inlineOut)
    (if crMode cr == CaptureBothCombined
       then ""                             -- one file renders one line
       else slot "stderr" (crErr cr) inlineErr)
  where
    slot name mCaptured inline = case mCaptured of
      Just (path, bytes)
        | crMode cr == CaptureBothCombined
        -> "[output → " <> path <> ", " <> T.pack (show bytes) <> " bytes]"
        | otherwise
        -> "[" <> name <> " → " <> path <> ", " <> T.pack (show bytes) <> " bytes]"
      Nothing -> inline
```

`formatExitResult` drops empty slots and joins with `\n`, so this reproduces all
five frozen examples — verified as an executable model against every one of
them, plus a guard that a two-file call with equal sizes still renders two lines:

| requirement example | rendered |
|---|---|
| stdout captured | `[stdout → …]` / `[exit code: 0]` |
| both separately | `[stdout → …]` / `[stderr → …]` / `[exit code: 0]` |
| combined | `[output → …]` / `[exit code: 0]` |
| stderr only, stdout inline | `Build complete.` / `[stderr → …]` / `[exit code: 1]` |
| failing, stderr inline | `[stdout → …]` / `error: cannot find symbol` / `[exit code: 1]` |

The mode is carried in `crMode` rather than inferred by comparing `crOut` to
`crErr`: an inferred test renders a two-file call whose sizes happen to be equal
as though it were combined.

## 7. Validation at the authorize gate

`uoAuthorize` is pure and runs before dispatch. It gains:

- `capture_output` must parse via `parseCaptureOutput` (§2.1) — an unknown value
  is **refused, not coerced to `none`** (requirement 9).
- `stdin_file` must be a name the lexical validators accept, so a blocked or
  escaping path is refused before anything runs. Existence, type and (remotely)
  containment are executor-side (§4.3, §5.4), because they are properties of the
  execution machine.

`uoRun` re-validates defensively (it is reachable without `uoAuthorize` in
tests), but the model-visible refusal happens at the gate, so the ACK record
names a call that was denied rather than one that ran and failed.

## 8. What this does not touch

- `SHELL_EXEC` — out of scope.
- The 50 KB inline cap and `readBounded` — untouched for non-captured streams.
- `tmp/` cleanup — out of scope. A timed-out or orphaned capturing call leaves a
  `0600` file that may contain command output, possibly including an
  env-printed credential (§5.6), and nothing ever deletes it. That is the
  honest cost of "the files survive the call".
- Host-key pinning — unchanged; the one ssh call goes through `sshExecArgv`,
  which pins `StrictHostKeyChecking=yes` and `UserKnownHostsFile=`
  (`Remote.hs:94-107`). A test asserts both are still in the argv.

### 8.1 Recorded, not acted on

**PRE-EXISTING (file an issue).** "No opcode may ever read or write anything
under `~/.seal/`" is not literally true and was not made true here: session
workdirs live under `~/.seal/cache/workdirs/<id>/` (`Config/Paths.hs`), so
`<workdir>/tmp/…` is inside it, and `mkRealRemoteRunner` touches
`~/.seal/ssh-mux/` before every spawn. What the invariant protects is the
security-critical children — `security.toml`, `exec-known-hosts`, `keys/`,
`config/vault/`, `ssh-mux/` — and those stay unreachable because `.seal` is a
blocked segment for anything a caller influences. A wording defect in the
requirement, not one this design introduces.

**PRE-EXISTING (file an issue).** `blockedNames` is compared case-sensitively
(`Path.hs:53-54`, `66`) while the filesystem is not, and the *pure* validators
have no post-canonicalization re-check. Locally this is masked by
`blockedSegment` after `canonicalizePath`; remotely there is no canonicalization
at all, which is why §5.4 does a real resolution check on the machine. The
underlying defect stays filed.

**NEW REQUIREMENT (declined, default).** A reviewer proposed adding the execution
machine's name to the capture line so a model on a `machine:` call knows to pass
`machine:` to `FILE_READ`. That changes frozen reply text, so it is declined;
the need is met by §2.2's schema description and §9's skill text.

## 9. Documentation the feature needs to be usable

`config/skills/core/seal-usage.md`'s `BIN_EXEC` section documents neither
argument today. It gains both, plus the guidance the frozen reply has nowhere to
put: **`SHELL_EXEC` already does `> file`** for anything needing no credentials,
so reach for capture on `git`/`gh` (where `SHELL_EXEC` gets no credentials) and
use `SHELL_EXEC` for everything else.

## 10. Risks

| risk | mitigation |
|---|---|
| `process` closes a `UseHandle`, so sizes cannot be stat'ed | Capture **streams** the existing pipes and counts bytes; no `UseHandle` on the output path (§4.1). |
| Combined output needs one shared offset | ONE pipe, write end `hDuplicate`d to both streams and the read end streamed (§4.1), so `withManagedProcess` keeps its bracket; a negative test rejects `2>&1 > f`. |
| Remote status could be confused with command output | Status is a `seal-capture`-prefixed line on the *outer* stdout, matched from the end; the command's own output never reaches that stream. |
| `set -C` in the wrong shell | Emitted in the redirecting shell; the test asserts the exact composed string, which a prefix check would pass. |
| `sh -c` quoting regressions | Two boundaries as an ordered recipe (§5.1), one producer function, exact-byte assertions for a hostile path. |
| Remote path confinement | Same-shell `pwd -P` identity for `tmp/` and `stdin_ok` containment (§5.4, §5.5), not `test -f`. |
| Generated names are unmemorable | Deliberate (requirements, flagged issue 3): the reply states the name. |

## 11. Test plan (TDD order)

1. **Pure, first, RED:** `renderCapture` for all five table rows as exact
   strings, plus the equal-sizes-two-files guard; `parseCaptureOutput`
   accept/reject with an unknown value refused, not coerced; the relativizer,
   including its non-prefixed fallback.
2. **Authorize gate:** bad `capture_output` and a blocked/escaping `stdin_file`
   each return `Left` with zero exec calls recorded.
3. **Local streaming:** `printf` with `CaptureStdout` → reported size equals the
   file's byte length; and again above 50 KB — the case the old cap truncated,
   and also the case that proves the count is a copy count and not a cap.
4. **Local combined:** both streams → one file, all four interleaved lines
   present, one rendered line. A second assertion that the file is **not**
   truncated to the stderr-only content (the double-open bug).
5. **Local separate:** two paths, two sizes, contents not swapped.
6. **Empty stream:** file exists, 0 bytes (flagged issue 3).
7. **stdin, local:** `cat` with `stdin_file` returns the contents; a *missing*
   file reports "does not exist" and specifically **not** "not implemented"; a
   FIFO or `/dev/zero` is refused.
8. **Schema:** `binExecSchema` declares both keys and exactly the five enum
   values.
9. **Remote composed string, exact:** `set -C` and `umask 077` inside the
   same shell as the redirects; `mkdir -p tmp` present; `cd` into `tmp` with the
   `pwd -P` identity check; **the command in a subshell so `cwd:` survives**;
   absolute workdir-rooted paths; `StrictHostKeyChecking=yes` in the argv.
10. **Credential arms:** the secret-env composition matches §5.2 byte for byte;
   redirection inside the command's subshell; escaped at both boundaries. A
   hostile `stdin_file` (`x; $(…)`, an unbalanced quote, a newline) yields a dead
   command with no side effect **and no token in the output**.
11. **Routing is unchanged by the new arguments:** `git`/`gh` with a registered
   credential plus `stdin_file` and `capture_output: "none"` still reaches
   `uioBinExecEnv`/`uioBinExecGitEnv` and still carries the injected credential
   — asserted on the composed string, since `</dev/null` is invisible to an
   output comparison.
12. **Remote collision reports a collision, not a size:** a pre-existing capture
   name yields `status=collision` and never the stale file's byte count (the
   defect revision 4 had).
13. **Remote `stdin_file` containment:** symlinked final component, symlinked
   parent, FIFO, missing file, and `../../etc/passwd` are each refused; a real
   file at the workdir root is accepted.
14. **Remote `tmp/` identity and mode:** a symlinked `tmp/` is refused before
   exec; a capture file is mode `0600`, not the umask default.
15. **`cwd:` survives capture:** `capture_output: "stdout"` with `cwd: "sub"`
   runs in `sub`, asserted both on the composed string and with a real process.
16. **No regression:** `noCapture` produces byte-identical output to today's
   tests, and `stdin_file` with `capture_output: none` keeps today's un-forced
   rendering.
17. **Timeout + capture:** asserted only to return an error, fixing no report
   format; the orphaned file is documented (§8).
18. **Reported path round-trips:** the relative path in the reply can be passed
   straight to `FILE_READ` and resolve to the file that was written.

Per the multiple-execution-machines learnings: after each test goes green I will
break the implementation and confirm it goes red — in particular the size
assertion (reading a constant cannot fail), the empty-stream test (a helper
returning `Just []` passes whether the file exists), the `set -C` assertion (a
prefix substring passes on the broken nested-shell form), and the collision test
(a `wc -c` probe passes on a stale file, which is exactly how revision 4 broke).
