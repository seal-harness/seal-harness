{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Tests for 'Seal.Session.Search' — the single owner of session-search
-- /match semantics/.
--
-- The engine's contract is narrow: given a 'SearchQuery' and a transcript
-- directory, return 'SessionHits' — the true hit count, at most
-- 'sqMaxSnippets' locatable snippets, and the auxiliary counts the opcode
-- needs. Candidate generation (engram / ripgrep / in-memory) may only
-- OVER-collect; every decision about what matches is made here.
--
-- Two groups are deliberately heavy:
--
-- * the __secret-oracle__ group. Redacting a snippet is not enough: the
--   match itself must never consult a secret's bytes, so a query equal to
--   a secret yields ZERO hits rather than a redacted one, and no
--   single-character extension of a prefix may change any count. That
--   sweep is what a membership oracle looks like from the outside.
-- * the __property__ group, which compares the batched, windowed,
--   redaction-carrying implementation against 'referenceSearch' — a
--   separate whole-file implementation in this file applying the same
--   documented rules without batching. A property with no named reference
--   oracle is satisfiable by any implementation at all.
module Seal.Session.SearchSpec (spec) where

import Data.Aeson (object, (.=))
import Data.Bifunctor (bimap)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( createDirectoryIfMissing, findExecutable )
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Agent.Injection
  ( Injection (..), MessageContext (..), classifyMessage
  , idleWakeText, injectionMarker )
import Seal.Config.Paths
  ( SealPaths (..), sessionConversationPath, sessionDir )
import Seal.Core.Types (OpName (..), SessionId, ToolCallId (..), sessionIdText)
import Seal.Memory.Embedding (EmbeddingBackend (..), nullEmbeddingBackend)
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..)
  , pattern Message )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Search
import Seal.Session.Store (newSession, saveSessionMeta)
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

-- | A 'SealPaths' rooted at a temp directory.
mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths
  { spHome = root, spConfig = root </> "config"
  , spState = root </> "state", spKeys = root </> "keys"
  , spCache = root </> "cache"
  }

-- | Write a conversation.jsonl from already-encoded lines.
-- | Seed a session's own conversation.jsonl (main's firstMatchingText tests
-- address a session by id, not by directory).
seedConversation :: SealPaths -> SessionId -> [Text] -> IO ()
seedConversation paths sid msgLines = do
  let dir = sessionDir paths sid
  createDirectoryIfMissing True dir
  writeFile (sessionConversationPath paths sid) $
    T.unpack (T.intercalate "\n" msgLines <> "\n")

seedLines :: FilePath -> [Text] -> IO ()
seedLines dir msgLines = do
  createDirectoryIfMissing True dir
  writeFile (dir </> "conversation.jsonl")
    (T.unpack (T.intercalate "\n" msgLines <> "\n"))

-- | Encode one message as a conversation line.
enc :: Message -> Text
enc m = TE.decodeUtf8 (encodeConvLine (ConvLine m))

userMsg :: Text -> Text
userMsg t = enc (Message User [CbText t])

assistantMsg :: Text -> Text
assistantMsg t = enc (Message Assistant [CbText t])

toolResultMsg :: ToolCallId -> Text -> Bool -> Text
toolResultMsg tcid t isErr =
  enc (Message User [CbToolResult tcid [TrpText t] isErr])

secretUseMsg :: ToolCallId -> Text -> Text
secretUseMsg tcid value =
  enc (Message Assistant
        [ CbToolUse tcid (OpName "SECRET_MANAGE") (object ["value" .= value]) ])

-- | A secret-op tool use whose argument is the fake secret used throughout
-- this spec (the argument is what a model persists; search must never
-- match it).
secretUseDefault :: ToolCallId -> Text
secretUseDefault tcid = secretUseMsg tcid "AKIAZZZFAKE1234567"

plainUseMsg :: ToolCallId -> Text -> Text
plainUseMsg tcid value =
  enc (Message Assistant
        [ CbToolUse tcid (OpName "SEARCH_FILES") (object ["pattern" .= value]) ])

-- | Seed a transcript directory with the given lines and no metadata.
withTranscript :: [Text] -> (FilePath -> IO a) -> IO a
withTranscript lines' act = withSystemTempDirectory "seal-engine" $ \dir ->
  seedLines dir lines' >> act dir

-- | Run the engine and assert it succeeded.
runEngine :: SearchQuery -> FilePath -> IO SessionHits
runEngine sq0 dir = do
  r <- searchTranscriptDir sq0 dir
  case r of
    Right h  -> pure h
    Left err -> fail ("searchTranscriptDir failed: " <> T.unpack err) >> pure empty

