{-# LANGUAGE OverloadedStrings #-}
-- | Session search — the single owner of /match semantics/.
--
-- What this module decides, and what it refuses to decide:
--
-- * It decides __what matches__: the match unit is exactly the text
--   @get@ renders ('snippetText', aliased as @renderBlock@ in
--   'Seal.ISA.Ops.Session'), matched case-insensitively as a substring.
--   No other surface is consulted — in particular a 'CbToolUse''s
--   @cbInput@ is never matched, because arguments are not redacted and
--   matching them would turn search into a membership oracle over a
--   secret a model persisted as an argument.
-- * It decides __who authored a hit__: classification lives in
--   'Seal.Agent.Injection', so @from: user@ excludes harness-injected
--   notices, tool output, thinking, and model-authored delegation
--   prompts by one rule.
-- * It decides __what comes back__: at most 'sqMaxSnippets' hits carrying
--   their true @conversation.jsonl@ line index (the coordinate
--   @get around_index@ accepts), plus the /true/ total, so a caller can
--   say "you asked this three times" without paging.
-- * It decides __secrecy__: a secret-bearing tool result is redacted
--   /before/ matching, so it contributes zero hits rather than a
--   redacted one. Redacting on emit alone would leave @hits: 1@ vs
--   @hits: 0@ answering "does this secret contain AKIA…?" one bit per
--   query.
--
-- It refuses to decide __which sessions to look at__. That is candidate
-- generation, owned by the three tiers ('engram', 'ripgrep', 'in-memory').
-- A tier may only OVER-collect: the engine re-derives every count from the
-- transcript, so a tier can never change what is reported.
--
-- 'snippetText' lives here rather than in 'Seal.ISA.Ops.Session' because
-- that module already imports this one. Inverting the ownership is what
-- makes @get@ and search byte-identical without an import cycle.
module Seal.Session.Search
  ( -- * Types
    SearchQuery (..)
  , AuthorFilter (..)
  , Author (..)
  , Hit (..)
  , SessionHits (..)
  , defaultSearchQuery
    -- * The rendering that is also the match unit
  , snippetText
    -- * The engine
  , searchTranscriptDir
  , searchBatchSize
  , keeps
    -- * The capability handle (candidate generation)
  , SessionSearchBackend (..)
  , inMemorySessionSearchBackend
  , ripgrepSessionSearchBackend
  , engramSessionSearchBackend
  , resolveSessionSearchBackend
  ) where

import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.Foldable (for_)
import Data.Maybe (isNothing, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (OnDecodeError)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, takeDirectory, (</>))
import System.IO (hClose)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  , withCreateProcess )

import Seal.Agent.Injection
  ( Author (..), MessageContext (..), classifyMessage )
import Seal.Config.Paths
  ( SealPaths, resolveChildSessionPath, sessionDir, sessionsRoot )
import Seal.Core.Types (OpName (..), SessionId, ToolCallId, mkSessionId)
import Seal.ISA.Registry (secretOpcodes)
import Seal.Memory.Embedding (EmbeddingBackend (..))
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..) )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Transcript.ConvIndex (convLineCount, ensureIndex, readConvIndexed)

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------

-- | Which authors a caller wants to see.
--
-- 'FilterUser' admits only 'AuthorUser'; 'FilterAssistant' only
-- 'AuthorAssistant'; 'FilterAny' admits all five. 'AuthorTool' and
-- 'AuthorThinking' are therefore unreachable by any filter /by name/ — they
-- appear only under 'FilterAny', which is what lets a hit be rendered
-- truthfully instead of being mislabelled @[user]@.
data AuthorFilter = FilterUser | FilterAssistant | FilterAny
  deriving stock (Eq, Show)

