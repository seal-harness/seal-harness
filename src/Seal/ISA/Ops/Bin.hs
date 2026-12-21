{-# LANGUAGE OverloadedStrings #-}
-- | BIN_EXEC (Untrusted): run a named binary with a list of argv
-- arguments, via 'System.Process.proc' (RawCommand — no shell
-- interpreter) — on the local or remote backend, selected at wiring time
-- via the 'UntrustedIO' capability. The binary name and args are
-- validated 'BinName' / 'BinArg' (reject empty, NUL). An optional
-- operator-configured allow-list (a 'Set' of permitted binary names)
-- gates the binary; when the allow-list is 'Nothing' the binary is
-- permitted by the gate (the autonomy policy still applies). An optional
-- @cwd@ parameter selects the working directory: a relative path is
-- SafePath-confined to the workspace root (the session's workdir); an
-- absolute path is passed through verbatim. When omitted, the executor
-- defaults to the workspace root. All IO through the 'UntrustedIO' seam;
-- this module never imports 'System.Process'.
--
-- **Git credential injection:** when @binary == "git"@, the opcode
-- resolves the cwd's @remote.origin.url@ (via a pre-flight @git config
-- --get remote.origin.url@ — no auth needed, reads @.git/config@), looks
-- it up in the repo registry, and — if the URL matches a registered repo
-- with a credential — resolves the credential via 'resolveCloneTarget'
-- (deploy key: starts the per-repo ssh-agent + injects @SSH_AUTH_SOCK@ /
-- @GIT_SSH_COMMAND@; PAT: injects @GIT_TERMINAL_PROMPT=0@). The git
-- command then runs via 'uioBinExecGitEnv' (agent forwarding for remote
-- deploy keys) or 'uioBinExecEnv' (PAT) instead of 'uioBinExec', so
-- @git fetch@ / @git pull@ / @git push@ authenticate without the model
-- needing to know the credential mechanism. Unregistered repos and
-- non-git binaries fall through to the plain 'uioBinExec' path.
--
-- **gh credential injection:** when @binary == "gh"@, the opcode mirrors
-- the git path's pre-flight + registry lookup, but differs in the final
-- exec step: for a PAT/MachineUser repo it injects @GH_TOKEN@ (the raw
-- token bytes from 'ceRawToken') into the env via 'uioBinExecEnv' (gh
-- authenticates via @GH_TOKEN@, not @http.extraHeader@ or SSH). Deploy-key
-- repos fall through to plain exec (gh can't use SSH). When the argv
-- contains @-R@ / @--repo@ (gh acts on a different repo than the cwd's
-- @origin@), credential injection is skipped (plain exec + a non-secret
-- NOTE in 'orParts' so the agent learns the skip was deliberate).
module Seal.ISA.Ops.Bin
  ( binExecOp
  , binExecSchema
  , extractGhRepoFlag
  ) where

import Control.Applicative ((<|>))
import Data.Aeson (Value, object, withObject, (.:), (.:?), (.=))
import Data.Aeson qualified as A (decode)
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.FilePath (isAbsolute)

import Seal.Config.Machines (Selectable)
import Seal.ISA.Ops.Machine (machinePropertySchema)
import Seal.Core.Types (OpName (..))
import Seal.ISA.Opcode
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Path
  ( PathError (..), WorkspaceRoot (..), mkSafePathRemote )
import Seal.Security.Policy (SecurityPolicy (..), AutonomyLevel (..))
import Seal.SourceControl.Clone (CloneEnv (..), renderCloneError)
import Seal.SourceControl.Repo (lookupRepoByUrl, RepoRegistry (..), SourceRepo (srId))
import Seal.Tools.Args (BinArg, BinName, mkBinName, mkBinArg, textBinArg, textBinName)
import Seal.Tools.Exec.Capture
  ( CaptureSpec (..), ExecOutput (..), noCapture, parseCaptureOutput )
import Seal.Tools.Exec.UIO
  ( UIO, UntrustedErr, renderUntrustedErr, uioBinExec, uioBinExecEnv, uioBinExecGitEnv
  )
import Seal.Tools.Exec.UIOGit (uioCdRepoRegList, uioResolveClone, uioWithClone)
import Seal.Tools.Exec.Types (RemotePath, getRemotePath, mkRemotePath)

-- | BIN_EXEC opcode. Input: @{ binary: BinName, args: [BinArg, ...],
-- cwd?: Text }@. The @args@ field is optional (defaults to @[]@); the
-- @binary@ field is required; the @cwd@ field is optional (defaults to
-- the workspace root). When 'sbAllowList' is 'Nothing', any 'BinName'
-- passes the authorize gate (the autonomy policy still applies); when it
-- is @'Just' set@, the binary must be in @set@ or the gate returns
-- 'Denied'.
binExecOp
  :: WorkspaceRoot
  -> SecurityPolicy
  -> Maybe (Set Text)
  -> [Selectable]
  -> Opcode
binExecOp wsRoot policy mAllowList selectable = UntrustedOpcode
  { uoName = OpName "BIN_EXEC"
  , uoDesc = "Run a named binary with argv args (no shell, optional allow-list). Git and gh binaries get credential injection from registered repos. Optionally write stdout/stderr to a file in the workdir's tmp/ with capture_output, and feed the command a file on stdin with stdin_file."
  , uoInSchema = binExecSchema selectable
  , uoOutSchema = object []
  , uoAuthorize = \v ->
      case (binaryField v, argsField v) of
        (Nothing, _) -> Left "BIN_EXEC requires {binary:string, args:[string]}"
        (Just binText, mArgsText) ->
          case spAutonomy policy of
            Deny -> Left "BIN_EXEC denied by autonomy policy"
            _    -> case mAllowList of
              Just allowList
                | binText `Set.notMember` allowList ->
                  Left ("BIN_EXEC: binary \"" <> binText <> "\" not in the allow-list")
              _ -> case mkBinName binText of
                     Left _err -> Left "BIN_EXEC: invalid binary name"
                     Right _   -> case traverse mkBinArg <$> mArgsText of
                                    Just (Left _err) -> Left "BIN_EXEC: invalid arg"
                                    _ -> authorizeCwd wsRoot v >> authorizeCapture wsRoot v
  , uoRun = \v -> do
      let mBin  = binaryField v
          mArgs = argsField v
          mCwd  = cwdField v
          recorded = object
            [ "binary" .= mBin
            , "arg_count" .= (fmap length mArgs :: Maybe Int)
            , "cwd" .= mCwd
            ]
      case mBin of
        Nothing -> pure (OpResult [TrpText "BIN_EXEC: missing binary"] True recorded)
        Just binText ->
          case mkBinName binText of
            Left err -> pure (OpResult [TrpText ("BIN_EXEC: invalid binary: " <> err)] True recorded)
            Right bin ->
              case traverse mkBinArg (fromMaybe [] mArgs) of
                   Left err -> pure (OpResult [TrpText ("BIN_EXEC: invalid arg: " <> err)] True recorded)
                   Right args ->
                    -- Defensive re-validation: uoRun is reachable without
                    -- uoAuthorize in tests, so a bad argument must not reach an
                    -- executor that would then have to guess.
                    case captureSpecFor v of
                     Left capErr ->
                       pure (OpResult [TrpText ("BIN_EXEC: " <> capErr)] True recorded)
                     Right capSpec ->
                      case authorizeCapture wsRoot v of
                       Left capErr ->
                         pure (OpResult [TrpText capErr] True recorded)
                       Right () ->
                        case resolveCwd wsRoot mCwd of
                         Left _err ->
                           pure (OpResult [TrpText "BIN_EXEC: invalid cwd"] True recorded)
                         Right mCwdPath -> do
                           if textBinName bin == "git"
                             then runGitWithCredentials capSpec bin args mCwdPath recorded
                              else if textBinName bin == "gh"
                                then case args of
                                  -- Block dangerous `gh auth` subcommands
                                  -- — they write secrets to disk on the
                                  -- untrusted machine (gh auth login stores
                                  -- a token in ~/.config/gh/hosts.yml; gh
                                  -- auth token prints the token to stdout →
                                  -- transcript; gh auth setup-git configures
                                  -- a credential helper that writes to disk).
                                  -- `gh auth status` is read-only and allowed.
                                  (firstArg : secondArg : _)
                                    | textBinArg firstArg == "auth"
                                    , let sub = textBinArg secondArg
                                    , sub `elem` ["login", "token", "setup-git", "refresh", "git-credential"] ->
                                      pure (OpResult
                                      [ TrpText ("BIN_EXEC: `gh auth " <> sub <> "` is blocked — it writes secrets to disk on the untrusted machine (gh auth login stores a token in ~/.config/gh/hosts.yml; gh auth token prints the token to stdout → transcript). The harness injects GH_TOKEN from the vault automatically. Use gh pr create / gh repo clone / etc. directly — they authenticate via the injected GH_TOKEN.")
                                      ] True recorded)
                                  _ -> runGhWithCredentials capSpec bin args mCwdPath recorded
                               else plainResult recorded (textBinName bin)
                                      <$> uioBinExec capSpec bin args mCwdPath
  }

-- | The result for a call that ran (or failed to run) without the capture
-- machinery adding anything: the executor's 'eoInline' is already final.
--
-- __This is the one place the opcode renders.__ It never calls 'renderCapture':
-- the executor applied it when it wrote the files, so rendering again here
-- would emit a second @[exit code: N]@ line.
plainResult :: Value -> Text -> Either UntrustedErr ExecOutput -> OpResult
plainResult recorded cmdName res = case res of
  Left err  -> OpResult [TrpText (renderUntrustedErr err)] True recorded
  Right out -> execOpResult cmdName [TrpText (eoInline out)] recorded (eoInline out)

binExecSchema :: [Selectable] -> Value
binExecSchema selectable =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ "binary" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The binary name (PATH lookup) or path. Must be in the operator allow-list when one is configured." :: Text)
            ]
        , "args" .= object
            [ "type" .= ("array" :: Text)
            , "items" .= object [ "type" .= ("string" :: Text) ]
            , "description" .= ("Argv tokens passed verbatim to the binary (no shell interpretation)." :: Text)
            ]
        , "cwd" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("Optional working directory. A relative path is confined to the session workdir; an absolute path is used verbatim. Defaults to the session workdir." :: Text)
            ]
        , "timeout" .= object
            [ "type" .= ("integer" :: Text)
            , "description" .= ("Per-call timeout in seconds; if the tool doesn't finish in this time, it's killed. Default 120, max 600." :: Text)
            ]
        , "capture_output" .= object
            [ "type" .= ("string" :: Text)
            , "enum" .= (["none", "stdout", "stderr", "both", "combined"] :: [Text])
            , "description" .= ("Which streams to write to a generated file instead of returning inline. \"stdout\" writes standard output to tmp/out-<token>.log; \"stderr\" writes standard error to tmp/err-<token>.log; \"both\" writes two separate files sharing one token; \"combined\" writes both streams, interleaved in the command's own write order, to one tmp/output-<token>.log. \"none\" (the default) returns both streams inline. Captured output is never truncated, and the reply names each file and its size in bytes. Read the file with FILE_READ (add \"offset\" to page through a large one) - and if you used a machine: above, pass the same machine: to FILE_READ, because the file is on that machine." :: Text)
            ]
        , "stdin_file" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("File whose contents become the command's standard input. A relative path is resolved against the session workdir; an absolute path is used verbatim. Must be a regular file on the machine that runs the command." :: Text)
            ]
        , "machine" .= machinePropertySchema selectable
        ]
    , "required" .= (["binary"] :: [Text])
    ]

