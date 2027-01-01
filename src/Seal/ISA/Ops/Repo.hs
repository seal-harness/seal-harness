{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.Repo
  ( setupRepoOp
  , runSetupRepo
  , parseSetupRepoInput
  , parseRepoProbe
  , renderCloneResult
  , SwitchTransport (..)
  , switchTransport
  , validateRepoUrl
  , sanitizeRepoName
  , normalizeRepoUrl
  , isShellMetachar
  , CloneResult (..)
  , cloneRepoIO
  , tryCodegraphInit
  ) where

import Data.Aeson (Value, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.Char (isAlphaNum)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.Machines (Selectable)
import Seal.ISA.Ops.Machine (machinePropertySchema)
import Seal.Core.Types (OpName (..))
import Seal.ISA.Opcode
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Policy (AutonomyLevel (..))
import Seal.SourceControl.Clone
  ( CloneDeps (..), CloneEnv (..), renderCloneError, resolveCloneTarget
  , withCloneTarget )
import Seal.SourceControl.Repo (normalizeRepoUrl, lookupRepoByUrl, SourceRepo (..), RepoRegistry (..))
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.Tools.Args
  ( BranchName, branchNameText, mkBranchName, mkShellCommand, ShellCommand )
import Seal.Tools.Exec.UIO
  ( UIO, renderUntrustedErr, uioLiftIO, uioOutputSink, uioUntrustedIO )
import Seal.Tools.Exec.UIOGit (uioCdCloneDeps)
import Seal.Tools.Exec.UntrustedIO (UntrustedIO)
import Seal.Tools.Exec.UntrustedIO qualified as UIORec
  (UntrustedIO (uioShellExec, uioShellExecEnv, uioShellExecGitEnv))
import Seal.Tools.Exec.Types (RemotePath, mkRemotePath)
import Seal.Tools.OutputLog (OutputSink)

-- | SETUP_REPO opcode. Input: @{url: Text, branch?: Text}@. Authorize:
-- autonomy must not be 'Deny' and the input must parse + validate
-- ('parseSetupRepoInput'). Run: a shallow @git clone@ into
-- @\<workdir\>\/\<sanitized-repo-name\>@ via 'uioShellExec', after a
-- branch-aware idempotency check (read the existing remote + the branch it
-- has checked out). 'orRecorded': the target path + status (secret-free).
--
-- No 'WorkspaceRoot' argument: the clone's root is the 'UIOEnv' the
-- dispatcher supplies (the per-session workdir), so the opcode never needs
-- one — and the delegation worker (which has no workspace root in scope but
-- does have the child's 'UIOEnv') can build this op for a handoff session's
-- pre-turn checkout.
setupRepoOp :: CloneDeps -> AutonomyLevel -> [Selectable] -> Opcode
setupRepoOp deps autonomy selectable = UntrustedOpcode
  { uoName = OpName "SETUP_REPO"
  , uoDesc = "Clone a remote repository into the session workspace (shallow, idempotent; an optional branch or tag is checked out). Discover any skills it ships via the available-skills catalog on the next turn."
  , uoInSchema = setupRepoSchema selectable
  , uoOutSchema = object []
  , uoAuthorize = \v ->
      case parseSetupRepoInput v of
        Left err -> Left err
        Right _ -> case autonomy of
          Deny -> Left "SETUP_REPO denied by autonomy policy"
          _    -> Right ()
  , uoRun = \v ->
      let recorded = object [ "url" .= (urlField v :: Maybe Text) ]
      in case parseSetupRepoInput v of
           Left err -> pure (OpResult [TrpText err] True recorded)
           Right (url, mBranch) -> runSetupRepo deps url mBranch recorded
  }

setupRepoSchema :: [Selectable] -> Value
setupRepoSchema selectable =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ "url" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The repository URL to clone (https://, git://, ssh://, or git@host:path). Cloned shallowly into <workdir>/<repo-name>." :: Text)
            ]
        , "branch" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The branch or tag to check out. Omit to use the remote's default branch." :: Text)
            ]
        , "machine" .= machinePropertySchema selectable
        ]
    , "required" .= (["url"] :: [Text])
    ]

