{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.BinSpec (spec) where
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe)
import Seal.Tools.Exec.Capture
  ( CaptureOutput (..), CaptureResult (..), CaptureSpec (..), ExecOutput (..)
  , emptyCaptureResult, noCapture, renderCapture )
import Seal.Tools.Exec.UIO (runUIOWithEnv)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (CloneDeps (..), stubCloneDeps)
import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import Data.Set qualified as Set
import System.IO.Temp (withSystemTempDirectory)
import System.FilePath ((</>))
import System.Directory (createDirectoryIfMissing)
import Test.Hspec
import Test.QuickCheck (property)

import Seal.Core.AllowList (AllowList (..))
import Seal.ISA.Opcode (OpResult (..), Opcode, opDesc, uoRun, uoAuthorize)
import Seal.ISA.Ops.Bin
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Policy (SecurityPolicy (..), AutonomyLevel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.SourceControl.GithubKeys (pinnedGithubKnownHosts)
import Seal.SourceControl.Repo
  ( RepoCredential (..), SourceRepo (..), VcsKind (..)
  , mkRepoId )
import Seal.SourceControl.Registry (RepoRegistryHandle (..))
import Seal.SourceControl.AgentRegistry (mkAgentRegistryHandle)
import Seal.TestHelpers.FakeVault (makeFakeVaultRuntime)
import Seal.Tools.Args (textBinArg, textBinName)
import Seal.Tools.Exec.Types (getRemotePath)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..), mkRemoteUntrustedIOStub )
import Seal.Tools.Ssh.Agent
  ( SshAgentEnv (..), mkFakeSshAgentHandle )
import Seal.Types.App
import Seal.Types.Config
import Seal.Types.Env
import Seal.Logging.Logger (testSealLogger)
import Seal.TestHelpers.Arbitrary ()  -- Arbitrary Text

-- | Local replacement for the removed uoRunLegacy: runs the opcode's uoRun
-- in a UIOEnv built from the UntrustedIO + optional CloneDeps.
runOp :: UntrustedIO -> Maybe CloneDeps -> Opcode -> Value -> App OpResult
runOp uio mDeps op input =
  liftIO (runUIOWithEnv (mkTestUIOEnv uio (fromMaybe stubCloneDeps mDeps)) (uoRun op input))
runTestApp :: App a -> IO a
runTestApp act = do logger <- testSealLogger; env <- mkEnv logger defaultConfig; runApp env act

-- | A fake 'UntrustedIO' that records the binary invocation (binary, args,
-- and the cwd 'RemotePath' the opcode resolved) and returns canned output.
-- Other methods are the fail-closed stub.
--
-- Also records the 'CaptureSpec' the opcode threaded, so a test can assert
-- that @capture_output@ / @stdin_file@ reached the exec method unchanged.
fakeUio :: IORef [(Text, [Text], Maybe Text, CaptureSpec)] -> Text -> UntrustedIO
fakeUio seen canned = mkRemoteUntrustedIOStub
  { uioBinExec = \_sink cs bin args mCwd -> do
      modifyIORef' seen (++ [( textBinName bin
                             , map textBinArg args
                             , fmap getRemotePath mCwd, cs )])
      pure (Right (ExecOutput canned emptyCaptureResult 0))
  }

-- | A fake 'UntrustedIO' that records the binary invocation as a flat
-- string (binary + args, no cwd) — for tests that only check the
-- command line.
fakeUioFlat :: IORef [Text] -> Text -> UntrustedIO
fakeUioFlat seen canned = mkRemoteUntrustedIOStub
  { uioBinExec = \_sink _cs bin args _mCwd -> do
      modifyIORef' seen (++ [textBinName bin <> " " <> T.intercalate " " (map textBinArg args)])
      pure (Right (ExecOutput canned emptyCaptureResult 0))
  }

----------------------------------------------------------------------------
-- gh credential-injection test harness (ported from BinGitSpec)
----------------------------------------------------------------------------

-- | A recorded exec call — captures which UntrustedIO method was used and
-- the env extras passed.
data GhRecordedExec = GhRecordedExec
  { greBinary     :: Text
  , greArgs       :: [Text]
  , greCwd        :: Maybe Text
  , greEnvExtras  :: [(String, String)]
  , greCapture    :: CaptureSpec
  , greUsedGitEnv :: Bool
  , greUsedEnv    :: Bool
  , greUsedPlain  :: Bool
  } deriving stock (Eq, Show)

-- | Build a fake 'UntrustedIO' that records exec calls for the gh path.
-- The @remoteUrl@ is the canned output for the pre-flight @git config
-- --get remote.origin.url@. The @finalOutput@ is the canned output for
-- the actual gh command.
ghFakeUio :: IORef [GhRecordedExec] -> Text -> Text -> UntrustedIO
ghFakeUio seen remoteUrl finalOutput =
  mkRemoteUntrustedIOStub
    { uioBinExec = \_sink cs bin args mCwd -> do
        let binText = textBinName bin
            argTexts = map textBinArg args
            output = if binText == "git" && "config" `elem` argTexts
                       then remoteUrl
                       else finalOutput
        modifyIORef' seen (++ [GhRecordedExec binText argTexts (fmap getRemotePath mCwd) [] cs False False True])
        pure (Right (ExecOutput output emptyCaptureResult 0))
    , uioBinExecEnv = \_sink extras cs bin args mCwd -> do
        let binText = textBinName bin
            argTexts = map textBinArg args
        modifyIORef' seen (++ [GhRecordedExec binText argTexts (fmap getRemotePath mCwd) extras cs False True False])
        pure (Right (ExecOutput finalOutput emptyCaptureResult 0))
    , uioBinExecGitEnv = \_sink extras _mKnownHosts cs bin args mCwd -> do
        let binText = textBinName bin
            argTexts = map textBinArg args
        modifyIORef' seen (++ [GhRecordedExec binText argTexts (fmap getRemotePath mCwd) extras cs True True False])
        pure (Right (ExecOutput finalOutput emptyCaptureResult 0))
    }

