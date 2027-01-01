{-# LANGUAGE OverloadedStrings #-}
module Seal.Transcript.Reconstruct
  ( reconstruct
  , reconstructStreaming
  , reconstructStreamingPage
  ) where

import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class (Message (..), ToolChoice (..), ToolDefinition (..))
import Seal.Transcript.ConvIndex
  ( ConvIndexHandles, readConvLinesWith, withConvIndex
  , convLineCount )
import Seal.Transcript.Entries
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))

maxLinesPerEntry :: Int
maxLinesPerEntry = 100

capStart :: Int -> Int -> Int
capStart start end = max start (end - maxLinesPerEntry)

reconstruct :: [Message] -> [EntryRecord] -> [TranscriptEntry]
reconstruct conv = go 0 Nothing
  where
    go :: Int -> Maybe Envelope -> [EntryRecord] -> [TranscriptEntry]
    go _ _       [] = []
    go start mEnv (e : es) =
      case erKind e of
        EKRequest ->
          let env = effectiveAtE e mEnv
              end = erConvLen e
              msgs = take (end - start) (drop start conv)
              sys = if envSystem env /= (envSystem =<< mEnv)
                      then envSystem env
                      else Nothing
              tools = if envTools env /= maybe [] envTools mEnv
                        then Just (envTools env)
                        else Nothing
              payload = requestPayload env sys tools msgs
              entry = toEntry end e Request (modelOf env) payload
          in entry : go end (Just env) es
        EKResponse ->
          let end = erConvLen e
              msgs = take (end - start) (drop start conv)
              payload = responsePayload mEnv msgs e
              entry = toEntry end e Response (mEnv >>= modelOf) payload
          in entry : go end mEnv es
        EKHarness ->
          let delta = erConvLen e
              end = start + delta
              payload = harnessPayload (take delta (drop start conv)) e
              entry = toEntry end e Request Nothing payload
          in entry : go end mEnv es
        EKCompaction ->
          let end = erConvLen e
              entry = toEntry end e Request Nothing (compactionPayload e)
          in entry : go end mEnv es

effectiveAtE :: EntryRecord -> Maybe Envelope -> Envelope
effectiveAtE e mEnv =
  let baseline = fromMaybe defaultEnv mEnv
  in case erEnvelope e of
       Nothing -> baseline
       Just d  -> applyDelta baseline d

defaultEnv :: Envelope
defaultEnv = Envelope (ModelId "") Nothing [] ToolAuto 0

-- | The model to attribute to an entry: the envelope's model, or 'Nothing'
-- when the envelope carries no model.
--
-- A request written without an envelope delta reconstructs against
-- 'defaultEnv', whose model is the empty string. The frontend uses this
-- value as the message label, so an empty label must never be emitted —
-- 'Nothing' lets the frontend fall back to its own label instead.
modelOf :: Envelope -> Maybe ModelId
modelOf env = case envModel env of
  m@(ModelId t)
    | not (T.null t) -> Just m
    | otherwise      -> Nothing

requestPayload :: Envelope -> Maybe Text -> Maybe [ToolDefinition] -> [Message] -> Value
requestPayload env sys mTools msgs = object $
  [ "model"      .= envModel env
  , "messages"   .= msgs
  ] <> toolsField
    <> [ "toolChoice" .= envToolChoice env
       , "maxTokens"  .= envMaxTokens env
       ] <> systemField
  where
    systemField = case sys of
      Nothing -> []
      Just s  -> ["system" .= s]
    toolsField = case mTools of
      Nothing -> []
      Just ts -> ["tools" .= ts]

responsePayload :: Maybe Envelope -> [Message] -> EntryRecord -> Value
responsePayload mEnv msgs e = object
  [ "model"    .= (envModel <$> mEnv)
  , "content"  .= concatMap msgContent msgs
  , "usage"    .= erUsage e
  , "stop"     .= erStop e
  , "durationMs" .= erDurationMs e
  ]