-- | One search request.
data SearchQuery = SearchQuery
  { sqText :: !Text
    -- ^ Stripped, non-empty, at most 500 characters. The opcode enforces
    -- the length cap at authorize time; the engine trims and ignores an
    -- empty query.
  , sqAuthor :: !AuthorFilter
  , sqMaxSnippets :: !Int
    -- ^ How many 'Hit's to return. The TOTAL is always reported in full.
  , sqSnippetWidth :: !Int
    -- ^ Character bound on 'hitSnippet'.
  , sqDescription :: !(Maybe Text)
    -- ^ The session description. The ENGINE decides whether it matches
    -- (under 'FilterAny' only) and reports it as 'shDescOnly' — the opcode
    -- only passes it through, so the comparison rule has one home.
  , sqFirstMessageHarness :: !Bool
    -- ^ This transcript's first user-role message was authored by a
    -- /model/, not a person. True for a child (delegated) transcript and
    -- for sessions whose creating channel supplied the prompt itself:
    -- @AGENT_START action=handoff@ (@smChannel = "agent"@, top-level) and
    -- @CRON_MANAGE@ (@smChannel = "cron"@). Directory nesting cannot
    -- identify those two, which is why the flag is per-transcript rather
    -- than per-tree.
  } deriving stock (Eq, Show)

-- | The documented defaults: 'FilterAny', 3 snippets, 120 characters, no
-- description, human first message.
defaultSearchQuery :: Text -> SearchQuery
defaultSearchQuery t = SearchQuery
  { sqText = T.strip t
  , sqAuthor = FilterAny
  , sqMaxSnippets = 3
  , sqSnippetWidth = 120
  , sqDescription = Nothing
  , sqFirstMessageHarness = False
  }

-- | One locatable match.
data Hit = Hit
  { hitIndex :: !Int
    -- ^ The match's TRUE @conversation.jsonl@ line index — the same
    -- coordinate @SESSION_MANAGE action=get around_index@ accepts.
  , hitAuthor :: !Author
  , hitSnippet :: !Text
    -- ^ 'snippetText' of the matching block, redacted and width-bounded.
  } deriving stock (Eq, Show)

-- | Everything one session contributes.
data SessionHits = SessionHits
  { shHits :: ![Hit]
    -- ^ At most 'sqMaxSnippets', in transcript order.
  , shTotal :: !Int
    -- ^ The TRUE count of admitted hits — one per matching message index,
    -- including those beyond 'sqMaxSnippets' and excluding those the
    -- author filter rejected.
  , shDescOnly :: !Bool
    -- ^ The description matched under 'FilterAny' and no message did. A
    -- description has no message position, so it can never be a 'Hit'.
  , shUnreadable :: !Bool
    -- ^ The transcript could not be read, so the caller must not report
    -- "no match" as fact.
  , shOtherAuthor :: !Int
    -- ^ HITS that matched the query but whose author the filter rejected.
    -- The opcode aggregates these into a /session/ count for its
    -- cross-filter hint, which is why this counts hits while that string
    -- says "session(s)".
  } deriving stock (Eq, Show)

emptyHits :: SessionHits
emptyHits = SessionHits
  { shHits = [], shTotal = 0, shDescOnly = False, shUnreadable = False
  , shOtherAuthor = 0 }

-- ---------------------------------------------------------------------------
-- The match unit == the render unit
-- ---------------------------------------------------------------------------

-- | Render a content block as readable text. This is BOTH what @get@ shows
-- and what search matches, so the two can never disagree about what a hit
-- looks like.
--
-- @CbToolUse@ renders the opcode name only: @cbInput@ is structurally
-- unreachable here, which is what keeps tool-call arguments out of both
-- the match surface and every snippet.
snippetText :: ContentBlock -> Text
snippetText (CbText t) = t
snippetText (CbThinking t) = "[thinking] " <> t
snippetText (CbToolUse { cbName = OpName n }) = "[tool call: " <> n <> "]"
snippetText (CbToolResult { cbParts = parts, cbIsError = isErr }) =
  let label = if isErr then "[tool error]" else "[tool result]"
      content = T.intercalate "\n" [t | TrpText t <- parts]
  in if T.null content then label else label <> " " <> content

