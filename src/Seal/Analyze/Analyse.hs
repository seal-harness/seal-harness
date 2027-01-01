{-# LANGUAGE OverloadedStrings #-}
module Seal.Analyze.Analyse
  ( classify
  , deriveProgram
  , normaliseRepo
  , acceptedMachine
  , acceptedModel
  , sanitizeRepo
  , decodeEntries
  , analyseSource
  , analyseSourceWith
  , Source (..)
  , isTurnStart
  , marksHuman
  , entryOpcode
  , roundedMs
  ) where

import Data.Aeson (Value (..), decode)
import Data.Char (isAlphaNum, isAscii, isDigit, isSpace)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), diffUTCTime)

import Seal.Config.Machines (mkMachineName)
import Seal.Analyze.Context
  ( ContextResult (..), MsgRow (..), TruncRow (..), attributeMessages
  , emptyContextResult )
import Seal.Analyze.Types
  ( Category (..), ProfileRow (..), sanitizeFieldNamed )
import Seal.Providers.Class (Message, StopReason (..), Usage (..))
import Seal.Transcript.Entries
  ( EntryKind (..), EntryRecord (..) )
import Seal.Transcript.Origin ()

data Source = Source
  { srcPath      :: Text
  , srcSessionId :: Maybe Text
  , srcParent    :: Maybe Text
  , srcProvider  :: Maybe Text
  , srcModel     :: Maybe Text
  , srcChannel   :: Maybe Text
  , srcRepo      :: Maybe Text
  , srcEntries   :: [EntryRecord]
  , srcBadLines  :: Int
  , srcMessages  :: [Message]
  , srcAbsentConv    :: !Bool
  , srcConvBadLines  :: !(Maybe Int)
  } deriving stock (Eq, Show)

roundedMs :: UTCTime -> Integer
roundedMs t = round (realToFrac (diffUTCTime t epoch) * 1000 :: Double)
  where epoch = UTCTime (read "1970-01-01") 0

decodeEntries :: Text -> ([EntryRecord], Int)
decodeEntries body =
  let ls = filter (not . T.null) (T.lines body)
      parsed = map (decode . BL.fromStrict . TE.encodeUtf8) ls
      es = catMaybes parsed
  in (es, length ls - length es)

isTurnStart :: EntryRecord -> Bool
isTurnStart e = erKind e == EKRequest && isJust (erEnvelope e)

marksHuman :: EntryRecord -> Bool
marksHuman e =
  erKind e == EKHarness
    && (Map.member "approval" (erMeta e) || Map.member "denial" (erMeta e))

entryOpcode :: EntryRecord -> Maybe Text
entryOpcode e = case Map.lookup "op" (erMeta e) of
  Just (Object o) -> case KeyMap.lookup (Key.fromText "name") o of
    Just (String nm) -> Just nm
    _                -> Nothing
  _ -> Nothing

entryStop :: EntryRecord -> Maybe StopReason
entryStop = erStop

classify :: EntryRecord -> EntryRecord -> Category
classify a b
  | isTurnStart b      = CatBetweenTurns
  | marksHuman b       = CatHumanWait
  | marksHuman a       = CatHumanWait
  | erKind a == EKRequest =
      if erKind b == EKResponse then CatModel else CatUnaccounted
  | erKind a == EKResponse =
      if entryStop a == Just StopToolUse && erKind b == EKHarness
        then CatTool
        else CatBetweenTurns
  | erKind a == EKHarness =
      case entryOpcode a of
        Just "ASK_HUMAN" -> CatHumanWait
        Just _           -> CatTool
        Nothing          -> CatUnaccounted
  | otherwise = CatUnaccounted