urlField :: Value -> Maybe Text
urlField = parseMaybe (withObject "in" (.: "url"))

branchField :: Value -> Maybe Text
branchField v = case parseMaybe (withObject "in" (.:? "branch")) v of
  Just (Just b) -> Just b
  _             -> Nothing

parseSetupRepoInput :: Value -> Either Text (Text, Maybe BranchName)
parseSetupRepoInput v = do
  rawUrl <- case urlField v of
    Just u  -> Right u
    Nothing -> Left "SETUP_REPO requires {url:string}"
  url <- case validateRepoUrl rawUrl of
    Right u  -> Right u
    Left err -> Left ("SETUP_REPO: invalid url: " <> err)
  mBranch <- case branchField v of
    Nothing -> Right Nothing
    Just raw
      | T.null (T.strip raw) -> Right Nothing
      | otherwise -> case mkBranchName raw of
          Right b  -> Right (Just b)
          Left err -> Left ("SETUP_REPO: invalid branch: " <> err)
  pure (url, mBranch)

validateRepoUrl :: Text -> Either Text Text
validateRepoUrl raw =
  let url = T.strip raw
  in if T.null url
       then Left "url is empty"
       else if not (hasAcceptableScheme url)
              then Left "url must use https://, http://, git://, ssh://, or git@host:path"
              else if T.any isShellMetachar url
                     then Left "url contains forbidden shell metacharacters"
                     else Right url

hasAcceptableScheme :: Text -> Bool
hasAcceptableScheme url =
  any (`T.isPrefixOf` url)
      [ "https://", "http://", "git://", "ssh://" ]
  || isScpStyle url

isScpStyle :: Text -> Bool
isScpStyle url =
  case T.breakOn "@" url of
    (user, rest) | not (T.null user), not (T.null rest) ->
      let afterAt = T.drop 1 rest
      in T.any (== ':') afterAt
             && not (":" `T.isPrefixOf` afterAt)
             && not ("/" `T.isPrefixOf` user)
    _ -> False

isShellMetachar :: Char -> Bool
isShellMetachar c = c `elem` (";`$\\\"'|\n\r&<>(){}*?[]#!~" :: String)

sanitizeRepoName :: Text -> Text
sanitizeRepoName url =
  let trimmed = T.dropWhileEnd (== '/') url
      lastSeg = case T.breakOnEnd "/" trimmed of
        (_, seg) | not (T.null seg) -> seg
        _ -> case T.breakOnEnd ":" trimmed of
               (_, seg) | not (T.null seg) -> seg
               _ -> trimmed
      withoutGit = fromMaybe lastSeg (T.stripSuffix ".git" lastSeg)
      sanitized = T.map (\c -> if isAlphaNum c || c == '_' || c == '-' then c else '-') withoutGit
      trimmedName = T.dropWhile (== '-') (T.dropWhileEnd (== '-') sanitized)
  in if T.null trimmedName then "repo" else trimmedName

data CloneResult
  = CloneCloned Text
  | CloneNoop Text
  | CloneConflict Text Text
  | CloneSwitched Text Text
  | CloneFailed Text
  deriving stock (Eq, Show)

data SwitchTransport
  = SwitchViaShellEnv
  | SwitchViaGitEnv
  deriving stock (Eq, Show)

switchTransport :: Maybe ByteString -> SwitchTransport
switchTransport (Just _rawToken) = SwitchViaShellEnv
switchTransport Nothing          = SwitchViaGitEnv

branchFlag :: Maybe BranchName -> Text
branchFlag Nothing  = ""
branchFlag (Just b) = " --branch=" <> shellQ (branchNameText b)

parseRepoProbe :: Text -> (Text, Maybe Text)
parseRepoProbe out = case T.lines out of
  []             -> ("", Nothing)
  (urlLine : ls) -> (T.strip urlLine, firstNonBlank ls)