-- ---------------------------------------------------------------------------
-- The engine
-- ---------------------------------------------------------------------------

-- | Lines per batched read. Matches the existing convention in this
-- repository so a large store is never fully resident.
searchBatchSize :: Int
searchBatchSize = 500

-- | Search one transcript directory.
--
-- Returns 'Left' only when the transcript itself cannot be read (a missing
-- or corrupt index); an empty transcript is @Right@ with zero hits. The
-- caller distinguishes "unreadable" from "nothing matched" through
-- 'shUnreadable', so it never reports a failure as a negative result.
searchTranscriptDir :: SearchQuery -> FilePath -> IO (Either Text SessionHits)
searchTranscriptDir sq dir
  | T.null (sqText sq) = pure (Right emptyHits)
  | otherwise = do
      let convPath = dir </> "conversation.jsonl"
          idxPath = dir </> "conversation.idx"
      exists <- doesFileExist convPath
      if not exists
        -- A session created but never used has no transcript at all. That
        -- is an empty transcript, not a corrupt one: the caller reports
        -- "unreadable" in its footer, so claiming it here would be a
        -- falsehood about a perfectly healthy session.
        then pure (Right (describeOnly sq emptyHits))
        else do
          eIdx <- ensureIndex convPath idxPath
          case eIdx of
            Left _ -> pure (Right (describeOnly sq emptyHits { shUnreadable = True }))
            Right () -> do
              total <- convLineCount idxPath
              acc <- go sq convPath idxPath 0 total emptyAcc
              pure (Right (finish sq acc))

-- | Fold over the transcript in windows. The secret-id accumulator crosses
-- window boundaries, so a tool use in one batch redacts its result in the
-- next.
go :: SearchQuery -> FilePath -> FilePath -> Int -> Int -> Acc -> IO Acc
go sq convPath idxPath start total acc
  | start >= total = pure acc
  | otherwise = do
      let end = min (start + searchBatchSize) total
      eLines <- readConvIndexed convPath idxPath start end
      case eLines of
        Left _ -> pure acc { accUnreadable = True }
        Right pairs -> do
          let decoded = [ (i, m) | (i, v) <- pairs
                                 , A.Success m <- [A.fromJSON v] ]
              acc' = foldl (stepMessage sq) acc decoded
          go sq convPath idxPath end total acc'

-- | The engine's fold state. The secret-id accumulator is threaded across
-- batches so a tool use in one window redacts its result in the next.
data Acc = Acc
  { accSecretIds :: !(Set ToolCallId)
  , accSeenUser :: !Bool
  , accHits :: ![Hit]      -- ^ reverse transcript order
  , accTotal :: !Int
  , accOther :: !Int
  , accUnreadable :: !Bool
  }

emptyAcc :: Acc
emptyAcc = Acc Set.empty False [] 0 0 False

-- | Fold one message into the accumulator.
--
-- Order matters and is the whole security argument (§5.3): seed the
-- secret-id accumulator with this message's secret tool uses UNION the
-- prior set, /then/ redact this message, /then/ match. Seeding after
-- redacting would let a tool use and its result in the same message
-- escape, and matching before redacting would answer questions about a
-- secret's bytes.
stepMessage :: SearchQuery -> Acc -> (Int, Message) -> Acc
stepMessage sq acc (lineNo, msg) =
  let isFirstUser = msgRole msg == User && not (accSeenUser acc)
      seenUser' = accSeenUser acc || msgRole msg == User
      msgSecretIds = Set.fromList
        [ tcid | CbToolUse tcid name _ <- msgContent msg
               , name `Set.member` secretOpcodes ]
      secretIds' = accSecretIds acc <> msgSecretIds
      redacted = redactWith secretIds' msg
      ctx = MessageContext
        { mcFirstMessageHarness = sqFirstMessageHarness sq && isFirstUser }
      classified = classifyMessage ctx redacted
      qLower = matchText sq
      matching = [ (a, b) | (a, b) <- classified
                          , qLower `T.isInfixOf` T.toCaseFold (snippetText b) ]
      admitted = [ (a, b) | (a, b) <- matching, authorAdmits (sqAuthor sq) a ]
      -- The hit unit is one per MESSAGE INDEX (the earlier matching block
      -- wins), so a message that matched only in rejected blocks counts as
      -- ONE elsewhere-author hit, not one per block.
      rejected = if null admitted && not (null matching) then 1 else 0
  in case admitted of
       ((a, b) : _) ->
         let hit = Hit lineNo a (boundSnippet (sqSnippetWidth sq) (snippetText b))
             shown = if length (accHits acc) < sqMaxSnippets sq
                       then hit : accHits acc
                       else accHits acc
         in acc { accSecretIds = secretIds', accSeenUser = seenUser'
                , accHits = shown, accTotal = accTotal acc + 1
                , accOther = accOther acc + rejected }
       [] ->
         acc { accSecretIds = secretIds', accSeenUser = seenUser'
             , accOther = accOther acc + rejected }