-- | A query with 'FilterAny' and the documented defaults.
q :: Text -> SearchQuery
q = defaultSearchQuery

qAs :: AuthorFilter -> Text -> SearchQuery
qAs f t = (defaultSearchQuery t) { sqAuthor = f }

-- | Shorthand for inspecting hits.
totalOf :: SessionHits -> Int
totalOf = shTotal

-- | The first hit's snippet, total rather than partial so a missing hit
-- fails the assertion instead of crashing the suite.
firstSnippet :: SessionHits -> Text
firstSnippet h = case shHits h of
  (x : _) -> hitSnippet x
  []      -> "<no hits>"

spec :: Spec
spec = describe "Seal.Session.Search (engine)" $ do

  -- -------------------------------------------------------------------------
  -- DoD 1 — snippetText is the single rendering, pinned per constructor
  -- -------------------------------------------------------------------------
  describe "snippetText (DoD 1, golden per constructor)" $ do
    it "renders CbText verbatim" $
      snippetText (CbText "hello there") `shouldBe` "hello there"

    it "renders CbThinking with its label" $
      snippetText (CbThinking "weighing options")
        `shouldBe` "[thinking] weighing options"

    it "renders CbToolUse with only the opcode name — never cbInput" $
      snippetText (CbToolUse (ToolCallId "t1") (OpName "SECRET_MANAGE")
                     (object ["value" .= ("AKIAARG" :: Text)]))
        `shouldBe` "[tool call: SECRET_MANAGE]"

    it "renders a non-empty CbToolResult" $
      snippetText (CbToolResult (ToolCallId "t1") [TrpText "ok"] False)
        `shouldBe` "[tool result] ok"

    it "renders an ERROR CbToolResult with the error label" $
      snippetText (CbToolResult (ToolCallId "t1") [TrpText "boom"] True)
        `shouldBe` "[tool error] boom"

    it "renders an empty CbToolResult as the bare label" $
      snippetText (CbToolResult (ToolCallId "t1") [] False)
        `shouldBe` "[tool result]"

    it "renders an empty ERROR CbToolResult as the bare error label" $
      snippetText (CbToolResult (ToolCallId "t1") [] True)
        `shouldBe` "[tool error]"

    it "joins several result parts with newlines" $
      snippetText (CbToolResult (ToolCallId "t1") [TrpText "a", TrpText "b"] False)
        `shouldBe` "[tool result] a\nb"

  -- -------------------------------------------------------------------------
  -- DoD 2 — author filtering
  -- -------------------------------------------------------------------------
  describe "author filtering (DoD 2)" $ do
    it "matches user text under FilterUser" $
      withTranscript [userMsg "the flaky auth test"] $ \dir -> do
        h <- runEngine (qAs FilterUser "flaky auth") dir
        totalOf h `shouldBe` 1
        map hitAuthor (shHits h) `shouldBe` [AuthorUser]

    it "does NOT match assistant text under FilterUser" $
      withTranscript [userMsg "hello", assistantMsg "the flaky auth test"]
        $ \dir -> do
          h <- runEngine (qAs FilterUser "flaky auth") dir
          totalOf h `shouldBe` 0
          shHits h `shouldBe` []

    it "DOES match assistant text under FilterAssistant" $
      withTranscript [userMsg "hello", assistantMsg "the flaky auth test"]
        $ \dir -> do
          h <- runEngine (qAs FilterAssistant "flaky auth") dir
          totalOf h `shouldBe` 1
          map hitAuthor (shHits h) `shouldBe` [AuthorAssistant]

    it "does NOT match tool-result text under FilterUser" $
      withTranscript [userMsg "run it", toolResultMsg (ToolCallId "t1") "flaky auth" False]
        $ \dir -> do
          h <- runEngine (qAs FilterUser "flaky auth") dir
          totalOf h `shouldBe` 0

    it "DOES match tool-result text under FilterAny, tagged AuthorTool" $
      withTranscript [userMsg "run it", toolResultMsg (ToolCallId "t1") "flaky auth" False]
        $ \dir -> do
          h <- runEngine (qAs FilterAny "flaky auth") dir
          totalOf h `shouldBe` 1
          map hitAuthor (shHits h) `shouldBe` [AuthorTool]

    it "does NOT match a subagent-completion notice under FilterUser" $
      withTranscript
        [ userMsg "hi"
        , userMsg (injectionMarker InCompletion <> "abc completed] status=Completed")
        ] $ \dir -> do
          hUser <- runEngine (qAs FilterUser "completed") dir
          totalOf hUser `shouldBe` 0
          hAny <- runEngine (qAs FilterAny "completed") dir
          totalOf hAny `shouldBe` 1
          map hitAuthor (shHits hAny) `shouldBe` [AuthorHarness]

    it "does NOT match the continuation prompt under FilterUser" $
      withTranscript [userMsg "hi", userMsg (injectionMarker InContinuation)]
        $ \dir -> do
          h <- runEngine (qAs FilterUser "truncated by the output length") dir
          totalOf h `shouldBe` 0

    it "does NOT match a handoff-peer notice under FilterUser, does under FilterAny" $
      withTranscript
        [ userMsg "hi"
        , userMsg (injectionMarker InPeerNotice <> "\nagent=seal-coder child_session=x\nIt finished its turn.")
        ] $ \dir -> do
          hUser <- runEngine (qAs FilterUser "finished its turn") dir
          totalOf hUser `shouldBe` 0
          hAny <- runEngine (qAs FilterAny "finished its turn") dir
          totalOf hAny `shouldBe` 1
          map hitAuthor (shHits hAny) `shouldBe` [AuthorHarness]

    it "a human message that merely starts with [session  still matches FilterUser" $
      withTranscript [userMsg "note: [session notes from the meeting]"] $ \dir -> do
        h <- runEngine (qAs FilterUser "notes from the meeting") dir
        totalOf h `shouldBe` 1
        map hitAuthor (shHits h) `shouldBe` [AuthorUser]

    it "does NOT match the idle wake under FilterUser but does under FilterAny" $
      withTranscript [userMsg "hi", userMsg idleWakeText] $ \dir -> do
        h1 <- runEngine (qAs FilterUser "idle wake") dir
        totalOf h1 `shouldBe` 0
        h2 <- runEngine (qAs FilterAny "idle wake") dir
        totalOf h2 `shouldBe` 1
        map hitAuthor (shHits h2) `shouldBe` [AuthorHarness]

    -- The §3.4 regression: the wake text changed from "." precisely so a
    -- human typing a bare dot is still human text.
    it "DOES match a human message of exactly \".\" under FilterUser" $
      withTranscript [userMsg "."] $ \dir -> do
        h <- runEngine (qAs FilterUser ".") dir
        totalOf h `shouldBe` 1
        map hitAuthor (shHits h) `shouldBe` [AuthorUser]

  -- -------------------------------------------------------------------------
  -- DoD 3/4 — location and counts
  -- -------------------------------------------------------------------------
  describe "hit location and counts (DoD 3, DoD 4)" $ do
    it "reports three user occurrences as shTotal 3 with three hits" $
      withTranscript
        [ userMsg "needle one", assistantMsg "nothing"
        , userMsg "needle two", userMsg "needle three"
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "needle") dir
          totalOf h `shouldBe` 3
          length (shHits h) `shouldBe` 3
          map hitIndex (shHits h) `shouldBe` [0, 2, 3]

    it "reports the TRUE total while showing only sqMaxSnippets" $
      withTranscript [ userMsg ("needle " <> T.pack (show i)) | i <- [1 .. 7 :: Int] ]
        $ \dir -> do
          h <- runEngine ((q "needle") { sqMaxSnippets = 3 }) dir
          totalOf h `shouldBe` 7
          length (shHits h) `shouldBe` 3
          map hitIndex (shHits h) `shouldBe` [0, 1, 2]

    it "counts one hit per message even when two blocks match" $
      withTranscript
        [ enc (Message User [CbText "needle one", CbText "needle two"]) ]
        $ \dir -> do
          h <- runEngine (qAs FilterUser "needle") dir
          totalOf h `shouldBe` 1
          length (shHits h) `shouldBe` 1
          -- the EARLIER matching block wins
          firstSnippet h `shouldBe` "needle one"

    it "reports a hit's TRUE conversation.jsonl line index" $
      withTranscript
        [ userMsg "warmup"
        , assistantMsg "reply"
        , userMsg "needle here"
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "needle") dir
          map hitIndex (shHits h) `shouldBe` [2]

    it "keeps true indices when a malformed line precedes the hit" $
      withTranscript
        [ userMsg "warmup"
        , "{not valid json"
        , userMsg "needle here"
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "needle") dir
          map hitIndex (shHits h) `shouldBe` [2]

    it "matches a query spanning a JSON escape (matcher works on decoded text)" $
      -- The on-disk bytes contain the six-character sequence \u00e9; the
      -- decoded text is a single é. Matching must happen on the decoded
      -- form, or the two backends diverge (design F2).
      withTranscript
        [ "{\"role\":\"User\",\"content\":[{\"tag\":\"CbText\",\"contents\":\"caf\\u00e9 needle\"}]}"
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "café") dir
          totalOf h `shouldBe` 1

  -- -------------------------------------------------------------------------
  -- DoD 6 / the secret oracle (§5.3) — the load-bearing group
  -- -------------------------------------------------------------------------
  describe "secret redaction and the membership oracle (§5.3, DoD 6)" $ do
    let fakeSecret = "AKIAZZZFAKE1234567" :: Text

    it "redacts a secret-op tool result's content in a snippet" $
      withTranscript
        [ secretUseDefault (ToolCallId "s1")
        , toolResultMsg (ToolCallId "s1") ("value=" <> fakeSecret) False
        ] $ \dir -> do
          h <- runEngine (q "redacted") dir
          totalOf h `shouldBe` 1
          firstSnippet h `shouldBe` "[tool result] <redacted:secret>"

    it "yields ZERO hits for a query equal to the secret, under FilterAny" $
      withTranscript
        [ secretUseDefault (ToolCallId "s1")
        , toolResultMsg (ToolCallId "s1") ("value=" <> fakeSecret) False
        ] $ \dir -> do
          h <- runEngine (qAs FilterAny fakeSecret) dir
          totalOf h `shouldBe` 0
          shHits h `shouldBe` []
          shOtherAuthor h `shouldBe` 0

    it "yields ZERO hits for a query equal to the secret, under FilterUser" $
      withTranscript
        [ secretUseDefault (ToolCallId "s1")
        , toolResultMsg (ToolCallId "s1") ("value=" <> fakeSecret) False
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser fakeSecret) dir
          totalOf h `shouldBe` 0
          shOtherAuthor h `shouldBe` 0

    it "survives a single-character prefix sweep (no oracle bit)" $
      withTranscript
        [ secretUseDefault (ToolCallId "s1")
        , toolResultMsg (ToolCallId "s1") ("value=" <> fakeSecret) False
        ] $ \dir -> do
          -- Every prefix of the secret, extended by every printable
          -- character class, must report the same count (zero). A single
          -- differing count would be one bit of an oracle.
          let sweep = [ T.take n fakeSecret <> T.singleton c
                      | n <- [1 .. T.length fakeSecret - 1]
                      , c <- ['a', 'A', '0', '9', 'Z', 'z', '-', '_']
                      ]
          counts <- mapM (\qq -> totalOf <$> runEngine (qAs FilterAny qq) dir) sweep
          counts `shouldSatisfy` all (== 0)

    it "never leaks tool-call ARGUMENTS into a snippet" $
      withTranscript
        [ plainUseMsg (ToolCallId "a1") "AKIAARGSECRET"
        ] $ \dir -> do
          -- The argument bytes are not a match surface.
          hArg <- runEngine (qAs FilterAny "AKIAARGSECRET") dir
          totalOf hArg `shouldBe` 0
          -- And the rendered snippet of a matching tool call omits them.
          hCall <- runEngine (qAs FilterAny "tool call") dir
          totalOf hCall `shouldBe` 1
          firstSnippet hCall `shouldBe` "[tool call: SEARCH_FILES]"
          T.isInfixOf "AKIAARGSECRET" (firstSnippet hCall)
            `shouldBe` False

    it "redacts a tool-use and its result in the SAME message (union-before-redact)" $
      -- §5.3 / Security #60: seeding after redacting lets this escape.
      withTranscript
        [ enc (Message User
                [ CbToolUse (ToolCallId "s9") (OpName "SECRET_MANAGE")
                    (object ["value" .= fakeSecret])
                , CbToolResult (ToolCallId "s9") [TrpText fakeSecret] False
                ])
        ] $ \dir -> do
          h <- runEngine (qAs FilterAny fakeSecret) dir
          totalOf h `shouldBe` 0

    it "carries the secret accumulator ACROSS batch boundaries" $
      -- A tool-use in one 500-line window whose result lands in the next.
      withTranscript
        ( [ secretUseMsg (ToolCallId "x1") fakeSecret ]
          <> [ userMsg ("filler " <> T.pack (show i)) | i <- [1 .. searchBatchSize + 5 :: Int] ]
          <> [ toolResultMsg (ToolCallId "x1") ("value=" <> fakeSecret) False ]
        ) $ \dir -> do
          h <- runEngine (qAs FilterAny fakeSecret) dir
          totalOf h `shouldBe` 0

  -- -------------------------------------------------------------------------
  -- DoD 2/9 — description matching is the ENGINE's decision
  -- -------------------------------------------------------------------------
  describe "description matching (DoD 9)" $ do
    it "does not match a description under FilterUser" $
      withTranscript [userMsg "unrelated"] $ \dir -> do
        h <- runEngine ((qAs FilterUser "auth") { sqDescription = Just "debug the auth flow" }) dir
        totalOf h `shouldBe` 0
        shDescOnly h `shouldBe` False

    it "matches a description under FilterAny and flags shDescOnly" $
      withTranscript [userMsg "unrelated"] $ \dir -> do
        h <- runEngine ((qAs FilterAny "auth") { sqDescription = Just "debug the auth flow" }) dir
        totalOf h `shouldBe` 0
        shDescOnly h `shouldBe` True

    it "does not flag shDescOnly when a message also matched" $
      withTranscript [userMsg "the auth thing"] $ \dir -> do
        h <- runEngine ((qAs FilterAny "auth") { sqDescription = Just "debug the auth flow" }) dir
        totalOf h `shouldBe` 1
        shDescOnly h `shouldBe` False

  -- -------------------------------------------------------------------------
  -- DoD 17/18 — model-authored first messages (delegation, handoff, cron)
  -- -------------------------------------------------------------------------
  describe "model-authored first messages (DoD 17/18)" $ do
    it "treats a child transcript's first user message as harness text" $
      -- A child transcript dir, flagged via sqFirstMessageHarness.
      withTranscript
        [ userMsg "refactor the parser please", assistantMsg "ok" ]
        $ \dir -> do
          let base = qAs FilterUser "refactor"
          hChild <- runEngine base { sqFirstMessageHarness = True } dir
          totalOf hChild `shouldBe` 0
          map hitAuthor (shHits hChild) `shouldBe` []
          -- And WITHOUT the flag it is human text (proving the flag is
          -- load-bearing rather than the message being excluded anyway).
          hPlain <- runEngine base dir
          totalOf hPlain `shouldBe` 1

    it "treats a LATER user message as human even when the first is harness" $
      withTranscript
        [ userMsg "refactor the parser please"
        , userMsg "actually I asked about the auth test"
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "auth test") { sqFirstMessageHarness = True } dir
          totalOf h `shouldBe` 1

  -- -------------------------------------------------------------------------
  -- DoD 19 — an unreadable transcript is distinguishable from no-match
  -- -------------------------------------------------------------------------
  describe "unreadable transcripts (DoD 19)" $ do
    it "sets shUnreadable when the conversation index is corrupt" $
      withTranscript [userMsg "needle here"] $ \dir -> do
        -- A structurally-invalid index: one Word64 (validateIndex needs at
        -- least two entries). ensureIndex reports IndexCorrupt rather than
        -- rebuilding, so the engine must surface it.
        let idxPath = dir </> "conversation.idx"
        writeFile idxPath "\0\0\0\0\0\0\0\0"
        h <- runEngine (qAs FilterUser "needle") dir
        shUnreadable h `shouldBe` True
        totalOf h `shouldBe` 0

    it "does NOT report a never-written transcript as unreadable" $
      -- A session created but never used has no conversation.jsonl. That
      -- is an empty transcript, not a corrupt one: reporting it as
      -- unreadable would put a falsehood in the caller's footer.
      withSystemTempDirectory "seal-engine" $ \dir -> do
        h <- runEngine (qAs FilterUser "needle") dir
        shUnreadable h `shouldBe` False
        totalOf h `shouldBe` 0

    it "leaves shUnreadable false for a readable transcript" $
      withTranscript [userMsg "needle here"] $ \dir -> do
        h <- runEngine (qAs FilterUser "needle") dir
        shUnreadable h `shouldBe` False
        totalOf h `shouldBe` 1

  -- -------------------------------------------------------------------------
  -- Other-author accounting (CTO F3 / PM 77)
  -- -------------------------------------------------------------------------
  describe "shOtherAuthor" $ do
    it "counts hits the author filter rejected, and excludes them from shTotal" $
      withTranscript
        [ userMsg "hello"
        , toolResultMsg (ToolCallId "t1") "needle in a tool result" False
        , assistantMsg "needle in prose"
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "needle") dir
          totalOf h `shouldBe` 0
          shOtherAuthor h `shouldBe` 2

    it "is zero when the filter admits everything" $
      withTranscript [userMsg "needle"] $ \dir -> do
        h <- runEngine (qAs FilterAny "needle") dir
        shOtherAuthor h `shouldBe` 0

    it "counts the secret-matching hit as zero, not as another author" $
      -- The redaction removes the bytes BEFORE matching, so there is no
      -- hit at all to attribute.
      withTranscript
        [ secretUseDefault (ToolCallId "s1")
        , toolResultMsg (ToolCallId "s1") "AKIAZZZFAKE1234567" False
        ] $ \dir -> do
          h <- runEngine (qAs FilterUser "AKIAZZZFAKE1234567") dir
          totalOf h `shouldBe` 0
          shOtherAuthor h `shouldBe` 0

  -- -------------------------------------------------------------------------
  -- Property: the batched engine == a whole-file reference implementation
  -- -------------------------------------------------------------------------
  describe "searchTranscriptDir == referenceSearch (property)" $ do
    it "agrees with the whole-file reference under every AuthorFilter" $
      withMaxSuccess 8 $ property $ \(TranscriptCase qtext lines') ->
        forAllFilters $ \filt ->
          ioProperty $ withSystemTempDirectory "seal-prop" $ \dir -> do
            seedLines dir lines'
            let sq = (defaultSearchQuery qtext) { sqAuthor = filt
                                                , sqMaxSnippets = 3
                                                , sqSnippetWidth = 120 }
            actual <- searchTranscriptDir sq dir
            let decoded = decodeWithIndices lines'
                expected = referenceSearch sq decoded
            pure $ case actual of
              Left err -> counterexample ("engine error: " <> T.unpack err) False
              Right got ->
                counterexample
                  ("actual:   " <> show got <> "\nexpected: " <> show expected)
                  (got == expected)

  -- -------------------------------------------------------------------------
  -- Tier agreement + resolution
  -- -------------------------------------------------------------------------
  describe "backend tiers agree with the reference engine" $ do
    it "in-memory tier finds a user hit via the handle" $
      withSystemTempDirectory "seal-tier" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedLines (sessionDir paths (smId meta)) [userMsg "the flaky auth test"]
        got <- ssbSearch inMemorySessionSearchBackend paths [meta]
                 (defaultSearchQuery "flaky auth")
        case got of
          Left e -> expectationFailure ("backend failed: " <> T.unpack e)
          Right pairs -> do
            map fst pairs `shouldBe` [smId meta]
            map (shTotal . snd) pairs `shouldBe` [1]

    it "ripgrep tier agrees with in-memory for an ASCII query" $ do
      mRg <- findExecutable "rg"
      case mRg of
        Nothing -> pendingWith "rg binary not found on PATH"
        Just _ -> withSystemTempDirectory "seal-tier" $ \tmp -> do
          let paths = mkPaths tmp
          m1 <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          seedLines (sessionDir paths (smId m1)) [userMsg "the flaky auth test"]
          m2 <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          seedLines (sessionDir paths (smId m2)) [assistantMsg "unrelated"]
          let sq = defaultSearchQuery "flaky auth"
              metas = sortOn (Down . smLastActive) [m1, m2]
          inMem <- ssbSearch inMemorySessionSearchBackend paths metas sq
          rgOut <- ssbSearch ripgrepSessionSearchBackend paths metas sq
          fmap totalPairs rgOut `shouldBe` fmap totalPairs inMem
          where
            totalPairs = map (bimap sessionIdText shTotal)

    it "keeps a description-only match under the ripgrep tier" $
      -- The description lives in session.json, not conversation.jsonl, so
      -- rg never names that session. It must still be a candidate: the
      -- ENGINE decides the description matched (design 6.2 step 5).
      withSystemTempDirectory "seal-tier" $ \tmp -> do
        let paths = mkPaths tmp
        fresh <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        let meta = fresh { smDescription = Just "debug the auth flow" }
        saveSessionMeta paths meta
        got <- ssbSearch ripgrepSessionSearchBackend paths [meta]
                 (defaultSearchQuery "auth")
        case got of
          Left e -> expectationFailure ("backend failed: " <> T.unpack e)
          Right pairs -> do
            map fst pairs `shouldBe` [smId meta]
            map (shDescOnly . snd) pairs `shouldBe` [True]

    it "falls back to in-memory for a non-ASCII query (F-rg)" $ do
      mRg <- findExecutable "rg"
      case mRg of
        Nothing -> pendingWith "rg binary not found on PATH"
        Just _ -> withSystemTempDirectory "seal-tier" $ \tmp -> do
          let paths = mkPaths tmp
          meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
          seedLines (sessionDir paths (smId meta)) [userMsg "café needle"]
          got <- ssbSearch ripgrepSessionSearchBackend paths [meta]
                   (defaultSearchQuery "café")
          fmap (map (shTotal . snd)) got `shouldBe` Right [1]

  describe "firstMatchingText" $ do
    it "returns the whole matching message text, not a shortened snippet" $ do
      withSystemTempDirectory "seal-search" $ \tmp -> do
        let paths = mkPaths tmp
            long = T.replicate 300 "a" <> " the Needle is here"
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) [userMsg "Hello", assistantMsg long, userMsg "needle again"]
        firstMatchingText paths (smId meta) "needle" `shouldReturn` Just long

    it "finds nothing for a blank query or a session without the text" $ do
      withSystemTempDirectory "seal-search" $ \tmp -> do
        let paths = mkPaths tmp
        meta <- newSession paths "anthropic" "claude-opus-4" "cli" Nothing Nothing
        seedConversation paths (smId meta) [userMsg "Hello"]
        firstMatchingText paths (smId meta) "   " `shouldReturn` Nothing
        firstMatchingText paths (smId meta) "absent" `shouldReturn` Nothing

  describe "resolveSessionSearchBackend" $ do
    it "returns in-memory when rg is unavailable" $
      withSystemTempDirectory "seal-tier" $ \tmp -> do
        b <- resolveSessionSearchBackend nullEmbeddingBackend (mkPaths tmp)
               (const (pure Nothing))
        ssbBackendName b `shouldBe` "in-memory"

    it "returns ripgrep when rg is available" $
      withSystemTempDirectory "seal-tier" $ \tmp -> do
        b <- resolveSessionSearchBackend nullEmbeddingBackend (mkPaths tmp)
               (const (pure (Just "/usr/bin/rg")))
        ssbBackendName b `shouldBe` "ripgrep"

    it "returns engram when the embedding backend is engram" $
      withSystemTempDirectory "seal-tier" $ \tmp -> do
        let fakeEmb = nullEmbeddingBackend { ebBackendName = "engram" }
        b <- resolveSessionSearchBackend fakeEmb (mkPaths tmp)
               (const (pure (Just "/usr/bin/engram")))
        ssbBackendName b `shouldBe` "engram"

