{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Transcript
  ( readTranscriptEntries
  , readTranscriptEntriesTimed
  , readTranscriptEntriesLimited
  , ReadLimit (..)
  , limitFromMaybe
  , TranscriptSource (..)
  , TranscriptTimings (..)
  , renderServerTiming
  , setEncodeMs
  , firstUserMessageSnippet
  , firstUserMessageSnippetFast
  , sessionEntryFactsFast
  , SessionEntryFacts (..)
  , showIso
  , reconEntryToFrontend
  , reconEntriesToFrontend
  , teLineToFrontend
  , convLineToFrontend
  , trailingConvEntries
  ) where

import Data.Aeson (Value (..), object, (.=))
import Control.Exception (catch, SomeException)
import Data.Aeson qualified as A
import Data.Aeson.Key (Key)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Debug.Trace (trace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, defaultTimeLocale, diffUTCTime, formatTime, getCurrentTime)
import Data.Vector qualified as V
import System.Directory (doesFileExist)
import System.Posix.Process (getProcessID)
import System.Process (readProcess)

import Katip (Severity (DebugS), ls)
import Seal.Logging.Global (globalLogIO)
import Seal.Config.Paths
  (SealPaths, sessionConversationPath
  , sessionEntriesPath, sessionTranscriptPath
  , SessionTranscriptFiles (..), sessionTranscriptDir)
import Seal.Core.Types (SessionId)
import Seal.Providers.Class (ContentBlock (..), Message (..), Role (..), Usage (..))
import Seal.Transcript.ConvIndex
  (convLineCount, ensureIndex, readConvLinesRaw)
import Seal.Transcript.Entries (EntryRecord (..), EntryKind (..))
import Seal.Transcript.ToolTally (ToolTally (..), sumTallies, tallyFromMeta)
import Seal.Transcript.Reconstruct (reconstructStreaming, reconstructStreamingPage)
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))
import Seal.Util.StrictIO (readFileTextStrict, streamFirstMatch)

vmRSS :: IO Text
vmRSS = do
  exists <- doesFileExist "/proc/self/status"
  if exists
    then do
      raw <- readFileTextStrict "/proc/self/status"
      pure $ case [l | l <- T.lines raw, T.isPrefixOf "VmRSS:" l] of
        (l : _) -> T.strip l
        []      -> "N/A"
    else vmRSSMacOS `catch` \(_ :: SomeException) -> pure "N/A"

vmRSSMacOS :: IO Text
vmRSSMacOS = do
  pid <- getProcessID
  rss <- readProcess "ps" ["-o", "rss=", "-p", show pid] ""
  pure (T.strip (T.pack rss))

data ReadLimit
  = ReadAll
  | ReadLastN Int
  | ReadFirstN Int
  deriving (Eq, Show)

limitFromMaybe :: Maybe Int -> ReadLimit
limitFromMaybe Nothing  = ReadAll
limitFromMaybe (Just n) = ReadLastN n

data TranscriptSource
  = TSMissing
  | TSLegacy
  | TSConvEntries
  | TSConvOnly
  deriving (Eq, Show)

data TranscriptTimings = TranscriptTimings
  { ttSource       :: TranscriptSource
  , ttEntryCount   :: Int
  , ttFileReadMs   :: Integer
  , ttParseMs      :: Integer
  , ttReconstructMs :: Integer
  , ttRewriteMs    :: Integer
  , ttEncodeMs     :: Integer
  , ttTotalMs      :: Integer
  }

renderServerTiming :: TranscriptTimings -> BC.ByteString
renderServerTiming t =
  let phase name ms desc =
        BC.pack name <> ";dur=" <> BC.pack (show ms) <> ";desc=\"" <> BC.pack desc <> "\""
      tag name desc = BC.pack name <> ";desc=\"" <> BC.pack desc <> "\""
      srcDesc = case ttSource t of
        TSMissing      -> "missing"
        TSLegacy       -> "legacy"
        TSConvEntries  -> "conv+entries"
        TSConvOnly     -> "conv-only"
      parts =
        [ phase "tt" (ttTotalMs t)       "total"
        , phase "fr" (ttFileReadMs t)    "file-read"
        , phase "pr" (ttParseMs t)        "parse"
        , phase "rc" (ttReconstructMs t) "reconstruct"
        , phase "rw" (ttRewriteMs t)      "rewrite"
        , phase "en" (ttEncodeMs t)       "encode"
        , tag  "src" srcDesc
        , tag  "n"   (show (ttEntryCount t))
        ]
  in BC.intercalate ", " parts

setEncodeMs :: Integer -> Integer -> TranscriptTimings -> TranscriptTimings
setEncodeMs encodeMs totalMs tt = tt { ttEncodeMs = encodeMs, ttTotalMs = totalMs }

