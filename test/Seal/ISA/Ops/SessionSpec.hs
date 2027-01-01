{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.ISA.Ops.SessionSpec
  ( spec
  , callerSessionId, fixedSessionId, localBackend, mkPaths, orIsError
  , orParts, orRecorded, runTestApp, seedConversation, seedMeta, toolResultMsg
  , userMsg
  ) where

import Control.Concurrent (threadDelay)
import Data.IORef (newIORef, readIORef, writeIORef)
import Control.Monad (forM_)
import Data.Functor (($>))
import Data.Aeson (encode, object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key (fromText)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, getCurrentTime)
import System.Directory (createDirectoryIfMissing, findExecutable)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths
  ( SealPaths (..), agentSessionDir, sessionConversationPath
  , sessionConversationIndexPath, sessionDir )
import Seal.Core.Types
  ( OpName (..), SessionId, ToolCallId (..), mkSessionId, sessionIdText
  , PlainSendRequest (..), SendMode (..), SendPlainOutcome (..) )
import Seal.ISA.Opcode
import Seal.ISA.Ops.Session (sessionManageOp, sessionNewOp, sessionListOp, sessionSearchOp, sessionGetOp, sessionSendOp, SessionSendDeps (..))
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..), ToolResultPart (..))
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Config.Machines (machineNameText)
import Seal.Session.Store (newSession, saveSessionMeta)
import Seal.Session.Search (inMemorySessionSearchBackend)
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)
import Seal.Transcript.ConvIndex (buildIndex)
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Logging.Logger (testSealLogger)

import Data.Either (fromRight, isLeft)

runTestApp :: App a -> IO a
runTestApp act = do
  logger <- testSealLogger
  env <- mkEnv logger defaultConfig
  runApp env act

mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths
  { spHome = root, spConfig = root </> "config"
  , spState = root </> "state", spKeys = root </> "keys"
  , spCache = root </> "cache"
  }

sessionIdFromResult :: OpResult -> SessionId
sessionIdFromResult r =
  case orRecorded r of
    A.Object o -> case KeyMap.lookup (fromText "session_id") o of
      Just (A.String t) -> fixedSessionId t
      _                 -> error "sessionIdFromResult: no session_id recorded"
    _ -> error "sessionIdFromResult: recorded metadata is not an object"

seedConversation :: SealPaths -> SessionId -> [Text] -> IO ()
seedConversation paths sid msgLines = do
  let dir = sessionDir paths sid
  createDirectoryIfMissing True dir
  writeFile (sessionConversationPath paths sid) $
    T.unpack (T.intercalate "\n" msgLines <> "\n")

userMsg :: Text -> Text
userMsg t = TE.decodeUtf8 (encodeConvLine (ConvLine (Message User [CbText t])))

assistantMsg :: Text -> Text
assistantMsg t = TE.decodeUtf8 (encodeConvLine (ConvLine (Message Assistant [CbText t])))

toolResultMsg :: Text -> Text
toolResultMsg = toolResultMsgFor (ToolCallId "call-1")

toolResultMsgFor :: ToolCallId -> Text -> Text
toolResultMsgFor tcid t = TE.decodeUtf8
  (encodeConvLine (ConvLine (Message User [CbToolResult tcid [TrpText t] False])))

toolUseMsg :: ToolCallId -> Text -> Text
toolUseMsg tcid name = TE.decodeUtf8
  (encodeConvLine
    (ConvLine (Message Assistant [CbToolUse tcid (OpName name) (object [])])))

numberedMsgs :: Int -> [Text]
numberedMsgs n =
  [ (if even i then userMsg else assistantMsg) ("msg" <> T.pack (show i))
  | i <- [0 .. n - 1] ]

fixedSessionId :: Text -> SessionId
fixedSessionId t = fromRight (error "invalid fixed session id") (mkSessionId t)

callerSessionId :: SessionId
callerSessionId = fixedSessionId "20260101-120000-900"

lineageChildSid, lineageParentSid, lineageRootSid :: SessionId
lineageChildSid = fixedSessionId "20260101-130000-101"
lineageParentSid = fixedSessionId "20260101-130000-102"
lineageRootSid = fixedSessionId "20260101-130000-103"

testLineage :: [SessionId]
testLineage = [lineageChildSid, lineageParentSid, lineageRootSid]

seedMeta :: SessionId -> UTCTime -> Maybe Text -> SessionMeta
seedMeta sid t mDesc = SessionMeta
  { smId = sid, smProvider = "anthropic", smModel = "claude-opus-4"
  , smChannel = "cli", smParent = Nothing, smAgent = Nothing
  , smSystemOverride = Nothing, smAgentName = Nothing
  , smDescription = mDesc
  , smSealFrontMatter = True
  , smRepoUrl = Nothing
  ,smMachine    = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt = t, smLastActive = t }

hitSnippetContents :: Text -> [Text]
hitSnippetContents t =
  [ T.drop (3 + T.length (T.takeWhile (/= ']') tagPart) + 1) rest
  | l <- T.lines t
  , "  #" `T.isPrefixOf` l
  , let rest = T.drop 3 l
        (tagPart, _) = T.breakOn "] " rest
  ]

seedChildConversation :: SealPaths -> SessionId -> SessionId -> [Text] -> IO ()
seedChildConversation paths parentSid childSid msgLines = do
  let dir = agentSessionDir paths parentSid childSid
  createDirectoryIfMissing True dir
  writeFile (dir </> "conversation.jsonl") $
    T.unpack (T.intercalate "\n" msgLines <> "\n")

