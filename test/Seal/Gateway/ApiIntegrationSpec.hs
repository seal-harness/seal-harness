{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ApiIntegrationSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket)
import Control.Monad (unless)
import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.IORef (readIORef)
import Data.Foldable (toList)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, findExecutable )
import System.Posix.Files (setFileMode)
import System.Environment (lookupEnv, setEnv)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Process (readCreateProcessWithExitCode, proc)
import Test.Hspec

import Seal.Providers.Class
  ( ContentBlock (..), CompletionResponse (..), StopReason (..), Usage (..) )
import Seal.Config.Paths (SealPaths (..))
import Seal.SourceControl.Repo (RepoCredential (..), srUrl)
import Seal.TestHelpers.ApiTestHarness
import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Gateway.API (ApiDeps (..))
import Seal.Gateway.Stream (gatewayFeatures)
import Seal.Gateway.StreamBroker (StreamBroker (..))

spec :: Spec
spec = do
  deployKeySpec
  patSetupRepoSpec
  workdirSkillListSpec
  turnSpec
  healthSpec
  stateSpec
  errorCodeSpec

deployKeySpec :: Spec
deployKeySpec = describe "Seal.Gateway.ApiIntegration (git deploy-key)" $ do
  runApiTest
    (Just DummyRepoConfig
      { drcRepoId = "test-repo"
      , drcCredential = CredDeployKey "seal-deploy-key-passphrase:test-repo"
      })
    testBody

  where
    testBody :: ApiTestEnv -> IO ()
    testBody env = do
      gitExe <- findExecutable "git"
      case gitExe of
        Nothing -> pendingWith "git not available"
        Just _ -> pure ()

      case ateDummyRepo env of
        Nothing -> expectationFailure "expected dummy repo"
        Just dr -> do
          putStrLn ""
          putStrLn "═══════════════════════════════════════════════════"
          putStrLn ("MODE: " <> T.unpack (uemLabel (ateIsRemote env)))
          putStrLn ("BARE REPO: " <> drBareRepoPath dr)
          putStrLn ("KEYFILE: " <> fromMaybe "<none>" (drKeyfilePath dr))
          keyExists <- doesFileExist (fromMaybe "" (drKeyfilePath dr))
          putStrLn ("KEYFILE EXISTS: " <> show keyExists)
          let knownHostsPath = maybe "" takeDirectory (drKeyfilePath dr) </> "known_hosts"
          khExists <- doesFileExist knownHostsPath
          putStrLn ("KNOWN_HOSTS: " <> knownHostsPath <> " (exists=" <> show khExists <> ")")
          putStrLn "VAULT KEY: seal-deploy-key-passphrase:test-repo"
          putStrLn ("REPO URL: " <> T.unpack (srUrl (drRepo dr)))
          let paths = atePaths env
              workdirRoot = spCache paths </> "workdirs"
          putStrLn ("WORKDIR ROOT: " <> workdirRoot)
          let secFile = spHome paths </> "security.toml"
          secExists <- doesFileExist secFile
          putStrLn ("SECURITY.TOML: " <> secFile <> " (exists=" <> show secExists <> ")")
          putStrLn "═══════════════════════════════════════════════════"

          let cloneCmd = T.pack ("git clone " <> drBareRepoPath dr <> " repo")
          setScript env
            [
              CompletionResponse
                [ CbToolUse (ToolCallId "t1") (OpName "SHELL_EXEC")
                    (object ["command" .= cloneCmd])
                ]
                StopToolUse (Usage 0 0)
            , CompletionResponse
                [ CbToolUse (ToolCallId "t2") (OpName "FILE_WRITE")
                    (object
                      [ "path" .= ("repo/foo.txt" :: Text)
                      , "content" .= ("this is a test" :: Text)
                      ])
                ]
                StopToolUse (Usage 0 0)
            , CompletionResponse
                [ CbToolUse (ToolCallId "t3") (OpName "SHELL_EXEC")
                    (object ["command" .= ("cd repo && git config user.email test@seal.local && git config user.name 'Seal Test' && git add foo.txt && git commit -m 'add foo' && git push -u origin HEAD" :: Text)])
                ]
                StopToolUse (Usage 0 0)
            , CompletionResponse [CbText "Pushed successfully"] StopEnd (Usage 0 0)
            ]

          sid <- callApiNewTab env "ollama" "llama3.2"
          putStrLn ("SESSION ID: " <> T.unpack sid)

          (sendSt, sendBody) <- sendMsgToSessionRaw env sid "Clone the repo, add foo.txt, commit, and push"
          putStrLn ("SEND STATUS: " <> show sendSt)
          putStrLn ("SEND BODY: " <> show sendBody)

          entries <- getTranscript env sid
          putStrLn ("TRANSCRIPT ENTRIES: " <> show (length entries))
          mapM_ (\e -> putStrLn ("  ENTRY: " <> show e)) entries

          assertTranscriptContains env sid "Pushed successfully"

          (logEc, logOut, logErr) <- readCreateProcessWithExitCode
            (proc "git" ["--git-dir", drBareRepoPath dr, "log", "--all", "--oneline"]) ""
          putStrLn ("BARE REPO LOG EC: " <> show logEc)
          putStrLn ("BARE REPO LOG OUT: " <> show logOut)
          unless (null logErr) (putStrLn ("BARE REPO LOG ERR: " <> logErr))
          logEc `shouldBe` ExitSuccess
          T.strip (T.pack logOut) `shouldSatisfy` ("add foo" `T.isInfixOf`)