readTranscriptEntries
  :: SealPaths -> Text -> String -> SessionId -> IO [Value]
readTranscriptEntries paths model fallbackTs sid =
  fst <$> readTranscriptEntriesTimed paths model fallbackTs sid ReadAll

readTranscriptEntriesLimited
  :: ReadLimit -> SealPaths -> Text -> String -> SessionId -> IO [Value]
readTranscriptEntriesLimited lim paths model fallbackTs sid =
  fst <$> readTranscriptEntriesTimed paths model fallbackTs sid lim

readTranscriptEntriesTimed
  :: SealPaths -> Text -> String -> SessionId -> ReadLimit -> IO ([Value], TranscriptTimings)
readTranscriptEntriesTimed paths model fallbackTs sid rlim = do
  tStart <- getCurrentTime
  SessionTranscriptFiles{ stfLegacy = legacyPath, stfConversation = convPath
                        , stfEntries = entriesPath, stfIndex = idxPath
                        } <- sessionTranscriptDir paths sid
  legacyExists <- doesFileExist legacyPath
  convExists   <- doesFileExist convPath
  if legacyExists
    then do
      tFr0 <- getCurrentTime
      raw <- readFileTextStrict legacyPath
      tFr1 <- getCurrentTime
      tPr0 <- getCurrentTime
      let vals = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                          (filter (not . T.null) (T.lines raw))
      tPr1 <- getCurrentTime
      tRw0 <- getCurrentTime
      let frontend = map teLineToFrontend vals
          limited = case rlim of
            ReadAll     -> frontend
            ReadLastN n -> drop (max 0 (length frontend - n)) frontend
            ReadFirstN n -> take n frontend
      tRw1 <- getCurrentTime
      tEnd <- getCurrentTime
      let tt = TranscriptTimings
            { ttSource        = TSLegacy
            , ttEntryCount    = length frontend
            , ttFileReadMs    = ms tFr0 tFr1
            , ttParseMs       = ms tPr0 tPr1
            , ttReconstructMs = 0
            , ttRewriteMs     = ms tRw0 tRw1
            , ttEncodeMs      = 0
            , ttTotalMs       = ms tStart tEnd
            }
      pure (limited, tt)
    else if convExists
      then do
        entriesExist <- doesFileExist entriesPath
        if entriesExist
          then do
            tFr2 <- getCurrentTime
            eraw <- readFileTextStrict entriesPath
            tFr3 <- getCurrentTime
            tPr2 <- getCurrentTime
            let evs = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                               (filter (not . T.null) (T.lines eraw)) :: [EntryRecord]
            tPr3 <- getCurrentTime
            rssIdx0 <- vmRSS
            tIdx0 <- getCurrentTime
            idxResult <- ensureIndex convPath idxPath
            tIdx1 <- getCurrentTime
            rssIdx1 <- vmRSS
            globalLogIO DebugS $ ls $ "[transcript] ensureIndex " <> show idxResult
                     <> " (" <> show (ms tIdx0 tIdx1 :: Integer) <> "ms) rss=" <> T.unpack rssIdx0 <> " -> " <> T.unpack rssIdx1
            totalLines <- convLineCount idxPath
            let maxConvLen = if null evs then 0 else maximum (map erConvLen evs)
                trailingCount = totalLines - maxConvLen
            let (reconLimit, trailingLimit, fromBeginning) = case rlim of
                  ReadLastN n | n > 0 ->
                    let trailingBudget = min n (min trailingCount (n `div` 2))
                        reconBudget = n - trailingBudget
                    in (Just reconBudget, trailingBudget, False)
                  ReadFirstN n | n > 0 ->
                    let reconBudget = min n (length evs)
                        trailingBudget = max 0 (n - reconBudget)
                    in (Just reconBudget, min trailingBudget trailingCount, True)
                  _ -> (Nothing, trailingCount, False)
            rssRecon0 <- vmRSS
            tRc0 <- getCurrentTime
            (reconstructed, reconStartIdx) <- case reconLimit of
              Just n | n > 0 && n < length evs ->
                let start = if fromBeginning then 0 else length evs - n
                in (, start) <$> reconstructStreamingPage convPath idxPath evs start n
              _ -> (, 0) <$> reconstructStreaming convPath idxPath evs
            let reconFrontend = reconEntriesToFrontend reconStartIdx reconstructed
            let trailingStart = if fromBeginning
                                then 0
                                else max 0 (trailingCount - trailingLimit)
            trailing <- if trailingCount > 0 && trailingLimit > 0
              then do
                let readStart = maxConvLen + trailingStart
                    readEnd = maxConvLen + min trailingCount (trailingStart + trailingLimit)
                globalLogIO DebugS $ ls $ "[transcript] trailing-read readStart=" <> show readStart <> " readEnd=" <> show readEnd <> " (convLines " <> show readStart <> ".." <> show (readEnd - 1) <> ")"
                eTrailingVals <- readConvLinesRaw convPath idxPath readStart readEnd
                let trailingVals = case eTrailingVals of
                      Right vs -> vs
                      Left err -> trace ("[transcript] trailing-read ERROR: " <> T.unpack err) []
                globalLogIO DebugS $ ls $ "[transcript] trailing-read got " <> show (length trailingVals) <> " values"
                pure (trailingConvEntries model fallbackTs (maxConvLen + trailingStart) trailingVals)
              else do
                globalLogIO DebugS $ ls $ "[transcript] trailing-read SKIPPED trailingCount=" <> show trailingCount <> " trailingLimit=" <> show trailingLimit
                pure []
            let frontend = reconFrontend <> trailing
            rssRecon1 <- vmRSS
            tRc1 <- getCurrentTime
            tEnd <- getCurrentTime
            globalLogIO DebugS $ ls $ "[transcript] conv+entries sid=" <> show sid
                     <> " evs=" <> show (length evs)
                     <> " totalLines=" <> show totalLines
                     <> " maxConvLen=" <> show maxConvLen
                     <> " trailingCount=" <> show trailingCount
                    <> " rlim=" <> show rlim
                     <> " reconLimit=" <> show reconLimit
                     <> " trailingLimit=" <> show trailingLimit
                     <> " reconFrontend=" <> show (length reconFrontend)
                     <> " trailing=" <> show (length trailing)
                     <> " frontend=" <> show (length frontend)
                     <> " rss=" <> T.unpack rssRecon0 <> " -> " <> T.unpack rssRecon1
                     <> " idxMs=" <> show (ms tIdx0 tIdx1 :: Integer)
            let tt = TranscriptTimings
                  { ttSource        = TSConvEntries
                  , ttEntryCount    = length evs + trailingCount
                  , ttFileReadMs    = ms tFr2 tFr3
                  , ttParseMs       = ms tPr2 tPr3
                  , ttReconstructMs = ms tRc0 tRc1
                  , ttRewriteMs     = 0
                  , ttEncodeMs      = 0
                  , ttTotalMs       = ms tStart tEnd
                  }
            pure (frontend, tt)
          else do
            _ <- ensureIndex convPath idxPath
            totalLines <- convLineCount idxPath
            let (readStart, readCount) = case rlim of
                  ReadLastN n | n >= 0 && n < totalLines -> (totalLines - n, n)
                  ReadFirstN n | n >= 0 && n < totalLines -> (0, n)
                  _ -> (0, totalLines)
            tRw0 <- getCurrentTime
            eMsgs <- readConvLinesRaw convPath idxPath readStart (readStart + readCount)
            let msgVals = case eMsgs of
                  Right vs -> vs
                  Left _ -> []
                frontend = zipWith (convLineToFrontend model [] fallbackTs) [readStart..] msgVals
            tRw1 <- getCurrentTime
            tEnd <- getCurrentTime
            let tt = TranscriptTimings
                  { ttSource        = TSConvOnly
                  , ttEntryCount    = totalLines
                  , ttFileReadMs    = 0
                  , ttParseMs       = 0
                  , ttReconstructMs = 0
                  , ttRewriteMs     = ms tRw0 tRw1
                  , ttEncodeMs      = 0
                  , ttTotalMs       = ms tStart tEnd
                  }
            pure (frontend, tt)
      else do
        tEnd <- getCurrentTime
        let tt = TranscriptTimings
              { ttSource        = TSMissing
              , ttEntryCount    = 0
              , ttFileReadMs    = 0
              , ttParseMs       = 0
              , ttReconstructMs = 0
              , ttRewriteMs     = 0
              , ttEncodeMs      = 0
              , ttTotalMs       = ms tStart tEnd
              }
        pure ([], tt)
  where
    ms a b = round (realToFrac (b `diffUTCTime` a) * 1000 :: Double)

