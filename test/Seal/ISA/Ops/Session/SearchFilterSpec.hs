{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.Session.SearchFilterSpec (spec) where

import Data.Aeson (Value, object, (.=))
import Data.Aeson.Types (Pair)
import Data.Either (fromRight)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, defaultTimeLocale, parseTimeOrError)
import Test.Hspec

import Seal.Agent.Def.Types (mkAgentDefId)
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)
import Seal.ISA.Ops.Session (authorizeManage)
import Seal.ISA.Ops.Session.SearchSchema
  ( SearchFilters (..), SessionSearchInput (..)
  , authorizeSearchInput, defaultSearchFilters, matchesFilters
  , parseSearchInput )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Search (AuthorFilter (..))

day :: Text -> UTCTime
day t = parseTimeOrError True defaultTimeLocale "%Y-%m-%d" (T.unpack t)

sidOf :: Text -> SessionId
sidOf t = fromRight (error ("bad fixture session id: " <> T.unpack t)) (mkSessionId t)

meta :: Text -> Text -> Text -> Text -> Maybe Text -> SessionMeta
meta sid repo channel agent desc = SessionMeta
  { smId = sidOf sid
  , smProvider = "anthropic"
  , smModel = "claude-opus-4"
  , smChannel = channel
  , smParent = Nothing
  , smAgent = either (const Nothing) Just (mkAgentDefId agent)
  , smSystemOverride = Nothing
  , smAgentName = Nothing
  , smDescription = desc
  , smSealFrontMatter = True
  , smRepoUrl = if T.null repo then Nothing else Just repo
  , smMachine = Nothing
  , smRepoBranch = Nothing
  , smBranchedFrom = Nothing
  , smAgentChosen = False
  , smModelChosen = False
  , smCreatedAt = day "2026-03-01"
  , smLastActive = day "2026-03-10"
  }

fixtures :: [SessionMeta]
fixtures =
  [ meta "20260301-100000-001" "github.com/acme/api"  "cli"      "coder"    (Just "flaky auth test")
  , meta "20260301-100000-002" "github.com/acme/web"  "web"      "coder"    (Just "auth refactor")
  , meta "20260301-100000-003" "github.com/other/api" "telegram" "reviewer" (Just "database pool")
  , meta "20260301-100000-004" ""                     "signal"   "reviewer" (Just "no repo session")
  , meta "20260301-100000-005" "github.com/acme/api"  "cli"      "coder"    (Just "archived work")
  ]

ids :: [SessionMeta] -> [Text]
ids = map (sessionIdText . smId)

firstFixture :: SessionMeta
firstFixture = case fixtures of
  (m : _) -> m
  [] -> error "fixtures is empty"

neutral :: SearchFilters
neutral = defaultSearchFilters

childMeta :: Text -> SessionMeta
childMeta sid =
  (meta sid "" "agent" "" Nothing) { smParent = Just (sidOf "20260301-100000-001") }

archivedMeta :: Text -> SessionMeta
archivedMeta sid = (meta sid "github.com/acme/api" "cli" "coder" Nothing)
  { smLastActive = day "2026-01-01" }

isLeft :: Either a b -> Bool
isLeft = either (const True) (const False)

oneCase :: (String, SearchFilters, [Text]) -> Spec
oneCase (label, fs, expected) = describe label $
  it ("keeps " <> show expected) $
    ids (filter (matchesFilters [] fs) fixtures) `shouldBe` expected

searchObj :: [Pair] -> Value
searchObj extra = object
  (["action" .= ("search" :: Text), "query" .= ("q" :: Text)] <> extra)