compactionPayload :: EntryRecord -> Value
compactionPayload e =
  case (summary, folded, keptFrom) of
    (Just s, Just f, Just k) ->
      object ["compaction" .= object
        [ "summary" .= s, "folded" .= f, "keptFrom" .= k ]]
    _ -> Null
  where
    summary = case Map.lookup "checkpoint.summary" (erMeta e) of
      Just (String t) | not (T.null (T.strip t)) -> Just t
      _ -> Nothing
    folded = readInt "checkpoint.folded"
    keptFrom = readInt "checkpoint.keptFrom"
    readInt key = case Map.lookup key (erMeta e) of
      Just v -> case A.fromJSON v of
        A.Success n -> Just (n :: Int)
        A.Error _ -> Nothing
      Nothing -> Nothing

harnessPayload :: [Message] -> EntryRecord -> Value
harnessPayload msgs e =
  let base = object
        [ "messages" .= msgs
        , "harness"  .= erHarness e
        , "op"       .= (Map.lookup "op" (erMeta e) :: Maybe Value)
        , "input"    .= (Map.lookup "input" (erMeta e) :: Maybe Value)
        , "result"   .= (Map.lookup "result" (erMeta e) :: Maybe Value)
        , "channel"  .= (Map.lookup "channel" (erMeta e) :: Maybe Value)
        , "modelChange" .= (Map.lookup "modelChange" (erMeta e) :: Maybe Value)
        , "stopNote" .= (Map.lookup "stopNote" (erMeta e) :: Maybe Value)
        ]
      withFailure = attachMeta "failure" base
      attachMeta key v = case Map.lookup key (erMeta e) of
        Nothing -> v
        Just x  -> case v of
          Object o -> Object (KeyMap.insert (Key.fromText key) x o)
          other    -> other
      attachBoth = attachMeta "machine" . attachMeta "callId"
      withSessionNotice = attachMeta "sessionNotice"
      withMachineAndCallId = withSessionNotice (attachBoth withFailure)
  in case Map.lookup "approval" (erMeta e) of
       Nothing -> withMachineAndCallId
       Just approvalVal -> withSessionNotice $ attachBoth $ object
         [ "messages" .= msgs
         , "harness"  .= erHarness e
         , "op"       .= (Map.lookup "op" (erMeta e) :: Maybe Value)
         , "input"    .= (Map.lookup "input" (erMeta e) :: Maybe Value)
         , "result"   .= (Map.lookup "result" (erMeta e) :: Maybe Value)
         , "channel"  .= (Map.lookup "channel" (erMeta e) :: Maybe Value)
         , "approval" .= approvalVal
         ]

toEntry
  :: Int
  -> EntryRecord -> Direction -> Maybe ModelId -> Value -> TranscriptEntry
toEntry convLenAfter e dir model payload = TranscriptEntry
  { teId = erId e
  , teTimestamp = erTimestamp e
  , teModel = model
  , teDirection = dir
  , tePayload = payload
  , teDurationMs = erDurationMs e
  , teCorrelation = erCorrelation e
  , teConvLen = Just convLenAfter
  , teMeta = erMeta e
  }

reconstructStreaming
  :: FilePath
  -> FilePath
  -> [EntryRecord]
  -> IO [TranscriptEntry]
reconstructStreaming convPath idxPath entries = do
  lc <- convLineCount idxPath
  withConvIndex convPath idxPath $ \hs -> go hs lc 0 Nothing entries
  where
    go :: ConvIndexHandles -> Int -> Int -> Maybe Envelope -> [EntryRecord] -> IO [TranscriptEntry]
    go _ _ _ _       [] = pure []
    go hs lc start mEnv (e : es) =
      case erKind e of
        EKRequest -> do
          let env = effectiveAtE e mEnv
              end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let sys = if envSystem env /= (envSystem =<< mEnv)
                      then envSystem env
                      else Nothing
              tools = if envTools env /= maybe [] envTools mEnv
                        then Just (envTools env)
                        else Nothing
              payload = requestPayload env sys tools (msgsFromEither eMsgs)
              entry = toEntry end e Request (modelOf env) payload
          rest <- go hs lc end (Just env) es
          pure (entry : rest)
        EKResponse -> do
          let end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = responsePayload mEnv (msgsFromEither eMsgs) e
              entry = toEntry end e Response (mEnv >>= modelOf) payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKHarness -> do
          let end = start + erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = harnessPayload (msgsFromEither eMsgs) e
              entry = toEntry end e Request Nothing payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKCompaction -> do
          let end = erConvLen e
              entry = toEntry end e Request Nothing (compactionPayload e)
          rest <- go hs lc end mEnv es
          pure (entry : rest)

    readMsgsH :: ConvIndexHandles -> Int -> Int -> Int -> IO (Either a [Message])
    readMsgsH hs lc s e
      | s >= e = pure (Right [])
      | otherwise = do
          result <- readConvLinesWith hs lc s e
          pure (case result of
                   Right ms -> Right ms
                   Left _   -> Right [])

    msgsFromEither :: Either a [Message] -> [Message]
    msgsFromEither (Right ms) = ms
    msgsFromEither (Left _)   = []