spec :: Spec
spec = describe "Seal.ISA.Ops.Session" $ do
  describe "SESSION_NEW" $ do
    it "creates a new session and returns its id + metadata" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionNewOp paths
        r <- runTestApp (opRun op localBackend (object []))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] ->
            T.null t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "accepts optional provider/model/description" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionNewOp paths
        r <- runTestApp (opRun op localBackend
          (object
            [ "provider" .= ("ollama" :: Text)
            , "model" .= ("llama3" :: Text)
            , "description" .= ("test session" :: Text)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "ollama" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    describe "provider and model default to the system default" $ do
      let writeConfig :: FilePath -> Text -> IO ()
          writeConfig root body = do
            let dir = root </> "config"
            createDirectoryIfMissing True dir
            BS.writeFile (dir </> "config.toml") (TE.encodeUtf8 body)

      it "uses the configured default provider and model when the caller names neither" $
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          writeConfig tmp (T.unlines
            [ "default_provider = \"ollama\""
            , "default_model = \"qwen4:latest\"" ])
          let paths = mkPaths tmp
              op = sessionNewOp paths
          r <- runTestApp (opRun op localBackend (object []))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              T.isInfixOf "ollama" t `shouldBe` True
              T.isInfixOf "qwen4:latest" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

      it "uses the configured default when only the model is given" $
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          writeConfig tmp (T.unlines
            [ "default_provider = \"ollama\""
            , "default_model = \"qwen4:latest\"" ])
          let paths = mkPaths tmp
              op = sessionNewOp paths
          r <- runTestApp (opRun op localBackend
            (object ["model" .= ("llama3" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              T.isInfixOf "ollama" t `shouldBe` True
              T.isInfixOf "llama3" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

      it "keeps a provider the caller names, and its model falls back to that provider" $
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          writeConfig tmp "default_provider = \"anthropic\""
          let paths = mkPaths tmp
              op = sessionNewOp paths
          r <- runTestApp (opRun op localBackend
            (object ["provider" .= ("ollama" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              T.isInfixOf "ollama" t `shouldBe` True
              T.isInfixOf "llama3.2" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

    describe "machine" $ do
      it "records the execution machine the caller names" $
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionNewOp paths
          r <- runTestApp (opRun op localBackend
            (object [ "machine" .= ("gpu-box" :: Text) ]))
          orIsError r `shouldBe` False
          mMeta <- readSessionMeta paths (sessionIdFromResult r)
          fmap machineNameText (mMeta >>= smMachine) `shouldBe` Just "gpu-box"

      it "leaves the machine unset when the caller names none, so it resolves at call time" $
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionNewOp paths
          r <- runTestApp (opRun op localBackend (object []))
          orIsError r `shouldBe` False
          mMeta <- readSessionMeta paths (sessionIdFromResult r)
          (mMeta >>= smMachine) `shouldBe` Nothing

      it "rejects a machine name that is not a valid machine name" $
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionNewOp paths
          r <- runTestApp (opRun op localBackend
            (object [ "machine" .= ("not a machine!" :: Text) ]))
          orIsError r `shouldBe` True

  describe "SESSION_LIST" $ do
    it "returns an empty message when no sessions exist" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionListOp paths
        r <- runTestApp (opRun op localBackend (object []))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> t `shouldBe` "(no sessions found)"
          _ -> expectationFailure "expected a single text part"

    it "lists existing sessions with id, provider, model" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        _ <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let op = sessionListOp paths
        r <- runTestApp (opRun op localBackend (object []))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "claude-opus-4" t `shouldBe` True
            T.isInfixOf "anthropic" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

  describe "SESSION_SEARCH" $ do
    it "returns no matches for an empty session store" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("anything" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> t `shouldBe` "(no sessions found for \"anything\")"
          _ -> expectationFailure "expected a single text part"

    it "errors on missing query" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object []))
        orIsError r `shouldBe` True

    it "errors on empty query" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("" :: Text)]))
        orIsError r `shouldBe` True

    it "finds sessions by description match" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smDescription = Just "debug the auth flow" })
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("auth" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "auth" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "finds sessions by first user message snippet" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "How do I fix the database connection pool?"
          , assistantMsg "Let me look into that."
          ]
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("database" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "database" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "does not match non-existent query" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smDescription = Just "debug the auth flow" })
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("kubernetes" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> t `shouldBe` "(no sessions found for \"kubernetes\")"
          _ -> expectationFailure "expected a single text part"

  describe "SESSION_GET" $ do
    it "errors on missing session id" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend (object []))
        orIsError r `shouldBe` True

    it "errors on non-existent session" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["session_id" .= ("20260101-120000-000" :: Text)]))
        orIsError r `shouldBe` True

    it "returns transcript entries for a session with conversation" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "Hello world"
          , assistantMsg "Hi there"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "Hello world" t `shouldBe` True
            T.isInfixOf "Hi there" t `shouldBe` True
            T.isInfixOf "messages" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "paginates with offset" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "msg0"
          , assistantMsg "msg1"
          , userMsg "msg2"
          , assistantMsg "msg3"
          , userMsg "msg4"
          , assistantMsg "msg5"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "order" .= ("front-to-back" :: Text)
            , "session_id" .= sessionIdText (smId meta)
            , "offset" .= (4 :: Int)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "msg4" t `shouldBe` True
            T.isInfixOf "msg5" t `shouldBe` True
            T.isInfixOf "msg0" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "defaults to back-to-front (last messages first)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "msg0"
          , assistantMsg "msg1"
          , userMsg "msg2"
          , assistantMsg "msg3"
          , userMsg "msg4"
          , assistantMsg "msg5"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "msg4" t `shouldBe` True
            T.isInfixOf "msg5" t `shouldBe` True
            T.isInfixOf "msg0" t `shouldBe` False
            T.isInfixOf "msg1" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "back-to-front paginates from the end with offset" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "msg0"
          , assistantMsg "msg1"
          , userMsg "msg2"
          , assistantMsg "msg3"
          , userMsg "msg4"
          , assistantMsg "msg5"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "order" .= ("back-to-front" :: Text)
            , "offset" .= (2 :: Int)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "msg2" t `shouldBe` True
            T.isInfixOf "msg3" t `shouldBe` True
            T.isInfixOf "msg4" t `shouldBe` False
            T.isInfixOf "msg5" t `shouldBe` False
            T.isInfixOf "msg0" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "back-to-front renders messages in chronological order within window" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "alpha"
          , assistantMsg "beta"
          , userMsg "gamma"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "order" .= ("back-to-front" :: Text)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            let betaPos = T.length (fst (T.breakOn "beta" t))
                gammaPos = T.length (fst (T.breakOn "gamma" t))
            betaPos `shouldSatisfy` (< gammaPos)
          _ -> expectationFailure "expected a single text part"

    it "returns metadata header for the session" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smDescription = Just "my test session" })
        seedConversation paths (smId meta) [ userMsg "hi" ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "my test session" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

  describe "secret discipline" $ do
    it "orRecorded never contains transcript content" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "secret-value-123"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "secret-value-123" recorded `shouldBe` False

  describe "SESSION_MANAGE" $ do
    describe "action = new" $ do
      it "creates a new session and returns its id + metadata" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend (object ["action" .= ("new" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> T.null t `shouldBe` False
            _ -> expectationFailure "expected a single text part"

      it "accepts optional provider/model/description" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend
            (object
              [ "action" .= ("new" :: Text)
              , "provider" .= ("ollama" :: Text)
              , "model" .= ("llama3" :: Text)
              , "description" .= ("test session" :: Text)
              ]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> T.isInfixOf "ollama" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

    describe "action = list" $ do
      it "returns an empty message when no sessions exist" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend (object ["action" .= ("list" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> t `shouldBe` "(no sessions found)"
            _ -> expectationFailure "expected a single text part"

      it "lists existing sessions" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
          _ <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend (object ["action" .= ("list" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              T.isInfixOf "claude-opus-4" t `shouldBe` True
              T.isInfixOf "anthropic" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

    describe "action = search" $ do
      it "finds sessions by description match" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
          meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          saveSessionMeta paths (meta { smDescription = Just "debug the auth flow" })
          let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend
            (object ["action" .= ("search" :: Text), "query" .= ("auth" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> T.isInfixOf "auth" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

      it "errors on missing query" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend (object ["action" .= ("search" :: Text)]))
          orIsError r `shouldBe` True

    describe "action = get" $ do
      it "returns transcript entries for a session with conversation" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
          meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          seedConversation paths (smId meta)
            [ userMsg "Hello world"
            , assistantMsg "Hi there"
            ]
          let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend
            (object
              [ "action" .= ("get" :: Text)
              , "session_id" .= sessionIdText (smId meta)
              ]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              T.isInfixOf "Hello world" t `shouldBe` True
              T.isInfixOf "Hi there" t `shouldBe` True
            _ -> expectationFailure "expected a single text part"

      it "respects order=back-to-front" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
          meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          seedConversation paths (smId meta)
            [ userMsg "msg0"
            , assistantMsg "msg1"
            , userMsg "msg2"
            , assistantMsg "msg3"
            , userMsg "msg4"
            , assistantMsg "msg5"
            ]
          let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend
            (object
              [ "action" .= ("get" :: Text)
              , "session_id" .= sessionIdText (smId meta)
              , "order" .= ("back-to-front" :: Text)
              , "limit" .= (2 :: Int)
              ]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              T.isInfixOf "msg4" t `shouldBe` True
              T.isInfixOf "msg5" t `shouldBe` True
              T.isInfixOf "msg0" t `shouldBe` False
            _ -> expectationFailure "expected a single text part"

      it "errors on missing session_id" $ do
        withSystemTempDirectory "seal-session-spec" $ \tmp -> do
          let paths = mkPaths tmp
              op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
          r <- runTestApp (opRun op localBackend (object ["action" .= ("get" :: Text)]))
          orIsError r `shouldBe` True

    describe "authorize gate" $ do
      it "accepts new with no extra fields" $
        opAuthorize (sessionManageOp undefined inMemorySessionSearchBackend [callerSessionId])
          (object ["action" .= ("new" :: Text)])
          `shouldBe` Right ()

      it "accepts list with no extra fields" $
        opAuthorize (sessionManageOp undefined inMemorySessionSearchBackend [callerSessionId])
          (object ["action" .= ("list" :: Text)])
          `shouldBe` Right ()

      it "rejects search without query" $
        opAuthorize (sessionManageOp undefined inMemorySessionSearchBackend [callerSessionId])
          (object ["action" .= ("search" :: Text)])
          `shouldBe` Left "search requires {query:string}"

      it "rejects get without session_id" $
        opAuthorize (sessionManageOp undefined inMemorySessionSearchBackend [callerSessionId])
          (object ["action" .= ("get" :: Text)])
          `shouldBe` Left "get requires {session_id:string}"

      it "rejects unknown action" $
        opAuthorize (sessionManageOp undefined inMemorySessionSearchBackend [callerSessionId])
          (object ["action" .= ("frobnicate" :: Text)])
          `shouldBe` Left "unknown session action: frobnicate"

  describe "output log actions" $ do
    it "read_output pages a log file from the current session's tool-output" $
      withSystemTempDirectory "seal-session-log-read" $ \tmp -> do
        let paths = mkPaths tmp
            dir = sessionDir paths callerSessionId </> "tool-output"
        createDirectoryIfMissing True dir
        writeFile (dir </> "000001.log") "l1\nl2\nl3\nl4\n"
        let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object
          [ "action" .= ("read_output" :: Text)
          , "file" .= ("000001.log" :: Text)
          , "offset" .= (0 :: Int)
          , "limit" .= (2 :: Int)
          ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "l1" t `shouldBe` True
            T.isInfixOf "l2" t `shouldBe` True
            T.isInfixOf "offset=2" t `shouldBe` True
          _ -> expectationFailure "expected one text part"

    it "read_output reports a missing log cleanly" $
      withSystemTempDirectory "seal-session-log-missing" $ \tmp -> do
        let paths = mkPaths tmp
            op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object
          [ "action" .= ("read_output" :: Text)
          , "file" .= ("000009.log" :: Text)
          ]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> t `shouldBe` "tool output not found: 000009.log"
          _ -> expectationFailure "expected one text part"

    it "rejects a file name that is not a six-digit log name" $ do
      let op = sessionManageOp (mkPaths "/tmp") inMemorySessionSearchBackend [callerSessionId]
      opAuthorize op (object
        [ "action" .= ("read_output" :: Text)
        , "file" .= ("../conversation.jsonl" :: Text)
        ]) `shouldSatisfy` isLeft

    it "summarize_output runs agr on the named file and records its size" $
      withSystemTempDirectory "seal-session-log-summarize" $ \tmp -> do
        hasAgr <- findExecutable "agr"
        case hasAgr of
          Nothing -> pendingWith "agr not installed"
          Just _ -> do
            let paths = mkPaths tmp
                dir = sessionDir paths callerSessionId </> "tool-output"
            createDirectoryIfMissing True dir
            writeFile (dir </> "000001.log") "line one\nline two\nline three\n"
            let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
            r <- runTestApp (opRun op localBackend (object
              [ "action" .= ("summarize_output" :: Text)
              , "file" .= ("000001.log" :: Text)
              , "max_items" .= (5 :: Int)
              ]))
            orIsError r `shouldBe` False
            case orParts r of
              [TrpText t] -> T.null t `shouldBe` False
              _ -> expectationFailure "expected one text part"
            case orRecorded r of
              A.Object o -> do
                KeyMap.lookup (fromText "action") o `shouldBe` Just (A.String "summarize_output")
                KeyMap.lookup (fromText "file") o `shouldBe` Just (A.String "000001.log")
                KeyMap.lookup (fromText "size") o `shouldBe` Just (A.Number 29)
              _ -> expectationFailure "expected recorded object"

  describe "self-read guard" $ do
    it "SESSION_MANAGE get on the current session is refused" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "Hello world"
          , assistantMsg "Hi there"
          ]
        let op = sessionManageOp paths inMemorySessionSearchBackend [smId meta]
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("get" :: Text)
            , "session_id" .= sessionIdText (smId meta)
            ]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "current session" t `shouldBe` True
            T.isInfixOf "Hello world" t `shouldBe` False
            T.isInfixOf "Hi there" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "SESSION_GET (legacy) on the current session is refused" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "Hello world"
          , assistantMsg "Hi there"
          ]
        let op = sessionGetOp paths [smId meta]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "current session" t `shouldBe` True
            T.isInfixOf "Hello world" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "a child agent reading its own transcript is refused" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-005"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "child hello world"
          , assistantMsg "child response"
          ]
        let op = sessionGetOp paths [childSid]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText childSid]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "current session" t `shouldBe` True
            T.isInfixOf "child hello world" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "get on a different session still succeeds" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "Hello world"
          , assistantMsg "Hi there"
          ]
        let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("get" :: Text)
            , "session_id" .= sessionIdText (smId meta)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "Hello world" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "records self-read refusals in orRecorded without transcript content" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "secret-value-123"
          ]
        let op = sessionGetOp paths [smId meta]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` True
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf (sessionIdText (smId meta)) recorded `shouldBe` True
        T.isInfixOf "\"self_read\":true" recorded `shouldBe` True
        T.isInfixOf "secret-value-123" recorded `shouldBe` False

  describe "lineage guard" $ do
    it "SESSION_MANAGE get on an ancestor (parent) is refused" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smId = lineageParentSid })
        seedConversation paths lineageParentSid
          [ userMsg "parent secret work"
          , assistantMsg "parent answer"
          ]
        let op = sessionManageOp paths inMemorySessionSearchBackend testLineage
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("get" :: Text)
            , "session_id" .= sessionIdText lineageParentSid
            ]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "ancestor" t `shouldBe` True
            T.isInfixOf (sessionIdText lineageParentSid) t `shouldBe` True
            T.isInfixOf "parent secret work" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "SESSION_GET (legacy) on an ancestor (root) is refused" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smId = lineageRootSid })
        seedConversation paths lineageRootSid
          [ userMsg "root secret work"
          ]
        let op = sessionGetOp paths testLineage
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText lineageRootSid]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "ancestor" t `shouldBe` True
            T.isInfixOf "root secret work" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "an op with a lineage still reads unrelated sessions" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "unrelated hello world"
          ]
        let op = sessionGetOp paths testLineage
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "unrelated hello world" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "records ancestor-read refusals in orRecorded without transcript content" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smId = lineageParentSid })
        seedConversation paths lineageParentSid
          [ userMsg "ancestor-secret-value-123"
          ]
        let op = sessionGetOp paths testLineage
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText lineageParentSid]))
        orIsError r `shouldBe` True
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf (sessionIdText lineageParentSid) recorded `shouldBe` True
        T.isInfixOf "\"ancestor_read\":true" recorded `shouldBe` True
        T.isInfixOf "self_read" recorded `shouldBe` False
        T.isInfixOf "ancestor-secret-value-123" recorded `shouldBe` False

    it "search excludes every lineage session while finding unrelated sessions" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths
          (parentMeta { smId = lineageParentSid
                      , smDescription = Just "needle parent session" })
        threadDelay 2000
        rootMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths
          (rootMeta { smId = lineageRootSid
                    , smDescription = Just "needle root session" })
        threadDelay 2000
        unrelatedMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths
          (unrelatedMeta { smDescription = Just "needle unrelated session" })
        seedChildConversation paths lineageParentSid lineageChildSid
          [ userMsg "needle child work" ]
        let op = sessionSearchOp paths inMemorySessionSearchBackend testLineage
        r <- runTestApp (opRun op localBackend
          (object ["query" .= ("needle" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf (sessionIdText (smId unrelatedMeta)) t `shouldBe` True
            T.isInfixOf "description matched" t `shouldBe` True
            T.isInfixOf (sessionIdText lineageParentSid) t `shouldBe` False
            T.isInfixOf (sessionIdText lineageRootSid) t `shouldBe` False
            T.isInfixOf (sessionIdText lineageChildSid) t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf (sessionIdText lineageParentSid) recorded `shouldBe` False
        T.isInfixOf "\"match_count\"" recorded `shouldBe` True

  describe "search result cap" $ do
    it "renders at most 20 rows with a footer when matches exceed the cap" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        now <- getCurrentTime
        forM_ [0 .. 29 :: Int] $ \i ->
          saveSessionMeta paths
            (seedMeta (fixedSessionId (T.pack ("20260301-140000-" <> show (100 + i)))) now
              (Just (T.pack ("needle session " <> show i))))
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("needle" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            (length [ () | l <- T.lines t, " | anthropic/" `T.isInfixOf` l ])
              `shouldBe` 20
            (length [ () | l <- T.lines t, " | anthropic/" `T.isInfixOf` l ])
              `shouldBe` 20
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"match_count\":0" recorded `shouldBe` True
        T.isInfixOf "\"match_total\":30" recorded `shouldBe` True

    it "renders all rows with no footer when matches are within the cap" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        now <- getCurrentTime
        forM_ [0 .. 2 :: Int] $ \i ->
          saveSessionMeta paths
            (seedMeta (fixedSessionId (T.pack ("20260302-140000-" <> show (200 + i)))) now
              (Just (T.pack ("needle session " <> show i))))
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("needle" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            (length [ () | l <- T.lines t, " | anthropic/" `T.isInfixOf` l ])
              `shouldBe` 3
            T.isInfixOf "showing" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

  describe "search snippet clamp" $ do
    it "clamps every rendered snippet to 120 chars of content" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        now <- getCurrentTime
        let longText = "longneedle start " <> T.replicate 40 "0123456789"
        let longConvSid = fixedSessionId "20260303-140000-300"
        saveSessionMeta paths (seedMeta longConvSid now Nothing)
        seedConversation paths longConvSid [ userMsg longText ]
        let longDescSid = fixedSessionId "20260303-140000-301"
        saveSessionMeta paths (seedMeta longDescSid now (Just longText))
        let parentSid = fixedSessionId "20260303-140000-302"
            childSid = fixedSessionId "20260303-140000-303"
        seedChildConversation paths parentSid childSid [ userMsg longText ]
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend (object ["query" .= ("longneedle" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.length longText `shouldSatisfy` (> 200)
            let snips = hitSnippetContents t
            length snips `shouldBe` 1
            forM_ snips $ \sn ->
              (T.length sn <= 120 || (T.length sn == 121 && "…" `T.isSuffixOf` sn))
                `shouldBe` True
            let headers = [ l | l <- T.lines t, " | anthropic/" `T.isInfixOf` l ]
                descOf l = case T.splitOn " | " l of
                  (_ : _ : d : _) -> d
                  _ -> ""
            forM_ headers $ \h -> (T.length (descOf h) <= 240) `shouldBe` True
          _ -> expectationFailure "expected a single text part"

  describe "search self-exclusion" $ do
    it "SESSION_MANAGE search does not include the current session in results" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "How do I fix the database connection pool?"
          , assistantMsg "Let me look into that."
          ]
        let op = sessionManageOp paths inMemorySessionSearchBackend [smId meta]
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("search" :: Text)
            , "query" .= ("database" :: Text)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "a matching session was not searched" t `shouldBe` True
            T.isInfixOf (sessionIdText (smId meta)) t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf (sessionIdText (smId meta)) recorded `shouldBe` False

    it "SESSION_SEARCH (legacy) does not include the current session in results" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "How do I fix the database connection pool?"
          , assistantMsg "Let me look into that."
          ]
        let op = sessionSearchOp paths inMemorySessionSearchBackend [smId meta]
        r <- runTestApp (opRun op localBackend
          (object ["query" .= ("database" :: Text)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "a matching session was not searched" t `shouldBe` True
            T.isInfixOf (sessionIdText (smId meta)) t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "search finds other sessions while excluding the current session" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        currentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        threadDelay 2000
        otherMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId currentMeta)
          [ userMsg "database connection pool question" ]
        seedConversation paths (smId otherMeta)
          [ userMsg "database connection pool answer" ]
        let op = sessionManageOp paths inMemorySessionSearchBackend [smId currentMeta]
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("search" :: Text)
            , "query" .= ("database" :: Text)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf (sessionIdText (smId otherMeta)) t `shouldBe` True
            T.isInfixOf (sessionIdText (smId currentMeta)) t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf (sessionIdText (smId otherMeta)) recorded `shouldBe` True
        T.isInfixOf (sessionIdText (smId currentMeta)) recorded `shouldBe` False

    it "a child agent's own transcript is excluded from search results" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-006"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "debug the subagent database pool"
          ]
        let op = sessionSearchOp paths inMemorySessionSearchBackend [childSid]
        r <- runTestApp (opRun op localBackend
          (object [ "query" .= ("database" :: Text)
                  , "include_children" .= True ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "a matching session was not searched" t `shouldBe` True
            T.isInfixOf (sessionIdText childSid) t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

  describe "child session visibility" $ do
    it "SESSION_GET returns the child's messages for a child session id" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-001"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "child hello world"
          , assistantMsg "child response"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText childSid]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "child hello world" t `shouldBe` True
            T.isInfixOf "child response" t `shouldBe` True
            T.isInfixOf "child session of" t `shouldBe` True
            T.isInfixOf (sessionIdText (smId parentMeta)) t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "SESSION_SEARCH finds child transcript content" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-002"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "debug the subagent grpc pool"
          ]
        let op = sessionSearchOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object [ "query" .= ("grpc" :: Text)
                  , "include_children" .= True ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "grpc" t `shouldBe` True
            T.isInfixOf "child of" t `shouldBe` True
            T.isInfixOf (sessionIdText childSid) t `shouldBe` True
            T.isInfixOf (sessionIdText (smId parentMeta)) t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "SESSION_LIST with include_children=true shows the child with attribution" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-003"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "child work"
          ]
        let op = sessionListOp paths
        r <- runTestApp (opRun op localBackend
          (object ["include_children" .= True]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "child of" t `shouldBe` True
            T.isInfixOf (sessionIdText childSid) t `shouldBe` True
            T.isInfixOf (sessionIdText (smId parentMeta)) t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "SESSION_LIST without include_children omits child sessions" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-004"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "child work"
          ]
        let op = sessionListOp paths
        r <- runTestApp (opRun op localBackend (object []))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf (sessionIdText childSid) t `shouldBe` False
            T.isInfixOf (sessionIdText (smId parentMeta)) t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

  describe "byte budget and conversation.idx reads" $ do
    it "reads the same window via conversation.idx as via the whole-file path" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "msg0"
          , assistantMsg "msg1"
          , userMsg "msg2"
          , assistantMsg "msg3"
          , userMsg "msg4"
          , assistantMsg "msg5"
          ]
        let op = sessionGetOp paths [callerSessionId]
            readVia args = runTestApp (opRun op localBackend
              (object ([ "session_id" .= sessionIdText (smId meta) ] <> args)))
            argsAsc = [ "order" .= ("front-to-back" :: Text)
                      , "offset" .= (4 :: Int), "limit" .= (2 :: Int) ]
            argsDesc = [ "order" .= ("back-to-front" :: Text)
                       , "offset" .= (2 :: Int), "limit" .= (2 :: Int) ]
            argsPast = [ "order" .= ("front-to-back" :: Text)
                       , "offset" .= (50 :: Int), "limit" .= (2 :: Int) ]
        asc1 <- readVia argsAsc
        desc1 <- readVia argsDesc
        past1 <- readVia argsPast
        _ <- buildIndex (sessionConversationPath paths (smId meta))
                        (sessionConversationIndexPath paths (smId meta))
        asc2 <- readVia argsAsc
        desc2 <- readVia argsDesc
        past2 <- readVia argsPast
        (asc2, desc2, past2) `shouldBe` (asc1, desc1, past1)
        orIsError asc2 `shouldBe` False
        case orParts asc2 of
          [TrpText t] -> do
            T.isInfixOf "msg4" t `shouldBe` True
            T.isInfixOf "msg5" t `shouldBe` True
            T.isInfixOf "msg0" t `shouldBe` False
            T.isInfixOf "[content truncated]" t `shouldBe` False
            T.isInfixOf "output truncated at" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded asc2)))
        T.isInfixOf "\"truncated\":false" recorded `shouldBe` True
        case orParts desc2 of
          [TrpText t] -> do
            T.isInfixOf "msg2" t `shouldBe` True
            T.isInfixOf "msg3" t `shouldBe` True
            T.isInfixOf "msg4" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "uses the idx line count as total when the index is present" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "ok alpha"
          , "{not a json message line"
          , userMsg "ok beta"
          ]
        let op = sessionGetOp paths [callerSessionId]
            args = object ["session_id" .= sessionIdText (smId meta)]
        beforeIdx <- runTestApp (opRun op localBackend args)
        _ <- buildIndex (sessionConversationPath paths (smId meta))
                        (sessionConversationIndexPath paths (smId meta))
        afterIdx <- runTestApp (opRun op localBackend args)
        orIsError afterIdx `shouldBe` False
        case orParts afterIdx of
          [TrpText t] -> do
            T.isInfixOf "ok alpha" t `shouldBe` True
            T.isInfixOf "ok beta" t `shouldBe` True
            T.isInfixOf "of 3" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recordedBefore = TE.decodeUtf8 (BL.toStrict (encode (orRecorded beforeIdx)))
            recordedAfter = TE.decodeUtf8 (BL.toStrict (encode (orRecorded afterIdx)))
        T.isInfixOf "\"total_messages\":2" recordedBefore `shouldBe` True
        T.isInfixOf "\"total_messages\":3" recordedAfter `shouldBe` True

    it "bounds the rendered page to the byte budget on a large transcript (idx path)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let bigMsgs =
              [ toolResultMsg ("budget payload " <> T.pack (show i) <> " "
                  <> T.replicate 1200 "x")
              | i <- [0 .. 199 :: Int] ]
        seedConversation paths (smId meta) bigMsgs
        _ <- buildIndex (sessionConversationPath paths (smId meta))
                        (sessionConversationIndexPath paths (smId meta))
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object [ "session_id" .= sessionIdText (smId meta)
                  , "limit" .= (200 :: Int) ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            BS.length (TE.encodeUtf8 t) `shouldSatisfy` (<= 98304)
            T.isInfixOf "output truncated at" t `shouldBe` True
            T.isInfixOf "narrow the window (limit / offset / around_index)" t `shouldBe` True
            T.isInfixOf "[content truncated]" t `shouldBe` False
            T.isInfixOf "messages 1-200 of 200" t `shouldBe` True
            T.isInfixOf "budget payload 0 " t `shouldBe` True
            T.isInfixOf "budget payload 199 " t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"truncated\":true" recorded `shouldBe` True
        T.isInfixOf "payload" recorded `shouldBe` False

    it "bounds the rendered page to the byte budget without an index (fallback)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let bigMsgs =
              [ toolResultMsg ("budget payload " <> T.pack (show i) <> " "
                  <> T.replicate 1200 "x")
              | i <- [0 .. 199 :: Int] ]
        seedConversation paths (smId meta) bigMsgs
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object [ "session_id" .= sessionIdText (smId meta)
                  , "limit" .= (200 :: Int) ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            BS.length (TE.encodeUtf8 t) `shouldSatisfy` (<= 98304)
            T.isInfixOf "output truncated at" t `shouldBe` True
            T.isInfixOf "budget payload 0 " t `shouldBe` True
            T.isInfixOf "budget payload 199 " t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"truncated\":true" recorded `shouldBe` True

    it "truncates a single huge message to the per-message cap with a visible marker" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let bigText = "permsg-head-marker "
                      <> T.replicate 10000 "0123456789"
                      <> " permsg-tail-marker-xyzzy"
        seedConversation paths (smId meta) [ userMsg bigText ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object [ "session_id" .= sessionIdText (smId meta)
                  , "limit" .= (1 :: Int) ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "[content truncated]" t `shouldBe` True
            T.isInfixOf "permsg-head-marker" t `shouldBe` True
            T.isInfixOf "permsg-tail-marker-xyzzy" t `shouldBe` False
            T.isInfixOf "output truncated at" t `shouldBe` False
            BS.length (TE.encodeUtf8 t) `shouldSatisfy` (< 20000)
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"truncated\":true" recorded `shouldBe` True
        T.isInfixOf "permsg" recorded `shouldBe` False

    it "reads a child session window identically via conversation.idx" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-007"
        seedChildConversation paths (smId parentMeta) childSid
          [ userMsg "child alpha"
          , assistantMsg "child beta"
          , userMsg "child gamma"
          ]
        let op = sessionGetOp paths [callerSessionId]
            args = object
              [ "session_id" .= sessionIdText childSid
              , "limit" .= (2 :: Int)
              ]
        beforeIdx <- runTestApp (opRun op localBackend args)
        let childDir = agentSessionDir paths (smId parentMeta) childSid
        _ <- buildIndex (childDir </> "conversation.jsonl") (childDir </> "conversation.idx")
        afterIdx <- runTestApp (opRun op localBackend args)
        orIsError afterIdx `shouldBe` False
        afterIdx `shouldBe` beforeIdx
        case orParts afterIdx of
          [TrpText t] -> do
            T.isInfixOf "child beta" t `shouldBe` True
            T.isInfixOf "child gamma" t `shouldBe` True
            T.isInfixOf "child alpha" t `shouldBe` False
            T.isInfixOf "child session of" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "caps an oversized session-meta header to the header byte budget" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths
          (meta { smDescription = Just (T.replicate 65536 "d") })
        seedConversation paths (smId meta)
          [ userMsg "tiny body alpha", assistantMsg "tiny body beta" ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            let headerLine = T.takeWhile (/= '\n') t
            BS.length (TE.encodeUtf8 headerLine) `shouldSatisfy` (<= 2048)
            T.isInfixOf "[content truncated]" t `shouldBe` True
            T.isInfixOf "tiny body alpha" t `shouldBe` True
            T.isInfixOf "tiny body beta" t `shouldBe` True
            T.isInfixOf "output truncated at" t `shouldBe` False
            BS.length (TE.encodeUtf8 t) `shouldSatisfy` (<= 98304)
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"truncated\":true" recorded `shouldBe` True
        T.isInfixOf "dddd" recorded `shouldBe` False

    it "leaves a short session description header whole (no marker, not truncated)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths
          (meta { smDescription = Just "short description" })
        seedConversation paths (smId meta) [ userMsg "tiny body alpha" ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "short description" t `shouldBe` True
            T.isInfixOf "[content truncated]" t `shouldBe` False
            T.isInfixOf "output truncated at" t `shouldBe` False
            BS.length (TE.encodeUtf8 t) `shouldSatisfy` (<= 98304)
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"truncated\":false" recorded `shouldBe` True

  describe "read-path secret redaction" $ do
    it "redacts SECRET_MANAGE tool results in a foreign session (SESSION_MANAGE get)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "before the secret"
          , toolUseMsg (ToolCallId "call-1") "SECRET_MANAGE"
          , toolResultMsg "super-secret-value"
          , userMsg "after the secret"
          ]
        let op = sessionManageOp paths inMemorySessionSearchBackend [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("get" :: Text)
            , "session_id" .= sessionIdText (smId meta)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "<redacted:secret>" t `shouldBe` True
            T.isInfixOf "super-secret-value" t `shouldBe` False
            T.isInfixOf "after the secret" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "super-secret-value" recorded `shouldBe` False

    it "renders non-secret op tool results verbatim" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ toolUseMsg (ToolCallId "call-b") "BIN_EXEC"
          , toolResultMsgFor (ToolCallId "call-b") "harmless tool output"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText (smId meta)]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "harmless tool output" t `shouldBe` True
            T.isInfixOf "<redacted:secret>" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"

    it "redacts a result whose tool-use message is outside the window (pre-window margin)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "margin0"
          , toolUseMsg (ToolCallId "call-1") "SECRET_MANAGE"
          , toolResultMsg "super-secret-value"
          , userMsg "window-end"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "order" .= ("front-to-back" :: Text)
            , "offset" .= (2 :: Int)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "<redacted:secret>" t `shouldBe` True
            T.isInfixOf "super-secret-value" t `shouldBe` False
            T.isInfixOf "margin0" t `shouldBe` False
            T.isInfixOf "window-end" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "super-secret-value" recorded `shouldBe` False

    it "redacts a margin-supplied secret via the conversation.idx ranged path" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "margin0"
          , toolUseMsg (ToolCallId "call-1") "SECRET_MANAGE"
          , toolResultMsg "super-secret-value"
          , userMsg "window-end"
          ]
        _ <- buildIndex (sessionConversationPath paths (smId meta))
                        (sessionConversationIndexPath paths (smId meta))
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "order" .= ("front-to-back" :: Text)
            , "offset" .= (2 :: Int)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "<redacted:secret>" t `shouldBe` True
            T.isInfixOf "super-secret-value" t `shouldBe` False
            T.isInfixOf "window-end" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "redacts secret results on the child-resolution branch" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-011"
        seedChildConversation paths (smId parentMeta) childSid
          [ toolUseMsg (ToolCallId "call-1") "SECRET_MANAGE"
          , toolResultMsg "super-secret-value"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object ["session_id" .= sessionIdText childSid]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "<redacted:secret>" t `shouldBe` True
            T.isInfixOf "super-secret-value" t `shouldBe` False
            T.isInfixOf "child session of" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "super-secret-value" recorded `shouldBe` False

  describe "around_index windowing" $ do
    it "centers the window on around_index with true global #N indices (idx path)" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 12)
        _ <- buildIndex (sessionConversationPath paths (smId meta))
                        (sessionConversationIndexPath paths (smId meta))
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (5 :: Int)
            , "limit" .= (4 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg3", "msg4", "msg5", "msg6"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["msg2", "msg7"] $ \m ->
              T.isInfixOf m t `shouldBe` False
            forM_ ["(#3)", "(#4)", "(#5)", "(#6)"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["(#2)", "(#7)"] $ \m ->
              T.isInfixOf m t `shouldBe` False
            let posOf m = T.length (fst (T.breakOn m t))
            posOf "msg3" `shouldSatisfy` (< posOf "msg4")
            posOf "msg4" `shouldSatisfy` (< posOf "msg5")
            posOf "msg5" `shouldSatisfy` (< posOf "msg6")
            T.isInfixOf "messages 4-7 of 12" t `shouldBe` True
            T.isInfixOf "3 before, 5 after" t `shouldBe` True
            T.isInfixOf "around_index=2 for an earlier window" t `shouldBe` True
            T.isInfixOf "around_index=7 for a later window" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"offset\":3" recorded `shouldBe` True
        T.isInfixOf "\"limit\":4" recorded `shouldBe` True
        T.isInfixOf "\"around_index\":5" recorded `shouldBe` True
        T.isInfixOf "\"order\":\"front-to-back\"" recorded `shouldBe` True

    it "overrides offset when both are present" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 12)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (5 :: Int)
            , "offset" .= (99 :: Int)
            , "limit" .= (4 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg3", "msg4", "msg5", "msg6"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["msg2", "msg7"] $ \m ->
              T.isInfixOf m t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"offset\":3" recorded `shouldBe` True

    it "defaults to limit 20 in around mode" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 30)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (15 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg5", "msg24"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["msg4", "msg25"] $ \m ->
              T.isInfixOf m t `shouldBe` False
            T.count "(#" t `shouldBe` 20
            T.isInfixOf "messages 6-25 of 30" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"limit\":20" recorded `shouldBe` True
        T.isInfixOf "\"offset\":5" recorded `shouldBe` True
        T.isInfixOf "\"around_index\":15" recorded `shouldBe` True

    it "clamps a negative around_index to a window from the transcript start" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 12)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (-5 :: Int)
            , "limit" .= (4 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg0", "msg1", "msg2", "msg3"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["msg4", "msg8"] $ \m ->
              T.isInfixOf m t `shouldBe` False
            T.isInfixOf "messages 1-4 of 12" t `shouldBe` True
            T.isInfixOf "8 after" t `shouldBe` True
            T.isInfixOf "around_index=4 for a later window" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"offset\":0" recorded `shouldBe` True
        T.isInfixOf "\"around_index\":-5" recorded `shouldBe` True

    it "clamps an around_index beyond the end to a window ending at the tail" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 12)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (100 :: Int)
            , "limit" .= (4 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg8", "msg9", "msg10", "msg11"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["msg6", "msg7"] $ \m ->
              T.isInfixOf m t `shouldBe` False
            T.isInfixOf "messages 9-12 of 12" t `shouldBe` True
            T.isInfixOf "8 before" t `shouldBe` True
            T.isInfixOf "around_index=7 for an earlier window" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"offset\":8" recorded `shouldBe` True
        T.isInfixOf "\"around_index\":100" recorded `shouldBe` True

    it "anchors near the tail end the window at the newest message" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 12)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (11 :: Int)
            , "limit" .= (4 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg8", "msg11"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            T.isInfixOf "msg7" t `shouldBe` False
            T.isInfixOf "8 before - read with around_index=7 for an earlier window" t
              `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "covers the whole transcript when the around window spans it" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) (numberedMsgs 12)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (6 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg0", "msg11", "(#0)", "(#11)"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            T.isInfixOf "messages 1-12 of 12 (whole transcript)]" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"limit\":12" recorded `shouldBe` True
        T.isInfixOf "\"offset\":0" recorded `shouldBe` True

    it "returns the empty-transcript message without error for an around read" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (5 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> T.isInfixOf "(0 messages in transcript)" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"

    it "applies the byte budget to around windows" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let bigMsgs =
              [ toolResultMsg ("budget payload " <> T.pack (show i) <> " "
                  <> T.replicate 5900 "x")
              | i <- [0 .. 59 :: Int] ]
        seedConversation paths (smId meta) bigMsgs
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (30 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            BS.length (TE.encodeUtf8 t) `shouldSatisfy` (<= 98304)
            T.isInfixOf "output truncated at" t `shouldBe` True
            T.isInfixOf "narrow the window (limit / offset / around_index)" t
              `shouldBe` True
            T.isInfixOf "budget payload 20 " t `shouldBe` True
            T.isInfixOf "budget payload 10 " t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"truncated\":true" recorded `shouldBe` True
        T.isInfixOf "payload" recorded `shouldBe` False

    it "redacts margin-adjacent secrets in around windows" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta)
          [ userMsg "margin0"
          , toolUseMsg (ToolCallId "call-1") "SECRET_MANAGE"
          , toolResultMsg "super-secret-value"
          , userMsg "window-end"
          , userMsg "after-tail"
          ]
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText (smId meta)
            , "around_index" .= (3 :: Int)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "<redacted:secret>" t `shouldBe` True
            T.isInfixOf "super-secret-value" t `shouldBe` False
            T.isInfixOf "window-end" t `shouldBe` True
            T.isInfixOf "margin0" t `shouldBe` False
            T.isInfixOf "after-tail" t `shouldBe` False
            T.isInfixOf "messages 3-4 of 5" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "super-secret-value" recorded `shouldBe` False

    it "refuses an around_index read of a lineage member with the same refusal" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        saveSessionMeta paths (meta { smId = lineageParentSid })
        seedConversation paths lineageParentSid
          [ userMsg "parent secret work"
          , assistantMsg "parent answer"
          ]
        let op = sessionManageOp paths inMemorySessionSearchBackend testLineage
        r <- runTestApp (opRun op localBackend
          (object
            [ "action" .= ("get" :: Text)
            , "session_id" .= sessionIdText lineageParentSid
            , "around_index" .= (0 :: Int)
            ]))
        orIsError r `shouldBe` True
        case orParts r of
          [TrpText t] -> do
            T.isInfixOf "ancestor" t `shouldBe` True
            T.isInfixOf (sessionIdText lineageParentSid) t `shouldBe` True
            T.isInfixOf "parent secret work" t `shouldBe` False
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"ancestor_read\":true" recorded `shouldBe` True

    it "supports around_index on the child-resolution branch" $ do
      withSystemTempDirectory "seal-session-spec" $ \tmp -> do
        let paths = mkPaths tmp
        parentMeta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let childSid = fixedSessionId "20260101-120000-012"
        seedChildConversation paths (smId parentMeta) childSid (numberedMsgs 6)
        let op = sessionGetOp paths [callerSessionId]
        r <- runTestApp (opRun op localBackend
          (object
            [ "session_id" .= sessionIdText childSid
            , "around_index" .= (4 :: Int)
            , "limit" .= (2 :: Int)
            ]))
        orIsError r `shouldBe` False
        case orParts r of
          [TrpText t] -> do
            forM_ ["msg3", "msg4", "(#3)", "(#4)"] $ \m ->
              T.isInfixOf m t `shouldBe` True
            forM_ ["msg2", "msg5"] $ \m ->
              T.isInfixOf m t `shouldBe` False
            T.isInfixOf "child session of" t `shouldBe` True
            T.isInfixOf "messages 4-5 of 6" t `shouldBe` True
          _ -> expectationFailure "expected a single text part"
        let recorded = TE.decodeUtf8 (BL.toStrict (encode (orRecorded r)))
        T.isInfixOf "\"offset\":3" recorded `shouldBe` True
        T.isInfixOf "\"around_index\":4" recorded `shouldBe` True

  describe "SESSION_SEND" $ do
    let testTarget = fixedSessionId "20260101-130000-abc"
        testAncestor = fixedSessionId "20260101-110000-800"

    it "returns 'Turn started' when the session is idle" $ do
      callRef <- newIORef (Nothing :: Maybe (SessionId, Text, SendMode))
      outcomeRef <- newIORef SPOStarted
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> do
                writeIORef callRef (Just (psrTo req, psrMessage req, psrMode req))
                readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("hello world" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> "Turn started" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
      readIORef callRef `shouldReturn` Just (testTarget, "hello world", SendQueued)

    it "returns 'Queued' when the session is running" $ do
      outcomeRef <- newIORef SPOQueued
      let deps = SessionSendDeps
            { ssdSend = Just $ \_ -> readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("hello again" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> "Queued behind a running turn" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"

    it "refuses to send to the current session" $ do
      callRef <- newIORef (Nothing :: Maybe (SessionId, Text, SendMode))
      outcomeRef <- newIORef SPOStarted
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> do
                writeIORef callRef (Just (psrTo req, psrMessage req, psrMode req))
                readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText callerSessionId, "message" .= ("loop" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> "cannot send a message to the current session" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
      readIORef callRef `shouldReturn` Nothing

    it "refuses to send to an ancestor session" $ do
      callRef <- newIORef (Nothing :: Maybe (SessionId, Text, SendMode))
      outcomeRef <- newIORef SPOStarted
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> do
                writeIORef callRef (Just (psrTo req, psrMessage req, psrMode req))
                readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId, testAncestor] deps
          input = object ["session_id" .= sessionIdText testAncestor, "message" .= ("feedback" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> "ancestor session" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
      readIORef callRef `shouldReturn` Nothing

    it "returns the error when the session does not exist" $ do
      outcomeRef <- newIORef (SPOError "session not found")
      let deps = SessionSendDeps
            { ssdSend = Just $ \_ -> readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= ("s_nonexistent" :: Text), "message" .= ("hello" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> "session not found" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"

    it "rejects an empty message at authorization" $ do
      callRef <- newIORef (Nothing :: Maybe (SessionId, Text, SendMode))
      outcomeRef <- newIORef SPOStarted
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> do
                writeIORef callRef (Just (psrTo req, psrMessage req, psrMode req))
                readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      readIORef callRef `shouldReturn` Nothing

    it "rejects a missing session_id at authorization" $ do
      let deps = SessionSendDeps { ssdSend = Just (\_ -> pure SPOStarted) }
          op = sessionSendOp [callerSessionId] deps
          input = object ["message" .= ("hello" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True

    it "passes SendAnswersQuestion to the callback when mode=answer" $ do
      callRef <- newIORef (Nothing :: Maybe (SessionId, Text, SendMode))
      outcomeRef <- newIORef (SPOAnswered "yes")
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> do
                writeIORef callRef (Just (psrTo req, psrMessage req, psrMode req))
                readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("yes" :: Text), "mode" .= ("answer" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> "Consumed as answer" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
      readIORef callRef `shouldReturn` Just (testTarget, "yes", SendAnswersQuestion)

    it "starts a turn when mode=answer but no question is pending" $ do
      callRef <- newIORef (Nothing :: Maybe (SessionId, Text, SendMode))
      outcomeRef <- newIORef SPOStarted
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> do
                writeIORef callRef (Just (psrTo req, psrMessage req, psrMode req))
                readIORef outcomeRef
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("hello" :: Text), "mode" .= ("answer" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText t] -> "Turn started" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
      readIORef callRef `shouldReturn` Just (testTarget, "hello", SendAnswersQuestion)

    it "tells the callback which session is sending" $ do
      reqRef <- newIORef (Nothing :: Maybe PlainSendRequest)
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> writeIORef reqRef (Just req) $> SPOStarted
            }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("hi" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` False
      mReq <- readIORef reqRef
      psrFrom <$> mReq `shouldBe` Just callerSessionId
      psrTo <$> mReq `shouldBe` Just testTarget

    it "carries the message and the mode through to the callback" $ do
      reqRef <- newIORef (Nothing :: Maybe PlainSendRequest)
      let deps = SessionSendDeps
            { ssdSend = Just $ \req -> writeIORef reqRef (Just req) $> SPOAnswered "ok"
            }
          op = sessionSendOp [callerSessionId] deps
          input = object
            [ "session_id" .= sessionIdText testTarget
            , "message" .= ("the text" :: Text)
            , "mode" .= ("answer" :: Text) ]
      _ <- runTestApp (opRun op localBackend input)
      mReq <- readIORef reqRef
      psrMessage <$> mReq `shouldBe` Just "the text"
      psrMode <$> mReq `shouldBe` Just SendAnswersQuestion

    it "returns a graceful error when send wiring is absent" $ do
      let deps = SessionSendDeps { ssdSend = Nothing }
          op = sessionSendOp [callerSessionId] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("hello" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> "not available" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"

    it "refuses when the wiring supplies no lineage, and sends nothing" $ do
      callRef <- newIORef False
      let deps = SessionSendDeps
            { ssdSend = Just $ \_ -> writeIORef callRef True $> SPOStarted }
          op = sessionSendOp [] deps
          input = object ["session_id" .= sessionIdText testTarget, "message" .= ("hello" :: Text)]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> "no session lineage" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
      readIORef callRef `shouldReturn` False

    it "rejects a message exceeding the 100 KiB cap" $ do
      let deps = SessionSendDeps { ssdSend = Just (\_ -> pure SPOStarted) }
          op = sessionSendOp [callerSessionId] deps
          bigMsg = T.replicate 102401 "x"
          input = object ["session_id" .= sessionIdText testTarget, "message" .= bigMsg]
      r <- runTestApp (opRun op localBackend input)
      orIsError r `shouldBe` True
      case orParts r of
        [TrpText t] -> "100 KiB limit" `T.isInfixOf` t `shouldBe` True
        _ -> expectationFailure "expected one text part"