firstNonBlank :: [Text] -> Maybe Text
firstNonBlank [] = Nothing
firstNonBlank (l : ls)
  | T.null (T.strip l) = firstNonBlank ls
  | otherwise          = Just (T.strip l)

firstLine :: Text -> Text
firstLine t = case T.lines t of
  (l : _) -> T.strip l
  []      -> ""

cloneRepoIO :: CloneDeps -> UntrustedIO -> Text -> Maybe BranchName -> IO CloneResult
cloneRepoIO = cloneRepoIOWithSink Nothing

cloneRepoIOWithSink :: Maybe OutputSink -> CloneDeps -> UntrustedIO -> Text -> Maybe BranchName -> IO CloneResult
cloneRepoIOWithSink mSink deps uio url mBranch = do
  let repoName = sanitizeRepoName url
      cleanUrl = T.strip url
      mCwdPath = case mkRemotePath "." of
        Right rp -> Just rp
        Left _   -> Nothing
      checkCmd = "if [ -d " <> shellQ repoName <> "/.git ]; then git -C "
                 <> shellQ repoName <> " config --get remote.origin.url; git -C "
                 <> shellQ repoName <> " rev-parse --abbrev-ref HEAD; else rm -rf "
                 <> shellQ repoName <> "; echo __NONE__; fi"
      cloneFresh = do
        eRepos <- rrhList (cdRepoReg deps)
        let mRepo = case eRepos of
              Right repos -> lookupRepoByUrl cleanUrl
                               (RepoRegistry (Map.fromList [(srId r, r) | r <- repos]))
              Left _      -> Nothing
        case mRepo of
          Just repo -> cloneWithCredential mSink deps uio repo repoName mBranch mCwdPath
          Nothing   -> cloneBareUrl mSink uio cleanUrl repoName mBranch mCwdPath
  checkRes <- UIORec.uioShellExec uio mSink (shellCmd checkCmd) mCwdPath
  case checkRes of
    Left err -> pure (CloneFailed ("idempotency check failed: " <> renderUntrustedErr err))
    Right out -> case parseRepoProbe out of
      (existingUrl, mCurrent)
        | existingUrl == "__NONE__" -> cloneFresh
        | normalizeRepoUrl existingUrl /= normalizeRepoUrl cleanUrl ->
            pure (CloneConflict repoName existingUrl)
        | otherwise -> case mBranch of
            Nothing -> pure (CloneNoop repoName)
            Just b
              | mCurrent == Just (branchNameText b) -> pure (CloneNoop repoName)
              | otherwise -> switchBranch mSink deps uio cleanUrl repoName b mCwdPath

cloneWithCredential
  :: Maybe OutputSink -> CloneDeps -> UntrustedIO -> SourceRepo -> Text -> Maybe BranchName
  -> Maybe RemotePath -> IO CloneResult
cloneWithCredential mSink deps uio repo repoName mBranch mCwdPath = do
  eTarget <- resolveCloneTarget deps repo
  case eTarget of
    Left err -> pure (CloneFailed ("credential resolution failed: " <> renderCloneError err))
    Right target -> withCloneTarget target $ \env -> do
      case ceRawToken env of
        Just tokenBytes -> do
          let token = map (toEnum . fromIntegral) (BS.unpack tokenBytes)
              envExtras = ("GH_TOKEN", token) : ceEnvExtras env
              ghCmd = "gh repo clone " <> shellQ (ceUrl env) <> " "
                      <> shellQ repoName <> " -- --depth 1" <> branchFlag mBranch
          cloneRes <- UIORec.uioShellExecEnv uio mSink envExtras (shellCmd ghCmd) mCwdPath
          case cloneRes of
            Left err -> pure (CloneFailed ("clone failed (transport): " <> renderUntrustedErr err))
            Right _out -> verifyClone mSink uio repoName _out mCwdPath
        Nothing -> do
          let gitConfigArgs = map T.unpack (ceGitConfigArgs env)
              cloneCmd = "git " <> T.unwords (map T.pack gitConfigArgs)
                         <> " clone --depth 1" <> branchFlag mBranch
                         <> " -- " <> shellQ (ceUrl env) <> " " <> shellQ repoName
          cloneRes <- UIORec.uioShellExecGitEnv uio mSink (ceEnvExtras env) (ceKnownHostsContent env) (shellCmd cloneCmd) mCwdPath
          case cloneRes of
            Left err -> pure (CloneFailed ("clone failed (transport): " <> renderUntrustedErr err))
            Right _out -> verifyClone mSink uio repoName _out mCwdPath