-- | Assemble the result, folding in the description decision.
finish :: SearchQuery -> Acc -> SessionHits
finish sq acc =
  let hits = reverse (accHits acc)
      base = SessionHits
        { shHits = hits
        , shTotal = accTotal acc
        , shDescOnly = False
        , shUnreadable = accUnreadable acc
        , shOtherAuthor = accOther acc
        }
  in describeOnly sq base

-- | The description is matched only under 'FilterAny' (it is metadata, not
-- something a person said), and only reported as 'shDescOnly' when no
-- message matched — so a description can never fabricate a hit index.
describeOnly :: SearchQuery -> SessionHits -> SessionHits
describeOnly sq h
  | sqAuthor sq /= FilterAny = h
  | shTotal h > 0 = h
  | otherwise =
      case sqDescription sq of
        Just d | matchText sq `T.isInfixOf` T.toCaseFold d -> h { shDescOnly = True }
        _ -> h

-- | The folded query text used for comparison.
matchText :: SearchQuery -> Text
matchText = T.toCaseFold . sqText

-- | Does an author pass the filter?
authorAdmits :: AuthorFilter -> Author -> Bool
authorAdmits FilterUser AuthorUser = True
authorAdmits FilterAssistant AuthorAssistant = True
authorAdmits FilterAny _ = True
authorAdmits _ _ = False

-- | Bound a snippet to @width@ characters, marking a cut with an ellipsis.
boundSnippet :: Int -> Text -> Text
boundSnippet width t
  | T.length t <= width = t
  | otherwise = T.take width t <> "\x2026"

-- | Replace every tool result whose id is in the accumulator with the
-- existing transcript placeholder. Reuses the same string
-- 'Seal.Handles.Transcript.redactMessages' writes, so a search snippet and
-- a transcript read cannot disagree about what redaction looks like.
redactWith :: Set ToolCallId -> Message -> Message
redactWith ids m = m { msgContent = map redactBlock (msgContent m) }
  where
    redactBlock (CbToolResult tcid parts isErr)
      | tcid `Set.member` ids = CbToolResult tcid (map redactPart parts) isErr
      | otherwise = CbToolResult tcid parts isErr
    redactBlock b = b
    redactPart (TrpText t) | not (T.null t) = TrpText "<redacted:secret>"
    redactPart p = p

-- ---------------------------------------------------------------------------
-- The capability handle
-- ---------------------------------------------------------------------------

-- | The session-search capability handle. Per CONTRIBUTING.md this is a
-- record of IO actions, not a type class.
--
-- 'ssbSearch' takes the candidate metas the opcode already filtered and
-- returns hits PAIRED WITH their session id: a bare @[SessionHits]@ would
-- drop the identity the row header needs, and the opcode cannot zip
-- positionally because a prefilter may drop sessions.
data SessionSearchBackend = SessionSearchBackend
  { ssbSearch :: SealPaths -> [SessionMeta] -> SearchQuery
              -> IO (Either Text [(SessionId, SessionHits)])
  , ssbBackendName :: Text
  }

