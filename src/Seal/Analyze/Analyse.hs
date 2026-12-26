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
  , srcMessages  :: [Message]   -- ^ the decoded conversation.jsonl (empty when absent)
  , srcAbsentConv    :: !Bool   -- ^ the source has no conversation.jsonl
  , srcConvBadLines  :: !(Maybe Int) -- ^ lines that failed to decode (Nothing = unreadable/absent)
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
  -- Both exec opcodes are tokenised the same way: the FIRST whitespace token
  -- only. A @binary@ string of @curl -H "Authorization: Bearer T"@ otherwise
  -- wrote the token into the CSV (design §8, finding 84). A legitimate path
  -- with a space (@/Applications/My App/bin/tool@) truncates to
  -- @/Applications/My@ — a stated limitation.
  "BIN_EXEC"   -> firstToken (stripPrefixes (fieldText "binary"))
  "SHELL_EXEC" -> firstToken (stripPrefixes (fieldText "command"))
  _            -> Nothing
  where
    fieldText k = case input of
      Object o -> case KeyMap.lookup (Key.fromText k) o of
        Just (String s) -> s
        _               -> ""
      _ -> ""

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

    -- A leading @VAR=value@ assignment is not a program. Quote-aware (an
    -- assignment's value can hold spaces: @TOKEN="ghp_aaaa bbbb" curl@ drops
    -- the whole assignment, leaving @curl@). A lone assignment has no command
    -- left: the empty string, so 'firstToken' yields @Nothing@ rather than
    -- emitting @AWS_SECRET_ACCESS_KEY=wJalr...@ as a program (finding 120).
    dropAssign t = case dropWhile isAssignWord (shellWords t) of
        [] -> ""
        ws -> T.unwords ws

    -- True for one shell word that is an assignment: @NAME=value@ where NAME
    -- is a shell identifier, and the word is not an option (leading dash).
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

-- | Normalise a repo URL for comparison and display.
--
-- Three steps, in this order, because each one was wrong before (findings
-- 87, 121):
--
--   1. **Strip userinfo through the LAST @\@@ before the first @/@ of the
--      pre-@?@ authority.** A naive first-@\@@ strip is inert when the
--      authority ends at @?@ — @https://user:pa?ss\@host/x@ truncated at the
--      @?@ first and printed @https://user:pa@. And the last @\@@ matters: a
--      credential can itself contain an @\@@. @git\@host:org/x#frag@ and
--      @https://host/\@org/repo@ have no @\@@ before a @/@ and survive intact.
--   2. Strip the query and fragment (@?@, @#@) — @normalizeRepoUrl@ alone
--      leaves @?private_token=…@ intact, and @validateRepoUrl@ accepts that
--      shape, so a credential in a query parameter could reach the CSV.
--   3. Apply the same normalisation @normalizeRepoUrl@ does (scheme, SCP
--      colon, trailing @.git@, trailing slash, lowercase) — but without its
--      blanket @\@@ strip, which would eat a legitimate @\@@ in the path.
-- A thin wrapper, deliberately: two normalisers is what created the bug in
-- the first place.
normaliseRepo :: Text -> Text
normaliseRepo raw =
  let stripped = stripUserinfo (T.strip raw)
      noQuery = T.takeWhile (\c -> c /= '?' && c /= '#') stripped
  in normalizeRepoKeepingAt noQuery

-- | Drop @userinfo\@@ from the authority: the part before the first @/@
-- after the scheme, through the LAST @\@@ still in that authority. A URL with
-- no @\@@ in its authority (@git\@host:org/x#frag@, @https://host/\@org/repo@)
-- is returned unchanged (its @\@@, if any, is in the path).
stripUserinfo :: Text -> Text
stripUserinfo raw =
  let (scheme, rest) = splitScheme raw
      (authority, path) = T.breakOn "/" rest
      (_, afterAt) = T.breakOnEnd "@" authority
  in if T.null afterAt then raw else scheme <> afterAt <> path

-- | Split @scheme://@ off a URL, as @(prefix, rest)@.
splitScheme :: Text -> (Text, Text)
splitScheme t = case T.breakOn "://" t of
  (pre, rest) | not (T.null rest) -> (pre <> "://", T.drop 3 rest)
  _ -> ("", t)

-- | @normalizeRepoUrl@ without its blanket @\@@ strip: after 'stripUserinfo'
-- there is no userinfo left to remove, and an @\@@ in the path
-- (@https://host/\@org/repo@) is legitimate and must survive (finding 121).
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

-- | @sanitizeField 256 . normaliseRepo@ — the one helper every @prRepo@ write
-- site uses (design §8, finding 119). The @stRepo@ initialiser, the
-- @SETUP_REPO@ site and @SourceSummary.ssRepo@ all go through here, so a
-- @session.json@ @repo_url@ cannot carry userinfo or a @?token@ into the
-- report or the CSV.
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
--
-- The context-derived columns (design §4) stay blank here; 'analyseSourceWith'
-- fills them from the 'ContextResult'.
analyseSource :: Source -> [ProfileRow]
analyseSource = analyseSourceWith emptyContextResult

-- | 'analyseSource' with the context analysis attached: the ten
-- @prMessage*@/@prCtx*@ columns are filled from the 'ContextResult'
-- (design §4.1, §4.2).
--
-- * The row at position @i@ (interval @(events !! i, events !! i+1)@) carries
--   the message its @to@-endpoint created, by 'attributeMessages'.
-- * @prCtxEstimate@ is the running cumulative estimate over the messages
--   whose index is @<=@ the row's message index (a scan, not a per-row
--   recomputation).
-- * The request columns are filled only on a row whose @from@-endpoint is a
--   real request (@EKRequest@, @convLen > 0@); its 'TruncRow' is matched by
--   @convLen@.
analyseSourceWith :: ContextResult -> Source -> [ProfileRow]
analyseSourceWith ctx src = zipWith3 fill [0 ..] pairs (analyseSourceCore src)
  where
    events = sortOn erTimestamp (srcEntries src)
    pairs = zip events (drop 1 events)
    msgRows = Map.fromList [ (mrIndex m, m) | m <- ctxMessages ctx ]
    msgTokens = Map.fromList [ (mrIndex m, mrEstTokens m) | m <- ctxMessages ctx ]
    -- position of the *to*-endpoint -> the message index that entry created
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

-- | The rows, without the context columns (the original computation).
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
            -- The per-message and per-context figures (design §4) are filled
            -- from the context analysis (Seal.Analyze.Context) by
            -- 'analyseSourceWith'; a plain 'analyseSource' leaves them blank.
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