-- ---------------------------------------------------------------------------
-- The reference implementation (§7 "the law, named")
-- ---------------------------------------------------------------------------

-- | A deliberately simple whole-file implementation: no windows, no
-- batching, no short-circuit, applying the same documented rules.
--
-- It takes already-decoded messages PAIRED WITH their true line indices,
-- because index preservation is the property under test rather than
-- something both sides should rediscover.
referenceSearch :: SearchQuery -> [(Int, Message)] -> SessionHits
referenceSearch sq decoded =
  let (hits, tot, other, _) = foldl step ([], 0, 0, (Set.empty, False)) decoded
      descMatch = sqAuthor sq == FilterAny
        && maybe False (matchesText (sqText sq)) (sqDescription sq)
  in SessionHits
       { shHits = reverse hits
       , shTotal = tot
       , shDescOnly = descMatch && tot == 0
       , shUnreadable = False
       , shOtherAuthor = other
       }
  where
    step (acc, tot, other, (secretIds, seenUser))
         (lineNo, msg) =
      let isFirstUser = msgRole msg == User && not seenUser
          seenUser' = seenUser || msgRole msg == User
          msgSecretIds = Set.fromList
            [ tcid | CbToolUse tcid name _ <- msgContent msg
                   , name `Set.member` secretSearchOpcodes ]
          secretIds' = secretIds <> msgSecretIds
          redacted = redactMsg secretIds' msg
          ctx = MessageContext (sqFirstMessageHarness sq && isFirstUser)
          classified = classifyMessage ctx redacted
          passing = [ (a, b) | (a, b) <- classified
                             , authorAdmits (sqAuthor sq) a
                             , matchesText (sqText sq) (snippetText b) ]
          failing = [ (a, b) | (a, b) <- classified
                             , not (authorAdmits (sqAuthor sq) a)
                             , matchesText (sqText sq) (snippetText b) ]
      in case passing of
           ((a, b) : _) ->
             let hit = Hit lineNo a (boundSnippet (sqSnippetWidth sq) (snippetText b))
             in ( if length acc < sqMaxSnippets sq then hit : acc else acc
                , tot + 1, other, (secretIds', seenUser') )
           [] -> case failing of
             (_ : _) -> (acc, tot, other + 1, (secretIds', seenUser'))
             []      -> (acc, tot, other, (secretIds', seenUser'))