firstUserMessageSnippet :: SealPaths -> SessionId -> IO (Maybe Text)
firstUserMessageSnippet paths sid = do
  let legacyPath = sessionTranscriptPath paths sid
      convPath   = sessionConversationPath paths sid
  legacyExists <- doesFileExist legacyPath
  convExists   <- doesFileExist convPath
  if convExists
    then do
      raw <- readFileTextStrict convPath
      let msgs = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                          (filter (not . T.null) (T.lines raw)) :: [Message]
      pure (snippetFromMessages msgs)
    else if legacyExists
      then do
        raw <- readFileTextStrict legacyPath
        let entries = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                               (filter (not . T.null) (T.lines raw)) :: [TranscriptEntry]
        pure (snippetFromMessages (legacyRequestMessages entries))
      else pure Nothing

snippetFromMessages :: [Message] -> Maybe Text
snippetFromMessages msgs =
  case filter (\m -> msgRole m == User) msgs of
    (m : _) -> case [t | CbText t <- msgContent m] of
      (t : _) -> Just (truncateSnippet 80 t)
      []      -> Nothing
    [] -> Nothing

truncateSnippet :: Int -> Text -> Text
truncateSnippet n t
  | T.length t <= n = t
  | otherwise       = T.take n t <> "…"

legacyRequestMessages :: [TranscriptEntry] -> [Message]
legacyRequestMessages = concatMap go
  where
    go te
      | teDirection te /= Request = []
      | otherwise = case tePayload te of
          A.Object o -> case KeyMap.lookup (Key.fromText "messages") o of
            Just (A.Array arr) -> mapMaybe decodeMsg (V.toList arr)
            _ -> []
          _ -> []
    decodeMsg v = case A.fromJSON v :: A.Result Message of
      A.Success m -> Just m
      A.Error _   -> Nothing