cloneBareUrl
  :: Maybe OutputSink -> UntrustedIO -> Text -> Text -> Maybe BranchName -> Maybe RemotePath
  -> IO CloneResult
cloneBareUrl mSink uio cleanUrl repoName mBranch mCwdPath = do
  let cloneCmd = "git clone --depth 1" <> branchFlag mBranch
                 <> " -- " <> shellQ cleanUrl <> " " <> shellQ repoName
  cloneRes <- UIORec.uioShellExec uio mSink (shellCmd cloneCmd) mCwdPath
  case cloneRes of
    Left err -> pure (CloneFailed ("clone failed (transport): " <> renderUntrustedErr err))
    Right _out -> verifyClone mSink uio repoName _out mCwdPath

verifyClone :: Maybe OutputSink -> UntrustedIO -> Text -> Text -> Maybe RemotePath -> IO CloneResult
verifyClone mSink uio repoName cloneOut mCwdPath = do
  let verifyCmd = "test -d " <> shellQ repoName <> "/.git && echo __OK__ || echo __MISSING__"
  vRes <- UIORec.uioShellExec uio mSink (shellCmd verifyCmd) mCwdPath
  case vRes of
    Left err -> pure (CloneFailed ("clone verify failed: " <> renderUntrustedErr err))
    Right vOut
      | "__OK__" `T.isInfixOf` vOut -> do
          _ <- tryCodegraphInitWithSink mSink uio repoName mCwdPath
          pure (CloneCloned repoName)
      | otherwise -> pure (CloneFailed
                            ("clone did not land — git output:\n"
                             <> T.strip cloneOut))

switchBranch
  :: Maybe OutputSink -> CloneDeps -> UntrustedIO -> Text -> Text -> BranchName -> Maybe RemotePath
  -> IO CloneResult
switchBranch mSink deps uio cleanUrl repoName branch mCwdPath = do
  eRepos <- rrhList (cdRepoReg deps)
  let mRepo = case eRepos of
        Right repos -> lookupRepoByUrl cleanUrl
                         (RepoRegistry (Map.fromList [(srId r, r) | r <- repos]))
        Left _      -> Nothing
  case mRepo of
    Nothing -> runSwitch (UIORec.uioShellExec uio mSink) (shellCmd (switchCmd repoName b))
    Just repo -> do
      eTarget <- resolveCloneTarget deps repo
      case eTarget of
        Left err -> pure (CloneFailed ("credential resolution failed: " <> renderCloneError err))
        Right target -> withCloneTarget target $ \env ->
          runSwitch (switchExec env) (shellCmd (switchCmd repoName b))
  where
    b = branchNameText branch
    switchExec env = case switchTransport (ceRawToken env) of
      SwitchViaShellEnv -> UIORec.uioShellExecEnv uio mSink (ceEnvExtras env)
      SwitchViaGitEnv ->
        UIORec.uioShellExecGitEnv uio mSink (ceEnvExtras env) (ceKnownHostsContent env)
    runSwitch exec cmd = do
      res <- exec cmd mCwdPath
      case res of
        Left err -> pure (CloneFailed ("switch failed (transport): " <> renderUntrustedErr err))
        Right out -> verifySwitch exec out
    verifySwitch exec switchOut = do
      let verifyCmd = "git -C " <> shellQ repoName <> " rev-parse --abbrev-ref HEAD"
      vRes <- exec (shellCmd verifyCmd) mCwdPath
      case vRes of
        Left err -> pure (CloneFailed ("switch verify failed: " <> renderUntrustedErr err))
        Right vOut
          | firstLine vOut == b -> do
              _ <- tryCodegraphInitWithSink mSink uio repoName mCwdPath
              pure (CloneSwitched repoName b)
          | otherwise -> pure (CloneFailed
              ("switch to " <> b <> " did not take — git output:\n"
               <> T.strip switchOut <> "\n" <> T.strip vOut))