-- | The same redaction rule the engine applies: every tool result whose id
-- is in the accumulator has its non-empty text parts replaced.
redactMsg :: Set ToolCallId -> Message -> Message
redactMsg ids m = m { msgContent = map go (msgContent m) }
  where
    go (CbToolResult tcid parts isErr)
      | tcid `Set.member` ids = CbToolResult tcid (map part parts) isErr
      | otherwise = CbToolResult tcid parts isErr
    go b = b
    part (TrpText t) | not (T.null t) = TrpText "<redacted:secret>"
    part p = p

-- | The reference implementation's OWN comparison rule, written out rather
-- than imported: an oracle that shares the engine's helper cannot detect a
-- bug in it.
matchesText :: Text -> Text -> Bool
matchesText query haystack =
  T.toCaseFold (T.strip query) `T.isInfixOf` T.toCaseFold haystack

-- | The reference implementation's own author rule.
authorAdmits :: AuthorFilter -> Author -> Bool
authorAdmits FilterUser AuthorUser = True
authorAdmits FilterAssistant AuthorAssistant = True
authorAdmits FilterAny _ = True
authorAdmits _ _ = False

-- | The reference implementation's own snippet bound.
boundSnippet :: Int -> Text -> Text
boundSnippet width t
  | T.length t <= width = t
  | otherwise = T.take width t <> "\x2026"

