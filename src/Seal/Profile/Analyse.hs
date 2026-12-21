{-# LANGUAGE OverloadedStrings #-}
-- | The analysis: transcript events in, profile rows out. Pure — no @IO@ in
-- any signature, which is what makes the algorithm testable without a
-- filesystem and the determinism claim checkable by calling it twice.
--
-- The classification table (design §2.1) is the whole correctness argument, so
-- it is written as a rule list with the precedence visible. Two rules exist
-- because measurement found the obvious version wrong:
--
--   * the *to*-endpoint decides a turn boundary (classifying by the from-event
--     attributed 531 371 s of operator idle time to tool time);
--   * an approval-gate boundary counts at *either* end, because
--     @gatePromptLoop@ blocks on the human before @recordApprovalEvidence@
--     writes the evidence entry — so the wait lives in the interval that
--     *ends* at the approval entry, not the one that starts there.
module Seal.Profile.Analyse
  ( classify
  , deriveProgram
  , normaliseRepo
  , acceptedMachine
  , decodeEntries
  , analyseSource
  , Source (..)
  , isTurnStart
  , marksHuman
  , entryOpcode
  , roundedMs
  ) where

import Data.Aeson (Value (..), decode)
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
import Seal.Profile.Types (Category (..), ProfileRow (..), mkLabel, sanitizeField)
import Seal.Providers.Class (StopReason (..), Usage (..))
import Seal.SourceControl.Repo (normalizeRepoUrl)
import Seal.Transcript.Entries
  ( EntryKind (..), EntryRecord (..) )
import Seal.Transcript.Origin ()

-- | One @--entries@ file and what the operator told us about it.
data Source = Source
  { srcPath      :: Text          -- ^ as given on the command line
  , srcSessionId :: Maybe Text    -- ^ from --session, else the dir name
  , srcParent    :: Maybe Text    -- ^ --session's @parent@, when present
  , srcProvider  :: Maybe Text
  , srcModel     :: Maybe Text
  , srcChannel   :: Maybe Text
  , srcRepo      :: Maybe Text    -- ^ @session.json@'s @repo_url@
  , srcEntries   :: [EntryRecord]
  , srcBadLines  :: Int
  } deriving stock (Eq, Show)

-- | Round a timestamp to whole milliseconds. Row boundaries are these rounded
-- values, so adjacent rows share an exact boundary and @duration_ms@
-- telescopes to the span with no drift. Flooring each interval independently
-- instead drifts — measured at 1 308 ms over a real 2 592-interval session.
roundedMs :: UTCTime -> Integer
roundedMs t = round (realToFrac (diffUTCTime t epoch) * 1000 :: Double)
  where epoch = UTCTime (read "1970-01-01") 0

-- | Decode an @entries.jsonl@ body. Returns the events and the count of lines
-- that failed to decode, so a torn tail is reported rather than dropped.
decodeEntries :: Text -> ([EntryRecord], Int)
decodeEntries body =
  let ls = filter (not . T.null) (T.lines body)
      parsed = map (decode . BL.fromStrict . TE.encodeUtf8) ls
      es = catMaybes parsed
  in (es, length ls - length es)

-- | A @request@ carrying an @envelope@ opens a turn; continuation requests
-- omit it. Verified on all 279 real sessions: envelope-carrying requests never
-- exceed total requests.
isTurnStart :: EntryRecord -> Bool
isTurnStart e = erKind e == EKRequest && isJust (erEnvelope e)

-- | An approval-gate boundary. @recordApprovalEvidence@ writes @approval@;
-- @recordDenialEvidence@ writes @denial@. The denial entries are *not*
-- attributed to a human (their own comment says so), but they still end the
-- gate interval, and @DrTimedOut@ is genuinely time spent at a prompt.
marksHuman :: EntryRecord -> Bool
marksHuman e =
  erKind e == EKHarness
    && (Map.member "approval" (erMeta e) || Map.member "denial" (erMeta e))

-- | The opcode name recorded on a harness entry, when it has one.
entryOpcode :: EntryRecord -> Maybe Text
entryOpcode e = case Map.lookup "op" (erMeta e) of
  Just (Object o) -> case KeyMap.lookup (Key.fromText "name") o of
    Just (String nm) -> Just nm
    _                -> Nothing
  _ -> Nothing

-- | The stop reason recorded on a response entry.
entryStop :: EntryRecord -> Maybe StopReason
entryStop = erStop

-- | Classify the interval @[a, b)@. Rules are tried top to bottom; the first
-- match wins, and the precedence *is* the correctness argument (design §2.1).
classify :: EntryRecord -> EntryRecord -> Category
classify a b
  -- 1. A turn starts at b: whatever ran before was the operator's own time.
  | isTurnStart b      = CatBetweenTurns
  -- 2. An approval-gate boundary at either end.
  | marksHuman b       = CatHumanWait
  | marksHuman a       = CatHumanWait
  -- 3. Otherwise the interval belongs to what a was doing.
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

-- | The program an exec call ran, for the "build times" view.
--
-- Input is read for @BIN_EXEC@ and @SHELL_EXEC@ **only** — no other opcode's
-- input is touched, because @SECRET_MANAGE put@ carries a value there.
deriveProgram :: Text -> Value -> Maybe Text
deriveProgram opcode input = case opcode of
  "BIN_EXEC"   -> field "binary"
  "SHELL_EXEC" -> firstToken (stripPrefixes (fieldText "command"))
  _            -> Nothing
  where
    fieldText k = case input of
      Object o -> case KeyMap.lookup (Key.fromText k) o of
        Just (String s) -> s
        _               -> ""
      _ -> ""
    field k = let s = fieldText k in if T.null s then Nothing else Just s

    -- Peel leading `(`, `cd <arg> &&`/`;`, and `VAR=value` prefixes, then take
    -- the first whitespace-or-metacharacter-delimited token.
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
                    -- A bare `cd <dir>` with nothing after it is not a
                    -- program; the whole command is the `cd`, so drop it
                    -- entirely rather than reporting "cd" as the program.
                    _ -> ""
           Nothing -> t

    dropAssign t =
      let (tok, rest) = T.break (== ' ') t
      in if "=" `T.isInfixOf` tok && not (T.null rest) && T.head (T.strip rest) /= '-'
           then T.strip rest
           else t

    firstToken t =
      let tok = T.takeWhile (\c -> c /= ' ' && c /= ';' && c /= '&' && c /= '|'
                                 && c /= '(' && c /= ')') (T.strip t)
      in if T.null tok then Nothing else Just tok

-- | Normalise a repo URL for comparison and display.
--
-- Strips at the first @?@ or @#@ first — @normalizeRepoUrl@ alone leaves
-- @?private_token=…@ intact, and @validateRepoUrl@ accepts that shape, so a
-- credential in a query parameter could otherwise reach the CSV — then
-- delegates to the existing, audited normaliser (which removes userinfo).
-- A thin wrapper, deliberately, because two normalisers is what created the
-- bug in the first place.
normaliseRepo :: Text -> Text
normaliseRepo raw =
  let noQuery = T.takeWhile (\c -> c /= '?' && c /= '#') (T.strip raw)
  in normalizeRepoUrl noQuery

-- | A recognised machine name: anything @mkMachineName@ accepts, **or** the
-- reserved literal @local@, which @mkMachineName@ deliberately rejects.
--
-- The second case is not a nicety: @local@ is what @localMachineName@ records
-- for the harness machine and it is 21 295 of 21 295 machine values in the
-- real corpus. A @mkMachineName@-only rule would blank the column on every
-- real row. The resolution-failure path stores the raw model string; this test
-- is what excludes it.
acceptedMachine :: Text -> Maybe Text
acceptedMachine t
  | t == "local" = Just t
  | otherwise = case mkMachineName t of
      Right _ -> Just t
      Left _  -> Nothing

-- | Analyse one source into rows.
--
-- Turn numbering (design §2.4): a turn-start opens turn 1; intervals before the
-- first anchor fold into turn 1 (they are the run-up to it), and each later
-- anchor opens the next turn. That keeps the CSV's @turn@ column 1-based with
-- no @0@ sentinel for a consumer to trip over.
analyseSource :: Source -> [ProfileRow]
analyseSource src = reverse (snd (foldl' step (initState, []) pairs))
  where
    events = sortOn erTimestamp (srcEntries src)
    pairs  = zip events (drop 1 events)

    initState = St
      { stTurn = 1
      , stSeq = 1
      , stRepo = sanitizeField 256 <$> srcRepo src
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
                Just u  -> Just (normaliseRepo u)
                Nothing -> stRepo st
            }
          cat     = classify e n
          durMs   = fromIntegral (roundedMs (erTimestamp n) - roundedMs (erTimestamp e))
          opcode  = entryOpcode e
          input   = fromMaybe Null (Map.lookup "input" (erMeta e))
          program = opcode >>= \o -> deriveProgram o input
          usage   = erUsage e
          row = ProfileRow
            { prSource     = sanitizeField 512 (srcPath src)
            , prSessionId  = txt 64 (srcSessionId src)
            , prParent     = txt 64 (srcParent src)
            , prTurn       = turnHere
            , prSeq        = stSeq st
            , prCategory   = cat
            , prOpcode     = txt 64 opcode
            , prProgram    = txt 64 program
            , prRepo       = stRepo st
            , prMachine    = txt 64 (entryMachine e)
            , prModel      = if cat == CatModel then txt 128 (srcModel src) else Nothing
            , prLabel      = labelFor cat opcode input
            , prStart      = erTimestamp e
            , prEnd        = erTimestamp n
            , prDurationMs = durMs
            , prOk         = okOf cat e
            , prTokensIn   = uInput <$> usage
            , prTokensOut  = uOutput <$> usage
            , prStop       = txt 32 (erStop e >>= entryStopText)
            }
      in (st', row)

    txt b = fmap (sanitizeField b)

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

    -- The label carries the command's first line only; the program has its own
    -- column (operator amendment). A non-exec row carries no label, because its
    -- opcode name already has a column and its input may hold a secret.
    labelFor cat opcode input
      | cat /= CatTool = Nothing
      | otherwise = case opcode of
          Just o | o `elem` (["SHELL_EXEC", "BIN_EXEC"] :: [Text]) ->
            case input of
              Object m -> case KeyMap.lookup (Key.fromText "command") m of
                Just (String c) -> Just (mkLabel c)
                _               -> Nothing
              _ -> Nothing
          _ -> Nothing

entryStopText :: StopReason -> Maybe Text
entryStopText = \case
  StopEnd       -> Just "StopEnd"
  StopToolUse   -> Just "StopToolUse"
  StopMaxTokens -> Just "StopMaxTokens"
  StopOther t   -> Just ("StopOther:" <> t)

-- | Fold state for 'analyseSource'.
data St = St
  { stTurn       :: !Int
  , stSeq        :: !Int
  , stRepo       :: !(Maybe Text)
  , stSeenAnchor :: !Bool
  }


-- | Whether a row counts as successful.
--
-- Three branches, and the third is the one that matters: a harness entry with
-- @error@ or @timeout_s@ is a failure; a model row follows
-- @meta.outcome == "completed"@ when the field is present; and an **absent**
-- outcome is @true@, not @false@. 44 075 real responses carry no outcome, so a
-- naive @maybe False@ would mark most real model time as failure.
okOf :: Category -> EntryRecord -> Bool
okOf cat e = case cat of
  CatModel -> case Map.lookup "outcome" (erMeta e) of
    Just (String o) -> o == "completed"
    Just _          -> True
    Nothing         -> True
  _ -> not (Map.member "error" (erMeta e) || Map.member "timeout_s" (erMeta e))