deriveProgram :: Text -> Value -> Maybe Text
deriveProgram opcode input = case opcode of
  "BIN_EXEC"   -> firstToken (stripPrefixes (fieldText "binary"))
  "SHELL_EXEC" -> firstToken (stripPrefixes (fieldText "command"))
  _            -> Nothing
  where
    fieldText k = case input of
      Object o -> case KeyMap.lookup (Key.fromText k) o of
        Just (String s) -> s
        _               -> ""
      _ -> ""

    stripPrefixes s0 =
      let s = T.strip s0
          again t =
            let t1 = T.dropWhile (== '(') (T.strip t)
                t2 = dropCd t1
                t3 = dropAssign t2
            in if t3 /= t then again t3 else t3
      in again s

    dropCd t =
      let afterCd = T.stripPrefix "cd " t
      in case afterCd of
           Just rest -> case T.breakOn "&&" rest of
             (_, r) | not (T.null r) -> T.strip (T.drop 2 r)
             _ -> case T.breakOn ";" rest of
                    (_, r) | not (T.null r) -> T.strip (T.drop 1 r)
                    _ -> ""
           Nothing -> t

    dropAssign t = case dropWhile isAssignWord (shellWords t) of
        [] -> ""
        ws -> T.unwords ws

    isAssignWord w =
      let (name, rest) = T.break (== '=') w
      in not (T.null rest)
           && not (T.null name)
           && not ("-" `T.isPrefixOf` name)
           && T.all (\c -> isAlphaNum c || c == '_') name
           && not (isDigit (T.head name))

    -- Split on whitespace, keeping a quoted span as part of its word (the
    -- quotes dropped). Both quote kinds are understood: this is not a shell,
    -- it is a tokeniser that must not split an assignment whose value has
    -- spaces (@TOKEN="ghp_aaaa bbbb"@ / @TOKEN='ghp_aaaa bbbb'@ is ONE word).
    shellWords :: Text -> [Text]
    shellWords = go
      where
        go t = case T.dropWhile isSpace t of
          "" -> []
          t' -> let (w, rest) = takeWord t' in w : go rest

        takeWord = scan ""
          where
            scan acc s = case T.uncons s of
              Nothing -> (acc, "")
              Just (c, rest) | isSpace c -> (acc, rest)
              Just (q, rest) | q == '"' || q == '\'' ->
                let (inside, after) = T.breakOn (T.singleton q) rest
                in if T.null after
                     then scan (acc <> inside) ""
                     else scan (acc <> inside) (T.drop 1 after)
              Just (c, rest) -> scan (T.snoc acc c) rest

    -- The first whitespace-or-metacharacter-delimited token. Quotes are not
    -- interpreted here — the token is text, so a quoted value cannot smuggle
    -- a space-delimited secret into the column. A URL token loses its
    -- userinfo (@https://user:pw@host/repo@ → @host/repo@), because a binary
    -- given as a URL with a credential must not write it to the CSV
    -- (finding 120).
    firstToken t =
      let tok = T.takeWhile (\c -> not (isSpace c) && c /= ';' && c /= '&' && c /= '|'
                                 && c /= '(' && c /= ')') (T.strip t)
          safe = if "://" `T.isInfixOf` tok || "@" `T.isInfixOf` tok
                   then normaliseRepo tok
                   else tok
      in if T.null safe then Nothing else Just safe

normaliseRepo :: Text -> Text
normaliseRepo raw =
  let stripped = stripUserinfo (T.strip raw)
      noQuery = T.takeWhile (\c -> c /= '?' && c /= '#') stripped
  in normalizeRepoKeepingAt noQuery

stripUserinfo :: Text -> Text
stripUserinfo raw =
  let (scheme, rest) = splitScheme raw
      (authority, path) = T.breakOn "/" rest
      (_, afterAt) = T.breakOnEnd "@" authority
  in if T.null afterAt then raw else scheme <> afterAt <> path

splitScheme :: Text -> (Text, Text)
splitScheme t = case T.breakOn "://" t of
  (pre, rest) | not (T.null rest) -> (pre <> "://", T.drop 3 rest)
  _ -> ("", t)

normalizeRepoKeepingAt :: Text -> Text
normalizeRepoKeepingAt raw =
  let t2 = foldr (\s acc -> fromMaybe acc (T.stripPrefix s acc))
                 (T.strip raw)
                 [ "https://", "http://", "git://", "ssh://", "file://" ]
      t4 = case T.breakOn ":" t2 of
             (host, rest) | not (T.null rest), not (T.any (== '/') host) ->
               host <> "/" <> T.drop 1 rest
             _ -> t2
      stripTail t = T.dropWhileEnd (== '/')
        (fromMaybe t (T.stripSuffix ".git" (T.dropWhileEnd (== '/') t)))
  in T.toLower (stripTail t4)

sanitizeRepo :: Text -> Text
sanitizeRepo = sanitizeFieldNamed "prRepo" . normaliseRepo

-- | A model string worth showing: a plausible model id, else 'Nothing'
-- (design §8, finding 54). The same shape test the rest of the harness uses
-- for a one-word identifier — non-empty, no whitespace or control characters,
-- no leading dash (it must never look like an option), and bounded.
--
-- A @session.json@ is untrusted input, so an arbitrary string in
-- @smModel@ must not reach the CSV or the report's header.
acceptedModel :: Text -> Maybe Text
acceptedModel m
  | T.null m = Nothing
  | T.length m > 128 = Nothing
  | "-" `T.isPrefixOf` m = Nothing
  | T.all okChar m = Just m
  | otherwise = Nothing
  where
    okChar c = isAscii c && (isAlphaNum c || c `elem` ("-_.:/@+" :: String))

acceptedMachine :: Text -> Maybe Text
acceptedMachine t
  | t == "local" = Just t
  | otherwise = case mkMachineName t of
      Right _ -> Just t
      Left _  -> Nothing

analyseSource :: Source -> [ProfileRow]
analyseSource = analyseSourceWith emptyContextResult

analyseSourceWith :: ContextResult -> Source -> [ProfileRow]
analyseSourceWith ctx src = zipWith3 fill [0 ..] pairs (analyseSourceCore src)
  where
    events = sortOn erTimestamp (srcEntries src)
    pairs = zip events (drop 1 events)
    msgRows = Map.fromList [ (mrIndex m, m) | m <- ctxMessages ctx ]
    msgTokens = Map.fromList [ (mrIndex m, mrEstTokens m) | m <- ctxMessages ctx ]
    createdBy = Map.fromListWith min
      [ (pos, idx)
      | (idx, e) <- attributeMessages events
      , Just pos <- [indexOfEntry e]
      ]
    indexOfEntry e = case [ i | (i, x) <- zip [0 :: Int ..] events, x == e ] of
      (i : _) -> Just i
      []      -> Nothing

    fill i (_, toE) row =
      let msgIdx = Map.lookup (i + 1) createdBy
          mr = msgIdx >>= (`Map.lookup` msgRows)
          cumEst = case msgIdx of
            Nothing -> totalTokens
            Just k  -> sum [ v | (j, v) <- Map.toList msgTokens, j <= k ]
          tr = requestTrunc (erKind (fst (pairs !! i)), erConvLen (fst (pairs !! i)))
      in row
           { prMessageIndex = msgIdx
           , prMessageRole = mrRole <$> mr
           , prMessageBlocks = mrBlocks <$> mr
           , prMessageBytes = mrBytes <$> mr
           , prMessageTokens = mrEstTokens <$> mr
           , prCtxEstimate = Just cumEst
           , prCtxWindow = trWindow <$> tr
           , prCtxBudget = tr >>= trBudget
           , prCtxTruncated = trTruncated <$> tr
           , prCtxKept = trKept <$> tr
           }
      where
        _ = toE

    totalTokens = sum [ mrEstTokens m | m <- ctxMessages ctx ]
    requestTrunc (k, convLen)
      | k == EKRequest && convLen > 0 =
          case [ t | t <- ctxTruncations ctx, trConvLen t == convLen ] of
            (t : _) -> Just t
            []      -> Nothing
      | otherwise = Nothing

analyseSourceCore :: Source -> [ProfileRow]
analyseSourceCore src = reverse (snd (foldl' step (initState, []) pairs))
  where
    events = sortOn erTimestamp (srcEntries src)
    pairs  = zip events (drop 1 events)

    initState = St
      { stTurn = 1
      , stSeq = 1
      , stRepo = sanitizeRepo <$> srcRepo src
      , stSeenAnchor = False
      }

    step (st, acc) (e, n) = let (st', row) = mkRow st e n in (st', row : acc)

    mkRow st e n =
      let turnHere
            | isTurnStart e && not (stSeenAnchor st) = 1
            | isTurnStart e                          = stTurn st + 1
            | otherwise                              = stTurn st
          st' = st
            { stTurn = turnHere
            , stSeq = stSeq st + 1
            , stSeenAnchor = stSeenAnchor st || isTurnStart e
            , stRepo = case setupRepoUrl e of
                Just u  -> Just (sanitizeRepo u)
                Nothing -> stRepo st
            }
          cat     = classify e n
          durMs   = fromIntegral (roundedMs (erTimestamp n) - roundedMs (erTimestamp e))
          opcode  = entryOpcode e
          input   = fromMaybe Null (Map.lookup "input" (erMeta e))
          program = opcode >>= \o -> deriveProgram o input
          usage   = erUsage e
          row = ProfileRow
            { prSource     = sanitizeFieldNamed "prSource" (srcPath src)
            , prSessionId  = txt "prSessionId" (srcSessionId src)
            , prParent     = txt "prParent" (srcParent src)
            , prTurn       = turnHere
            , prSeq        = stSeq st
            , prCategory   = cat
            , prOpcode     = txt "prOpcode" opcode
            , prProgram    = txt "prProgram" program
            , prRepo       = stRepo st
            , prMachine    = txt "prMachine" (entryMachine e)
            , prModel      = if cat == CatModel then acceptedModel =<< srcModel src else Nothing
            , prStart      = erTimestamp e
            , prEnd        = erTimestamp n
            , prDurationMs = durMs
            , prOk         = okOf cat e
            , prTokensIn   = uInput <$> usage
            , prTokensOut  = uOutput <$> usage
            , prStop       = txt "prStop" (erStop e >>= entryStopText)
            , prMessageIndex   = Nothing
            , prMessageRole    = Nothing
            , prMessageBlocks  = Nothing
            , prMessageBytes   = Nothing
            , prMessageTokens  = Nothing
            , prCtxEstimate    = Nothing
            , prCtxWindow      = Nothing
            , prCtxBudget      = Nothing
            , prCtxTruncated   = Nothing
            , prCtxKept        = Nothing
            }
      in (st', row)

    txt :: Text -> Maybe Text -> Maybe Text
    txt name = fmap (sanitizeFieldNamed name)

    entryMachine e = case Map.lookup "machine" (erMeta e) of
      Just (String m) -> acceptedMachine m
      _               -> Nothing

    setupRepoUrl e = case entryOpcode e of
      Just "SETUP_REPO" -> case Map.lookup "input" (erMeta e) of
        Just (Object o) -> case KeyMap.lookup (Key.fromText "url") o of
          Just (String u) -> Just u
          _               -> Nothing
        _ -> Nothing
      _ -> Nothing

entryStopText :: StopReason -> Maybe Text
entryStopText = \case
  StopEnd       -> Just "StopEnd"
  StopToolUse   -> Just "StopToolUse"
  StopMaxTokens -> Just "StopMaxTokens"
  StopOther t   -> Just ("StopOther:" <> t)

data St = St
  { stTurn       :: !Int
  , stSeq        :: !Int
  , stRepo       :: !(Maybe Text)
  , stSeenAnchor :: !Bool
  }


okOf :: Category -> EntryRecord -> Bool
okOf cat e = case cat of
  CatModel -> case Map.lookup "outcome" (erMeta e) of
    Just (String o) -> o == "completed"
    Just _          -> True
    Nothing         -> True
  _ -> not (Map.member "error" (erMeta e) || Map.member "timeout_s" (erMeta e))