-- | Decode the seeded lines, keeping each line's true index. Mirrors the
-- engine's "pair before decode" rule: an undecodable line is dropped and
-- costs nobody else its index.
decodeWithIndices :: [Text] -> [(Int, Message)]
decodeWithIndices ls =
  [ (i, m) | (i, l) <- zip [0 ..] ls
           , Just m <- [A.decode (BL.fromStrict (TE.encodeUtf8 l))] ]

-- ---------------------------------------------------------------------------
-- Generator
-- ---------------------------------------------------------------------------

-- | A transcript case with the properties the plan requires of the
-- generator: more than 'searchBatchSize' lines (so the window seam is
-- exercised), at least one malformed line, at least one multi-block
-- message, and a secret-op tool use in batch N whose result lands in
-- batch N+1 with the query matching its bytes.
data TranscriptCase = TranscriptCase Text [Text]

instance Show TranscriptCase where
  show (TranscriptCase qtext ls) =
    "TranscriptCase " <> show qtext <> " (" <> show (length ls) <> " lines)"

instance Arbitrary TranscriptCase where
  arbitrary = do
    qtext <- elements ["needle", "alphabet", "zeta", "q"]
    pure (genCase qtext)

genCase :: Text -> TranscriptCase
genCase qtext =
  TranscriptCase qtext [ filler i | i <- [0 .. n] ]
  where
    n = searchBatchSize + 7
    useIdx = searchBatchSize - 2   -- last line of batch 0
    resIdx = searchBatchSize + 2   -- batch 1
    filler i
      | i == useIdx = secretUseMsg (ToolCallId "prop-secret") qtext
      | i == resIdx = toolResultMsg (ToolCallId "prop-secret")
                        ("leaked " <> qtext) False
      | i == 3 = "{this line is not json"
      | i == 5 = enc (Message User [CbText ("multi " <> qtext),
                                    CbText ("block " <> qtext)])
      | i == 7 = userMsg (injectionMarker InCompletion <> "x completed] status=Completed")
      | i == 9 = userMsg idleWakeText
      | i == 11 = enc (Message Assistant [CbThinking ("thinking " <> qtext)])
      | i `mod` 3 == 0 = userMsg ("filler " <> qtext <> " " <> T.pack (show i))
      | i `mod` 3 == 1 = assistantMsg ("reply " <> T.pack (show i))
      | otherwise = userMsg ("chatter " <> T.pack (show i))

-- | Run a property under each 'AuthorFilter'.
forAllFilters :: (AuthorFilter -> Property) -> Property
forAllFilters f = conjoin [ f FilterUser, f FilterAssistant, f FilterAny ]

-- ---------------------------------------------------------------------------
-- Constants mirrored from the libraries under test
-- ---------------------------------------------------------------------------

-- | The secret opcode set, mirrored rather than imported: this spec is the
-- engine's independent oracle, so it may not share the engine's constant.
secretSearchOpcodes :: Set OpName
secretSearchOpcodes = Set.fromList [OpName "SECRET_MANAGE"]

empty :: SessionHits
empty = SessionHits [] 0 False False 0