spec :: Spec
spec = describe "SESSION_MANAGE search schema + filters (WU-4)" $ do

  describe "schema (DoD 1)" $ do
    it "parses every documented search field" $ do
      let v = object
            [ "action" .= ("search" :: Text)
            , "query" .= ("needle" :: Text)
            , "from" .= ("user" :: Text)
            , "sessions" .= (["20260301-100000-001"] :: [Text])
            , "repo" .= ("acme" :: Text)
            , "channel" .= ("cli" :: Text)
            , "agent" .= ("coder" :: Text)
            , "since" .= ("2026-03-01" :: Text)
            , "before" .= ("2026-03-31" :: Text)
            , "include_children" .= True
            , "limit" .= (7 :: Int)
            ]
      case parseSearchInput v of
        Left e -> expectationFailure (T.unpack e)
        Right si -> do
          ssiFrom si `shouldBe` FilterUser
          map sessionIdText (ssiSessions si) `shouldBe` ["20260301-100000-001"]
          ssiRepo si `shouldBe` Just "acme"
          ssiChannel si `shouldBe` Just "cli"
          ssiAgent si `shouldBe` Just "coder"
          fmap show (ssiSince si) `shouldBe` Just "2026-03-01 00:00:00 UTC"
          fmap show (ssiBefore si) `shouldBe` Just "2026-04-01 00:00:00 UTC"
          ssiIncludeChildren si `shouldBe` True
          ssiLimit si `shouldBe` 7

    it "defaults every optional field" $ do
      let v = object ["action" .= ("search" :: Text), "query" .= ("n" :: Text)]
      case parseSearchInput v of
        Left e -> expectationFailure (T.unpack e)
        Right si -> do
          ssiFrom si `shouldBe` FilterAny
          ssiSessions si `shouldBe` []
          ssiRepo si `shouldBe` Nothing
          ssiChannel si `shouldBe` Nothing
          ssiAgent si `shouldBe` Nothing
          ssiSince si `shouldBe` Nothing
          ssiBefore si `shouldBe` Nothing
          ssiIncludeChildren si `shouldBe` False
          ssiLimit si `shouldBe` 20

  describe "from rejects unknown values (DoD 2)" $ do
    it "accepts user, assistant and any" $
      mapM_ (\f -> authorizeManage (object
                [ "action" .= ("search" :: Text)
                , "query" .= ("q" :: Text)
                , "from" .= (f :: Text) ])
                `shouldBe` Right ())
            ["user", "assistant", "any"]

    it "REJECTS an unknown value rather than defaulting to any" $
      authorizeSearchInput (searchObj [ "from" .= ("human" :: Text) ])
        `shouldSatisfy` isLeft

  describe "malformed input rejects (DoD 3)" $ do
    it "rejects a malformed since date" $
      authorizeSearchInput (searchObj [ "since" .= ("last tuesday" :: Text) ])
        `shouldSatisfy` isLeft

    it "rejects a malformed before date" $
      authorizeSearchInput (searchObj [ "before" .= ("2026-13-45" :: Text) ])
        `shouldSatisfy` isLeft

    it "rejects a malformed sessions id" $
      authorizeSearchInput (searchObj [ "sessions" .= (["not a session id!"] :: [Text]) ])
        `shouldSatisfy` isLeft

    it "accepts a well-formed sessions id" $
      authorizeSearchInput (searchObj [ "sessions" .= (["20260301-100000-001"] :: [Text]) ])
        `shouldBe` Right ()

  -- -------------------------------------------------------------------------
  -- A WRONG-TYPED field must not silently mean "no restriction".
  --
  -- The dangerous shape: a model sends `sessions: "<id>"` (a string, not an
  -- array) or `from: 5`. Treating an unparseable value as absent turns a
  -- request to search ONE session into a search of the WHOLE store, and
  -- turns a request for human text into a search of everything — a silent
  -- widening in both cases. Absent and malformed must be distinguishable.
  -- -------------------------------------------------------------------------
  describe "wrong-typed fields reject rather than widening" $ do
    it "rejects sessions as a bare string" $
      authorizeSearchInput (searchObj [ "sessions" .= ("20260301-100000-001" :: Text) ])
        `shouldSatisfy` isLeft

    it "rejects sessions as an array of non-strings" $
      authorizeSearchInput (searchObj [ "sessions" .= ([1, 2] :: [Int]) ])
        `shouldSatisfy` isLeft

    it "rejects from as a number" $
      authorizeSearchInput (searchObj [ "from" .= (5 :: Int) ])
        `shouldSatisfy` isLeft

    it "rejects since as a number" $
      authorizeSearchInput (searchObj [ "since" .= (20260301 :: Int) ])
        `shouldSatisfy` isLeft

    it "still treats an ABSENT sessions field as no restriction" $
      case parseSearchInput (searchObj []) of
        Left e -> expectationFailure (T.unpack e)
        Right si -> ssiSessionsGiven si `shouldBe` False

  describe "limits (DoD 4)" $ do
    it "clamps limit below the floor" $
      fmap ssiLimit (parseSearchInput (searchObj [ "limit" .= (0 :: Int) ]))
        `shouldBe` Right 1

    it "clamps limit above the ceiling" $
      fmap ssiLimit (parseSearchInput (searchObj [ "limit" .= (999 :: Int) ]))
        `shouldBe` Right 50

    it "rejects a query longer than 500 characters" $
      authorizeSearchInput (object
        [ "action" .= ("search" :: Text)
        , "query" .= T.replicate 501 "x" ])
        `shouldSatisfy` isLeft

    it "accepts a query of exactly 500 characters" $
      authorizeSearchInput (object
        [ "action" .= ("search" :: Text)
        , "query" .= T.replicate 500 "x" ])
        `shouldBe` Right ()

  describe "each filter narrows (DoD 5)" $
    mapM_ oneCase
      [ ( "repo substring, case-insensitive"
        , neutral { sfRepo = Just "ACME" }
        , ["20260301-100000-001", "20260301-100000-002", "20260301-100000-005"] )
      , ( "channel, case-insensitive exact"
        , neutral { sfChannel = Just "TELEGRAM" }
        , ["20260301-100000-003"] )
      , ( "agent, bare id"
        , neutral { sfAgent = Just "reviewer" }
        , ["20260301-100000-003", "20260301-100000-004"] )
      , ( "since is inclusive of that day"
        , neutral { sfSince = Just (day "2026-03-10") }
        , ids fixtures )
      , ( "since one day later excludes everything"
        , neutral { sfSince = Just (day "2026-03-11") }
        , [] )
      , ( "before is exclusive of that day"
        , neutral { sfBefore = Just (day "2026-03-10") }
        , [] )
      , ( "before one day later includes everything"
        , neutral { sfBefore = Just (day "2026-03-11") }
        , ids fixtures )
      , ( "sessions narrows to exactly those ids"
        , neutral { sfSessions = [ sidOf "20260301-100000-002"
                                 , sidOf "20260301-100000-004" ]
                  , sfSessionsGiven = True }
        , ["20260301-100000-002", "20260301-100000-004"] )
      , ( "sessions: [] selects nothing"
        , neutral { sfSessions = [], sfSessionsGiven = True }
        , [] )
      ]

  describe "archived (removed)" $ do
    it "refuses a string, a boolean or a non-boolean archived value" $ do
      mapM_ (\v -> authorizeSearchInput (searchObj [ "archived" .= (v :: Text) ]) `shouldSatisfy` isLeft)
        ["active", "archived", "both", "sometimes"]
      mapM_ (\v -> authorizeSearchInput (searchObj [ "archived" .= v ]) `shouldSatisfy` isLeft)
        [True, False]

    it "refuses archived as a number" $
      authorizeSearchInput (searchObj [ "archived" .= (1 :: Int) ])
        `shouldSatisfy` isLeft

    it "names the removal in the refusal" $
      case parseSearchInput (searchObj [ "archived" .= ("both" :: Text) ]) of
        Right _ -> expectationFailure "expected the archived option to be refused"
        Left e -> e `shouldSatisfy` T.isInfixOf "archived option was removed"

  describe "include_children (DoD 7)" $ do
    it "defaults to false, which EXCLUDES a child id" $
      matchesFilters [] defaultSearchFilters (childMeta "20260301-100000-901")
        `shouldBe` False

    it "true ADMITS a child id" $
      matchesFilters [] (defaultSearchFilters { sfIncludeChildren = True })
        (childMeta "20260301-100000-901")
        `shouldBe` True

    it "an explicitly named child id is still invisible unless include_children" $
      matchesFilters []
        (defaultSearchFilters { sfSessions = [sidOf "20260301-100000-901"]
                              , sfSessionsGiven = True })
        (childMeta "20260301-100000-901")
        `shouldBe` False

    it "an explicitly named child id IS visible with include_children" $
      matchesFilters []
        (defaultSearchFilters { sfSessions = [sidOf "20260301-100000-901"]
                              , sfSessionsGiven = True
                              , sfIncludeChildren = True })
        (childMeta "20260301-100000-901")
        `shouldBe` True

  describe "sessions (DoD 8)" $ do
    it "admits a named session" $
      matchesFilters []
        (defaultSearchFilters { sfSessions = [sidOf "20260301-100000-005"]
                              , sfSessionsGiven = True })
        (archivedMeta "20260301-100000-005")
        `shouldBe` True

  describe "before includes the named day" $
    it "parses before=2026-03-10 as the START OF 2026-03-11" $
      fmap (fmap show . ssiBefore) (parseSearchInput (searchObj [ "before" .= ("2026-03-10" :: Text) ]))
        `shouldBe` Right (Just "2026-03-11 00:00:00 UTC")

  describe "lineage" $
    it "excludes a lineage session even when it is named in sessions" $
      matchesFilters [sidOf "20260301-100000-001"]
        (defaultSearchFilters { sfSessions = [sidOf "20260301-100000-001"]
                              , sfSessionsGiven = True })
        firstFixture
        `shouldBe` False