teLineToFrontend :: A.Value -> A.Value
teLineToFrontend rawLine =
  let o = case rawLine of
        A.Object m -> m
        _          -> KeyMap.empty
      k = Key.fromText
      lookupT key = case KeyMap.lookup (k key) o of
        Just (A.String t) -> Just t
        _                 -> Nothing
      payloadVal = case KeyMap.lookup (k "payload") o of
        Just (A.String s) -> case A.decode (BL.fromStrict (TE.encodeUtf8 s)) of
          Just v  -> v
          Nothing -> A.String s
        other -> fromMaybe A.Null other
      mChannel = case KeyMap.lookup (k "meta") o of
        Just (A.Object mo) -> case KeyMap.lookup (k "channel") mo of
          Just (A.String ch) -> Just ch
          _                  -> Nothing
        _ -> Nothing
      mUserId = case KeyMap.lookup (k "meta") o of
        Just (A.Object mo) -> case KeyMap.lookup (k "userId") mo of
          Just (A.String u) -> Just u
          _                 -> Nothing
        _ -> Nothing
      mInternal = case KeyMap.lookup (k "meta") o of
        Just (A.Object mo) -> case KeyMap.lookup (k "internal") mo of
          Just (A.Bool b) -> Just b
          _               -> Nothing
        _ -> Nothing
  in object
     [ "id"        .= lookupT "id"
     , "timestamp" .= lookupT "timestamp"
     , "direction" .= lookupT "direction"
     , "payload"   .= payloadVal
     , "harness"   .= lookupT "correlation"
     , "model"     .= lookupT "model"
     , "channel"   .= mChannel
     , "userId"    .= mUserId
    , "internal"  .= mInternal
     , "raw"       .= TE.decodeUtf8 (BL.toStrict (A.encode rawLine))
     ]

trailingConvEntries
  :: Text
  -> String
  -> Int
  -> [A.Value]
  -> [A.Value]
trailingConvEntries model fallbackTs maxConvLen msgVals =
  let convCount = length msgVals
  in if convCount > maxConvLen
       then zipWith (convLineToFrontend model [] fallbackTs)
                    [maxConvLen ..]
                    (drop maxConvLen msgVals)
       else []

convLineToFrontend :: Text -> [String] -> String -> Int -> A.Value -> A.Value
convLineToFrontend model entryTimestamps fallbackTs idx rawLine =
  let o = case rawLine of
        A.Object m -> m
        _          -> KeyMap.empty
      k = Key.fromText
      role = case KeyMap.lookup (k "role") o of
        Just (A.String t) -> t
        _                  -> "user"
      rawContent = case KeyMap.lookup (k "content") o of
        Just (A.Array arr) -> arr
        _                  -> mempty
      contentBlocks = map cbToFrontend (V.toList rawContent)
      content = A.Array (V.fromList contentBlocks)
      direction :: Text
      direction = if T.toCaseFold role == "user" then "request" else "response"
      mOrigin = KeyMap.lookup (k "origin") o
      originField :: Text -> Maybe Text
      originField key = case mOrigin of
        Just (A.Object om) -> case KeyMap.lookup (k key) om of
          Just (A.String t) -> Just t
          _                 -> Nothing
        _ -> Nothing
      payloadJson = if direction == "request"
        then A.object ["messages" A..= [A.object ["role" A..= ("user" :: Text), "content" A..= content]]]
        else A.object ["content" A..= content]
      entryId = T.pack (show idx)
      ts = fromMaybe fallbackTs (lookup idx (zip [0..] entryTimestamps))
    in object
       [ "id"        .= entryId
       , "timestamp" .= T.pack ts
       , "direction" .= direction
       , "payload"   .= payloadJson
       , "harness"   .= (Nothing :: Maybe Text)
       , "model"     .= model
       , "convLen"   .= (idx + 1 :: Int)
       , "channel"   .= originField "channel"
       , "userId"    .= originField "userId"
      , "internal"  .= (Nothing :: Maybe Bool)
      , "raw"       .= TE.decodeUtf8 (BL.toStrict (A.encode rawLine))
      ]