-- | The authoritative tier: decode and classify every candidate.
inMemorySessionSearchBackend :: SessionSearchBackend
inMemorySessionSearchBackend = SessionSearchBackend
  { ssbSearch = inMemorySearch
  , ssbBackendName = "in-memory"
  }

inMemorySearch
  :: SealPaths -> [SessionMeta] -> SearchQuery
  -> IO (Either Text [(SessionId, SessionHits)])
inMemorySearch paths metas sq = do
  rs <- mapM (\m -> do
                dir <- sessionSearchDir paths m
                (,) (smId m) <$> searchTranscriptDir (perSessionQuery m sq) dir)
             metas
  let pairs = [ (sid, h) | (sid, Right h) <- rs, keeps h ]
  -- A single unreadable transcript does not sink the whole search: the
  -- engine has already reported it as 'shUnreadable' on that session's own
  -- result, which is where the caller can act on it.
  pure (Right pairs)

-- | Derive one session's query from the caller's.
--
-- Two fields are per-transcript, and only the handle has the metadata to
-- fill them: the description (the ENGINE decides whether it matches, so the
-- comparison rule keeps one home) and 'sqFirstMessageHarness', which is
-- true when this transcript's first user-role message was authored by a
-- model — a child (delegated) transcript, or a session whose creating
-- channel supplied the prompt itself (@agent@ for
-- @AGENT_START action=handoff@, @cron@ for @CRON_MANAGE@). Both of those
-- are TOP-LEVEL sessions, so directory nesting cannot identify them.
perSessionQuery :: SessionMeta -> SearchQuery -> SearchQuery
perSessionQuery m sq =
  sq { sqDescription = smDescription m
     , sqFirstMessageHarness =
         sqFirstMessageHarness sq || smChannel m `elem` ["agent", "cron"]
     }

-- | A session is a result when a message matched, or when only its
-- description did. A session retained /solely/ by 'shOtherAuthor' is
-- deliberately kept: the opcode drops it from the rows but counts it in
-- the cross-filter hint, and that count would otherwise be computed from
-- sessions already discarded.
keeps :: SessionHits -> Bool
keeps h = shTotal h > 0 || shDescOnly h || shOtherAuthor h > 0

-- | The ripgrep tier: a CANDIDATE PREFILTER only.
--
-- @rg@ greps raw bytes, so it cannot be the judge of a match: it would
-- match role tags, opcode names, and JSON escapes that the engine never
-- sees, and miss text the engine does see. It is used only to narrow which
-- sessions are decoded, and only for an ASCII query — a non-ASCII query
-- matches its @\\uXXXX@ escape form in the file but not the raw bytes, so
-- the prefilter would silently drop real hits (design §4, F-rg).
ripgrepSessionSearchBackend :: SessionSearchBackend
ripgrepSessionSearchBackend = SessionSearchBackend
  { ssbSearch = ripgrepSearch
  , ssbBackendName = "ripgrep"
  }

ripgrepSearch
  :: SealPaths -> [SessionMeta] -> SearchQuery
  -> IO (Either Text [(SessionId, SessionHits)])
ripgrepSearch paths metas sq
  | T.null (sqText sq) || not (T.all isAscii (sqText sq)) =
      inMemorySearch paths metas sq
  | otherwise = do
      let qStr = T.unpack (sqText sq)
          root = sessionsRoot paths
      exists <- doesDirectoryExist root
      if not exists
        then pure (Right [])
        else do
          eFiles <- tryRg ["-i", "-l", "--", qStr, root]
          case eFiles of
            Left _ -> inMemorySearch paths metas sq
            Right out -> do
              let matching = Set.fromList
                    (mapMaybe pathToSessionId (T.lines (TE.decodeUtf8With lenient out)))
                  -- The description lives in session.json, which rg never
                  -- sees, so a description-only match would be lost if the
                  -- candidate set were rg's output alone. Candidates may
                  -- only OVER-collect; the engine still decides.
                  descCandidates =
                    [ m | m <- metas
                        , maybe False (T.isInfixOf (matchText sq) . T.toCaseFold)
                            (smDescription m) ]
                  named = [ m | m <- metas, smId m `Set.member` matching ]
                  candidates = named <> [ m | m <- descCandidates, m `notElem` named ]
              -- Over-collection is safe; deciding is not. Even the
              -- sessions rg named are re-derived by the engine.
              inMemorySearch paths candidates sq
  where
    isAscii c = c < '\x80'