-- | Run a @git@ binary with credential injection when the cwd is inside a
-- registered repo. Pre-flight: resolve the repo root + remote URL (no
-- auth needed — reads @.git/config@), look up the URL in the repo
-- registry, and — if found — resolve the credential via
-- 'resolveCloneTarget' and execute via 'uioBinExecGitEnv' (deploy key:
-- agent forwarding) or 'uioBinExecEnv' (PAT). If the URL is not registered
-- or no credential is resolved, fall through to 'uioBinExec'. Errors
-- from the pre-flight or credential resolution are surfaced (not
-- silently swallowed).
runGitWithCredentials
  :: CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath -> Value
  -> UIO OpResult
runGitWithCredentials capSpec bin args mCwdPath recorded = do
  -- Pre-flight: resolve the remote URL from the cwd's .git/config.
  -- `git config --get remote.origin.url` reads local config only — no
  -- network, no auth needed. Parse -C <path> / --git-dir=<path> from the
  -- git args so the pre-flight reads config from the right repo (the
  -- agent may pass `git -C subdir push ...`).
  mRemoteUrl <- resolveRemoteUrl bin args mCwdPath
  case mRemoteUrl of
    Left err -> pure (OpResult [TrpText err] True recorded)
    Right Nothing -> do
      -- Not a git repo (or no remote) — fall through to plain exec.
      plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
    Right (Just remoteUrl) -> do
      -- Look up the URL in the repo registry.
      eRepos <- uioCdRepoRegList
      case eRepos of
        Left err -> pure (OpResult [TrpText ("BIN_EXEC: repo registry error: " <> err)] True recorded)
        Right repos -> do
          let registry = RepoRegistry (Map.fromList [(srId r, r) | r <- repos])
              mRepo = lookupRepoByUrl remoteUrl registry
          case mRepo of
            Nothing -> do
              -- URL not registered — fall through to plain exec (public repo).
              plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
            Just repo -> do
              -- Resolve the credential via the clone seam.
              eTarget <- uioResolveClone repo
              case eTarget of
                Left cloneErr ->
                  pure (OpResult [TrpText ("BIN_EXEC: credential resolution failed: " <> renderCloneError cloneErr)] True recorded)
                Right target ->
                  uioWithClone target $ \cloneEnv -> do
                    let envExtras = ceEnvExtras cloneEnv
                        mKnownHosts = ceKnownHostsContent cloneEnv
                        -- Deploy keys use uioBinExecGitEnv (agent forwarding);
                        -- PATs use uioBinExecEnv (no agent, just env overrides).
                        -- PAT auth is via GIT_CONFIG_PARAMETERS in envExtras
                        -- (injected as an env var, not argv — avoids the
                        -- token appearing in /proc/<pid>/cmdline). On the
                        -- remote arm, GIT_CONFIG_PARAMETERS is piped via
                        -- SSH stdin (secretEnvKeys triggers stdin injection).
                        -- Deploy keys have SSH_AUTH_SOCK in ceEnvExtras; PATs
                        -- don't.
                        hasAgent = any (\(k, _) -> k == "SSH_AUTH_SOCK") envExtras
                    (if hasAgent
                       then plainResult recorded (textBinName bin)
                              <$> uioBinExecGitEnv envExtras mKnownHosts capSpec bin args mCwdPath
                       else plainResult recorded (textBinName bin)
                              <$> uioBinExecEnv envExtras capSpec bin args mCwdPath)

