{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Model
  ( modelCommandSpec
  , modelCommandSpecForSession
  , ModelTranscriptWriter
  , noModelTranscriptWriter
  , mkModelTranscriptWriter
  ) where

import Control.Monad (void)
import Data.Either (fromRight)
import Data.IORef (readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Aeson (object, (.=))
import Data.Map.Strict qualified as Map
import Data.Time (UTCTime, getCurrentTime)
import Options.Applicative

import Seal.Channel.Caps (ChannelCaps (..))
import Seal.Command.Provider (ProviderRuntime (..))
import Seal.Command.Spec
  ( Availability (..), CommandAction (..), CommandGroup (..), commandAction
  , CommandName (..), CommandSpec (..) )
import Seal.Config.File
  ( ProviderConfig (..), RuntimeConfig, defaultRuntimeConfig, loadRuntimeConfig
  , providerDefaultModel, updateRuntimeConfig, upsertProvider )
import Seal.Config.Paths (SealPaths, sessionDir)
import Seal.Core.Types (ModelId (..), SessionId)
import Seal.Core.TurnEngine (broadcastNewEntries, loadSessionMeta)
import Seal.Gateway.StreamBroker (StreamBroker)
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Handles.Transcript (IndexedTranscriptHandle (..), IndexedTranscriptWrite (..), withIndexedTranscript)
import Seal.Providers.Registry
  ( KnownProvider, configuredProviders, defaultModelFor, knownProviders, listSome
  , parseProvider, providerLabel, resolveDefaultModel, resolveProvider )
import Seal.Session.Lock (SessionLocks, tryWithSessionLock)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Store (SessionRuntime (..), saveSessionMeta)
import Seal.Transcript.Entries (EntryKind (..), EntryRecord (..))
import Seal.Vault.Commands (VaultRuntime (..))

newtype ModelTranscriptWriter = ModelTranscriptWriter (Maybe (SessionId -> Text -> Text -> IO ()))

noModelTranscriptWriter :: ModelTranscriptWriter
noModelTranscriptWriter = ModelTranscriptWriter Nothing

mkModelTranscriptWriter :: SealPaths -> SessionLocks -> Maybe StreamBroker -> ModelTranscriptWriter
mkModelTranscriptWriter paths locks mBroker =
  ModelTranscriptWriter $ Just $ \sid provider model -> do
    let dir = sessionDir paths sid
    mMeta <- loadSessionMeta paths sid
    now <- getCurrentTime
    entryId <- harnessIdToText <$> newHarnessId
    let createdAt = maybe now smCreatedAt mMeta
    void $ tryWithSessionLock locks sid $ withIndexedTranscript dir $ \h -> do
      itwRecordAndAck h (IndexedTranscriptWrite [] (modelChangeEntry entryId now provider model))
      broadcastNewEntries mBroker paths sid model createdAt

modelChangeEntry :: Text -> UTCTime -> Text -> Text -> EntryRecord
modelChangeEntry entryId now provider model = EntryRecord
  { erId = entryId
  , erTimestamp = now
  , erKind = EKHarness
  , erConvLen = 0
  , erEnvelope = Nothing
  , erUsage = Nothing
  , erStop = Nothing
  , erDurationMs = Nothing
  , erHarness = Just "model-change"
  , erCorrelation = Nothing
  , erMeta = Map.fromList
      [ ("modelChange", object ["provider" .= provider, "model" .= model]) ]
  }

modelCommandSpec :: ProviderRuntime -> SessionRuntime -> ModelTranscriptWriter -> CommandSpec
modelCommandSpec pr sr (ModelTranscriptWriter mw) =
  modelCommandSpecWith pr (Just <$> readIORef (srActive sr)) save mw
  where
    save m = do
      writeIORef (srActive sr) m
      saveSessionMeta (srPaths sr) m

modelCommandSpecForSession
  :: ProviderRuntime -> SealPaths -> IO SessionId -> ModelTranscriptWriter -> CommandSpec
modelCommandSpecForSession pr paths resolveSid (ModelTranscriptWriter mw) =
  modelCommandSpecWith pr resolveMeta save mw
  where
    resolveMeta = do
      sid <- resolveSid
      loadSessionMeta paths sid
    save = saveSessionMeta paths

modelCommandSpecWith
  :: ProviderRuntime
  -> IO (Maybe SessionMeta)
  -> (SessionMeta -> IO ())
  -> Maybe (SessionId -> Text -> Text -> IO ())
  -> CommandSpec
modelCommandSpecWith pr resolveMeta save mWriter = CommandSpec
  { csName         = CommandName "model"
  , csAliases      = []
  , csGroup        = GroupModel
  , csSynopsis     = "List models and set the active session's model"
  , csParserInfo   = modelParserInfo pr resolveMeta save mWriter
  , csAvailability = InteractiveOnly
  }

modelParserInfo
  :: ProviderRuntime -> IO (Maybe SessionMeta) -> (SessionMeta -> IO ())
  -> Maybe (SessionId -> Text -> Text -> IO ()) -> ParserInfo CommandAction
modelParserInfo pr resolveMeta save mWriter =
  info (modelParser pr resolveMeta save mWriter <**> helper)
    (  progDesc "List known providers/models and choose the session's model"
    <> header   "model — inspect and set the active session's model"
    )

modelParser
  :: ProviderRuntime -> IO (Maybe SessionMeta) -> (SessionMeta -> IO ())
  -> Maybe (SessionId -> Text -> Text -> IO ()) -> Parser CommandAction
modelParser pr resolveMeta save mWriter = hsubparser
  (  command "list"
       (info (listCmd pr resolveMeta <$> optional listProvArg)
             (progDesc "List known providers, or a provider's live models"))
  <> command "use"
       (info (useCmd pr resolveMeta save mWriter <$> provArg <*> optional modelArg)
             (progDesc "Set the session's provider and model (model optional)"))
  <> command "default"
       (info (defaultCmd pr <$> provArg <*> modelArg)
             (progDesc "Set a provider's default model"))
  <> metavar "COMMAND"
  )

provArg :: Parser Text
provArg = T.pack <$> strArgument (metavar "PROVIDER" <> help "Provider id (e.g. anthropic)")

listProvArg :: Parser Text
listProvArg = T.pack <$> strArgument
  (metavar "PROVIDER" <> help "Provider id to list live models for (e.g. ollama)")

modelArg :: Parser Text
modelArg = T.pack <$> strArgument (metavar "MODEL" <> help "Model id")

listCmd
  :: ProviderRuntime -> IO (Maybe SessionMeta) -> Maybe Text -> CommandAction
listCmd pr resolveMeta Nothing = commandAction $ \caps -> do
  eCfg <- loadRuntimeConfig (prConfigPath pr)
  let cfg = fromRight defaultRuntimeConfig eCfg
  mh <- readIORef (vrHandleRef (prVault pr))
  configured <- configuredProviders mh cfg
  if null configured
    then ccSend caps "no providers configured — run /provider add <provider>"
    else mapM_ (reportProviderQuiet pr caps cfg) configured
  mActive <- resolveMeta
  let activeLine = case mActive of
        Just a  -> "active: " <> smProvider a <> "/" <> smModel a
        Nothing -> "active: (no session)"
  ccSend caps activeLine
listCmd pr _ (Just provLbl) = commandAction $ \caps ->
  case parseProvider provLbl of
    Nothing -> ccSend caps (unknownProviderMsg provLbl)
    Just kp -> do
      eCfg <- loadRuntimeConfig (prConfigPath pr)
      let cfg = fromRight defaultRuntimeConfig eCfg
      reportProviderLoud pr caps cfg kp

reportProviderQuiet
  :: ProviderRuntime -> ChannelCaps -> RuntimeConfig -> KnownProvider -> IO ()
reportProviderQuiet pr caps cfg kp = do
  let lbl   = providerLabel kp
      ModelId dm = resolveDefaultModel (providerDefaultModel cfg lbl) lbl
  mh <- readIORef (vrHandleRef (prVault pr))
  eProv <- resolveProvider mh (prManager pr) cfg kp (defaultModelFor kp) (prCallCounter pr)
  eModels <- case eProv of
    Left _    -> pure (Left "unresolved")
    Right sp -> listSome sp
  case eModels of
    Left _   -> ccSend caps (lbl <> " (default model: " <> dm <> ")")
    Right [] -> ccSend caps (lbl <> " (default model: " <> dm <> ")")
    Right ms -> do
      ccSend caps (lbl <> " models (live):")
      mapM_ (\(ModelId m) -> ccSend caps ("  " <> m)) ms

reportProviderLoud
  :: ProviderRuntime -> ChannelCaps -> RuntimeConfig -> KnownProvider -> IO ()
reportProviderLoud pr caps cfg kp = do
  let lbl   = providerLabel kp
  mh <- readIORef (vrHandleRef (prVault pr))
  eProv <- resolveProvider mh (prManager pr) cfg kp (defaultModelFor kp) (prCallCounter pr)
  case eProv of
    Left e   -> ccSend caps ("could not list " <> lbl <> " models: " <> e)
    Right sp -> do
      eModels <- listSome sp
      case eModels of
        Left e   -> ccSend caps ("could not list " <> lbl <> " models: " <> e)
        Right [] -> ccSend caps (lbl <> " has no models available")
        Right ms -> do
          ccSend caps (lbl <> " models (live):")
          mapM_ (\(ModelId m) -> ccSend caps ("  " <> m)) ms

useCmd
  :: ProviderRuntime
  -> IO (Maybe SessionMeta)
  -> (SessionMeta -> IO ())
  -> Maybe (SessionId -> Text -> Text -> IO ())
  -> Text
  -> Maybe Text
  -> CommandAction
useCmd pr resolveMeta save mWriter provLbl mModel = commandAction $ \caps ->
  case parseProvider provLbl of
    Nothing -> ccSend caps (unknownProviderMsg provLbl)
    Just kp -> do
      model <- case mModel of
        Just m  -> pure m
        Nothing -> do
          eCfg <- loadRuntimeConfig (prConfigPath pr)
          let cfg = fromRight defaultRuntimeConfig eCfg
              ModelId m = resolveDefaultModel (providerDefaultModel cfg (providerLabel kp)) (providerLabel kp)
          pure m
      mActive <- resolveMeta
      case mActive of
        Nothing -> ccSend caps "no active session to update"
        Just m0 -> do
          let lbl = providerLabel kp
              m1 = m0 { smProvider = lbl, smModel = model, smModelChosen = True }
              confirm = "session model set to " <> lbl <> "/" <> model
          save m1
          case mWriter of
            Just w  -> w (smId m1) lbl model
            Nothing -> pure ()
          ccSend caps confirm

defaultCmd :: ProviderRuntime -> Text -> Text -> CommandAction
defaultCmd pr provLbl model = commandAction $ \caps ->
  case parseProvider provLbl of
    Nothing -> ccSend caps (unknownProviderMsg provLbl)
    Just kp -> do
      res <- updateRuntimeConfig (prConfigPath pr)
               (upsertProvider (providerLabel kp) (\p -> p { pcDefaultModel = Just model }))
      case res of
        Left e   -> ccSend caps e
        Right () -> ccSend caps (providerLabel kp <> " default model set to " <> model)

unknownProviderMsg :: Text -> Text
unknownProviderMsg lbl =
  "unknown provider: " <> lbl <> " (known: "
    <> T.intercalate ", " (map providerLabel knownProviders) <> ")"