patSetupRepoSpec :: Spec
patSetupRepoSpec =
  describe "Seal.Gateway.ApiIntegration (PAT SETUP_REPO)" $
    runApiTestOpts
      (Just DummyRepoConfig
        { drcRepoId = "test-repo"
        , drcCredential = CredPat "seal-pat-test:test-repo"
        })
      defaultApiTestOptions { atoFakeRemoteRunner = True }
      patTestBody

patTestBody :: ApiTestEnv -> IO ()
patTestBody env = case ateDummyRepo env of
  Nothing -> expectationFailure "expected dummy repo"
  Just dr -> do
    let url = srUrl (drRepo dr)
        markerPath = spHome (atePaths env) </> ghEnvMarkerName
    putStrLn ""
    putStrLn (  "═══ PAT SETUP_REPO ["
             <> T.unpack (uemLabel (ateIsRemote env)) <> "] url=" <> T.unpack url)

    sid <- callApiNewTab env "ollama" "llama3.2"

    withGhObserver env $ do
      (st, body) <- callSetupRepoRaw env sid url
      putStrLn ("SETUP-REPO STATUS: " <> show st)
      putStrLn ("SETUP-REPO BODY: " <> show body)

      entries <- getTranscript env sid
      putStrLn ("TRANSCRIPT ENTRIES: " <> show (length entries))
      mapM_ (\e -> putStrLn ("  ENTRY: " <> show e)) entries
      case ateCapturedSshArgv env of
        Nothing  -> pure ()
        Just ref -> do
          calls <- readIORef ref
          putStrLn ("CAPTURED SSH CALLS: " <> show (length calls))
          mapM_ (\(argv, _) ->
                  unless (null argv) (putStrLn ("  CMD: " <> last argv)))
                calls

      st `shouldBe` 200
      assertTranscriptContains env sid "\"cloned\""
      observed <- readGhEnvMarker markerPath
      lookup "URL" observed `shouldBe` Just url
      lookup "GH_TOKEN" observed `shouldBe` Just testPatToken
      lookup "GIT_TERMINAL_PROMPT" observed `shouldBe` Just "0"

withGhObserver :: ApiTestEnv -> IO a -> IO a
withGhObserver env action = bracket install uninstall (const action)
  where
    shimDir   = spHome (atePaths env) </> "shim"
    shimPath  = shimDir </> "gh"
    markerPath = spHome (atePaths env) </> ghEnvMarkerName
    install = do
      createDirectoryIfMissing True shimDir
      writeFile shimPath (T.unpack (ghShimScript testPatToken))
      setFileMode shimPath 0o755
      origPath <- lookupEnv "PATH"
      setEnv "PATH" (maybe shimDir (\p -> shimDir <> ":" <> p) origPath)
      setEnv "SEAL_TEST_GH_MARKER" markerPath
      pure origPath
    uninstall origPath = case origPath of
      Just p  -> setEnv "PATH" p
      Nothing -> setEnv "PATH" "/usr/bin:/bin"