switchCmd :: Text -> Text -> Text
switchCmd repoName b =
  "if git -C " <> qr <> " rev-parse --verify --quiet " <> shellQ ("refs/heads/" <> b)
    <> " >/dev/null\n"
  <> "then git -C " <> qr <> " checkout " <> shellQ b <> "\n"
  <> "else git -C " <> qr <> " fetch --depth 1 origin "
    <> shellQ ("refs/heads/" <> b <> ":refs/heads/" <> b)
    <> " && git -C " <> qr <> " checkout " <> shellQ b <> "\n"
  <> "fi"
  where
    qr = shellQ repoName

renderCloneResult :: Text -> Maybe Text -> CloneResult -> Text
renderCloneResult url mBranch res = case res of
  CloneCloned name ->
    "Cloned " <> T.strip url <> " into " <> name <> " (shallow"
      <> branchNote mBranch <> ")."
  CloneNoop name ->
    "Repo already exists — no-op (" <> name <> branchNote mBranch <> ")."
  CloneConflict name existing ->
    "A different repo already occupies " <> name <> " (existing: " <> existing <> ")."
  CloneSwitched name b ->
    "Repo already exists — switched to branch " <> b <> " (" <> name <> ")."
  CloneFailed err ->
    "SETUP_REPO failed — could not clone " <> T.strip url <> ":\n" <> err
  where
    branchNote = maybe "" (", branch " <>)

runSetupRepo :: CloneDeps -> Text -> Maybe BranchName -> Value -> UIO OpResult
runSetupRepo _fallbackDeps url mBranch recorded = do
  deps <- uioCdCloneDeps
  uio <- uioUntrustedIO
  mSink <- uioOutputSink
  res <- uioLiftIO (cloneRepoIOWithSink mSink deps uio url mBranch)
  let (target, status, isErr) = case res of
        CloneCloned name      -> (name, "cloned", False)
        CloneNoop name        -> (name, "noop", False)
        CloneConflict name _  -> (name, "conflict", True)
        CloneSwitched name _  -> (name, "switched", False)
        CloneFailed _         -> ("", "failed", True)
  pure (OpResult [TrpText (renderCloneResult url (branchNameText <$> mBranch) res)]
                 isErr (recordWith recorded target status))

shellCmd :: Text -> ShellCommand
shellCmd t = case mkShellCommand t of
  Right c  -> c
  Left _e  -> error "SETUP_REPO: internal: shell command rejected (NUL?) — unreachable"

recordWith :: Value -> Text -> Text -> Value
recordWith _ target status =
  object [ "target" .= target, "status" .= status ]

shellQ :: Text -> Text
shellQ t = "'" <> T.concatMap (\c -> if c == '\'' then "'\\''" else T.singleton c) t <> "'"

tryCodegraphInit :: UntrustedIO -> Text -> Maybe RemotePath -> IO ()
tryCodegraphInit = tryCodegraphInitWithSink Nothing

tryCodegraphInitWithSink :: Maybe OutputSink -> UntrustedIO -> Text -> Maybe RemotePath -> IO ()
tryCodegraphInitWithSink mSink uio repoName mCwdPath = do
  let checkCmd = "command -v codegraph >/dev/null 2>&1"
  checkRes <- UIORec.uioShellExec uio mSink (shellCmd checkCmd) mCwdPath
  case checkRes of
    Left _ -> pure ()
    Right _ -> do
      let repoPath = case mkRemotePath repoName of
            Right rp -> Just rp
            Left _   -> Nothing
      let initCmd = "codegraph init 2>&1 || true"
      _ <- UIORec.uioShellExec uio mSink (shellCmd initCmd) repoPath
      pure ()