cbToFrontend :: A.Value -> A.Value
cbToFrontend blk =
  let bo = case blk of
        A.Object m -> m
        _          -> KeyMap.empty
      k = Key.fromText
      tag = case KeyMap.lookup (k "tag") bo of
        Just (A.String t) -> Just t
        _                  -> Nothing
      contents = KeyMap.lookup (k "contents") bo
      lookupT key m = case KeyMap.lookup (k key) m of
        Just (A.String t) -> Just t
        _                 -> Nothing
      lookupB key m = case KeyMap.lookup (k key) m of
        Just (A.Bool b) -> Just b
        _               -> Nothing
  in case tag of
       Just "CbText" -> case contents of
         Just (A.String t) -> object ["type" .= ("text" :: Text), "text" .= t]
         _                 -> fallback
       Just "CbThinking" -> case contents of
         Just (A.String t) -> object ["type" .= ("thinking" :: Text), "thinking" .= t]
         _                 -> fallback
       Just "CbToolUse" -> object
         [ "type"  .= ("tool_use" :: Text)
         , "id"    .= fromMaybe "" (lookupT "id" bo)
         , "name"  .= fromMaybe "" (lookupT "name" bo)
         , "input" .= fromMaybe A.Null (KeyMap.lookup (k "input") bo)
         ]
       Just "CbToolResult" -> object
         [ "type"        .= ("tool_result" :: Text)
         , "tool_use_id" .= fromMaybe "" (lookupT "forId" bo)
         , "content"     .= toolResultPartsToFrontend (KeyMap.lookup (k "parts") bo)
         , "is_error"    .= fromMaybe False (lookupB "isError" bo)
         ]
       Just "CbAttachment" -> case KeyMap.lookup (k "attachment") bo of
         Just (A.Object ao) -> object
           [ "type"         .= fromMaybe "file" (lookupT "kind" ao)
           , "attachmentId" .= fromMaybe "" (lookupT "attachmentId" ao)
           , "name"         .= fromMaybe "" (lookupT "name" ao)
           , "mediaType"    .= fromMaybe "" (lookupT "mediaType" ao)
           , "path"         .= fromMaybe "" (lookupT "path" ao)
           , "size"         .= fromMaybe A.Null (KeyMap.lookup (k "size") ao)
           ]
         _ -> fallback
       _ -> fallback
  where
     fallback = object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]

toolResultPartsToFrontend :: Maybe A.Value -> A.Value
toolResultPartsToFrontend mparts =
  case mparts of
    Just (A.Array arr) ->
      A.Array (V.fromList (map trpToFrontend (V.toList arr)))
    other -> fromMaybe A.Null other

trpToFrontend :: A.Value -> A.Value
trpToFrontend blk =
  case blk of
    A.String t -> object ["type" .= ("text" :: Text), "text" .= t]
    A.Object m ->
      let tag = case KeyMap.lookup (Key.fromString "tag") m of
            Just (A.String t) -> Just t
            _                 -> Nothing
          contents = KeyMap.lookup (Key.fromString "contents") m
      in case tag of
           Just "TrpText" -> case contents of
             Just (A.String t) -> object ["type" .= ("text" :: Text), "text" .= t]
             _                 -> object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]
           _ -> object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]
    _ -> object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]

userSurfacingOps :: Set.Set Text
userSurfacingOps = Set.fromList ["SKILL_LOAD", "SKILL_MANAGE", "SETUP_REPO", "ASK_HUMAN"]

isUserSurfacingOp :: KeyMap.KeyMap Value -> Bool
isUserSurfacingOp o =
  case KeyMap.lookup (Key.fromText "op") o of
    Just (Object opObj) ->
      case KeyMap.lookup (Key.fromText "name") opObj of
        Just (String n)
          | n == "SKILL_MANAGE" -> isSkillLoadAction o
          | otherwise -> n `Set.member` userSurfacingOps
        _               -> False
    _ -> False

isCommandNote :: KeyMap.KeyMap Value -> Bool
isCommandNote o = any isObjectAt ["modelChange", "stopNote"]
  where
    isObjectAt key = case KeyMap.lookup (Key.fromText key) o of
      Just (Object _) -> True
      _               -> False