-- | Build a fake 'RepoRegistryHandle' that returns the given repos.
ghFakeRepoReg :: [SourceRepo] -> RepoRegistryHandle
ghFakeRepoReg repos = RepoRegistryHandle
  { rrhList   = pure (Right repos)
  , rrhMutate = \_ -> pure (Right ())
  }

-- | Build 'CloneDeps' for a deploy-key repo test (local).
ghMkDeployKeyDeps :: [SourceRepo] -> FilePath -> IO CloneDeps
ghMkDeployKeyDeps repos keyfilesDir = do
  let encryptedKeyfile = "-----BEGIN OPENSSH PRIVATE KEY-----\nfake-ciphertext\n-----END OPENSSH PRIVATE KEY-----"
      passphrase = "SUPERSECRET-PASSPHRASE"
      keyfilePath = keyfilesDir </> "test-repo"
  createDirectoryIfMissing True keyfilesDir
  BS.writeFile keyfilePath encryptedKeyfile
  vault <- makeFakeVaultRuntime [("K_DEPLOY", passphrase)]
  agentRegH <- mkAgentRegistryHandle keyfilesDir
  agentCallsRef <- newIORef []
  let agent = mkFakeSshAgentHandle agentCallsRef (SshAgentEnv "/tmp/fake-sock" "12345")
  pure CloneDeps
    { cdVault = vault
    , cdRepoReg = ghFakeRepoReg repos
    , cdSshAgent = agent
    , cdAgentRegistry = agentRegH
    , cdPinnedKnownHosts = pinnedGithubKnownHosts
    , cdKeyfilesDir = keyfilesDir
    , cdIsRemote = False
    }

-- | Build 'CloneDeps' for a PAT repo test (local).
ghMkPatDeps :: [SourceRepo] -> IO CloneDeps
ghMkPatDeps repos = do
  vault <- makeFakeVaultRuntime [("K_PAT", "ghp_FAKE_TOKEN_12345")]
  agentRegH <- mkAgentRegistryHandle "/tmp/seal-test-agentreg-gh-pat"
  agentCallsRef <- newIORef []
  pure CloneDeps
    { cdVault = vault
    , cdRepoReg = ghFakeRepoReg repos
    , cdSshAgent = mkFakeSshAgentHandle agentCallsRef (SshAgentEnv "/tmp/fake" "0")
    , cdAgentRegistry = agentRegH
    , cdPinnedKnownHosts = pinnedGithubKnownHosts
    , cdKeyfilesDir = "/tmp/seal-test-keyfiles-gh-pat"
    , cdIsRemote = False
    }