ghShimScript :: Text -> Text
ghShimScript expectedToken = T.unlines
  [ "#!/bin/sh"
  , "# seal-test gh shim: record what we were invoked with, then fail"
  , "# closed unless the credential env reached this process."
  , "{"
  , "  echo \"URL='$3'\""
  , "  echo \"GH_TOKEN='$GH_TOKEN'\""
  , "  echo \"GIT_TERMINAL_PROMPT='$GIT_TERMINAL_PROMPT'\""
  , "} >> \"$SEAL_TEST_GH_MARKER\""
  , "if [ \"$GH_TOKEN\" != \"" <> expectedToken <> "\" ] ||"
  , "   [ \"$GIT_TERMINAL_PROMPT\" != \"0\" ]; then"
  , "  echo \"gh-shim: credential env not delivered to gh process\" >&2"
  , "  exit 99"
  , "fi"
  , "[ \"$1\" = \"repo\" ] && [ \"$2\" = \"clone\" ] || {"
  , "  echo \"gh-shim: unexpected argv shape\" >&2"
  , "  exit 98"
  , "}"
  , "# gh repo clone <url> <dest> [-- --depth 1] — $4 is <dest>."
  , "mkdir -p \"$4/.git/objects\" || exit 1"
  , "echo \"Cloning into '$4'...\""
  ]
workdirSkillListSpec :: Spec
workdirSkillListSpec = describe "Seal.Gateway.ApiIntegration (/skill list with workdir skills)" $ do
  runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- callApiNewTab env "ollama" "llama3.2"
    let paths = atePaths env
        workdir = spCache paths </> "workdirs" </> T.unpack sid
        skillDir = workdir </> "foo" </> ".agents" </> "skills" </> "bar"
    createDirectoryIfMissing True skillDir
    writeFile (skillDir </> "SKILL.md")
      "---\nname: bar\ndescription: A repo-local skill.\n---\nDo bar things.\n"
    body <- sendMsgToSession env sid "/skill list"
    case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> do
        case KeyMap.lookup (Key.fromText "response") o of
          Just (A.String resp) ->
            T.isInfixOf "proj/foo/bar" resp `shouldBe` True
          Just other ->
            expectationFailure ("expected response string, got: " <> show other)
          Nothing ->
            expectationFailure "expected 'response' field in /skill list output"
      _ -> expectationFailure "expected JSON object"

turnSpec :: Spec
turnSpec = describe "Seal.Gateway.ApiIntegration (turn ids on send and stop)" $
  runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    setScript env
      [ CompletionResponse
          [ CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
              (object ["question" .= ("which branch?" :: Text)]) ]
          StopToolUse (Usage 0 0) ]
    sid <- callApiNewTab env "ollama" "llama3.2"
    (sendSt, sendBody) <- postApiJson env ["api", "sessions", sid, "send"]
      (object ["message" .= ("hello" :: Text)])
    sendSt `shouldBe` 200
    let field k = \case
          Just (A.Object o) -> KeyMap.lookup (Key.fromText k) o
          _ -> Nothing
    tid <- case field "turnId" sendBody of
      Just (A.String t) | "t_" `T.isPrefixOf` t -> pure t
      other -> expectationFailure ("expected a turn id, got " <> show other) >> pure ""
    _ <- waitForQuestion env sid
    (stopSt, stopBody) <- postApiJson env ["api", "sessions", sid, "stop"] (object [])
    stopSt `shouldBe` 200
    field "turn" stopBody `shouldBe`
      Just (object ["turnId" .= tid, "state" .= ("stopping" :: Text)])
  where
    waitForQuestion env sid = go (500 :: Int)
      where
        go 0 = expectationFailure "no open question"
        go n = do
          (_, body) <- getApiJson env ["api", "sessions", sid, "questions"]
          case body of
            Just (A.Array a) | not (null a) -> pure ()
            _ -> threadDelay 10000 >> go (n - 1)