isSkillLoadAction :: KeyMap.KeyMap Value -> Bool
isSkillLoadAction o =
  case KeyMap.lookup (Key.fromText "input") o of
    Just (Object inputObj) ->
      case KeyMap.lookup (Key.fromText "action") inputObj of
        Just (String a) -> a == "load"
        _               -> False
    _ -> False

reconEntryToFrontend :: Int -> TranscriptEntry -> Maybe A.Value
reconEntryToFrontend idx te =
  case tePayload te of
    A.Null -> Nothing
    A.Object o
      | KeyMap.member (Key.fromText "harness") o,
        not (KeyMap.member (Key.fromText "failure") o),
        not (KeyMap.member (Key.fromText "sessionNotice") o),
        not (KeyMap.member (Key.fromText "approval") o),
        not (isCommandNote o),
        not (isUserSurfacingOp o) -> Nothing
    payloadVal -> Just $
      let dirStr = case teDirection te of
            Request  -> "request" :: Text
            Response -> "response"
          payloadJson = rewritePayload False payloadVal (teDirection te)
          rawJson = rewritePayload True payloadVal (teDirection te)
          entryId = let raw = teId te in if T.null raw then T.pack (show idx) else raw
          mChannel = case Map.lookup "channel" (teMeta te) of
            Just (A.String ch) -> Just ch
            _                  -> Nothing
          mUserId = case Map.lookup "userId" (teMeta te) of
            Just (A.String u) -> Just u
            _                 -> Nothing
          mInternal = case Map.lookup "internal" (teMeta te) of
            Just (A.Bool b) -> Just b
            _               -> Nothing
          metaText key = case Map.lookup key (teMeta te) of
            Just (A.String t) -> Just t
            _                 -> Nothing
      in object
         [ "id"        .= entryId
         , "timestamp" .= T.pack (showIso (teTimestamp te))
         , "direction" .= dirStr
         , "payload"   .= payloadJson
         , "harness"   .= (Nothing :: Maybe Text)
         , "model"     .= teModel te
         , "convLen"   .= teConvLen te
         , "channel"   .= mChannel
         , "userId"    .= mUserId
        , "internal"  .= mInternal
         , "responseId" .= metaText "responseId"
         , "turnId"    .= metaText "turnId"
         , "outcome"   .= metaText "outcome"
         , "raw"       .= TE.decodeUtf8 (BL.toStrict (A.encode rawJson))
         ]

reconEntriesToFrontend :: Int -> [TranscriptEntry] -> [A.Value]
reconEntriesToFrontend startIdx tes = go Map.empty (zip [startIdx ..] tes)
  where
    go _ [] = []
    go pending ((idx, te) : rest) =
      let pending1 = case machineOfHarness te of
            Just (cid, name, ran) ->
              Map.insert cid (A.object [ "name" .= name, "ran" .= ran ]) pending
            Nothing -> pending
      in case reconEntryToFrontend idx te of
           Nothing -> go pending1 rest
           Just v
             -- A harness invocation CONTRIBUTES but never RECEIVES: a
             -- user-surfacing harness row (SETUP_REPO, SKILL_LOAD) is itself a
             -- Request entry, and must not be handed a machine map meant for
             -- the transcript entry that follows it.
             | isHarnessPayload te -> v : go pending1 rest
             | teDirection te == Request,
               let mine = Map.filterWithKey (\cid _ -> cid `Set.member` resultIds te) pending1,
               not (Map.null mine) ->
                 withMachines mine v : go Map.empty rest
             | teDirection te == Request, not (Map.null pending1) ->
                 v : go Map.empty rest
             | otherwise -> v : go pending1 rest

    isHarnessPayload te = case tePayload te of
      A.Object o -> KeyMap.member (Key.fromText "harness") o
      _          -> False

    -- The tool_use ids this request entry carries a tool_result for. The
    -- machines map is filtered to these, so a pending entry can only ride on
    -- the request that actually answers it.
    --
    -- NOTE the shape: @tePayload@ is the ON-DISK encoding (aeson's generic
    -- tagged form, @{"tag":"CbToolResult","forId":"c1"}@). The anthropic
    -- @tool_result@/@tool_use_id@ shape is produced later, inside
    -- 'reconEntryToFrontend' by 'cbToFrontend', so it must not be matched here.
    resultIds te = case tePayload te of
      A.Object o ->
        case KeyMap.lookup (Key.fromText "messages") o of
          Just (A.Array msgs) -> Set.fromList (concatMap blockIds (V.toList msgs))
          _                   -> Set.empty
      _ -> Set.empty

    blockIds (A.Object m) =
      case KeyMap.lookup (Key.fromText "content") m of
        Just (A.Array bs) -> concatMap resultId (V.toList bs)
        _                 -> []
    blockIds _ = []

    resultId (A.Object b)
      | KeyMap.lookup (Key.fromText "tag") b == Just (A.String "CbToolResult"),
        Just (A.String i) <- KeyMap.lookup (Key.fromText "forId") b = [i]
    resultId _ = []

    withMachines m v = case v of
      A.Object o ->
        let km = KeyMap.fromList [ (Key.fromText cid, fate) | (cid, fate) <- Map.toList m ]
        in A.Object (KeyMap.insert (Key.fromText "machines") (A.Object km) o)
      other -> other