reconstructStreamingPage
  :: FilePath
  -> FilePath
  -> [EntryRecord]
  -> Int
  -> Int
  -> IO [TranscriptEntry]
reconstructStreamingPage convPath idxPath entries startEntry limit = do
  lc <- convLineCount idxPath
  let (startConv, mEnv, _) = foldToStart entries 0 Nothing startEntry
      pageEntries = take limit (drop startEntry entries)
      endConv = case reverse pageEntries of
        [] -> startConv
        (lastE : _) -> erConvLen lastE
  putStrLn $ "[reconstruct] page entries=" <> show (length pageEntries)
           <> " startEntry=" <> show startEntry
           <> " convLines=" <> show (endConv - startConv)
           <> " convRange=[" <> show startConv <> ".." <> show endConv <> "]"
  withConvIndex convPath idxPath $ \hs -> go hs lc startConv mEnv pageEntries
  where
    foldToStart :: [EntryRecord] -> Int -> Maybe Envelope -> Int -> (Int, Maybe Envelope, [EntryRecord])
    foldToStart [] start mEnv _ = (start, mEnv, [])
    foldToStart (e : es) start mEnv n
      | n <= 0    = (start, mEnv, e : es)
      | otherwise =
          case erKind e of
            EKRequest ->
              let env = effectiveAtE e mEnv
              in foldToStart es (erConvLen e) (Just env) (n - 1)
            EKResponse ->
              foldToStart es (erConvLen e) mEnv (n - 1)
            EKHarness ->
              foldToStart es (start + erConvLen e) mEnv (n - 1)
            EKCompaction ->
              foldToStart es (erConvLen e) mEnv (n - 1)

    go :: ConvIndexHandles -> Int -> Int -> Maybe Envelope -> [EntryRecord] -> IO [TranscriptEntry]
    go _ _ _ _       [] = pure []
    go hs lc start mEnv (e : es) =
      case erKind e of
        EKRequest -> do
          let env = effectiveAtE e mEnv
              end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let sys = if envSystem env /= (envSystem =<< mEnv)
                      then envSystem env
                      else Nothing
              tools = if envTools env /= maybe [] envTools mEnv
                        then Just (envTools env)
                        else Nothing
              payload = requestPayload env sys tools (msgsFromEither eMsgs)
              entry = toEntry end e Request (modelOf env) payload
          rest <- go hs lc end (Just env) es
          pure (entry : rest)
        EKResponse -> do
          let end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = responsePayload mEnv (msgsFromEither eMsgs) e
              entry = toEntry end e Response (mEnv >>= modelOf) payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKHarness -> do
          let end = start + erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = harnessPayload (msgsFromEither eMsgs) e
              entry = toEntry end e Request Nothing payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKCompaction -> do
          let end = erConvLen e
              entry = toEntry end e Request Nothing (compactionPayload e)
          rest <- go hs lc end mEnv es
          pure (entry : rest)

    readMsgsH :: ConvIndexHandles -> Int -> Int -> Int -> IO (Either a [Message])
    readMsgsH hs lc s e
      | s >= e = pure (Right [])
      | otherwise = do
          result <- readConvLinesWith hs lc s e
          pure (case result of
                   Right ms -> Right ms
                   Left _   -> Right [])

    msgsFromEither :: Either a [Message] -> [Message]
    msgsFromEither (Right ms) = ms
    msgsFromEither (Left _)   = []