-- | Run a @gh@ binary with credential injection when the cwd is inside a
-- registered repo with a PAT/MachineUser credential. Mirrors
-- 'runGitWithCredentials' in shape (same pre-flight + registry lookup +
-- credential resolution) but differs in the final exec step: gh
-- authenticates via @GH_TOKEN@ in the env (not @http.extraHeader@ in
-- argv, and not SSH). When the argv contains @-R@ / @--repo@ (gh acts on
-- a different repo than the cwd's @origin@), credential injection is
-- skipped (plain exec + a non-secret NOTE in 'orParts'). Deploy-key repos
-- fall through to plain exec (gh can't use SSH). Unregistered repos and
-- non-git-cwd repos fall through to plain exec. Errors from the
-- pre-flight or credential resolution are surfaced (not silently
-- swallowed). The pre-flight always runs @git@ (not @gh@) — @gh@ doesn't
-- expose @git config@.
runGhWithCredentials
  :: CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath -> Value
  -> UIO OpResult
runGhWithCredentials capSpec bin args mCwdPath recorded =
  case extractGhRepoFlag (map textBinArg args) of
    Just _ -> do
      -- -R/--repo present: gh acts on a different repo than the cwd's
      -- origin. Skip injection (plain exec) + surface a non-secret NOTE
      -- so the agent learns the skip was deliberate (not an opaque auth
      -- failure).
      res <- uioBinExec capSpec bin args mCwdPath
      pure $ case res of
        Left err -> OpResult [TrpText (renderUntrustedErr err)] True recorded
        Right out -> execOpResult (textBinName bin)
          [ TrpText (eoInline out)
          , TrpText "BIN_EXEC: gh -R/--repo detected — credential injection skipped (gh uses ambient auth). Run gh from the target repo's workdir for credential injection."
          ] recorded (eoInline out)
    Nothing -> do
      -- Pre-flight: resolve the remote URL from the cwd's .git/config.
      -- Uses `git` (not `gh`) — gh doesn't expose `git config`.
      mRemoteUrl <- resolveRemoteUrl gitBin args mCwdPath
      case mRemoteUrl of
        Left err -> pure (OpResult [TrpText err] True recorded)
        Right Nothing -> do
          -- Not a git repo (or no origin) — fall through to plain exec.
          plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
        Right (Just remoteUrl) -> do
          eRepos <- uioCdRepoRegList
          case eRepos of
            Left err -> pure (OpResult [TrpText ("BIN_EXEC: repo registry error: " <> err)] True recorded)
            Right repos -> do
              let registry = RepoRegistry (Map.fromList [(srId r, r) | r <- repos])
                  mRepo = lookupRepoByUrl remoteUrl registry
              case mRepo of
                Nothing -> do
                  -- URL not registered — fall through to plain exec.
                  plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
                Just repo -> do
                  eTarget <- uioResolveClone repo
                  case eTarget of
                    Left cloneErr ->
                      pure (OpResult [TrpText ("BIN_EXEC: credential resolution failed: " <> renderCloneError cloneErr)] True recorded)
                    Right target ->
                      uioWithClone target $ \cloneEnv ->
                        case ceRawToken cloneEnv of
                          Nothing -> do
                            -- Deploy key: gh can't use SSH. Fall through
                            -- to plain exec (gh surfaces its own auth error).
                            plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
                          Just tokenBytes -> do
                            -- PAT/MachineUser: inject GH_TOKEN (byte-accurate
                            -- — map each Word8 to the Char with that
                            -- codepoint via toEnum . fromIntegral, avoiding
                            -- the U+FFFD corruption of decodeUtf8Lenient on
                            -- non-UTF-8 tokens; mirrors renderPatHeader's
                            -- raw-bytes discipline).
                            let token = map (toEnum . fromIntegral) (BS.unpack tokenBytes)
                                envExtras = ("GH_TOKEN", token)
                                          : ceEnvExtras cloneEnv
                            plainResult recorded (textBinName bin) <$> uioBinExecEnv envExtras capSpec bin args mCwdPath
  where
    -- The pre-flight always runs `git` (not `gh`) — gh doesn't expose
    -- `git config`. The literal "git" always parses as a valid BinName.
    gitBin = either (error "unreachable: mkBinName rejected a literal") id (mkBinName "git")

-- | Pre-flight: resolve the @remote.origin.url@ from the cwd's git
-- config. Runs @git config --get remote.origin.url@ via 'uioBinExec'
-- (no auth needed — reads @.git/config@). Returns:
--
--   * @Left err@ — the pre-flight git call itself failed (surfacable error).
--   * @Right Nothing@ — the cwd is not inside a git repo, or the repo
--     has no @remote.origin.url@ (fall through to plain exec).
--   * @Right (Just url)@ — the remote URL, trimmed.
--
-- Parses @-C <path>@ and @--git-dir=<path>@ from the git args (the agent
-- may pass @git -C subdir push ...@) so the pre-flight reads config from
-- the right repo, not the workdir root.
resolveRemoteUrl :: BinName -> [BinArg] -> Maybe RemotePath -> UIO (Either Text (Maybe Text))
resolveRemoteUrl bin args mCwdPath = do
  let arg t = case mkBinArg t of
        Right a -> a
        Left _  -> error "unreachable: mkBinArg rejected a literal"
      -- Extract -C <path> or --git-dir=<path> from the git args so the
      -- pre-flight reads config from the right repo.
      mGitDir = extractGitDir (map textBinArg args)
      preflightArgs = case mGitDir of
        Just dir -> [arg "-C", arg dir, arg "config", arg "--get", arg "remote.origin.url"]
        Nothing  -> [arg "config", arg "--get", arg "remote.origin.url"]
  res <- uioBinExec noCapture bin preflightArgs mCwdPath
  pure $ case res of
    Left err -> Left ("BIN_EXEC: pre-flight git config failed: " <> renderUntrustedErr err)
    Right out ->
      let trimmed = T.strip (T.filter (/= '\n') (eoInline out))
      in if T.null trimmed
           then Right Nothing
           else Right (Just trimmed)

binaryField :: Value -> Maybe Text
binaryField = parseMaybe (withObject "in" (.: "binary"))

-- | Extract the optional @args@ array. Returns 'Nothing' when the field
-- is absent; returns @'Just' []@ when present-but-empty.
--
-- **Defensive fallback:** some providers serialize array-typed
-- parameters as strings when the tool definition has no @input_schema@
-- (observed with Anthropic in on-demand mode — the model emits
-- @args: "[\"--version\"]"@ instead of @args: ["--version"]@). When the
-- primary array parse fails, the fallback parses @args@ as a 'Text'
-- string and decodes it as a JSON array. Without this, args are silently
-- dropped (binary runs with no arguments — e.g. @git@ prints usage
-- text instead of executing the requested subcommand).
argsField :: Value -> Maybe [Text]
argsField v =
  parseMaybe (withObject "in" (.: "args")) v
  <|> case parseMaybe (withObject "in" (.: "args")) v :: Maybe Text of
        Just s  -> A.decode (BL.fromStrict (TE.encodeUtf8 s))
        Nothing -> Nothing

-- | Extract the optional @capture_output@ string. 'Nothing' when absent, so
-- the default (no capture) is the absence of the key rather than a value.
captureOutputField :: Value -> Maybe Text
captureOutputField v =
  case parseMaybe (withObject "in" (.:? "capture_output")) v of
    Just (Just t) -> Just t
    _             -> Nothing

-- | Extract the optional @stdin_file@ string. 'Nothing' when absent.
stdinFileField :: Value -> Maybe Text
stdinFileField v =
  case parseMaybe (withObject "in" (.:? "stdin_file")) v of
    Just (Just t) -> Just t
    _             -> Nothing

-- | The 'CaptureSpec' this call asks the executor for.
--
-- __The token is not set here.__ @csToken = Nothing@ tells the executor to
-- generate one; the opcode has no way to make a random name, and the name must
-- be generated on the machine that writes the file.
--
-- A parse failure is impossible at this point (the authorize gate refused it),
-- but the function is total: 'uoRun' is reachable without 'uoAuthorize' in
-- tests, so it re-validates rather than trusting the gate.
captureSpecFor :: Value -> Either Text CaptureSpec
captureSpecFor v = do
  mode <- parseCaptureOutput (captureOutputField v)
  pure (CaptureSpec mode (stdinFileField v) Nothing)

-- | Validate @capture_output@ and @stdin_file@ at the authorize gate.
--
-- Both checks are lexical and pure, which is the whole of what can be decided
-- before an execution machine exists: whether the file behind @stdin_file@
-- exists, and whether it is a regular file on the machine, is the executor's
-- business (the local arm canonicalizes and stat's; the remote arm does its
-- check in-shell before the command runs).
authorizeCapture :: WorkspaceRoot -> Value -> Either Text ()
authorizeCapture wsRoot v = do
  _ <- either (\e -> Left ("BIN_EXEC: " <> e)) Right (parseCaptureOutput (captureOutputField v))
  case stdinFileField v of
    Nothing -> Right ()
    Just p  ->
      case mkRemotePath p of
        Left _err -> Left "BIN_EXEC: stdin_file must not start with '-'"
        Right rp  ->
          let rel = T.unpack (getRemotePath rp)
          in if isAbsolute rel
               then Right ()
               else case mkSafePathRemote wsRoot rel of
                      Left pe  -> Left (stdinEscapeErr pe)
                      Right _  -> Right ()

-- | Render a 'PathError' from @stdin_file@ validation. Separate from
-- 'cwdEscapeErr' so the refusal names the argument the model actually sent —
-- a message about @cwd@ would send it looking in the wrong place.
stdinEscapeErr :: PathError -> Text
stdinEscapeErr (PathEscapesWorkspace _) = "BIN_EXEC: stdin_file escapes the workspace"
stdinEscapeErr (PathIsBlocked _)        = "BIN_EXEC: stdin_file touches a blocked location"
stdinEscapeErr (PathDoesNotExist _)     = "BIN_EXEC: stdin_file does not exist"
stdinEscapeErr (PathInsecureMode _)     = "BIN_EXEC: stdin_file has insecure mode"

-- | Extract the optional @cwd@ string. Returns 'Nothing' when the field
-- is absent.
cwdField :: Value -> Maybe Text
cwdField v = case parseMaybe (withObject "in" (.:? "cwd")) v :: Maybe (Maybe Text) of
  Just (Just t) -> Just t
  _             -> Nothing

-- | Validate the @cwd@ at the authorize gate. A relative path is
-- SafePath-confined (rejects @..@ escapes + blocked names); an absolute
-- path is accepted verbatim (the operator explicitly chose an
-- out-of-workspace directory). 'mkRemotePath' defends against
-- option-injection (leading dash) + control chars for both kinds.
authorizeCwd :: WorkspaceRoot -> Value -> Either Text ()
authorizeCwd wsRoot v =
  case cwdField v of
    Nothing -> Right ()
    Just cwdText ->
      case mkRemotePath cwdText of
        Left _err -> Left "BIN_EXEC: cwd must not start with '-'"
        Right rp ->
          let rel = T.unpack (getRemotePath rp)
          in if isAbsolute rel
               then Right ()
               else case mkSafePathRemote wsRoot rel of
                      Left pe  -> Left (cwdEscapeErr pe)
                      Right _  -> Right ()

-- | Resolve the @cwd@ to a 'Maybe RemotePath' for the executor. 'Nothing'
-- means the caller omitted @cwd@ → the executor defaults to the workspace
-- root. @'Just' rp@ carries the validated 'RemotePath' (the arm applies
-- SafePath confinement for relative paths, pass-through for absolute).
resolveCwd :: WorkspaceRoot -> Maybe Text -> Either Text (Maybe RemotePath)
resolveCwd _ Nothing = Right Nothing
resolveCwd wsRoot (Just cwdText) =
  case mkRemotePath cwdText of
    Left _err -> Left "BIN_EXEC: cwd must not start with '-'"
    Right rp ->
      let rel = T.unpack (getRemotePath rp)
      in if isAbsolute rel
           then Right (Just rp)
           else case mkSafePathRemote wsRoot rel of
                  Left pe  -> Left (cwdEscapeErr pe)
                  Right _  -> Right (Just rp)

-- | Render a 'PathError' from cwd validation as a user-facing 'Text'.
-- Maps the two confinement failures to stable messages the authorize
-- gate returns (so the test suite can assert on them).
cwdEscapeErr :: PathError -> Text
cwdEscapeErr (PathEscapesWorkspace _) = "BIN_EXEC: cwd escapes the workspace"
cwdEscapeErr (PathIsBlocked _)        = "BIN_EXEC: cwd touches a blocked location"
cwdEscapeErr (PathDoesNotExist _)     = "BIN_EXEC: cwd does not exist"
cwdEscapeErr (PathInsecureMode _)     = "BIN_EXEC: cwd has insecure mode"

-- | Extract a @-C <path>@ or @--git-dir=<path>@ value from a git argv
-- list. Returns 'Nothing' when neither flag is present (the pre-flight
-- reads config from the workdir root / cwd). Handles both the
-- space-separated form (@-C subdir@) and the joined form (@-Csubdir@,
-- @--git-dir=subdir@). Only the first occurrence is used (git itself
-- takes the last, but for a single git invocation the first is
-- sufficient — the agent doesn't pass multiple -C flags).
extractGitDir :: [Text] -> Maybe Text
extractGitDir = go
  where
    go [] = Nothing
    go (x : xs)
      | x == "-C" = case xs of
          (p : _) -> Just p
          []      -> Nothing
      | "-C" `T.isPrefixOf` x
      , x /= "-C"
      = Just (T.drop 2 x)
      | "--git-dir=" `T.isPrefixOf` x
      = Just (T.drop (T.length "--git-dir=") x)
      | otherwise = go xs

-- | Extract the @-R owner\/repo@ or @--repo owner\/repo@ value from a
-- @gh@ argv list. Returns 'Just' the first value or 'Nothing' when
-- neither flag is present. @gh@ (cobra/pflag) accepts four forms:
--
--   * @-R value@ (space-separated short)
--   * @-Rvalue@ (joined short — pflag supports this for string
--     shorthand flags)
--   * @--repo value@ (space-separated long)
--   * @--repo=value@ (joined long with @=@)
--
-- Scans the ENTIRE argv (global flags may appear after the subcommand:
-- @gh pr create -R owner\/repo@ is valid). Only the first occurrence is
-- used (the return value is only used for the "is @-R@ present?" skip
-- decision, not for credential lookup — first-vs-last is irrelevant).
-- Mirrors 'extractGitDir' (which handles both space and joined forms for
-- @-C@ / @--git-dir=@).
extractGhRepoFlag :: [Text] -> Maybe Text
extractGhRepoFlag = go
  where
    go [] = Nothing
    go (x : xs)
      | x == "-R" = case xs of
          (v : _) -> Just v
          []      -> Nothing
      | "-R" `T.isPrefixOf` x
      , x /= "-R"
      = Just (T.drop 2 x)
      | x == "--repo" = case xs of
          (v : _) -> Just v
          []      -> Nothing
      | "--repo=" `T.isPrefixOf` x
      = Just (T.drop (T.length "--repo=") x)
      | otherwise = go xs