machineOfHarness :: TranscriptEntry -> Maybe (Text, Text, Bool)
machineOfHarness te =
  case tePayload te of
    A.Object o
      | KeyMap.member (Key.fromText "harness") o,
        Just (A.String cid) <- KeyMap.lookup (Key.fromText "callId") o,
        Just (A.String nm)  <- KeyMap.lookup (Key.fromText "machine") o ->
          let ran = case Map.lookup "error" (teMeta te) of
                      Just (A.String "machine") -> False
                      _                         -> True
          in Just (cid, nm, ran)
    _ -> Nothing

rewritePayload :: Bool -> A.Value -> Direction -> A.Value
rewritePayload preserveSchemas val dir =
  case val of
    A.Object o ->
      let k = Key.fromText
          rewriteMsgs = case KeyMap.lookup (k "messages") o of
            Just (A.Array arr) ->
              let msgs = map rewriteMessage (V.toList arr)
              in ["messages" .= A.Array (V.fromList msgs)]
            _ -> []
          rewriteContent = case KeyMap.lookup (k "content") o of
            Just (A.Array arr) ->
              let blocks = map cbToFrontend (V.toList arr)
              in ["content" .= A.Array (V.fromList blocks)]
            _ -> []
          passthrough key = case KeyMap.lookup key o of
            Just v  -> [key .= v]
            Nothing -> []
          usageFields = case KeyMap.lookup (k "usage") o of
            Just (A.Object uo) ->
              let uIn  = case KeyMap.lookup (k "input")  uo of
                    Just n -> Just n; _ -> Nothing
                  uOut = case KeyMap.lookup (k "output") uo of
                    Just n -> Just n; _ -> Nothing
              in case (uIn, uOut) of
                   (Just _, Just _) ->
                     [ "usage" .= object
                       [ "input_tokens"  .= uIn
                       , "output_tokens" .= uOut
                       ]
                     ]
                   _ -> []
            _ -> []
          toolsField = if preserveSchemas
            then passthrough (k "tools")
            else toolsWithDescriptions o
          fields = case dir of
            Request ->
              passthrough (k "system")
               <> passthrough (k "model")
               <> toolsField
               <> passthrough (k "toolChoice")
               <> passthrough (k "maxTokens")
               <> passthrough (k "approval")
               <> passthrough (k "compaction")
               <> passthrough (k "failure")
               <> passthrough (k "sessionNotice")
               <> passthrough (k "modelChange")
               <> passthrough (k "stopNote")
               <> passthrough (k "op")
                <> passthrough (k "input")
                <> passthrough (k "result")
                <> passthrough (k "channel")
                <> rewriteMsgs
            Response ->
              passthrough (k "model")
               <> rewriteContent
               <> usageFields
               <> passthrough (k "stop")
               <> passthrough (k "durationMs")
      in A.object fields
    _ -> val

toolsWithDescriptions :: KeyMap.KeyMap Value -> [(Key, Value)]
toolsWithDescriptions o =
  case KeyMap.lookup (Key.fromText "tools") o of
    Just (A.Array arr) ->
      let defs = map toolNameDesc (V.toList arr)
      in ["tools" .= A.Array (V.fromList defs)]
    _ -> []
  where
    toolNameDesc v = case v of
      A.Object td ->
        case ( KeyMap.lookup (Key.fromText "name") td
             , KeyMap.lookup (Key.fromText "description") td ) of
          (Just n, Just d) -> A.object ["name" .= n, "description" .= d]
          (Just n, Nothing) -> A.object ["name" .= n]
          (Nothing, _) -> case KeyMap.lookup (Key.fromText "function") td of
            Just (A.Object fn) -> case KeyMap.lookup (Key.fromText "name") fn of
              Just n -> case KeyMap.lookup (Key.fromText "description") fn of
                Just d -> A.object ["name" .= n, "description" .= d]
                Nothing -> A.object ["name" .= n]
              Nothing -> A.object ["name" .= A.Null]
            _ -> A.object ["name" .= A.Null]
      _ -> A.object ["name" .= A.Null]