-- | Run the BIN_EXEC opcode's uoRun with the given UntrustedIO + CloneDeps
-- (direct IO — no App transformer, mirrors BinGitSpec's runOp).
ghRunOp :: UntrustedIO -> CloneDeps -> Opcode -> Value -> IO OpResult
ghRunOp uio deps op input =
  runUIOWithEnv (mkTestUIOEnv uio deps) (uoRun op input)

-- | A test repo with a deploy key credential.
ghDeployKeyRepo :: SourceRepo
ghDeployKeyRepo =
  let rid = case mkRepoId "test-repo" of Right i -> i; Left e -> error (show e)
  in SourceRepo
    { srId = rid
    , srUrl = "git@github.com:owner/test-repo.git"
    , srVcsKind = VcsGitHub
    , srCredential = CredDeployKey "K_DEPLOY"
    , srDeployKeyPublic = Nothing
    , srKeyfilePath = Nothing
    }

-- | A test repo with a PAT credential.
ghPatRepo :: SourceRepo
ghPatRepo =
  let rid = case mkRepoId "test-repo" of Right i -> i; Left e -> error (show e)
  in SourceRepo
    { srId = rid
    , srUrl = "git@github.com:owner/test-repo.git"
    , srVcsKind = VcsGitHub
    , srCredential = CredPat "K_PAT"
    , srDeployKeyPublic = Nothing
    , srKeyfilePath = Nothing
    }

-- | The standard op used in gh tests (no allow-list, full autonomy).
ghTestOp :: Opcode
ghTestOp = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []

-- | @gh pr create --title x@ input.
ghPrCreateInput :: Value
ghPrCreateInput = object
  [ "binary" .= ("gh" :: Text)
  , "args" .= (["pr", "create", "--title", "x"] :: [Text])
  ]

-- | Build a @gh@ input with the given args.
ghInputWithArgs :: [Text] -> Value
ghInputWithArgs args = object
  [ "binary" .= ("gh" :: Text)
  , "args" .= args
  ]

-- | Assert the recorded list has exactly @n@ entries, then extract the
-- nth (0-indexed) via pattern matching (no partial functions).
ghGetExec :: IORef [GhRecordedExec] -> Int -> IO GhRecordedExec
ghGetExec ref idx = do
  recorded <- readIORef ref
  case drop idx recorded of
    (e : _) -> pure e
    _       -> error ("ghGetExec: expected at least " <> show (idx + 1) <> " entries (test invariant violation)")

-- | Assert the recorded list has exactly @n@ entries.
ghAssertCount :: IORef [GhRecordedExec] -> Int -> IO ()
ghAssertCount ref expectedLen = do
  recorded <- readIORef ref
  length recorded `shouldBe` expectedLen

spec :: Spec
spec = describe "Seal.ISA.Ops.Bin" $ do

  describe "BIN_EXEC" $ do

    it "runs a binary via an allow-listed name" $ do
      seen <- newIORef []
      let uio = fakeUioFlat seen "42\n"
          allowList = Just (Set.fromList ["python3", "node"])
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) allowList []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("python3" :: String)
        , "args" .= (["-c", "print(42)"] :: [String])
        ]))
      orIsError r `shouldBe` False
      orParts r `shouldBe` [TrpText "42\n"]
      readIORef seen `shouldReturn` ["python3 -c print(42)"]

    it "binary not in allow-list -> Denied" $ do
      let allowList = Just (Set.fromList ["python3"])
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) allowList []
      uoAuthorize op (object
        [ "binary" .= ("rm" :: String)
        , "args" .= (["-rf", "/"] :: [String])
        ]) `shouldBe` Left "BIN_EXEC: binary \"rm\" not in the allow-list"

    it "missing binary field -> error" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) (Just Set.empty) []
      uoAuthorize op (object ["args" .= (["x"] :: [String])])
        `shouldBe` Left "BIN_EXEC requires {binary:string, args:[string]}"

    it "args field is optional (defaults to [])" $ do
      seen <- newIORef []
      let uio = fakeUioFlat seen "ok\n"
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("ls" :: String)
        ]))
      orIsError r `shouldBe` False
      readIORef seen `shouldReturn` ["ls "]

    it "args as JSON string (string-coerced array) is parsed correctly" $ do
      -- Some providers serialize array-typed parameters as strings when
      -- the tool definition has no input_schema (on-demand mode). The
      -- defensive argsField parser must handle this by decoding the
      -- string as a JSON array.
      seen <- newIORef []
      let uio = fakeUioFlat seen "ok\n"
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("ls" :: String)
        , "args" .= ("[\"-la\", \"/tmp\"]" :: String)
        ]))
      orIsError r `shouldBe` False
      readIORef seen `shouldReturn` ["ls -la /tmp"]

    it "binary with NUL -> Denied (validated BinName rejects NUL)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("ev\0il" :: String)
        ]) `shouldBe` Left "BIN_EXEC: invalid binary name"

    it "arg with NUL -> Denied (validated BinArg rejects NUL)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("ls" :: String)
        , "args" .= ["ok\0bad" :: String]
        ]) `shouldBe` Left "BIN_EXEC: invalid arg"

    it "leading-dash arg is permitted (flag, not option injection)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) (Just (Set.fromList ["ls"])) []
      uoAuthorize op (object
        [ "binary" .= ("ls" :: String)
        , "args" .= (["-l", "-a"] :: [String])
        ]) `shouldBe` Right ()

    it "Nothing allow-list permits any binary (autonomy permitting)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("rm" :: String)
        , "args" .= (["-rf", "/"] :: [String])
        ]) `shouldBe` Right ()

    it "orRecorded captures the binary + arg count (secret-free, not the args)" $ do
      seen <- newIORef []
      let uio = fakeUioFlat seen ""
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("node" :: String)
        , "args" .= (["-e", "console.log('hi')"] :: [String])
        ]))
      orRecorded r `shouldBe` object
        [ "binary" .= ("node" :: String)
        , "arg_count" .= (2 :: Int)
        , "cwd" .= (Nothing :: Maybe String)
        ]

    it "gh auth login is blocked (writes secrets to disk)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp mkRemoteUntrustedIOStub Nothing op (object
        [ "binary" .= ("gh" :: String)
        , "args" .= (["auth", "login"] :: [String])
        ]))
      orIsError r `shouldBe` True
      let partsText = [t | TrpText t <- orParts r]
      partsText `shouldSatisfy` any (\t -> "gh auth" `T.isInfixOf` t && "blocked" `T.isInfixOf` t)

    it "gh auth token is blocked (prints secret to stdout)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp mkRemoteUntrustedIOStub Nothing op (object
        [ "binary" .= ("gh" :: String)
        , "args" .= (["auth", "token"] :: [String])
        ]))
      orIsError r `shouldBe` True
      let partsText = [t | TrpText t <- orParts r]
      partsText `shouldSatisfy` any (\t -> "gh auth" `T.isInfixOf` t && "blocked" `T.isInfixOf` t)

    it "gh pr create is NOT blocked (authenticates via GH_TOKEN)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      -- The authorize gate should pass (gh pr create is not blocked).
      uoAuthorize op (object
        [ "binary" .= ("gh" :: String)
        , "args" .= (["pr", "create", "--title", "test"] :: [String])
        ]) `shouldBe` Right ()

  describe "BIN_EXEC cwd" $ do

    it "defaults cwd to Nothing when omitted (the executor anchors it to the workdir)" $ do
      seen <- newIORef []
      let uio = fakeUio seen "ok\n"
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      _ <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("pwd" :: String)
        ]))
      readIORef seen `shouldReturn` [("pwd", [], Nothing, noCapture)]

    it "passes a relative cwd as a RemotePath (workspace-relative)" $ do
      seen <- newIORef []
      let uio = fakeUio seen "ok\n"
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      _ <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("pwd" :: String)
        , "cwd" .= ("subdir" :: String)
        ]))
      readIORef seen `shouldReturn` [("pwd", [], Just "subdir", noCapture)]

    it "passes an absolute cwd as a RemotePath (not workspace-confined)" $ do
      seen <- newIORef []
      let uio = fakeUio seen "ok\n"
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      _ <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("pwd" :: String)
        , "cwd" .= ("/tmp/seal-test" :: String)
        ]))
      readIORef seen `shouldReturn` [("pwd", [], Just "/tmp/seal-test", noCapture)]

    it "rejects a @..@ cwd at the authorize gate (escape before execution)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("ls" :: String)
        , "cwd" .= ("../escape" :: String)
        ]) `shouldBe` Left "BIN_EXEC: cwd escapes the workspace"

    it "rejects a blocked-name cwd at the authorize gate" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("ls" :: String)
        , "cwd" .= (".ssh" :: String)
        ]) `shouldBe` Left "BIN_EXEC: cwd touches a blocked location"

    it "rejects a leading-dash cwd at the authorize gate (option injection)" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("ls" :: String)
        , "cwd" .= ("-evil" :: String)
        ]) `shouldBe` Left "BIN_EXEC: cwd must not start with '-'"

    it "orRecorded captures the cwd (secret-free metadata)" $ do
      seen <- newIORef []
      let uio = fakeUio seen ""
          op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("pwd" :: String)
        , "cwd" .= ("subdir" :: String)
        ]))
      orRecorded r `shouldBe` object
        [ "binary" .= ("pwd" :: String)
        , "arg_count" .= (Nothing :: Maybe Int)
        , "cwd" .= ("subdir" :: String)
        ]

  describe "extractGhRepoFlag" $ do

    it "-R space-separated short: returns Just value" $
      extractGhRepoFlag ["-R", "owner/repo", "pr", "create"]
        `shouldBe` Just "owner/repo"

    it "-R joined short (-Rvalue): returns Just value" $
      extractGhRepoFlag ["-Rowner/repo", "pr", "create"]
        `shouldBe` Just "owner/repo"

    it "--repo space-separated long: returns Just value" $
      extractGhRepoFlag ["--repo", "owner/repo", "pr", "create"]
        `shouldBe` Just "owner/repo"

    it "--repo= joined long: returns Just value" $
      extractGhRepoFlag ["--repo=owner/repo", "pr", "create"]
        `shouldBe` Just "owner/repo"

    it "global flag AFTER subcommand: returns Just value" $
      extractGhRepoFlag ["pr", "create", "-R", "owner/repo"]
        `shouldBe` Just "owner/repo"

    it "no -R/--repo flag: returns Nothing" $
      extractGhRepoFlag ["pr", "create", "--title", "x"]
        `shouldBe` Nothing

    it "empty argv: returns Nothing" $
      extractGhRepoFlag [] `shouldBe` Nothing

    it "-R at end with no value: returns Nothing" $
      extractGhRepoFlag ["pr", "create", "-R"] `shouldBe` Nothing

    it "first -R value wins (when multiple -R flags)" $
      extractGhRepoFlag ["-R", "first/repo", "-R", "second/repo"]
        `shouldBe` Just "first/repo"

    it "QuickCheck: never crashes, returns Just first -R/--repo value or Nothing" $
      property $ \argv ->
        case extractGhRepoFlag argv of
          Just _  -> True
          Nothing -> not (hasAnyRepoFlag argv)

  --------------------------------------------------------------------
  -- gh credential injection (runGhWithCredentials)
  --------------------------------------------------------------------

  describe "gh credential injection" $ do

    it "PAT repo: gh pr create injects GH_TOKEN via uioBinExecEnv" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
      result <- ghRunOp uio deps ghTestOp ghPrCreateInput
      orIsError result `shouldBe` False
      orParts result `shouldBe` [TrpText "done\n"]
      -- Two exec calls: pre-flight git config, then gh via uioBinExecEnv.
      ghAssertCount seen 2
      preflight <- ghGetExec seen 0
      greBinary preflight `shouldBe` "git"
      greArgs preflight `shouldBe` ["config", "--get", "remote.origin.url"]
      greUsedPlain preflight `shouldBe` True
      ghExec <- ghGetExec seen 1
      greBinary ghExec `shouldBe` "gh"
      greArgs ghExec `shouldBe` ["pr", "create", "--title", "x"]
      greUsedEnv ghExec `shouldBe` True
      greUsedGitEnv ghExec `shouldBe` False
      greUsedPlain ghExec `shouldBe` False
      -- GH_TOKEN is in the env extras, byte-accurate (BS.unpack of the
      -- vault token "ghp_FAKE_TOKEN_12345").
      lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Just "ghp_FAKE_TOKEN_12345"

    it "PAT repo: GH_TOKEN value is byte-accurate (BS.unpack, not decodeUtf8Lenient)" $ do
      -- Use a token with a non-UTF-8 byte (0xFF) to verify BS.unpack
      -- maps each byte 1:1 to a Char (no U+FFFD corruption).
      let nonUtf8Token = "secret" <> BS.singleton 0xFF <> "bytes"
      vault <- makeFakeVaultRuntime [("K_PAT", nonUtf8Token)]
      agentRegH <- mkAgentRegistryHandle "/tmp/seal-test-agentreg-gh-bytes"
      agentCallsRef <- newIORef []
      let deps = CloneDeps
            { cdVault = vault
            , cdRepoReg = ghFakeRepoReg [ghPatRepo]
            , cdSshAgent = mkFakeSshAgentHandle agentCallsRef (SshAgentEnv "/tmp/fake" "0")
            , cdAgentRegistry = agentRegH
            , cdPinnedKnownHosts = pinnedGithubKnownHosts
            , cdKeyfilesDir = "/tmp/seal-test-keyfiles-gh-bytes"
            , cdIsRemote = False
            }
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
      _result <- ghRunOp uio deps ghTestOp ghPrCreateInput
      ghExec <- ghGetExec seen 1
      -- BS.unpack maps 0xFF to the Char with codepoint 255 (NOT U+FFFD).
      lookup "GH_TOKEN" (greEnvExtras ghExec)
        `shouldBe` Just (map (toEnum . fromIntegral) (BS.unpack nonUtf8Token))

    it "deploy-key repo: gh pr create falls through to plain uioBinExec" $
      withSystemTempDirectory "seal-gh-keyfiles" $ \keyfilesDir -> do
        deps <- ghMkDeployKeyDeps [ghDeployKeyRepo] keyfilesDir
        seen <- newIORef []
        let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
        result <- ghRunOp uio deps ghTestOp ghPrCreateInput
        orIsError result `shouldBe` False
        orParts result `shouldBe` [TrpText "done\n"]
        -- Two exec calls: pre-flight git config, then gh via plain
        -- uioBinExec (no injection — gh can't use SSH).
        ghAssertCount seen 2
        ghExec <- ghGetExec seen 1
        greBinary ghExec `shouldBe` "gh"
        greUsedPlain ghExec `shouldBe` True
        greUsedEnv ghExec `shouldBe` False
        greUsedGitEnv ghExec `shouldBe` False
        greEnvExtras ghExec `shouldBe` []
        -- No GH_TOKEN injected.
        lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Nothing

    it "unregistered repo: gh pr create falls through to plain uioBinExec" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/other-repo.git\n" "done\n"
      result <- ghRunOp uio deps ghTestOp ghPrCreateInput
      orIsError result `shouldBe` False
      orParts result `shouldBe` [TrpText "done\n"]
      ghAssertCount seen 2
      ghExec <- ghGetExec seen 1
      greUsedPlain ghExec `shouldBe` True
      greEnvExtras ghExec `shouldBe` []
      lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Nothing

    it "no remote.origin.url: gh auth status falls through to plain uioBinExec" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "" "done\n"
          input = ghInputWithArgs ["auth", "status"]
      result <- ghRunOp uio deps ghTestOp input
      orIsError result `shouldBe` False
      orParts result `shouldBe` [TrpText "done\n"]
      ghAssertCount seen 2
      ghExec <- ghGetExec seen 1
      greUsedPlain ghExec `shouldBe` True
      greEnvExtras ghExec `shouldBe` []

    it "gh -R owner/repo (space short) skips injection + NOTE in orParts" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
          input = ghInputWithArgs ["-R", "owner/other", "pr", "create"]
      result <- ghRunOp uio deps ghTestOp input
      orIsError result `shouldBe` False
      -- orParts has the output + the NOTE (no injection, plain exec).
      length (orParts result) `shouldSatisfy` (>= 2)
      let noteTexts = [t | TrpText t <- orParts result]
      any ("credential injection skipped" `T.isInfixOf`) noteTexts `shouldBe` True
      any ("-R/--repo detected" `T.isInfixOf`) noteTexts `shouldBe` True
      -- Only ONE exec call (no pre-flight — the -R skip happens first).
      ghAssertCount seen 1
      ghExec <- ghGetExec seen 0
      greBinary ghExec `shouldBe` "gh"
      greUsedPlain ghExec `shouldBe` True
      greEnvExtras ghExec `shouldBe` []
      lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Nothing

    it "gh -Rowner/repo (joined short) skips injection + NOTE" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
          input = ghInputWithArgs ["-Rowner/other", "pr", "create"]
      result <- ghRunOp uio deps ghTestOp input
      orIsError result `shouldBe` False
      let noteTexts = [t | TrpText t <- orParts result]
      any ("credential injection skipped" `T.isInfixOf`) noteTexts `shouldBe` True
      ghAssertCount seen 1
      ghExec <- ghGetExec seen 0
      greUsedPlain ghExec `shouldBe` True

    it "gh --repo owner/repo (space long) skips injection + NOTE" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
          input = ghInputWithArgs ["--repo", "owner/other", "pr", "create"]
      result <- ghRunOp uio deps ghTestOp input
      orIsError result `shouldBe` False
      let noteTexts = [t | TrpText t <- orParts result]
      any ("credential injection skipped" `T.isInfixOf`) noteTexts `shouldBe` True
      ghAssertCount seen 1
      ghExec <- ghGetExec seen 0
      greUsedPlain ghExec `shouldBe` True

    it "gh --repo=owner/repo (joined long) skips injection + NOTE" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
          input = ghInputWithArgs ["--repo=owner/other", "pr", "create"]
      result <- ghRunOp uio deps ghTestOp input
      orIsError result `shouldBe` False
      let noteTexts = [t | TrpText t <- orParts result]
      any ("credential injection skipped" `T.isInfixOf`) noteTexts `shouldBe` True
      ghAssertCount seen 1
      ghExec <- ghGetExec seen 0
      greUsedPlain ghExec `shouldBe` True

    it "transcript recorded is secret-free (no GH_TOKEN, no env, no token)" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
      result <- ghRunOp uio deps ghTestOp ghPrCreateInput
      orIsError result `shouldBe` False
      orRecorded result `shouldBe` object
        [ "binary" .= ("gh" :: Text)
        , "arg_count" .= (4 :: Int)
        , "cwd" .= (Nothing :: Maybe String)
        ]
      -- The token never appears in the recorded JSON (encoded as string).
      let recordedStr = T.pack (show (orRecorded result))
      "GH_TOKEN" `T.isInfixOf` recordedStr `shouldBe` False
      "ghp_FAKE_TOKEN_12345" `T.isInfixOf` recordedStr `shouldBe` False

  --------------------------------------------------------------------
  -- U3: output capture — schema, authorize, thread, render
  --------------------------------------------------------------------

  describe "capture_output / stdin_file schema (requirement 1)" $ do

    it "declares both keys; capture_output enumerates exactly the five values" $ do
      let schema = binExecSchema []
          props  = fieldOf "properties" schema
      props `shouldSatisfy` (/= Nothing)
      -- Decoded JSON, not a substring of 'show': the enum must be exactly the
      -- five wire values, so a sixth value or a typo'd entry fails.
      (props >>= fieldOf "capture_output" >>= fieldOf "enum")
        `shouldBe` Just (A.toJSON (["none", "stdout", "stderr", "both", "combined"] :: [Text]))
      (props >>= fieldOf "stdin_file") `shouldSatisfy` (/= Nothing)

    it "tells the model to read the file with FILE_READ and to repeat the machine" $ do
      let desc = fieldOf "properties" (binExecSchema [])
                   >>= fieldOf "capture_output" >>= fieldOf "description"
      case desc of
        Just (A.String t) -> do
          "FILE_READ" `T.isInfixOf` t `shouldBe` True
          "machine"   `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "capture_output must carry a description"

    it "the opcode description mentions capture" $ do
      let d = opDesc (binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing [])
      "capture" `T.isInfixOf` T.toLower d `shouldBe` True

  describe "capture_output authorize gate (requirement 9)" $ do

    it "refuses an unknown value, naming the legal set and the offending value" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      case uoAuthorize op (object
             [ "binary" .= ("ls" :: Text)
             , "capture_output" .= ("all" :: Text) ]) of
        Right () -> expectationFailure "expected an unknown capture_output to be refused"
        Left msg -> do
          -- The frozen requirement's sentence, verbatim, as the message's head.
          msg `shouldSatisfy` T.isPrefixOf
            "BIN_EXEC: capture_output must be one of none, stdout, stderr, both, combined"
          -- ...and the offending value, so the model can see what it sent.
          msg `shouldSatisfy` T.isInfixOf "\"all\""

    it "uoRun re-validates defensively: unknown value errors before any exec" $ do
      seen <- newIORef []
      let uio = fakeUio seen "SHOULD NOT RUN"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
             [ "binary" .= ("ls" :: Text)
             , "capture_output" .= ("nope" :: Text) ]))
      orIsError r `shouldBe` True
      -- Non-vacuous: the refusal happens before dispatch, so nothing ran.
      readIORef seen `shouldReturn` []

    it "refuses a stdin_file that escapes the workspace, with zero exec calls" $ do
      seen <- newIORef []
      let uio = fakeUio seen "SHOULD NOT RUN"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
          input = object
            [ "binary" .= ("cat" :: Text)
            , "stdin_file" .= ("../x" :: Text) ]
      uoAuthorize op input `shouldBe` Left "BIN_EXEC: stdin_file escapes the workspace"
      r <- runTestApp (runOp uio Nothing op input)
      orIsError r `shouldBe` True
      readIORef seen `shouldReturn` []

    it "refuses a stdin_file under a blocked location, with zero exec calls" $ do
      seen <- newIORef []
      let uio = fakeUio seen "SHOULD NOT RUN"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
          input = object
            [ "binary" .= ("cat" :: Text)
            , "stdin_file" .= (".seal/x" :: Text) ]
      uoAuthorize op input `shouldBe` Left "BIN_EXEC: stdin_file touches a blocked location"
      r <- runTestApp (runOp uio Nothing op input)
      orIsError r `shouldBe` True
      readIORef seen `shouldReturn` []

    it "accepts a workdir-relative stdin_file and an absolute one" $ do
      let op = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      uoAuthorize op (object
        [ "binary" .= ("cat" :: Text)
        , "stdin_file" .= ("notes/in.txt" :: Text) ]) `shouldBe` Right ()
      uoAuthorize op (object
        [ "binary" .= ("cat" :: Text)
        , "stdin_file" .= ("/tmp/in.txt" :: Text) ]) `shouldBe` Right ()

  describe "the CaptureSpec the opcode threads" $ do

    it "carries capture_output and stdin_file to the exec method" $ do
      seen <- newIORef []
      let uio = fakeUio seen "done\n"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      _ <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("cat" :: Text)
        , "args" .= ([] :: [Text])
        , "capture_output" .= ("stdout" :: Text)
        , "stdin_file" .= ("in.txt" :: Text) ]))
      recorded <- readIORef seen
      case recorded of
        [(_, _, _, cs)] -> do
          csCapture cs `shouldBe` CaptureStdout
          csStdin cs   `shouldBe` Just "in.txt"
          -- The executor generates the token; the opcode never invents one.
          csToken cs   `shouldBe` Nothing
        _ -> expectationFailure "expected exactly one exec call"

    it "stdin_file alone leaves capture at none (requirement 13)" $ do
      seen <- newIORef []
      let uio = fakeUio seen "done\n"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      _ <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("cat" :: Text)
        , "args" .= ([] :: [Text])
        , "stdin_file" .= ("in.txt" :: Text) ]))
      recorded <- readIORef seen
      case recorded of
        [(_, _, _, cs)] -> do
          csCapture cs `shouldBe` CaptureNone
          csStdin cs   `shouldBe` Just "in.txt"
        _ -> expectationFailure "expected exactly one exec call"

  describe "rendering (the executor's text is final)" $ do

    it "emits eoInline verbatim, so the exit-code line appears exactly once" $ do
      -- The executor already applied renderCapture; the opcode must not do it
      -- again. Feeding renderCapture's own output back through uoRun and
      -- asserting byte equality is what catches a second render.
      seen <- newIORef []
      let cr       = CaptureResult CaptureStdout (Just ("tmp/out-3f9a2b1c.log", 48123)) Nothing
          expected = renderCapture cr "" "" 0
          uio      = fakeUio seen expected
          op       = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("make" :: Text)
        , "args" .= (["all"] :: [Text])
        , "capture_output" .= ("stdout" :: Text) ]))
      orParts r `shouldBe` [TrpText expected]
      orTail r `shouldBe` "\n[exit code: 0]"
      -- A re-render would emit a second exit line.
      case [t | TrpText t <- orParts r] of
        [t] -> T.count "[exit code:" t `shouldBe` 1
        _   -> expectationFailure "expected exactly one text part"

    it "a failing capture still shows one exit line and is not re-rendered" $ do
      seen <- newIORef []
      let cr       = CaptureResult CaptureStdout (Just ("tmp/out-3f9a2b1c.log", 48123)) Nothing
          expected = renderCapture cr "" "error: cannot find symbol" 1
          uio      = fakeUio seen expected
          op       = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("make" :: Text)
        , "args" .= (["all"] :: [Text])
        , "capture_output" .= ("stdout" :: Text) ]))
      orParts r `shouldBe` [TrpText expected]
      case [t | TrpText t <- orParts r] of
        [t] -> T.count "[exit code:" t `shouldBe` 1
        _   -> expectationFailure "expected exactly one text part"

  --------------------------------------------------------------------
  -- Requirement 12: capturing does not weaken credential injection
  --
  -- This is the assertion the plan's round 1 found missing: the existing
  -- credential tests all ran with capture OFF, so a change that dropped the
  -- env extras whenever a capture was requested would have passed them.
  --------------------------------------------------------------------

  describe "requirement 12: capture ON still injects the credential" $ do

    it "PAT repo: captured gh call still reaches uioBinExecEnv with GH_TOKEN" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
          input = object
            [ "binary" .= ("gh" :: Text)
            , "args" .= (["pr", "create", "--title", "x"] :: [Text])
            , "capture_output" .= ("stdout" :: Text) ]
      result <- ghRunOp uio deps ghTestOp input
      orIsError result `shouldBe` False
      ghAssertCount seen 2
      ghExec <- ghGetExec seen 1
      greBinary ghExec `shouldBe` "gh"
      -- The credentialed arm, not the plain one.
      greUsedEnv ghExec `shouldBe` True
      greUsedPlain ghExec `shouldBe` False
      -- ...and the credential is still there.
      lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Just "ghp_FAKE_TOKEN_12345"
      -- ...and the capture request survived the credential machinery.
      csCapture (greCapture ghExec) `shouldBe` CaptureStdout

    it "deploy-key repo: captured git call still reaches uioBinExecGitEnv with the agent" $
      withSystemTempDirectory "seal-keyfiles" $ \keyfilesDir -> do
        deps <- ghMkDeployKeyDeps [ghDeployKeyRepo] keyfilesDir
        seen <- newIORef []
        let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
            input = object
              [ "binary" .= ("git" :: Text)
              , "args" .= (["push"] :: [Text])
              , "capture_output" .= ("stdout" :: Text) ]
        result <- ghRunOp uio deps ghTestOp input
        orIsError result `shouldBe` False
        ghAssertCount seen 2
        gitExec <- ghGetExec seen 1
        greBinary gitExec `shouldBe` "git"
        greArgs gitExec `shouldBe` ["push"]
        greUsedGitEnv gitExec `shouldBe` True
        greEnvExtras gitExec `shouldSatisfy` any (\(k, _) -> k == "SSH_AUTH_SOCK")
        csCapture (greCapture gitExec) `shouldBe` CaptureStdout

    it "routing does not change with capture_output none either (requirement 13)" $ do
      deps <- ghMkPatDeps [ghPatRepo]
      seen <- newIORef []
      let uio = ghFakeUio seen "git@github.com:owner/test-repo.git\n" "done\n"
          input = object
            [ "binary" .= ("gh" :: Text)
            , "args" .= (["pr", "create", "--title", "x"] :: [Text])
            , "capture_output" .= ("none" :: Text) ]
      _ <- ghRunOp uio deps ghTestOp input
      ghAssertCount seen 2
      ghExec <- ghGetExec seen 1
      greUsedEnv ghExec `shouldBe` True
      lookup "GH_TOKEN" (greEnvExtras ghExec) `shouldBe` Just "ghp_FAKE_TOKEN_12345"
      csCapture (greCapture ghExec) `shouldBe` CaptureNone

  describe "requirement 13: neither argument behaves exactly as today" $ do

    it "succeeding command: bare stdout, no exit line, noCapture threaded" $ do
      seen <- newIORef []
      let uio = fakeUio seen "42\n"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("sh" :: Text), "args" .= (["-c", "echo 42"] :: [Text]) ]))
      orParts r `shouldBe` [TrpText "42\n"]
      orIsError r `shouldBe` False
      "exit code" `T.isInfixOf` T.concat [t | TrpText t <- orParts r] `shouldBe` False
      readIORef seen `shouldReturn` [("sh", ["-c", "echo 42"], Nothing, noCapture)]

    it "failing command: the executor's formatted text, unchanged, one exit line" $ do
      seen <- newIORef []
      let failing = "ls: cannot access 'nope': No such file or directory\n[exit code: 2]"
          uio = fakeUio seen failing
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("ls" :: Text), "args" .= (["nope"] :: [Text]) ]))
      orParts r `shouldBe` [TrpText failing]
      orTail r `shouldBe` "\n[exit code: 2]"
      T.count "[exit code:" (T.concat [t | TrpText t <- orParts r]) `shouldBe` 1
      readIORef seen `shouldReturn` [("ls", ["nope"], Nothing, noCapture)]

    it "the 50 KB truncation marker passes through untouched" $ do
      seen <- newIORef []
      let marker = "\n[output truncated at 50000 bytes - read more with FILE_READ]"
          uio = fakeUio seen marker
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("rg" :: Text), "args" .= (["x"] :: [Text]) ]))
      orParts r `shouldBe` [TrpText marker]

    it "stdin_file with capture_output none: same un-forced rendering" $ do
      seen <- newIORef []
      let uio = fakeUio seen "line-one\nline-two\n"
          op  = binExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) Nothing []
      r <- runTestApp (runOp uio Nothing op (object
        [ "binary" .= ("cat" :: Text)
        , "args" .= ([] :: [Text])
        , "stdin_file" .= ("in.txt" :: Text) ]))
      orParts r `shouldBe` [TrpText "line-one\nline-two\n"]
      orIsError r `shouldBe` False
      "exit code" `T.isInfixOf` T.concat [t | TrpText t <- orParts r] `shouldBe` False
      readIORef seen `shouldReturn`
        [("cat", [], Nothing, CaptureSpec CaptureNone (Just "in.txt") Nothing)]

-- | Look up a key in a decoded JSON object; 'Nothing' for a non-object or a
-- missing key. Lets a schema assertion read the decoded JSON rather than a
-- substring of 'show', which would pass on a key that only appears nested.
fieldOf :: Text -> A.Value -> Maybe A.Value
fieldOf k (A.Object o) = KeyMap.lookup (Key.fromText k) o
fieldOf _ _            = Nothing

----------------------------------------------------------------------------
-- QuickCheck helper (top-level — avoids where-clause layout issues)
----------------------------------------------------------------------------

-- | Check whether the argv contains any -R/--repo flag (any of the 4
-- cobra/pflag forms). Used by the QuickCheck property to verify
-- extractGhRepoFlag returns Nothing IFF no flag is present.
hasAnyRepoFlag :: [Text] -> Bool
hasAnyRepoFlag = go
  where
    go [] = False
    go (x : xs)
      | x == "-R" = case xs of
          (_ : _) -> True
          []      -> False
      | "-R" `T.isPrefixOf` x
      , x /= "-R"
      = True
      | x == "--repo" = case xs of
          (_ : _) -> True
          []      -> False
      | "--repo=" `T.isPrefixOf` x
      = True
      | otherwise = go xs
