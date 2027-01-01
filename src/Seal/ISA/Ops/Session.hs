{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
-- | The Sessions opcode group. The consolidated entry point is
-- 'sessionManageOp' (\"SESSION_MANAGE\"), which dispatches on an @action@
-- field to one of four handlers: @new@, @list@, @search@, @get@.
--
-- The legacy opcodes ('sessionNewOp', 'sessionListOp', 'sessionSearchOp',
-- 'sessionGetOp') remain as thin shims that delegate to the same handlers.
--
-- All session opcodes are 'Trusted' — harness-internal operations that
-- manage the on-disk session store. 'orRecorded' carries secret-free
-- metadata only (session ids, provider/model labels, entry counts);
-- transcript content returned by the @get@ action goes in 'orParts'
-- (agent-visible) but never in 'orRecorded'.
module Seal.ISA.Ops.Session
  ( -- * Consolidated opcode
    sessionManageOp
    -- * Authorize gate (exported for its own spec)
  , authorizeManage
  , authorizeRetitle
  , retitleQuote
    -- * Legacy shims
  , sessionNewOp
  , sessionListOp
  , sessionSearchOp
  , sessionGetOp
    -- * Narrowed child-registry opcode
  , sessionSearchOnlyOp
    -- * Session send
  , SessionSendDeps (..)
  , sessionSendOp
  ) where

import Control.Exception (IOException, try)
import Control.Monad (join, when)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson
  ( Value (..), object, withObject, (.:), (.:?), (.=) )
import Data.Aeson qualified as A
import Data.Aeson.Key (fromText)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (Pair, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Either (fromRight)
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Data.Time (UTCTime, formatTime, defaultTimeLocale)
import Seal.Types.App (App)
import System.Directory (canonicalizePath, doesFileExist, getFileSize)
import System.FilePath ((</>))

import Seal.Config.File (defaultRuntimeConfig, loadRuntimeConfig)
import Seal.Config.Machines (MachineName, machineNameText, mkMachineName)
import Seal.Config.Paths
  ( SealPaths, agentSessionDir, sessionConversationPath, sessionDir
  , sessionMetaPath, resolveChildSessionPath, configFilePath )
import Seal.Core.Paging
  ( Page (..), PageParams (..), clamp, defaultPageParams, paginate, paginateDesc, windowSize )
import Seal.Text.LineFile (maxScanBytes, readLineWindowFile, renderWindow)
import Seal.Tools.OutputLog (isLogFileName)
import Seal.Tools.OutputTransform (capText, runAgrSummary)
import Seal.Tools.Timeout (ToolTimeoutConfig (..), defaultToolTimeoutConfig)
import Seal.Core.Types
  ( ModelId (..), OpName (..), SessionId, TrustLevel (..), mkSessionId
  , sessionIdText, SendMode (..), SendPlainOutcome (..), PlainSendRequest (..) )
import Seal.Handles.Transcript (redactMessages)
import Seal.ISA.Opcode
import Seal.ISA.Registry (secretOpcodes)
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..) )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Title (OwnTitleOutcome (..), setOwnTitle)
import Seal.ISA.Ops.Session.SearchSchema
  ( SessionSearchInput (..), authorizeSearchInput, lookupKey
  , matchesFilters, parseSearchInput, searchFiltersOf, searchInputProperties
  , zeroTime )
import Seal.Session.Search
  ( Author (..), AuthorFilter (..), Hit (..), SearchQuery (..)
  , SessionHits (..), SessionSearchBackend (..), defaultSearchQuery
  , snippetText )
import Seal.Providers.Registry (resolveDefaultModelForName)
import Seal.Session.Store
  ( defaultSessionSelection, listChildSessions, listSessions
  , newSession, saveSessionMeta )
import Seal.Transcript.ConvIndex (convLineCount, readConvLines)
import Seal.Util.StrictIO (readFileTextStrict, decodeFileStrict)

-- ---------------------------------------------------------------------------
-- Action enum
-- ---------------------------------------------------------------------------

data SessionAction
  = SessNew
  | SessList
  | SessSearch
  | SessGet
  | SessSummarizeOutput
  | SessReadOutput
  | SessRetitle

parseSessionAction :: Value -> Either Text SessionAction
parseSessionAction v =
  case parseMaybe (withObject "in" (.: "action")) v of
    Just t -> case t :: Text of
      "new"    -> Right SessNew
      "list"   -> Right SessList
      "search" -> Right SessSearch
      "get"    -> Right SessGet
      "summarize_output" -> Right SessSummarizeOutput
      "read_output" -> Right SessReadOutput
      "retitle" -> Right SessRetitle
      other    -> Left ("unknown session action: " <> other)
    Nothing -> Left "missing or invalid action field"

-- ---------------------------------------------------------------------------
-- Read order (front-to-back vs back-to-front)
-- ---------------------------------------------------------------------------

-- | Controls whether transcript pagination starts from the beginning
-- (front-to-back) or the end (back-to-front) of the session.
data ReadOrder = OrderAsc | OrderDesc
  deriving stock (Eq, Show)

-- | Parse the @order@ field from the input JSON. Absent → 'OrderDesc'
-- (back-to-front is the default, since the end of the session is usually
-- what the caller wants). Unrecognized values also default to 'OrderDesc'.
parseReadOrder :: Value -> ReadOrder
parseReadOrder v =
  case textField v "order" of
    Just "front-to-back" -> OrderAsc
    Just "back-to-front" -> OrderDesc
    _                    -> OrderDesc

-- | Dispatch to 'paginate' (front-to-back) or 'paginateDesc' (back-to-front).
paginateBy :: ReadOrder -> PageParams -> Int -> Maybe Int -> [a] -> Page a
paginateBy OrderAsc = paginate
paginateBy OrderDesc = paginateDesc

-- | Render the order as a JSON string value for the @orRecorded@ metadata.
renderOrderJson :: ReadOrder -> Text
renderOrderJson OrderAsc = "front-to-back"
renderOrderJson OrderDesc = "back-to-front"

-- ---------------------------------------------------------------------------
-- Page parameters
-- ---------------------------------------------------------------------------

-- | Page parameters for the @get@ action transcript pagination. A flat
-- 50-message default with a 200-message hard ceiling.
sessionPageParams :: PageParams
sessionPageParams = PageParams { ppFloor = 50, ppCeiling = 200, ppCoeff = 0.0 }

-- | Default window size for an around-anchored read (@around_index@):
-- when the caller passes no explicit @limit@, the anchored window covers
-- this many messages. Passed downstream as an explicit limit so the
-- 'sessionPageParams' floor (50) cannot enlarge it.
getAroundDefaultLimit :: Int
getAroundDefaultLimit = 20

-- ---------------------------------------------------------------------------
-- Get render budget
-- ---------------------------------------------------------------------------

-- | Total rendered-output budget for a single @get@ page: the rendered
-- text (header, message body, footer) never exceeds this many UTF-8
-- bytes, so no foreign-session read can flood the caller's context.
-- Oversized windows are cut with a truncation notice instead.
-- 96 KiB (98304 bytes).
getRenderBudgetBytes :: Int
getRenderBudgetBytes = 98304

-- | Per-message render cap: a single message whose rendered text exceeds
-- this many bytes is cut at the cap and marked @[content truncated]@, so
-- one huge tool result cannot consume the whole page budget. 8 KiB
-- (8192 bytes).
getRenderMessageBytes :: Int
getRenderMessageBytes = 8192

-- | Rendered-header cap: the rendered session-meta header line is capped
-- to this many UTF-8 bytes. The header embeds the session description
-- verbatim, and a description is unbounded agent-controlled input —
-- without this cap a single oversized description would blow the page
-- budget ('getRenderBudgetBytes') on its own. 2 KiB (2048 bytes).
getRenderHeaderBytes :: Int
getRenderHeaderBytes = 2048

-- | Byte headroom for the page footer (paging info plus the truncation
-- notice) so a fully-budgeted page still fits within 'getRenderBudgetBytes'
-- once header and footer are appended.
getRenderFooterReserveBytes :: Int
getRenderFooterReserveBytes = 512

-- | Marker line appended to a message whose rendered text was cut at
-- 'getRenderMessageBytes'.
contentTruncatedMarker :: Text
contentTruncatedMarker = "\n[content truncated]"

-- ---------------------------------------------------------------------------
-- Windowed transcript reads
-- ---------------------------------------------------------------------------

-- | A count-selected transcript window plus the pagination metadata the
-- page footer and recorded fields need.
data WindowedRead = WindowedRead
  { wrMessages :: [Message]  -- ^ the window's messages, in transcript order
  , wrMargin :: [Message]    -- ^ the messages just before the window start
                             -- (up to 'redactionScanMargin'), not rendered;
                             -- widens the secret-opcode scan of
                             -- 'redactWindowedRead'
  , wrWindowCount :: !Int   -- ^ count-based window size (line count on the idx path)
  , wrTotal :: !Int         -- ^ total messages (line count on the idx path)
  , wrOffset :: !Int        -- ^ 0-based start index of the window
  , wrHasMore :: !Bool      -- ^ more messages outside the window
  }

-- | Number of messages before the window start that the read also loads
-- ('wrMargin') for the secret-opcode scan: a tool-use block typically
-- precedes its tool-result block in the same or the immediately previous
-- message, so a 2-message margin is enough to associate a window-edge
-- tool result with the tool-use that produced it.
redactionScanMargin :: Int
redactionScanMargin = 2

-- | Resolve the transcript directory a @get@ read should use: the
-- session's own dir when it has a conversation file, otherwise the
-- child (sub-agent) dir when one exists (mirrors the whole-file read's
-- directory choice).
sessionReadDir :: SealPaths -> SessionId -> IO FilePath
sessionReadDir paths sid = do
  let convPath = sessionConversationPath paths sid
  exists <- doesFileExist convPath
  if exists
    then pure (sessionDir paths sid)
    else do
      mChild <- resolveChildSessionPath paths sid
      pure (maybe (sessionDir paths sid) snd mChild)

-- | Resolve the effective window parameters for a transcript read. An
-- around-anchor (@around_index@), when present, overrides the caller's
-- offset: the window becomes @limit@ messages starting at
-- @max 0 (around_index - limit div 2)@, read front-to-back so the
-- anchored message sits at the window's center. The caller's explicit
-- limit is honored; without one the around-mode default is
-- 'getAroundDefaultLimit' (resolved through 'windowSize', so it is
-- passed as an explicit limit — the pagination floor cannot resize it).
-- The start clamps to @[0, max 0 (total - limit)]@, so an anchor before
-- the transcript reads from message 0 and an anchor beyond the end
-- yields the window ending at the tail — out-of-range anchors clamp,
-- never error. Without an anchor the caller's order, offset, and limit
-- pass through unchanged.
effectiveWindowParams
  :: ReadOrder -> PageParams -> Int -> Maybe Int -> Maybe Int -> Int
  -> (ReadOrder, Int, Maybe Int)
effectiveWindowParams order params offset mLimit mAround total =
  case mAround of
    Nothing -> (order, offset, mLimit)
    Just around ->
      let limit = windowSize params total
            (Just (fromMaybe getAroundDefaultLimit mLimit))
          start = clamp 0 (max 0 (total - limit))
            (max 0 (around - limit `div` 2))
      in (OrderAsc, start, Just limit)

-- | Read the count-selected message window from a transcript directory.
-- Window selection is count-based ('paginateBy') on both paths; when
-- @conversation.idx@ exists only the window's byte range is read
-- ('readConvLines'), otherwise the whole file is read and sliced. An
-- around-anchor ('effectiveWindowParams') is translated here — where the
-- message total is known — into an equivalent front-to-back window, so
-- the anchored read runs through the same windowing machinery. On
-- the idx path the counts are the index's line counts — equal to the
-- decoded-message counts for well-formed files, diverging only on
-- malformed lines (accepted: guard behavior is identical, only the
-- count-based totals can differ). Any index read failure (missing
-- conversation file, corrupt index) falls back to the whole-file read.
-- Both paths also load a 'redactionScanMargin'-sized margin of messages
-- before the window start ('wrMargin').
readTranscriptWindow
  :: ReadOrder -> PageParams -> Int -> Maybe Int -> Maybe Int -> FilePath -> IO WindowedRead
readTranscriptWindow order params offset mLimit mAround dir = do
  let convPath = dir </> "conversation.jsonl"
      idxPath = dir </> "conversation.idx"
  idxExists <- doesFileExist idxPath
  if not idxExists
    then viaWholeFile
    else do
      lineTotal <- convLineCount idxPath
      if lineTotal <= 0
        then viaWholeFile
        else do
          -- Window selection is pure count math; the unit list reuses
          -- 'paginateBy' itself so the idx path cannot drift from the
          -- whole-file path's windowing.
          let (order', offset', mLimit') =
                effectiveWindowParams order params offset mLimit mAround lineTotal
              page = paginateBy order' params offset' mLimit' (replicate lineTotal ())
              start = pgOffset page
              count = length (pgItems page)
              marginStart = max 0 (start - redactionScanMargin)
          eMsgs <- readConvLines convPath idxPath marginStart (start + count)
          case eMsgs of
            Right msgs ->
              let margin = take (start - marginStart) msgs
                  window = drop (start - marginStart) msgs
              in pure WindowedRead
                { wrMessages = window
                , wrMargin = margin
                , wrWindowCount = count
                , wrTotal = lineTotal
                , wrOffset = start
                , wrHasMore = pgHasMore page
                }
            Left _ -> viaWholeFile
  where
    viaWholeFile = do
      msgs <- readMessagesFromDir dir
      let (order', offset', mLimit') =
            effectiveWindowParams order params offset mLimit mAround (length msgs)
          page = paginateBy order' params offset' mLimit' msgs
          start = pgOffset page
          marginStart = max 0 (start - redactionScanMargin)
      pure WindowedRead
        { wrMessages = pgItems page
        , wrMargin = take (start - marginStart) (drop marginStart msgs)
        , wrWindowCount = length (pgItems page)
        , wrTotal = pgTotal page
        , wrOffset = start
        , wrHasMore = pgHasMore page
        }

-- | Redact secret-opcode tool results from a windowed read's messages
-- before rendering: 'redactMessages' scans the window plus its pre-window
-- margin ('wrMargin') for 'CbToolUse' blocks of secret opcodes and
-- replaces the matching 'CbToolResult' parts inside the window with the
-- transcript placeholder. Foreign transcripts written before their
-- handle had secret ops configured would otherwise leak raw secret-op
-- results to any reader. The margin is only scanned, never rendered.
redactWindowedRead :: WindowedRead -> WindowedRead
redactWindowedRead wr = wr
  { wrMessages =
      redactMessages secretOpcodes (wrMargin wr <> wrMessages wr) (wrMessages wr)
  }

-- ---------------------------------------------------------------------------
-- Search result cap + snippet clamp
-- ---------------------------------------------------------------------------

-- | Maximum length, in characters of snippet content, of a rendered
-- search-result snippet. Backend snippets arrive up to ~200 chars; the
-- render clamp (via 'truncateSnippet') keeps every result a short
-- reference — the full transcript still requires a targeted @get@.
searchSnippetCap :: Int
searchSnippetCap = 120

-- ---------------------------------------------------------------------------
-- Handlers (shared between SESSION_MANAGE and legacy shims)
-- ---------------------------------------------------------------------------

-- | Parse the @machine@ field of a session-creation request: the execution
-- machine the new session should run on.
--
-- Absent or blank means "let it resolve at call time", which is what every
-- session created before this argument existed does — the machine follows
-- @machines.toml@ until something pins it. A named machine is recorded on the
-- session, so it keeps running where it started even if the config default
-- changes later.
--
-- Only the *name* is validated here (charset and length). Whether a machine of
-- that name is configured is decided when the session first runs, exactly as
-- for a session created in the web UI: a session whose machine has since been
-- removed fails with a message naming it rather than silently running
-- somewhere else. Validating against the registry here would make session
-- creation depend on @machines.toml@ being readable, which it otherwise need
-- not be.
parseMachineField :: Value -> Either Text (Maybe MachineName)
parseMachineField v = case textField v "machine" of
  Nothing -> Right Nothing
  Just raw
    | T.null (T.strip raw) -> Right Nothing
    | otherwise -> either (Left . ("invalid machine: " <>)) (Right . Just)
                     (mkMachineName (T.strip raw))

handleNew :: SealPaths -> Value -> App OpResult
handleNew paths v = case parseMachineField v of
  Left err -> pure (OpResult [TrpText err] True (object []))
  Right mMachine -> do
    -- Provider and model default to the operator's configured defaults, the
    -- same pair the web's new-session path resolves: naming neither means
    -- "the system default", not a hardcoded pair that may not even be
    -- installed. A provider the caller names keeps its own default model.
    eCfg <- liftIO (loadRuntimeConfig (configFilePath paths))
    let cfg = fromRight defaultRuntimeConfig eCfg
        (cfgProv, cfgModel) = defaultSessionSelection cfg
        mProvider = textField v "provider"
        provider = fromMaybe cfgProv mProvider
        -- A caller that names a provider but no model gets THAT provider's
        -- default, not the configured default model (which belongs to the
        -- configured provider). Naming neither gets the config's pair.
        model = case textField v "model" of
          Just m -> m
          Nothing -> case mProvider of
            Nothing -> cfgModel
            Just _  -> let ModelId t = resolveDefaultModelForName cfg provider in t
        channel = fromMaybe "api" (textField v "channel")
        mDesc = textField v "description"
    meta <- liftIO (newSession paths provider model channel Nothing mMachine)
    let meta' = case mDesc of
          Just d | not (T.null (T.strip d)) -> meta { smDescription = Just d }
          _ -> meta
    case mDesc of
      Just d | not (T.null (T.strip d)) -> liftIO (saveSessionMeta paths meta')
      _ -> pure ()
    let rendered = renderSessionMeta meta'
        recorded = object
          [ "session_id" .= sessionIdText (smId meta')
          , "provider" .= smProvider meta'
          , "model" .= smModel meta'
          , "channel" .= smChannel meta'
          , "description" .= smDescription meta'
          , "machine" .= fmap machineNameText (smMachine meta')
          ]
    pure (OpResult [TrpText rendered] False recorded)

handleList :: SealPaths -> Value -> App OpResult
handleList paths v =
  case lookupKey v "archived" of
    Just _  -> pure (OpResult [TrpText "list: the archived option was removed; re-run without it to list every session"] True (object []))
    Nothing -> do
      let includeChildren = fromMaybe False (boolField v "include_children")
      metas <- liftIO (listSessions paths)
      children <- if includeChildren
                    then liftIO (listChildSessions paths)
                    else pure []
      let parentLines = map renderSessionMeta metas
          childLines = [ renderChildSummary parentSid childSid
                       | (parentSid, childSid) <- children ]
          allLines = parentLines <> childLines
          rendered = case allLines of
            [] -> "(no sessions found)"
            _ -> T.intercalate "\n" allLines
          recorded = object
            [ "count" .= length metas
            , "include_children" .= includeChildren
            , "child_count" .= length children
            , "session_ids" .= fmap (sessionIdText . smId) metas
            ]
      pure (OpResult [TrpText rendered] False recorded)

-- | Search sessions (design §6.1-§6.5).
--
-- The handler is deliberately thin: the ENGINE decides what matched and who
-- authored it, 'Seal.ISA.Ops.Session.SearchSchema' decides what the input
-- means, and this function only resolves scope, renders rows, and reports.
--
-- Scope resolution order matters and is §6.2's:
--
-- 1. enumerate the session metas on disk;
-- 2. apply the metadata filters (which also subtract the lineage, and gate
--    child sessions on @include_children@);
-- 3. subtract @sessions@ narrowing — already done by the filter;
-- 4. add child transcripts, but ONLY when @include_children@;
-- 5. hand the candidates to the engine and drop sessions it found nothing
--    in — except sessions retained solely by 'shOtherAuthor', which exist to
--    feed the cross-filter hint.
--
-- Steps 1-2 run BEFORE any transcript is read, so a narrowing filter costs
-- nothing in IO.
handleSearch :: SessionSearchBackend -> SealPaths -> [SessionId] -> Value -> App OpResult
handleSearch searchBackend paths lineage v =
  case authorizeSearchInput v of
    Left e -> pure (OpResult [TrpText e] True (object []))
    Right () -> case parseSearchInput v of
      Left e -> pure (OpResult [TrpText e] True (object []))
      Right si -> do
        let filters = searchFiltersOf si
        parentMetas <- liftIO (listSessions paths)
        -- Child transcripts are not in the parent store at all; they are
        -- enumerated separately and only when asked for.
        children <- if ssiIncludeChildren si
                      then liftIO (listChildSessions paths)
                      else pure []
        childCandidates <- liftIO (mapM (childCandidate paths) children)
        let -- A child's own meta is synthesised so the same filter and
            -- engine paths apply; its parent link is what marks it a child.
            candidates =
              [ m | m <- parentMetas, matchesFilters lineage filters m ]
              <> [ m | Just m <- childCandidates
                     , matchesFilters lineage filters m
                     , smId m `notElem` map smId parentMetas ]
        eHits <- liftIO (ssbSearch searchBackend paths candidates (engineQuery si))
        case eHits of
          Left e -> pure (OpResult [TrpText e] True (object []))
          Right pairs -> do
            let metaOf sid = [ m | m <- candidates, smId m == sid ]
                found = [ (m, h) | (sid, h) <- pairs, isMessageHit h
                                 , m <- metaOf sid ]
                descOnly = [ m | (sid, h) <- pairs, shDescOnly h
                               , m <- metaOf sid ]
                -- The row cap counts SESSIONS, and a description-only row
                -- is a session too, so both lists are capped TOGETHER --
                -- otherwise 20 message rows plus N description rows would
                -- silently exceed the documented limit.
                shown = take (ssiLimit si) found
                shownDesc = take (max 0 (ssiLimit si - length shown)) descOnly
                -- The hint counts SESSIONS whose only matches the author
                -- filter rejected. Rows are not rendered for them; only the
                -- count survives, so `from: user` can tell the caller that
                -- something matched elsewhere.
                otherAuthorSessions =
                  length [ () | (_, h) <- pairs
                               , shTotal h == 0, not (shDescOnly h)
                               , shOtherAuthor h > 0 ]
                unreadableCount = length [ () | (_, h) <- pairs, shUnreadable h ]
                -- Did the lineage subtraction actually drop a session the
                -- store would otherwise have offered? The design pins the
                -- answer WITHOUT a count: a step-3 session was never
                -- searched, so "n matching" is unknowable without a second
                -- scan. This flag distinguishes "excluded by design" from
                -- "nothing matched", which is the difference between an
                -- honest reply and a falsehood the agent repeats.
                -- Every candidate the caller's lineage removed counts,
                -- including a CHILD transcript: a child can be the caller
                -- itself, and reporting "no sessions found" for it would be
                -- the same falsehood the parent case avoids.
                lineageExcluded =
                  any isLineageSession
                    (parentMetas <> catMaybes childCandidates)
                isLineageSession m = smId m `elem` lineage
                rendered = renderSearchReply si found descOnly shown shownDesc
                             otherAuthorSessions unreadableCount
                             (length candidates) (length parentMetas)
                             lineageExcluded
                recorded = object
                  [ "query" .= ssiQuery si
                  , "from" .= renderAuthorFilter (ssiFrom si)
                  -- orRecorded is DURABLE (entries.jsonl). The filter echo
                  -- is built from caller-supplied values, so echoing them
                  -- verbatim would write a model-supplied string -- which
                  -- can be a secret -- into the audit log forever. Only the
                  -- WHITELISTED keys are recorded, and their values are the
                  -- schema enum/boolean literals rather than raw input.
                  , "filters" .= renderRecordedFilters si
                  , "match_count" .= length shown
                  , "match_total" .= (length found + length descOnly)
                  , "session_ids" .= fmap (sessionIdText . smId . fst) shown
                  ]
            pure (OpResult [TrpText rendered] False recorded)

-- | Does this session get a MESSAGE-HIT row?
--
-- Only a session with at least one admitted message hit does. A
-- description-only session gets its own row shape (no index, no @hits:@
-- line), and a session retained solely for the cross-filter hint gets no row
-- at all — so the two sets are disjoint by construction rather than by
-- luck.
isMessageHit :: SessionHits -> Bool
isMessageHit h = shTotal h > 0

-- | A child transcript's synthesised meta, so the same filter and engine
-- path applies to it. 'smParent' is what marks it a child, so
-- @include_children = false@ excludes it without a special case.
childCandidate :: SealPaths -> (SessionId, SessionId) -> IO (Maybe SessionMeta)
childCandidate paths' (parentSid, childSid) = do
  -- A child's session.json lives at
  -- sessions/<parent>/agents/<child>/session.json, NOT at the top-level
  -- sessions/<child>/ path that 'readSessionMeta' derives from a SessionId.
  -- Reading through the wrong path would silently fall back to the
  -- synthesised record -- which carries no description, so a child could
  -- never match the agent filter or a description either way -- and, worse,
  -- would hide a child's recorded state.
  let childMetaPath =
        agentSessionDir paths' parentSid childSid </> "session.json"
  exists <- doesFileExist childMetaPath
  mChild <- if exists then decodeFileStrict childMetaPath else pure Nothing
  pure $ Just $ case mChild of
    Just m -> m { smParent = Just parentSid }
    -- A child written before child metas existed: synthesise just enough
    -- for the filter and the row header. Its transcript is found through
    -- resolveChildSessionPath, so no path is stored here.
    Nothing -> SessionMeta
      { smId = childSid
      , smProvider = "unknown"
      , smModel = "unknown"
      , smChannel = "agent"
      , smParent = Just parentSid
      , smAgent = Nothing
      , smSystemOverride = Nothing
      , smAgentName = Nothing
      , smDescription = Nothing
      , smSealFrontMatter = True
      , smRepoUrl = Nothing
      , smMachine = Nothing
      , smRepoBranch = Nothing
      , smBranchedFrom = Nothing
      , smAgentChosen = False
      , smModelChosen = False
      , smCreatedAt = zeroTime
      , smLastActive = zeroTime
      }

-- | The engine query a parsed input implies.
--
-- 'sqDescription' is left 'Nothing' here on purpose: the HANDLE fills it
-- per session from that session's meta ('Seal.Session.Search.perSessionQuery'),
-- because the description belongs to the session, not to the request.
engineQuery :: SessionSearchInput -> SearchQuery
engineQuery si = (defaultSearchQuery (ssiQuery si))
  { sqAuthor = ssiFrom si
  , sqMaxSnippets = 3
  , sqSnippetWidth = searchSnippetCap
  }

-- | Render the reply (§6.3).
renderSearchReply
  :: SessionSearchInput
  -> [(SessionMeta, SessionHits)]
  -> [SessionMeta]
  -> [(SessionMeta, SessionHits)]
  -> [SessionMeta]
  -> Int   -- ^ sessions whose only hits another author owned
  -> Int   -- ^ sessions whose transcript could not be read
  -> Int   -- ^ candidates searched
  -> Int   -- ^ parent sessions enumerated
  -> Bool  -- ^ the lineage subtraction excluded a stored session
  -> Text
renderSearchReply si found descOnly shown shownDesc otherAuthor unreadable
                  candidateCount enumeratedCount lineageExcluded
  | null shown && null descOnly = renderEmptyState si otherAuthor unreadable
                                    candidateCount enumeratedCount lineageExcluded
  | otherwise = budgeted si rows footers
  where
    rows = T.intercalate "\n\n"
      ( [ renderHitRow m h | (m, h) <- shown ]
        <> [ renderDescRow m | m <- shownDesc ] )
    -- The footers are the ONLY signal that some sessions were not rendered
    -- or not searched at all. Keeping them out of `rows` is what stops the
    -- budget from eating them: a cut reply loses its tail, and the tail
    -- would otherwise be the very lines that say "there is more" and "this
    -- one could not be read".
    footers = truncationFooter (length found + length descOnly)
                               (length shown + length shownDesc)
                <> unreadableFooter unreadable

-- | The row-cap footer: the true total, so a narrowed reply never reads as
-- "this is everything".
truncationFooter :: Int -> Int -> Text
truncationFooter total shownCount
  | total <= shownCount = ""
  | otherwise = "\n\n(showing " <> T.pack (show shownCount) <> " of "
      <> T.pack (show total) <> " sessions — narrow by repo, date, or author)"

-- | The unreadable-transcript footer (Designer F-9): the caller must not
-- report "no match" as fact when a transcript could not be read.
unreadableFooter :: Int -> Text
unreadableFooter n
  | n <= 0 = ""
  | otherwise = "\n\n(" <> T.pack (show n)
      <> " session(s) could not be read — index corrupt)"

-- | One message-hit row: header, @hits:@ count, then up to three
-- @#N [tag] snippet@ lines.
renderHitRow :: SessionMeta -> SessionHits -> Text
renderHitRow m h = T.intercalate "\n"
  ( [ renderSearchHeader m
    , "  hits: " <> T.pack (show (shTotal h)) ]
    <> [ "  #" <> T.pack (show (hitIndex hit))
           <> " [" <> renderAuthor (hitAuthor hit) <> "] "
           <> hitSnippet hit
       | hit <- shHits h ] )

-- | A description-only row: no index (there is none), no @hits: 0@.
renderDescRow :: SessionMeta -> Text
renderDescRow m = renderSearchHeader m <> "\n  description matched (not a message hit)"

-- | The row header: id, provider/model, clamped description, last-active.
--
-- The description is COLLAPSED before clamping. @smDescription@ is
-- model-settable and unbounded ('handleNew' writes it verbatim), so an
-- uncollapsed one can forge @hits:@ / @#N [user]@ lines in a later search's
-- output — a model reading the reply would see a row that does not exist.
renderSearchHeader :: SessionMeta -> Text
renderSearchHeader m =
  let (desc, _) = capHeader searchHeaderBytes (collapse (smDescription m))
      active = T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:%M" (smLastActive m))
      childPrefix = case smParent m of
        Just parent -> "[child of " <> sessionIdText parent <> "] "
        Nothing -> ""
  in childPrefix <> sessionIdText (smId m)
       <> " | " <> smProvider m <> "/" <> smModel m
       <> " | " <> desc
       <> " | last active: " <> active

-- | Collapse every whitespace run to one space and trim.
collapse :: Maybe Text -> Text
collapse = T.unwords . T.words . fromMaybe "(no description)"

-- | Per-row header budget in UTF-8 bytes.
searchHeaderBytes :: Int
searchHeaderBytes = 240

-- | The total reply budget, in UTF-8 bytes. 12 KiB is roughly three chat
-- chunks on both Telegram (3900) and Signal (4000), which is the actual
-- intent; a larger number was rejected in review as "nine chunks".
searchRenderBudgetBytes :: Int
searchRenderBudgetBytes = 12288

-- | Cut the reply at 'searchRenderBudgetBytes', appending the documented
-- notice. Cutting UTF-8 safely reuses 'truncateToBytes'.
budgeted :: SessionSearchInput -> Text -> Text -> Text
budgeted _si rows footers
  | utf8Bytes whole <= searchRenderBudgetBytes = whole
  | otherwise =
      T.intercalate "\n\n"
        ( filter (not . T.null)
            [ truncateToBytes
                (searchRenderBudgetBytes
                   - utf8Bytes searchBudgetNotice
                   - utf8Bytes footers)
                rows
            -- Re-attached AFTER the cut, not dropped with the rows.
            , footers
            , searchBudgetNotice
            ] )
  where
    whole = T.intercalate "\n\n" (filter (not . T.null) [rows, footers])

searchBudgetNotice :: Text
searchBudgetNotice = "\n\n[output truncated — narrow the search]"

-- | The empty states (§6.3). Precedence is stated by the design: the
-- @from: user@ miss wins when @from = user@, because it is the most
-- actionable message.
renderEmptyState
  :: SessionSearchInput -> Int -> Int -> Int -> Int -> Bool -> Text
renderEmptyState si otherAuthor _unreadable _candidateCount _enumeratedCount
                  lineageExcluded
  | ssiSessionsGiven si, null (ssiSessions si) =
      "(sessions: [] selected no sessions)"
  -- The lineage state outranks the generic miss: it says WHY nothing came
  -- back, where "no sessions found" would read as "nothing exists".
  | lineageExcluded =
      "(a matching session was not searched — a session cannot search its "
        <> "own lineage)"
  | ssiFrom si == FilterUser && otherAuthor > 0 =
      "No sessions match \"" <> ssiQuery si <> "\" in your own messages. ("
        <> T.pack (show otherAuthor)
        <> " session(s) match assistant/tool/harness text — retry with from: any.)"
  | ssiFrom si == FilterUser =
      "No sessions match \"" <> ssiQuery si <> "\" in your own messages."
  | otherwise = "(no sessions found for \"" <> ssiQuery si <> "\""
      <> echoSuffix <> ")"
  where
    -- The echo is only worth showing when something narrowed. An empty echo
    -- would render a dangling " — )", so it is omitted entirely.
    echo = renderFilterEcho si
    echoSuffix
      | T.null echo = ""
      | otherwise = " — " <> echo

-- | The @orRecorded@ filter summary.
--
-- Deliberately NOT the rendered echo. That echo is for the model and lives
-- in @orParts@; this is durable metadata, so it carries only the keys whose
-- values are NOT caller-supplied free text (an enum or a boolean). @repo@,
-- @channel@, @agent@ and @sessions@ are excluded: a repo filter value can be
-- anything the caller typed, including a secret, and a durable copy would
-- outlive the conversation.
renderRecordedFilters :: SessionSearchInput -> Text
renderRecordedFilters si =
  let pairs =
        [ ("from", renderAuthorFilter (ssiFrom si))
        , ("include_children", if ssiIncludeChildren si then "true" else "false")
        ]
  in T.intercalate ", " [ k <> "=" <> v | (k, v) <- pairs ]

-- | The filter echo: @k=v@ pairs in a pinned order, defaults omitted, at
-- most four then @+n more@. The keys are the REAL schema property names —
-- a model copies back what it reads, so @children@ would be rejected.
renderFilterEcho :: SessionSearchInput -> Text
renderFilterEcho si =
  let pairs =
        [ ("from", Just (renderAuthorFilter (ssiFrom si)))
        , ("repo", ssiRepo si)
        , ("channel", ssiChannel si)
        , ("agent", ssiAgent si)
        , ("since", renderDay <$> ssiSince si)
        , ("before", renderDay <$> ssiBefore si)
        , ("sessions", if ssiSessionsGiven si then Just "given" else Nothing)
        , ("include_children",
            if ssiIncludeChildren si then Just "true" else Nothing)
        ]
      applied = [ k <> "=" <> v
                | (k, Just v) <- pairs
                , not (isDefault k v) ]
      (front, rest) = splitAt 4 applied
  in if null rest
       then T.intercalate ", " front
       else T.intercalate ", " front <> ", +" <> T.pack (show (length rest)) <> " more"
  where
    -- A default is omitted so the echo shows only what NARROWED.
    isDefault "from" v = v == "any"
    isDefault _ _ = False

-- | A UTC day as @YYYY-MM-DD@.
renderDay :: UTCTime -> Text
renderDay = T.pack . formatTime defaultTimeLocale "%Y-%m-%d"

renderAuthorFilter :: AuthorFilter -> Text
renderAuthorFilter FilterUser = "user"
renderAuthorFilter FilterAssistant = "assistant"
renderAuthorFilter FilterAny = "any"

-- | The human/machine-facing author tag (§6.3).
renderAuthor :: Author -> Text
renderAuthor AuthorUser = "user"
renderAuthor AuthorAssistant = "assistant"
renderAuthor AuthorHarness = "harness"
renderAuthor AuthorTool = "tool"
renderAuthor AuthorThinking = "thinking"

-- | Refusal message for a session attempting to read its own transcript.
-- Reading own transcript content appends the read result to that same
-- transcript, so each successive read includes the outputs of every
-- previous read — an unbounded feedback loop that can exhaust the context
-- window in minutes.
selfReadRefusal :: Text
selfReadRefusal =
  T.concat
    [ "cannot read the transcript of the current session: a session reading "
    , "its own transcript appends the result to that same transcript, "
    , "creating an unbounded feedback loop. Use SESSION_MANAGE action=list "
    , "or search to find other sessions, or AGENT_STATUS for sub-agent progress."
    ]

-- | Refusal message for a session attempting to read the transcript of an
-- ancestor session (its spawner, or any earlier generation). The ancestor
-- transcript can contain reads of this session's own work; reading it
-- back appends those reads to this session's transcript in the same
-- feedback loop the self-read guard exists to prevent.
ancestorReadRefusal :: SessionId -> Text
ancestorReadRefusal sid =
  T.concat
    [ "cannot read the transcript of an ancestor session ("
    , sessionIdText sid
    , " is in this session's lineage): the ancestor transcript can contain "
    , "reads of your own work, and reading it back appends those reads to "
    , "your transcript in a loop. Use SESSION_MANAGE action=list or search "
    , "for unrelated sessions, or AGENT_STATUS for sub-agent progress."
    ]

handleGet :: SealPaths -> [SessionId] -> Value -> App OpResult
handleGet paths lineage v = do
  let mSidText = textField v "session_id"
      offset = fromMaybe 0 (intField v "offset")
      mLimit = intField v "limit"
      mAround = intField v "around_index"
      order = parseReadOrder v
  case mSidText >>= either (const Nothing) Just . mkSessionId . T.strip of
    Nothing -> pure (OpResult [TrpText "invalid session id"] True (object []))
    Just sid
      | self : _ <- lineage, sid == self -> pure (OpResult [TrpText selfReadRefusal] True (object
          [ "session_id" .= sessionIdText sid
          , "self_read" .= True
          ]))
      | sid `elem` lineage -> pure (OpResult
          [TrpText (ancestorReadRefusal sid)] True (object
          [ "session_id" .= sessionIdText sid
          , "ancestor_read" .= True
          ]))
      | otherwise -> do
      metaExists <- liftIO (doesFileExist (sessionMetaPath paths sid))
      mMeta <- if not metaExists
                 then pure Nothing
                 else liftIO (decodeFileStrict (sessionMetaPath paths sid))
      case mMeta of
        Just meta -> do
          dir <- liftIO (sessionReadDir paths sid)
          wr <- liftIO (readTranscriptWindow order sessionPageParams offset mLimit mAround dir)
          pure (renderGetPage (renderSessionMeta meta) order offset mAround
            [ "session_id" .= sessionIdText sid
            , "provider" .= smProvider meta
            , "model" .= smModel meta
            ] (redactWindowedRead wr))
        Nothing -> do
          mChild <- liftIO (resolveChildSessionPath paths sid)
          case mChild of
            Nothing -> pure (OpResult
              [TrpText ("session not found: " <> sessionIdText sid)] True
              (object ["session_id" .= sessionIdText sid]))
            Just (parentSid, childDir) -> do
              wr <- liftIO (readTranscriptWindow order sessionPageParams offset mLimit mAround childDir)
              pure (renderGetPage
                ("[child session of " <> sessionIdText parentSid <> "] " <> sessionIdText sid)
                order offset mAround
                [ "session_id" .= sessionIdText sid
                , "child_of" .= sessionIdText parentSid
                ] (redactWindowedRead wr))

-- | Assemble the @get@ page from a windowed read: header line (capped at
-- 'getRenderHeaderBytes' UTF-8 bytes), byte-budgeted message body, and
-- footer (the count-based paging footer plus a truncation notice when the
-- byte budget cut the body). The @userOffset@ is the caller-supplied
-- offset, used for the footer's paging guidance; @mAround@ is the
-- caller-supplied @around_index@ anchor — when present the window was
-- read front-to-back around that anchor, the footer points at
-- @around_index@ for the adjacent windows, and the recorded metadata
-- reports the effective window start plus the echoed anchor. The
-- recorded metadata stays content-free; @truncated@ is true when any
-- output was cut — the header, a single message, or the page budget.
renderGetPage :: Text -> ReadOrder -> Int -> Maybe Int -> [Pair] -> WindowedRead -> OpResult
renderGetPage rawHeader order userOffset mAround extraRecorded wr =
  let (header, headerTruncated) = capHeader getRenderHeaderBytes rawHeader
      bodyBudget = max minBodyBudget
        (getRenderBudgetBytes - utf8Bytes header - getRenderFooterReserveBytes)
      minBodyBudget = getRenderMessageBytes + utf8Bytes contentTruncatedMarker + 2
      br = renderBudgetedWindow bodyBudget getRenderMessageBytes (wrOffset wr) (wrMessages wr)
      pageTruncated = headerTruncated || brAnyTruncated br || brBudgetHit br
      body = T.intercalate "\n\n" (brParts br)
      effOrder = maybe order (const OrderAsc) mAround
      countFooter = case mAround of
        Just _  -> renderAroundPageFooter (wrOffset wr) (wrWindowCount wr) (wrTotal wr)
        Nothing -> renderPageFooter order (wrOffset wr) userOffset
          (wrWindowCount wr) (wrTotal wr) (wrHasMore wr)
      footer
        | brBudgetHit br =
            countFooter <> "\n[output truncated at " <> T.pack (show (brRenderedBytes br))
              <> " bytes — narrow the window (limit / offset / around_index) for the part you need]"
        | otherwise = countFooter
      rendered = T.intercalate "\n\n" (filter (not . T.null) [header, body, footer])
      recorded = object
        ( extraRecorded <>
          [ "order" .= renderOrderJson effOrder
          , "offset" .= wrOffset wr
          ] <>
          maybe [] (\a -> ["around_index" .= a]) mAround <>
          [ "limit" .= wrWindowCount wr
          , "total_messages" .= wrTotal wr
          , "has_more" .= wrHasMore wr
          , "truncated" .= pageTruncated
          ] )
  in OpResult [TrpText rendered] False recorded

-- ---------------------------------------------------------------------------
-- Authorize gate helpers
-- ---------------------------------------------------------------------------

authorizeSearch :: Value -> Either Text ()
authorizeSearch = authorizeSearchInput

authorizeGet :: Value -> Either Text ()
authorizeGet v =
  case textField v "session_id" of
    Nothing -> Left "get requires {session_id:string}"
    Just sid
      | T.null (T.strip sid) -> Left "get: session_id is empty"
      | otherwise -> Right ()

-- | Resolve the current session's tool-output file. The file name has already
-- been validated by 'authorizeOutputFile'; this adds the canonical-path check
-- under the session's own @tool-output/@ directory.
resolveLogFile :: SealPaths -> [SessionId] -> Text -> IO (Either Text (Integer, FilePath))
resolveLogFile paths lineage file = case lineage of
  [] -> pure (Left "no current session")
  (self : _) -> do
    let dir = sessionDir paths self </> "tool-output"
        path = dir </> T.unpack file
    exists <- doesFileExist path
    if not exists
      then pure (Left ("tool output not found: " <> file))
      else do
        eChecked <- try @IOException $ do
          cd <- canonicalizePath dir
          cp <- canonicalizePath path
          pure (T.pack (cd <> "/") `T.isPrefixOf` T.pack cp)
        case eChecked of
          Left ioErr -> pure (Left ("could not resolve tool output path: " <> T.pack (show ioErr)))
          Right False -> pure (Left "invalid tool output path")
          Right True -> do
            eSize <- try @IOException (getFileSize path)
            pure $ case eSize of
              Left ioErr -> Left ("could not read tool output: " <> T.pack (show ioErr))
              Right n -> Right (n, path)

handleSummarizeOutput :: SealPaths -> [SessionId] -> Value -> App OpResult
handleSummarizeOutput paths lineage v = do
  let file = fromMaybe "" (textField v "file")
      action = "summarize_output" :: Text
      recorded = object [ "action" .= action, "file" .= file ]
  eTarget <- liftIO (resolveLogFile paths lineage file)
  case eTarget of
    Left err -> pure (OpResult [TrpText err] True recorded)
    Right (size, path) -> do
      let flags = concat
            [ maybe [] (\t -> ["-s", t]) (textField v "find")
            , maybe [] (\t -> ["-k", t]) (textField v "kind")
            , maybe [] (\t -> ["-x", t]) (textField v "extract")
            , maybe [] (\n -> ["-n", T.pack (show n)]) (intField v "max_items")
            ]
          cap = ttcMaxOutputBytes defaultToolTimeoutConfig
          recorded' = object
            [ "action" .= action, "file" .= file, "size" .= size ]
      mOut <- liftIO (runAgrSummary cap path flags)
      pure $ case mOut of
        Nothing ->
          OpResult [TrpText ("could not summarize tool output: " <> file)] True recorded'
        Just out ->
          OpResult [TrpText (capText cap out)] False recorded'

handleReadOutput :: SealPaths -> [SessionId] -> Value -> App OpResult
handleReadOutput paths lineage v = do
  let file = fromMaybe "" (textField v "file")
      action = "read_output" :: Text
      offset = fromMaybe 0 (intField v "offset")
      mLimit = intField v "limit"
      recorded = object
        [ "action" .= action, "file" .= file
        , "offset" .= offset, "limit" .= mLimit ]
  eTarget <- liftIO (resolveLogFile paths lineage file)
  case eTarget of
    Left err -> pure (OpResult [TrpText err] True recorded)
    Right (size, path) -> do
      win <- liftIO (readLineWindowFile defaultPageParams offset mLimit maxScanBytes path)
      let recorded' = object
            [ "action" .= action, "file" .= file
            , "size" .= size, "offset" .= offset, "limit" .= mLimit ]
      pure (OpResult [TrpText (renderWindow win)] False recorded')

authorizeOutputFile :: Text -> Value -> Either Text ()
authorizeOutputFile action v =
  case textField v "file" of
    Nothing -> Left (action <> " requires {file:string}")
    Just file
      | not (isLogFileName file) ->
          Left (action <> ": file must be a log name such as 000008.log")
      | otherwise -> Right ()

validateTextOpt :: Value -> Text -> Either Text ()
validateTextOpt v key =
  case fieldValue v key of
    Nothing -> Right ()
    Just (String t)
      | T.length t > 500 -> Left (key <> " must be at most 500 characters")
      | T.any (== '\0') t -> Left (key <> " must not contain NUL")
      | otherwise -> Right ()
    Just _ -> Left (key <> " must be a string")

authorizeSummarizeOutput :: Value -> Either Text ()
authorizeSummarizeOutput v = do
  authorizeOutputFile "summarize_output" v
  mapM_ (validateTextOpt v) ["find", "kind", "extract"]
  case fieldValue v "max_items" of
    Nothing -> Right ()
    Just _ -> case intField v "max_items" of
      Just n | n >= 1 && n <= 1000 -> Right ()
      _ -> Left "max_items must be an integer between 1 and 1000"

authorizeReadOutput :: Value -> Either Text ()
authorizeReadOutput = authorizeOutputFile "read_output"

-- | Authorize gate for SESSION_MANAGE — dispatches per-action validation.
authorizeManage :: Value -> Either Text ()
authorizeManage v =
  case parseSessionAction v of
    Left e -> Left e
    Right action -> case action of
      SessNew    -> Right ()
      SessList   -> Right ()
      SessSearch -> authorizeSearch v
      SessGet    -> authorizeGet v
      SessSummarizeOutput -> authorizeSummarizeOutput v
      SessReadOutput -> authorizeReadOutput v
      SessRetitle -> authorizeRetitle v

-- | Authorize gate for @retitle@. Pure, exported for its spec.
--
-- The key set is ALLOW-listed: every key of the input object must be in
-- @{action, title}@. A deny-list of targeting-looking names would leave a
-- hole (@sessionID@, @sessionId_@, a typo) through which a model believing it
-- is renaming another session gets a misleading \"title set\" confirmation.
authorizeRetitle :: Value -> Either Text ()
authorizeRetitle v = case v of
  Object o
    | any (\k -> Key.toText k `notElem` ["action", "title"]) (KeyMap.keys o) ->
        Left "retitle names only this session and takes no other field"
    | otherwise -> case KeyMap.lookup (fromText "title") o of
        Just (String t)
          | T.null (T.strip t) -> Left "retitle: the title must not be blank"
          | otherwise -> Right ()
        _ -> Left "retitle requires {title:string}"
  _ -> Left "retitle requires {title:string}"

-- | The longest title a @retitle@ reply quotes, ellipsis included. Keeps the
-- whole applied sentence within 90 characters for the transcript row.
retitleQuoteMaxChars :: Int
retitleQuoteMaxChars = 60

-- | Cut a stored title to 'retitleQuoteMaxChars' for the applied reply, with
-- an ellipsis when it was cut. Pure and exported for its spec.
retitleQuote :: Text -> Text
retitleQuote t
  | T.length t <= retitleQuoteMaxChars = t
  | otherwise = T.dropWhileEnd (== ' ') (T.take (retitleQuoteMaxChars - 1) t) <> "…"

-- | The result for a retitle with no session record to name (an empty lineage
-- or a missing @session.json@): a wiring fault, so 'orIsError' is 'True'.
noSessionRecordResult :: OpResult
noSessionRecordResult =
  OpResult [TrpText "retitle: this session has no session record to name"] True (object [])

-- | Handle @retitle@: name THIS session and only this session.
--
-- The target is the head of @lineage@ (self first, the 'handleGet'
-- convention) — the caller. It reads ONLY @title@; 'authorizeRetitle' has
-- already refused any targeting key. A person-named refusal is not an error
-- ('orIsError' is 'False') and quotes no title.
handleRetitle :: SealPaths -> [SessionId] -> Value -> App OpResult
handleRetitle paths lineage v = case lineage of
  [] -> pure noSessionRecordResult
  self : _ -> do
    let submitted = fromMaybe "" (textField v "title")
    outcome <- liftIO (setOwnTitle paths self submitted)
    pure $ case outcome of
      OwnTitleSet t ->
        OpResult
          [TrpText ("Session title set to \"" <> retitleQuote t <> "\".")]
          False
          (object [ "session_id" .= sessionIdText self
                  , "applied" .= True
                  , "title" .= t
                  ])
      OwnTitleRefused ->
        OpResult
          [TrpText "Title not changed: the person has named this session. Keep their title."]
          False
          (object [ "session_id" .= sessionIdText self
                  , "applied" .= False
                  , "reason" .= ("person-named" :: Text)
                  ])
      OwnTitleUnreadable ->
        OpResult
          [TrpText "retitle: the title had no readable characters."]
          False
          (object [ "session_id" .= sessionIdText self
                  , "applied" .= False
                  , "reason" .= ("unreadable" :: Text)
                  ])
      OwnTitleNoSession -> noSessionRecordResult

-- ---------------------------------------------------------------------------
-- Consolidated opcode: SESSION_MANAGE
-- ---------------------------------------------------------------------------

-- | SESSION_MANAGE: action-based entry point for all session operations.
-- The @lineage@ is the current session's chain, self first — the head is
-- the current session.
sessionManageOp :: SealPaths -> SessionSearchBackend -> [SessionId] -> Opcode
sessionManageOp paths searchBackend lineage = TrustedOpcode
  { toName = OpName "SESSION_MANAGE"
  , toTrust = Trusted
  , toDesc = manageDescription
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          ([ fromText "action" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["new", "list", "search", "get", "summarize_output", "read_output", "retitle"] :: [Text])
              , "description" .= ("Operation to perform." :: Text)
              ]
          , fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider label (new). Default: the configured default provider." :: Text)
              ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model id (new). Default: the chosen provider's default model." :: Text)
              ]
          , fromText "channel" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Channel label (new). Default: \"api\"." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The person's title for the new session (new) — a different field from title." :: Text)
              ]
          , fromText "title" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The session's own title (retitle). One line, at most 80 characters; refused if the person has named the session." :: Text)
              ]
          , fromText "machine" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Execution machine to run the new session on (new). Omit to follow machines.toml's default; a name here pins the session to that machine for its life." :: Text)
              ]
          , fromText "include_children" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Also enumerate child (sub-agent) transcripts nested under sessions/*/agents/ (list). Default: false." :: Text)
              ]
          , fromText "query" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Search query (search)." :: Text)
              ]
          , fromText "session_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Session id to read (get). Cannot be a session in this session's lineage (self or an ancestor)." :: Text)
              ]
          , fromText "file" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Log file name, e.g. 000008.log (summarize_output/read_output)." :: Text)
              ]
          , fromText "find" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Only items whose bytes match this pattern (summarize_output)." :: Text)
              ]
          , fromText "kind" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Only items of this kind (summarize_output)." :: Text)
              ]
          , fromText "extract" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Extract matching item bytes instead of a summary (summarize_output)." :: Text)
              ]
          , fromText "max_items" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Maximum number of items to return (summarize_output)." :: Text)
              ]
          , fromText "offset" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Message offset, 0-based (get). In front-to-back mode, counts from start; in back-to-front mode, counts from end. Default: 0. Literal absolute paging; around_index is the anchor form." :: Text)
              ]
          , fromText "around_index" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Center the read window on this global message index (0-based, the same #N the transcript renders). Overrides offset. Clamps to the transcript. Default limit 20 in this mode." :: Text)
              ]
          , fromText "limit" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Max messages to return (get). Default: 50, max: 200." :: Text)
              ]
          , fromText "order" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["front-to-back", "back-to-front"] :: [Text])
              , "description" .= ("Read direction (get). front-to-back: offset from start. back-to-front: offset from end. Default: back-to-front." :: Text)
              ]
          ] <> searchInputProperties)
      , "required" .= (["action"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeManage
  , toBlocking = False
  , toRun = \_ v ->
      case parseSessionAction v of
        Left e -> pure (OpResult [TrpText e] True (object []))
        Right action -> case action of
          SessNew    -> handleNew paths v
          SessList   -> handleList paths v
          SessSearch -> handleSearch searchBackend paths lineage v
          SessGet    -> handleGet paths lineage v
          SessSummarizeOutput -> handleSummarizeOutput paths lineage v
          SessReadOutput -> handleReadOutput paths lineage v
          SessRetitle -> handleRetitle paths lineage v
  }


-- | The consolidated opcode's model-facing description.
--
-- The literal from design §6.5, shipped verbatim and golden-tested. Four
-- clauses are load-bearing and must not be dropped in an edit: the
-- @#N@ to @get around_index@ round trip (which is the whole point of
-- carrying a hit index), the from-retry rule, the retained lineage clause,
-- and the query cap.
manageDescription :: Text
manageDescription = T.concat
  [ "Search sessions. Use action to select: new, list, search, get, summarize_output, read_output, retitle. For "
  , "search: from=user means text a HUMAN TYPED — it excludes assistant "
  , "prose, tool calls/results, thinking, and harness-injected notices. Use "
  , "from=user when the person asks what they said; use from=any (default) "
  , "to search everything. Each result row carries #N, a message index — "
  , "pass it as get around_index=N to read the surrounding context. Search "
  , "never returns this session's lineage (itself or ancestors). If "
  , "from=user returns nothing but the reply says other authors matched, "
  , "retry with from=any. limit defaults to 20 sessions (max 50); query is "
  , "capped at 500 characters. include_children defaults false." ] <> retitleClause

-- | The @retitle@ clause of 'manageDescription'. A separate binding so the
-- child registry can drop it in one place ('childManageDescription').
retitleClause :: Text
retitleClause = T.concat
  [ " retitle sets this session's own short name, shown in the session "
  , "rail; it is refused if the person has already named the session (the "
  , "person's title always wins). One line, at most 80 characters, and it is "
  , "shown to people — never put a secret, token or key in it." ]

-- | 'manageDescription' narrowed for a SUB-AGENT: the action list drops
-- @new@ and @retitle@, and the @retitle@ clause goes with them. The literal
-- replaced here must track 'manageDescription' — a drift makes 'T.replace' a
-- silent no-op that would re-advertise the dropped actions.
childManageDescription :: Text
childManageDescription =
  T.replace
    "action to select: new, list, search, get, summarize_output, read_output, retitle"
    "action to select: list, search, get, summarize_output, read_output"
    (T.replace retitleClause "" manageDescription)

-- | The @search@-only opcode a SUB-AGENT may call.
--
-- §4 wanted @sessionManageOp@ added to the child registry so the two
-- registries cannot drift. Registering the consolidated opcode would also
-- hand a sub-agent @action=new@, because 'authorizeManage' returns
-- @Right ()@ for @SessNew@ — a capability nobody asked for. This opcode is
-- the same search implementation with the action enum narrowed, so the
-- de-drift goal is met and the widening is not.
sessionSearchOnlyOp
  :: SealPaths -> SessionSearchBackend -> [SessionId] -> Opcode
sessionSearchOnlyOp paths searchBackend lineage = TrustedOpcode
  { toName = OpName "SESSION_MANAGE"
  , toTrust = Trusted
  , toDesc = childManageDescription
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          ( [ fromText "action" .= object
                [ "type" .= ("string" :: Text)
                , "enum" .= (["list", "search", "get", "summarize_output", "read_output"] :: [Text])
                , "description" .= ("Operation to perform." :: Text)
                ]
            , fromText "query" .= object
                [ "type" .= ("string" :: Text)
                , "description" .= ("Search query (search)." :: Text)
                ]
            , fromText "session_id" .= object
                [ "type" .= ("string" :: Text)
                , "description" .= ("Session id to read (get)." :: Text)
                ]
            , fromText "file" .= object
                [ "type" .= ("string" :: Text)
                , "description" .= ("Log file name, e.g. 000008.log (summarize_output/read_output)." :: Text)
                ]
            , fromText "find" .= object
                [ "type" .= ("string" :: Text)
                , "description" .= ("Only items whose bytes match this pattern (summarize_output)." :: Text)
                ]
            , fromText "kind" .= object
                [ "type" .= ("string" :: Text)
                , "description" .= ("Only items of this kind (summarize_output)." :: Text)
                ]
            , fromText "extract" .= object
                [ "type" .= ("string" :: Text)
                , "description" .= ("Extract matching item bytes instead of a summary (summarize_output)." :: Text)
                ]
            , fromText "max_items" .= object
                [ "type" .= ("integer" :: Text)
                , "description" .= ("Maximum number of items to return (summarize_output)." :: Text)
                ]
            , fromText "offset" .= object
                [ "type" .= ("integer" :: Text)
                , "description" .= ("Message offset, 0-based (get). Default: 0." :: Text)
                ]
            , fromText "around_index" .= object
                [ "type" .= ("integer" :: Text)
                , "description" .= ("Center the read window on this global message index (get)." :: Text)
                ]
            , fromText "order" .= object
                [ "type" .= ("string" :: Text)
                , "enum" .= (["front-to-back", "back-to-front"] :: [Text])
                , "description" .= ("Read direction (get). Default: back-to-front." :: Text)
                ]
            ] <> searchInputProperties )
      , "required" .= (["action"] :: [Text])
      ]
  , toOutSchema = object []
  -- The authorizer is the CONSOLIDATED one, which is what refuses `new`:
  -- its action enum is validated before the handler runs, and the handler's
  -- own dispatch only knows list/search/get anyway.
  , toAuthorize = authorizeSearchOnly
  , toBlocking = False
  , toRun = \_ v ->
      case parseSessionAction v of
        Left e -> pure (OpResult [TrpText e] True (object []))
        Right SessList   -> handleList paths v
        Right SessSearch -> handleSearch searchBackend paths lineage v
        Right SessGet    -> handleGet paths lineage v
        Right SessSummarizeOutput -> handleSummarizeOutput paths lineage v
        Right SessReadOutput -> handleReadOutput paths lineage v
        Right SessNew    ->
          pure (OpResult
            [TrpText "SESSION_MANAGE action=new is not available to a sub-agent; \
                     \ask the parent session to create it"]
            True (object []))
        Right SessRetitle ->
          pure (OpResult
            [TrpText "SESSION_MANAGE action=retitle is not available to a sub-agent"]
            True (object []))
  }

-- | Gate for the narrowed opcode: no @new@, and the search checks still
-- apply.
authorizeSearchOnly :: Value -> Either Text ()
authorizeSearchOnly v =
  case parseSessionAction v of
    Left e -> Left e
    Right SessNew -> Left "SESSION_MANAGE action=new is not available to a sub-agent"
    Right SessList -> Right ()
    Right SessSearch -> authorizeSearchInput v
    Right SessGet -> authorizeGet v
    Right SessSummarizeOutput -> authorizeSummarizeOutput v
    Right SessReadOutput -> authorizeReadOutput v
    Right SessRetitle ->
      Left "SESSION_MANAGE action=retitle is not available to a sub-agent"

-- ---------------------------------------------------------------------------
-- Legacy shims (backward compatibility)
-- ---------------------------------------------------------------------------

-- | SESSION_NEW (legacy shim): delegates to the new handler.
sessionNewOp :: SealPaths -> Opcode
sessionNewOp paths = TrustedOpcode
  { toName = OpName "SESSION_NEW"
  , toTrust = Trusted
  , toDesc = "Create a new session with its own transcript and working directory. Returns the session id and metadata. (Legacy — prefer SESSION_MANAGE with action=\"new\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider label (e.g. \"anthropic\", \"ollama\"). Defaults to the configured default provider." :: Text)
              ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model id. Defaults to the chosen provider's default model." :: Text)
              ]
          , fromText "channel" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Channel label for the session (e.g. \"cli\", \"web\"). Defaults to \"api\"." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional human-readable description / title for the session." :: Text)
              ]
          , fromText "machine" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Execution machine to run the new session on. Omit to follow machines.toml's default; a name here pins the session to that machine for its life." :: Text)
              ]
          ]
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ v -> handleNew paths v
  }

-- | SESSION_LIST (legacy shim): delegates to the list handler.
sessionListOp :: SealPaths -> Opcode
sessionListOp paths = TrustedOpcode
  { toName = OpName "SESSION_LIST"
  , toTrust = Trusted
  , toDesc = "List all sessions (newest first). (Legacy — prefer SESSION_MANAGE with action=\"list\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "include_children" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Also enumerate child (sub-agent) transcripts nested under sessions/*/agents/. Default: false." :: Text)
              ]
          ]
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ v -> handleList paths v
  }

-- | SESSION_SEARCH (legacy shim): delegates to the search handler. The
-- @lineage@ is the current session's chain, self first.
sessionSearchOp :: SealPaths -> SessionSearchBackend -> [SessionId] -> Opcode
sessionSearchOp paths searchBackend lineage = TrustedOpcode
  { toName = OpName "SESSION_SEARCH"
  , toTrust = Trusted
  , toDesc = "Search sessions by text query. Full-transcript search across all messages (user, assistant, tool calls, tool results) and session descriptions. Case-insensitive. Uses engram semantic search when available, falls back to ripgrep literal search, then in-memory scan. Never includes this session's lineage (self or ancestors) in its results. Renders at most 20 result rows with a footer when more matched. (Legacy — prefer SESSION_MANAGE with action=\"search\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "query" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The search query (case-insensitive substring match)." :: Text)
              ]
          ]
      , "required" .= (["query"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeSearch
  , toBlocking = False
  , toRun = \_ v -> handleSearch searchBackend paths lineage v
  }

-- | SESSION_GET (legacy shim): delegates to the get handler. The @lineage@
-- is the current session's chain, self first.
sessionGetOp :: SealPaths -> [SessionId] -> Opcode
sessionGetOp paths lineage = TrustedOpcode
  { toName = OpName "SESSION_GET"
  , toTrust = Trusted
  , toDesc = "Read a session's transcript (conversation messages) with pagination. Returns a metadata header followed by rendered messages. Reads are anchor-based: pass around_index to center the window on a global message index (the #N the transcript renders); the default back-to-front read (order=back-to-front, offset=0) is the tail anchor — the window ending at the newest message — and offset remains for literal absolute paging. A session cannot read its own transcript or any ancestor's. (Legacy — prefer SESSION_MANAGE with action=\"get\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "session_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The session id to read." :: Text)
              ]
          , fromText "offset" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("0-based message offset. In front-to-back mode, counts from start; in back-to-front mode, counts from end. Default: 0. Literal absolute paging; around_index is the anchor form." :: Text)
              ]
          , fromText "around_index" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Center the read window on this global message index (0-based, the same #N the transcript renders). Overrides offset. Clamps to the transcript. Default limit 20 in this mode." :: Text)
              ]
          , fromText "limit" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Maximum number of messages to return. Default: 50, max: 200." :: Text)
              ]
          , fromText "order" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["front-to-back", "back-to-front"] :: [Text])
              , "description" .= ("Read direction. front-to-back: offset from start. back-to-front: offset from end. Default: back-to-front." :: Text)
              ]
          ]
      , "required" .= (["session_id"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeGet
  , toBlocking = False
  , toRun = \_ v -> handleGet paths lineage v
  }

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

fieldValue :: Value -> Text -> Maybe Value
fieldValue v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Extract a string field from a JSON object. Returns 'Nothing' when the
-- field is absent or the value is not a string.
textField :: Value -> Text -> Maybe Text
textField v key = case fieldValue v key of
  Just (String t) -> Just t
  _ -> Nothing

-- | Extract a boolean field from a JSON object.
boolField :: Value -> Text -> Maybe Bool
boolField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Extract an integer field from a JSON object.
intField :: Value -> Text -> Maybe Int
intField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Render a SessionMeta as a compact one-line summary.
renderSessionMeta :: SessionMeta -> Text
renderSessionMeta m =
  let sid = sessionIdText (smId m)
      desc = fromMaybe "(no description)" (smDescription m)
      created = T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:%M" (smCreatedAt m))
      active = T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:%M" (smLastActive m))
  in sid <> " | " <> smProvider m <> "/" <> smModel m
       <> " | " <> desc
       <> " | created: " <> created <> " | last active: " <> active

-- | Render a one-line summary for a child (sub-agent) session, attributing it
-- to its parent. The marker @[child of \<parent\>]@ distinguishes child
-- sessions from top-level ones in SESSION_LIST output.
renderChildSummary :: SessionId -> SessionId -> Text
renderChildSummary parentSid childSid =
  "[child of " <> sessionIdText parentSid <> "] " <> sessionIdText childSid

-- | The outcome of rendering a message window under the byte budget.
data BudgetedRender = BudgetedRender
  { brParts :: [Text]        -- ^ rendered messages, in window order
  , brAnyTruncated :: !Bool  -- ^ any content was cut (per message or budget)
  , brBudgetHit :: !Bool     -- ^ the budget stopped further messages
  , brRenderedBytes :: !Int  -- ^ UTF-8 bytes of the rendered body
  }

-- | Render window messages in order under the byte budget: each message
-- is capped at @perMsgCap@ bytes (marked 'contentTruncatedMarker' when
-- cut), and rendering stops before the first message that would push the
-- accumulated body past @bodyBudget@. Callers floor the budget so at
-- least one (capped) message always renders.
renderBudgetedWindow :: Int -> Int -> Int -> [Message] -> BudgetedRender
renderBudgetedWindow bodyBudget perMsgCap displayOffset = go 0 0 False []
  where
    go _ acc anyTrunc out [] =
      BudgetedRender (reverse out) anyTrunc False acc
    go relIdx acc anyTrunc out (m : rest) =
      let rendered = renderMessage displayOffset relIdx m
          (capped, msgTrunc) = capMessage perMsgCap rendered
          separator = if null out then 0 else 2
          acc' = acc + separator + utf8Bytes capped
      in if acc' > bodyBudget
           then BudgetedRender (reverse out) anyTrunc True acc
           else go (relIdx + 1) acc' (anyTrunc || msgTrunc) (capped : out) rest

-- | Cap a single rendered message at @perMsgCap@ UTF-8 bytes, appending
-- the truncation marker when the text was cut.
capMessage :: Int -> Text -> (Text, Bool)
capMessage perMsgCap rendered
  | utf8Bytes rendered > perMsgCap =
      (truncateToBytes perMsgCap rendered <> contentTruncatedMarker, True)
  | otherwise = (rendered, False)

-- | Cap the rendered header at @cap@ UTF-8 bytes, marker included: an
-- oversized header is cut to @cap@ minus the marker's bytes and
-- 'contentTruncatedMarker' is appended, so the capped header never
-- exceeds @cap@ even with the marker (same technique as 'capMessage').
capHeader :: Int -> Text -> (Text, Bool)
capHeader cap raw
  | utf8Bytes raw > cap =
      ( truncateToBytes (cap - utf8Bytes contentTruncatedMarker) raw
          <> contentTruncatedMarker
      , True )
  | otherwise = (raw, False)

-- | Truncate text to at most @cap@ UTF-8 bytes without splitting a code
-- point (the cut walks back over continuation bytes).
truncateToBytes :: Int -> Text -> Text
truncateToBytes cap t =
  let bs = TE.encodeUtf8 t
  in if BS.length bs <= cap
       then t
       else TE.decodeUtf8With lenientDecode (BS.take (cutBoundary cap bs) bs)

-- | The largest cut point @<= cap@ that does not split a UTF-8 code
-- point: walks back from @cap@ while the byte at the cut is a
-- continuation byte (@0b10xxxxxx@).
cutBoundary :: Int -> BS.ByteString -> Int
cutBoundary cap bs = go (min cap (BS.length bs))
  where
    go p
      | p <= 0 = 0
      | p >= BS.length bs = p
      | isContinuation (BS.index bs p) = go (p - 1)
      | otherwise = p
    isContinuation w = w >= 0x80 && w <= 0xBF

-- | UTF-8 encoded byte length of a text.
utf8Bytes :: Text -> Int
utf8Bytes = BS.length . TE.encodeUtf8

-- | Read all messages from a @conversation.jsonl@ in the given directory.
-- Returns @[]@ when the file is absent.
readMessagesFromDir :: FilePath -> IO [Message]
readMessagesFromDir dir = do
  let convPath = dir </> "conversation.jsonl"
  exists <- doesFileExist convPath
  if not exists
    then pure []
    else do
      raw <- readFileTextStrict convPath
      pure (mapMaybe decodeMsg (T.lines raw))

-- | Decode a JSON line into a Message.
decodeMsg :: Text -> Maybe Message
decodeMsg line = A.decode (BL.fromStrict (TE.encodeUtf8 line))

-- | Render a single message as readable text. The index is the 0-based
-- position within the full transcript (offset + relative index), shown
-- so the model can reference specific messages.
renderMessage :: Int -> Int -> Message -> Text
renderMessage offset relIdx msg =
  let globalIdx = offset + relIdx
      roleStr = case msgRole msg of
        User      -> "User"
        Assistant -> "Assistant"
      contentText = T.intercalate "\n" (map renderBlock (msgContent msg))
  in "## [" <> roleStr <> "] (#" <> T.pack (show globalIdx) <> ")\n" <> contentText

-- | Render a content block as readable text.
--
-- A one-line alias, not a second implementation: 'snippetText' lives in
-- 'Seal.Session.Search' because search matches exactly the text @get@
-- renders, and this module already imports that one. Defining the rule
-- twice would let a snippet and the message it points at disagree.
renderBlock :: ContentBlock -> Text
renderBlock = snippetText

-- | Render the pagination footer, telling the model how to page further.
-- The @displayOffset@ is the 0-based index in the transcript where the
-- window starts (used for "messages X-Y"). The @userOffset@ is the offset
-- value the caller passed (used for "read with offset=Z" guidance) — in
-- front-to-back mode these are the same; in back-to-front mode they differ.
renderPageFooter :: ReadOrder -> Int -> Int -> Int -> Int -> Bool -> Text
renderPageFooter order displayOffset userOffset count total hasMore
  | total == 0 = "(0 messages in transcript)"
  | count == 0 = pastEndMsg
  | hasMore    = moreMsg
  | otherwise  = endMsg
  where
    nextOffset = userOffset + count
    rangeText  = T.pack (show (displayOffset + 1)) <> "-"
                   <> T.pack (show (displayOffset + count))
    totalText  = T.pack (show total)
    pastEndMsg = case order of
      OrderAsc ->
        "[offset " <> T.pack (show userOffset) <> " is past end of transcript ("
          <> totalText <> " messages); read with offset=0 to start over]"
      OrderDesc ->
        "[offset " <> T.pack (show userOffset) <> " is past the beginning of transcript ("
          <> totalText <> " messages); read with offset=0 to start from the end]"
    moreMsg = case order of
      OrderAsc ->
        "[messages " <> rangeText <> " of " <> totalText <> "; "
          <> T.pack (show (total - displayOffset - count))
          <> " more - read with offset=" <> T.pack (show nextOffset)
          <> " for the next window]"
      OrderDesc ->
        "[messages " <> rangeText <> " of " <> totalText <> "; "
          <> T.pack (show displayOffset)
          <> " earlier - read with offset=" <> T.pack (show nextOffset)
          <> " for the next page back]"
    endMsg = case order of
      OrderAsc ->
        "[messages " <> rangeText <> " of " <> totalText <> " (end of transcript)]"
      OrderDesc ->
        "[messages " <> rangeText <> " of " <> totalText <> " (beginning of transcript)]"

-- | Render the around-mode page footer: the count-based global range
-- (the same @messages X-Y of Z@ the offset footer reports) plus guidance
-- pointing at @around_index@ anchors for the adjacent windows. The
-- anchors are the message indices just outside each window edge; an
-- anchored window always contains its anchor message, so stepping to
-- the edge anchors never skips messages.
renderAroundPageFooter :: Int -> Int -> Int -> Text
renderAroundPageFooter displayOffset count total
  | total == 0 = "(0 messages in transcript)"
  | before == 0 && after == 0 =
      "[messages " <> rangeText <> " of " <> totalText <> " (whole transcript)]"
  | otherwise =
      "[messages " <> rangeText <> " of " <> totalText <> "; " <> partText
        <> " - read with " <> T.intercalate " or " anchorTexts <> "]"
  where
    before = displayOffset
    windowEnd = displayOffset + count
    after = total - windowEnd
    rangeText = T.pack (show (displayOffset + 1)) <> "-" <> T.pack (show windowEnd)
    totalText = T.pack (show total)
    partText = case (before, after) of
      (0, a) -> T.pack (show a) <> " after"
      (b, 0) -> T.pack (show b) <> " before"
      (b, a) -> T.pack (show b) <> " before, " <> T.pack (show a) <> " after"
    anchorTexts =
      [ "around_index=" <> T.pack (show (displayOffset - 1))
          <> " for an earlier window" | before > 0 ]
        <> [ "around_index=" <> T.pack (show windowEnd)
               <> " for a later window" | after > 0 ]

-- ---------------------------------------------------------------------------
-- SESSION_SEND
-- ---------------------------------------------------------------------------

-- | Dependencies for @SESSION_SEND@. The callback writes a user message
-- to the target session, starts (or queues) a turn, ensures a tab, and
-- returns the outcome. 'Nothing' in test wirings without send plumbing.
newtype SessionSendDeps = SessionSendDeps
  { ssdSend :: Maybe (PlainSendRequest -> IO SendPlainOutcome)
  }

-- | Refusal message for a session attempting to send to itself. Sending to
-- yourself creates a re-entrancy hazard — the message would be processed
-- while the send is still in flight.
selfSendRefusal :: Text
selfSendRefusal =
  T.concat
    [ "cannot send a message to the current session: a session sending to "
    , "itself creates a re-entrancy hazard. Use SESSION_MANAGE action=list "
    , "or search to find other sessions."
    ]

-- | Refusal message for a session attempting to send to an ancestor.
-- Sending to an ancestor can create a feedback loop.
ancestorSendRefusal :: SessionId -> Text
ancestorSendRefusal sid =
  T.concat
    [ "cannot send a message to an ancestor session ("
    , sessionIdText sid
    , " is in this session's lineage): sending to an ancestor can create a "
    , "feedback loop. Use SESSION_MANAGE action=list or search for unrelated "
    , "sessions."
    ]

-- | Refusal message for a wiring that gives @SESSION_SEND@ no lineage. The
-- lineage head is the sender, so without it the message could only be
-- delivered unattributed — and for a message no person wrote, unattributed
-- means the receiving transcript presents it as the operator's own. Refusing
-- is the honest answer; every production wiring supplies a lineage.
noSenderRefusal :: Text
noSenderRefusal =
  T.concat
    [ "cannot send a message: this wiring gives SESSION_SEND no session "
    , "lineage, so the message could not be attributed to a sending session."
    ]

-- | The maximum message size accepted by @SESSION_SEND@, in UTF-8 bytes.
-- Prevents an agent from sending arbitrarily large messages that could
-- exhaust the target session's context window.
sendMessageByteLimit :: Int
sendMessageByteLimit = 102400  -- 100 KiB

-- | Parse and validate the @mode@ field. @\"answer\"@ maps to
-- 'SendAnswersQuestion'; anything else (i.e. @\"queue\"@, already
-- validated by authorization) maps to 'SendQueued'.
parseSendModeField :: Value -> SendMode
parseSendModeField v =
  case textField v "mode" of
    Just "answer" -> SendAnswersQuestion
    _              -> SendQueued

-- | Authorize @SESSION_SEND@: validate @session_id@, @message@, and @mode@.
-- Pure — no side effects, no callback invocation.
authorizeSend :: Value -> Either Text ()
authorizeSend v = do
  -- session_id must be present and parseable
  sidText <- maybe (Left "SESSION_SEND requires {session_id:string}") Right
               (textField v "session_id")
  case mkSessionId (T.strip sidText) of
    Left e  -> Left ("SESSION_SEND: invalid session_id: " <> e)
    Right _ -> Right ()
  -- message must be present and non-empty after trim
  msg <- maybe (Left "SESSION_SEND requires {message:string}") Right
          (textField v "message")
  when (T.null (T.strip msg)) $
    Left "SESSION_SEND: message must be non-empty."
  -- message must not exceed the byte limit
  let msgBytes = BS.length (TE.encodeUtf8 msg)
  when (msgBytes > sendMessageByteLimit) $
    Left "SESSION_SEND: message exceeds the 100 KiB limit."
  -- mode must be valid if present
  case textField v "mode" of
    Nothing -> Right ()
    Just m | m `elem` ["queue", "answer"] -> Right ()
           | otherwise -> Left "SESSION_SEND: mode must be \"queue\" or \"answer\"."

-- | SESSION_SEND: send a plain text message to an existing session by id.
-- The target session's harness loop wakes (if stopped) or queues the
-- message (if running). A frontend tab is created unless the session is
-- filed (marked on_hold/done/abandoned). Returns immediately — does not
-- block on turn completion.
sessionSendOp :: [SessionId] -> SessionSendDeps -> Opcode
sessionSendOp lineage sendDeps = TrustedOpcode
  { toName = OpName "SESSION_SEND"
  , toTrust = Trusted
  , toDesc = T.unlines
      [ "Send a plain text message to an existing session by id. The target session's"
      , "harness loop wakes (if stopped) or queues the message (if running), exactly as"
      , "if the operator typed it in the web UI. A frontend tab is created for the"
      , "target session unless it is filed (marked on_hold, done or abandoned)."
      , "Returns immediately — does not block on"
      , "turn completion. Cannot send to the current session or any ancestor (lineage"
      , "guard). No slash commands — the message is always treated as plain text."
      ]
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "session_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The session to send to. Cannot be the current session or an ancestor." :: Text)
              ]
          , fromText "message" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The plain text message to send. Must be non-empty, max 100 KiB (UTF-8 bytes)." :: Text)
              ]
          , fromText "mode" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["queue", "answer"] :: [Text])
              , "description" .= ("How to deliver the message. \"queue\" (default) starts a turn (or queues behind a running one); \"answer\" first offers the text as the answer to a pending ASK_HUMAN question, starting a turn only if there is none." :: Text)
              ]
          ]
      , "required" .= (["session_id", "message"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeSend
  , toBlocking = False
  , toRun = \_ v -> do
      let mSidText = textField v "session_id"
          msg = fromMaybe "" (textField v "message")
          mode = parseSendModeField v
      if T.null (T.strip msg)
        then pure (OpResult [TrpText "SESSION_SEND: message must be non-empty."] True (object []))
        else if BS.length (TE.encodeUtf8 msg) > sendMessageByteLimit
               then pure (OpResult [TrpText "SESSION_SEND: message exceeds the 100 KiB limit."] True (object []))
               else do
                 case mSidText >>= either (const Nothing) Just . mkSessionId . T.strip of
                   Nothing -> pure (OpResult [TrpText "invalid session id"] True (object []))
                   Just sid
                     | case lineage of self : _ -> sid == self; _ -> False -> pure (OpResult
                         [TrpText selfSendRefusal] True
                         (object ["session_id" .= sessionIdText sid, "self_send" .= True, "outcome" .= ("refused" :: Text)]))
                     | sid `elem` lineage -> pure (OpResult
                         [TrpText (ancestorSendRefusal sid)] True
                         (object ["session_id" .= sessionIdText sid, "ancestor_send" .= True, "outcome" .= ("refused" :: Text)]))
                     | otherwise -> case ssdSend sendDeps of
                         Nothing -> pure (OpResult
                           [TrpText "SESSION_SEND is not available in this wiring."] True
                           (object ["session_id" .= sessionIdText sid, "outcome" .= ("error" :: Text)]))
                         Just sendFn -> case lineage of
                           -- The session this opcode runs in is the sender:
                           -- the lineage head is always the current session
                           -- (the guards above already use it as @self@), and
                           -- it rides to the gateway so the receiving turn can
                           -- record who wrote the message. A wiring with an
                           -- empty lineage knows of no sender, and refuses
                           -- rather than delivering a message it cannot
                           -- attribute.
                           [] -> pure (OpResult
                             [TrpText noSenderRefusal] True
                             (object ["session_id" .= sessionIdText sid, "outcome" .= ("error" :: Text)]))
                           from : _ -> do
                             result <- liftIO (sendFn PlainSendRequest
                               { psrFrom = from, psrTo = sid
                               , psrMessage = msg, psrMode = mode })
                             let (errFlag, bodyText, outcomeTag :: Text) = case result of
                                   SPOStarted    -> (False, "Message sent to session " <> sessionIdText sid <> ". Turn started.", "started")
                                   SPOQueued     -> (False, "Message sent to session " <> sessionIdText sid <> ". Queued behind a running turn.", "queued")
                                   SPOAnswered ans -> (False, "Message sent to session " <> sessionIdText sid <> ". Consumed as answer to a pending question. Answer: " <> ans, "answered")
                                   SPOError e    -> (True, e, "error")
                             pure (OpResult
                               [TrpText bodyText]
                               errFlag
                               (object ["session_id" .= sessionIdText sid, "mode" .= sendModeText mode, "outcome" .= outcomeTag]))
  }
  where
    sendModeText :: SendMode -> Text
    sendModeText SendAnswersQuestion = "answer"
    sendModeText SendQueued          = "queue"