healthSpec :: Spec
healthSpec = describe "Seal.Gateway.ApiIntegration (restart id and features on health)" $
  runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    (st, body) <- getApiJson env ["api", "health"]
    st `shouldBe` 200
    let expected = A.String . sbBootId <$> adBroker (ateDeps env)
    expected `shouldSatisfy` (/= Nothing)
    (case body of
       Just (A.Object o) -> KeyMap.lookup (Key.fromText "bootId") o
       _ -> Nothing) `shouldBe` expected
    (case body of
       Just (A.Object o) -> KeyMap.lookup (Key.fromText "features") o
       _ -> Nothing) `shouldBe` Just (A.toJSON gatewayFeatures)
    gatewayFeatures `shouldContain` ["fork"]

stateSpec :: Spec
stateSpec = describe "Seal.Gateway.ApiIntegration (session state)" $
  runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    let field k = \case
          Just (A.Object o) -> KeyMap.lookup (Key.fromText k) o
          _ -> Nothing
        sub k v = field k (Just v)
    (missingSt, missingBody) <- getApiJson env ["api", "sessions", "20990101-000000-nope", "state"]
    missingSt `shouldBe` 404
    field "code" missingBody `shouldBe` Just (A.String "session_not_found")
    setScript env
      [ CompletionResponse
          [ CbText (T.replicate 100 "x")
          , CbToolUse (ToolCallId "q1") (OpName "ASK_HUMAN")
              (object ["question" .= ("which branch?" :: Text)]) ]
          StopToolUse (Usage 0 0) ]
    sid <- callApiNewTab env "ollama" "llama3.2"
    (_, idle) <- getApiJson env ["api", "sessions", sid, "state"]
    field "turn" idle `shouldBe` Just A.Null
    field "questions" idle `shouldBe` Just (A.Array mempty)
    (_, sendBody) <- postApiJson env ["api", "sessions", sid, "send"]
      (object ["message" .= ("hello" :: Text)])
    let waitForQuestion = go (500 :: Int)
          where
            go 0 = expectationFailure "no open question" >> pure Nothing
            go n = do
              (_, body) <- getApiJson env ["api", "sessions", sid, "state"]
              case field "questions" body of
                Just (A.Array a) | not (null a) -> pure body
                _ -> threadDelay 10000 >> go (n - 1)
    st <- waitForQuestion
    (sub "state" =<< field "turn" st) `shouldBe` Just (A.String "waiting_for_answer")
    (sub "turnId" =<< field "turn" st) `shouldBe` field "turnId" sendBody
    (sub "text" =<< field "live" st) `shouldBe` Just (A.String (T.replicate 100 "x"))
    (sub "turnId" =<< field "live" st) `shouldBe` field "turnId" sendBody
    case field "questions" st of
      Just (A.Array a) -> map (sub "question") (toList a) `shouldBe` [Just (A.String "which branch?")]
      other -> expectationFailure ("expected questions, got " <> show other)
    case field "seq" st of
      Just (A.Number n) -> n `shouldSatisfy` (> 0)
      other -> expectationFailure ("expected seq, got " <> show other)
    field "bootId" st `shouldBe` (A.String . sbBootId <$> adBroker (ateDeps env))

errorCodeSpec :: Spec
errorCodeSpec = describe "Seal.Gateway.ApiIntegration (error codes)" $
  runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    let code = \case
          Just (A.Object o) -> KeyMap.lookup (Key.fromText "code") o
          _ -> Nothing
    (agentsSt, agentsBody) <- getApiJson env ["api", "sessions", "20990101-000000-nope", "agents"]
    agentsSt `shouldBe` 404
    code agentsBody `shouldBe` Just (A.String "not_found")
    (sendSt, sendBody) <- postApiJson env ["api", "sessions", "20990101-000000-nope", "send"]
      (object ["message" .= ("hi" :: Text)])
    sendSt `shouldBe` 404
    code sendBody `shouldBe` Just (A.String "not_found")
