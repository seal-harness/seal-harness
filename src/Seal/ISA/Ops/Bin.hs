{-# LANGUAGE OverloadedStrings #-}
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

runGitWithCredentials
  :: CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath -> Value
  -> UIO OpResult
runGitWithCredentials capSpec bin args mCwdPath recorded = do
  mRemoteUrl <- resolveRemoteUrl bin args mCwdPath
  case mRemoteUrl of
    Left err -> pure (OpResult [TrpText err] True recorded)
    Right Nothing -> do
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
              plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
            Just repo -> do
              eTarget <- uioResolveClone repo
              case eTarget of
                Left cloneErr ->
                  pure (OpResult [TrpText ("BIN_EXEC: credential resolution failed: " <> renderCloneError cloneErr)] True recorded)
                Right target ->
                  uioWithClone target $ \cloneEnv -> do
                    let envExtras = ceEnvExtras cloneEnv
                        mKnownHosts = ceKnownHostsContent cloneEnv
                        hasAgent = any (\(k, _) -> k == "SSH_AUTH_SOCK") envExtras
                    (if hasAgent
                       then plainResult recorded (textBinName bin)
                              <$> uioBinExecGitEnv envExtras mKnownHosts capSpec bin args mCwdPath
                       else plainResult recorded (textBinName bin)
                              <$> uioBinExecEnv envExtras capSpec bin args mCwdPath)

runGhWithCredentials
  :: CaptureSpec -> BinName -> [BinArg] -> Maybe RemotePath -> Value
  -> UIO OpResult
runGhWithCredentials capSpec bin args mCwdPath recorded =
  case extractGhRepoFlag (map textBinArg args) of
    Just _ -> do
      res <- uioBinExec capSpec bin args mCwdPath
      pure $ case res of
        Left err -> OpResult [TrpText (renderUntrustedErr err)] True recorded
        Right out -> execOpResult (textBinName bin)
          [ TrpText (eoInline out)
          , TrpText "BIN_EXEC: gh -R/--repo detected — credential injection skipped (gh uses ambient auth). Run gh from the target repo's workdir for credential injection."
          ] recorded (eoInline out)
    Nothing -> do
      mRemoteUrl <- resolveRemoteUrl gitBin args mCwdPath
      case mRemoteUrl of
        Left err -> pure (OpResult [TrpText err] True recorded)
        Right Nothing -> do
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
                            plainResult recorded (textBinName bin) <$> uioBinExec capSpec bin args mCwdPath
                          Just tokenBytes -> do
                            let token = map (toEnum . fromIntegral) (BS.unpack tokenBytes)
                                envExtras = ("GH_TOKEN", token)
                                          : ceEnvExtras cloneEnv
                            plainResult recorded (textBinName bin) <$> uioBinExecEnv envExtras capSpec bin args mCwdPath
  where
    gitBin = either (error "unreachable: mkBinName rejected a literal") id (mkBinName "git")

resolveRemoteUrl :: BinName -> [BinArg] -> Maybe RemotePath -> UIO (Either Text (Maybe Text))
resolveRemoteUrl bin args mCwdPath = do
  let arg t = case mkBinArg t of
        Right a -> a
        Left _  -> error "unreachable: mkBinArg rejected a literal"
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

argsField :: Value -> Maybe [Text]
argsField v =
  parseMaybe (withObject "in" (.: "args")) v
  <|> case parseMaybe (withObject "in" (.: "args")) v :: Maybe Text of
        Just s  -> A.decode (BL.fromStrict (TE.encodeUtf8 s))
        Nothing -> Nothing

captureOutputField :: Value -> Maybe Text
captureOutputField v =
  case parseMaybe (withObject "in" (.:? "capture_output")) v of
    Just (Just t) -> Just t
    _             -> Nothing

stdinFileField :: Value -> Maybe Text
stdinFileField v =
  case parseMaybe (withObject "in" (.:? "stdin_file")) v of
    Just (Just t) -> Just t
    _             -> Nothing

captureSpecFor :: Value -> Either Text CaptureSpec
captureSpecFor v = do
  mode <- parseCaptureOutput (captureOutputField v)
  pure (CaptureSpec mode (stdinFileField v) Nothing)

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

stdinEscapeErr :: PathError -> Text
stdinEscapeErr (PathEscapesWorkspace _) = "BIN_EXEC: stdin_file escapes the workspace"
stdinEscapeErr (PathIsBlocked _)        = "BIN_EXEC: stdin_file touches a blocked location"
stdinEscapeErr (PathDoesNotExist _)     = "BIN_EXEC: stdin_file does not exist"
stdinEscapeErr (PathInsecureMode _)     = "BIN_EXEC: stdin_file has insecure mode"

cwdField :: Value -> Maybe Text
cwdField v = case parseMaybe (withObject "in" (.:? "cwd")) v :: Maybe (Maybe Text) of
  Just (Just t) -> Just t
  _             -> Nothing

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

cwdEscapeErr :: PathError -> Text
cwdEscapeErr (PathEscapesWorkspace _) = "BIN_EXEC: cwd escapes the workspace"
cwdEscapeErr (PathIsBlocked _)        = "BIN_EXEC: cwd touches a blocked location"
cwdEscapeErr (PathDoesNotExist _)     = "BIN_EXEC: cwd does not exist"
cwdEscapeErr (PathInsecureMode _)     = "BIN_EXEC: cwd has insecure mode"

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