rewriteMessage :: A.Value -> A.Value
rewriteMessage msg =
  case msg of
    A.Object mo ->
      let k = Key.fromText
          role = case KeyMap.lookup (k "role") mo of
            Just (A.String t) -> T.toLower t
            _                 -> "user" :: Text
          rawContent = case KeyMap.lookup (k "content") mo of
            Just (A.Array arr) -> arr
            _                  -> mempty
          blocks = map cbToFrontend (V.toList rawContent)
      in A.object
         [ "role"    .= role
         , "content" .= A.Array (V.fromList blocks)
         ]
    _ -> msg

showIso :: UTCTime -> String
showIso = formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%3QZ"

firstUserMessageSnippetFast :: SealPaths -> SessionId -> IO (Maybe Text)
firstUserMessageSnippetFast paths sid = do
  let legacyPath = sessionTranscriptPath paths sid
      convPath   = sessionConversationPath paths sid
  convExists <- doesFileExist convPath
  if convExists
    then streamFirstMatch matchFirstUserMsg convPath
    else do
      legacyExists <- doesFileExist legacyPath
      if legacyExists
        then streamFirstMatch matchFirstLegacyUserMsg legacyPath
        else pure Nothing
  where
    matchFirstUserMsg bs =
      case A.decodeStrict bs :: Maybe Message of
        Just m | msgRole m == User -> snippetFromMessages [m]
        _ -> Nothing
    matchFirstLegacyUserMsg bs =
      case A.decodeStrict bs :: Maybe TranscriptEntry of
        Just te | teDirection te == Request ->
          case legacyRequestMessages [te] of
            (m : _) | msgRole m == User -> snippetFromMessages [m]
            _ -> Nothing
        _ -> Nothing

data SessionEntryFacts = SessionEntryFacts
  { sefLastUserMessageAt :: Maybe Text
  , sefTokensUsed        :: Maybe Int
  , sefLastEntryAt       :: Maybe UTCTime
  , sefNewestEntry       :: Maybe (Text, UTCTime)
  , sefTokensTotal       :: Maybe Int
  , sefToolCalls         :: Maybe ToolTally
  } deriving stock (Eq, Show)

sessionEntryFactsFast :: SealPaths -> SessionId -> IO SessionEntryFacts
sessionEntryFactsFast paths sid = do
  let entriesPath = sessionEntriesPath paths sid
  entriesExist <- doesFileExist entriesPath
  if not entriesExist
    then pure (SessionEntryFacts Nothing Nothing Nothing Nothing Nothing Nothing)
    else do
      raw <- readFileTextStrict entriesPath
      let es = parseEntryRecordsLazy raw
      pure SessionEntryFacts
        { sefLastUserMessageAt = lastRequestTs es
        , sefTokensUsed        = lastNonZeroUsageTokens es
        , sefLastEntryAt       = erTimestamp <$> listToMaybe (reverse es)
        , sefNewestEntry       = newestMessageEntry es
        , sefTokensTotal       = totalUsageTokens es
        , sefToolCalls         = sessionToolCalls es
        }

sessionToolCalls :: [EntryRecord] -> Maybe ToolTally
sessionToolCalls es =
  sumTallies [ t | e <- es, Just t <- [tallyFromMeta (erMeta e)] ]

totalUsageTokens :: [EntryRecord] -> Maybe Int
totalUsageTokens es =
  let total = sum [ uIn + uOut | e <- es, erKind e == EKResponse, Just (Usage uIn uOut) <- [erUsage e] ]
  in if total > 0 then Just total else Nothing

newestMessageEntry :: [EntryRecord] -> Maybe (Text, UTCTime)
newestMessageEntry es =
  listToMaybe
    [ (if T.null (erId e) then T.pack (show i) else erId e, erTimestamp e)
    | (i, e) <- reverse (zip [0 :: Int ..] es)
    , isMessage e
    ]
  where
    isMessage e = case erKind e of
      EKRequest -> True
      EKResponse -> True
      EKHarness -> Map.member "failure" (erMeta e)
      EKCompaction -> False

lastNonZeroUsageTokens :: [EntryRecord] -> Maybe Int
lastNonZeroUsageTokens = go Nothing
  where
    go acc [] = acc
    go acc (e : es) = case erKind e of
      EKResponse -> case erUsage e of
        Just (Usage uIn uOut)
          | uIn + uOut > 0 -> go (Just (uIn + uOut)) es
        _ -> go acc es
      _ -> go acc es

parseEntryRecordsLazy :: Text -> [EntryRecord]
parseEntryRecordsLazy raw =
  mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
           (filter (not . T.null) (T.lines raw))

lastRequestTs :: [EntryRecord] -> Maybe Text
lastRequestTs = go Nothing
  where
    go acc [] = fmap (T.pack . showIso) acc
    go acc (e : es) = case erKind e of
      EKRequest -> go (Just (erTimestamp e)) es
      _         -> go acc es