-- | Run @rg@ with fixed argv (no shell). Exit code 1 means "no matches",
-- which is a successful empty result rather than a failure.
tryRg :: [String] -> IO (Either Text BS.ByteString)
tryRg args = do
  let cp = (proc "rg" args)
        { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe }
  withCreateProcess cp $ \mIn mOut mErr ph -> do
    for_ mIn hClose
    case (mOut, mErr) of
      (Just out, Just _err) -> do
        outBs <- BS.hGetContents out
        let !_ = BS.length outBs
        ec <- waitForProcess ph
        case ec of
          ExitSuccess   -> pure (Right outBs)
          ExitFailure 1 -> pure (Right outBs)
          ExitFailure _ -> pure (Left "rg failed")
      _ -> do
        _ <- waitForProcess ph
        pure (Left "rg: missing handles")

-- | Extract a 'SessionId' from a @conversation.jsonl@ path:
-- @\<root\>\/\<session-id\>\/conversation.jsonl@.
pathToSessionId :: Text -> Maybe SessionId
pathToSessionId filePath =
  let dir = takeDirectory (T.unpack filePath)
      sidText = T.pack (takeBaseName dir)
  in either (const Nothing) Just (mkSessionId sidText)

-- | The engram tier. Semantic search over session transcripts is not
-- implemented ('engramSearch' delegates to the in-memory tier
-- unconditionally); no semantic claim is made, and this tier exists so the
-- frozen requirement "the opcode keeps its existing backend selection"
-- stays true.
engramSessionSearchBackend :: SessionSearchBackend
engramSessionSearchBackend = SessionSearchBackend
  { ssbSearch = inMemorySearch
  , ssbBackendName = "engram"
  }

-- | Resolve the best available tier: engram when configured, else ripgrep
-- when @rg@ is on PATH, else in-memory.
resolveSessionSearchBackend
  :: EmbeddingBackend
  -> SealPaths
  -> (FilePath -> IO (Maybe FilePath))
  -> IO SessionSearchBackend
resolveSessionSearchBackend embedding _paths findBin =
  if ebBackendName embedding == "engram"
    then pure engramSessionSearchBackend
    else do
      mRg <- findBin "rg"
      case mRg of
        Just _  -> pure ripgrepSessionSearchBackend
        Nothing -> pure inMemorySessionSearchBackend

-- | The directory holding a session's transcript.
--
-- A top-level session lives at @sessions\/\<sid\>@. A CHILD transcript
-- does not: it lives at @sessions\/\<parent\>\/agents\/\<child\>@, which
-- cannot be derived from a 'SessionId', so the parent link is what lets this
-- resolve it. Mirrors 'Seal.ISA.Ops.Session.sessionReadDir' so search and
-- @get@ read the same file for the same session.
sessionSearchDir :: SealPaths -> SessionMeta -> IO FilePath
sessionSearchDir paths m = do
  let topLevel = sessionDir paths (smId m)
  exists <- doesFileExist (topLevel </> "conversation.jsonl")
  if exists || isNothing (smParent m)
    then pure topLevel
    else do
      mChild <- resolveChildSessionPath paths (smId m)
      pure (maybe topLevel snd mChild)

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | Lenient UTF-8 decoding (never throws on bad bytes).
lenient :: OnDecodeError
lenient _ _ = Nothing
