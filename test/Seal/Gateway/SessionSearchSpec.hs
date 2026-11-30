{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Gateway.SessionSearchSpec (spec) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BC
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Data.Vector qualified as V
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Config.Paths (SealPaths (..), sessionConversationPath, sessionDir)
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)
import Seal.Gateway.SessionSearch
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..))
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Search (inMemorySessionSearchBackend)
import Seal.Session.Store (newSessionMeta, saveSessionMeta)
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)

mkPaths :: FilePath -> SealPaths
mkPaths root = SealPaths
  { spHome = root, spConfig = root </> "config"
  , spState = root </> "state", spKeys = root </> "keys"
  , spCache = root </> "cache"
  }

seed :: SealPaths -> SessionId -> [(Role, Text)] -> IO ()
seed paths sid msgs = do
  createDirectoryIfMissing True (sessionDir paths sid)
  writeFile (sessionConversationPath paths sid) $ T.unpack $ T.concat
    [ TE.decodeUtf8 (encodeConvLine (ConvLine (Message r [CbText t]))) <> "\n" | (r, t) <- msgs ]

-- | A saved session with a fixed id, last active @ago@ seconds before a fixed time.
session :: SealPaths -> Text -> Int -> IO SessionMeta
session paths sidTxt ago = do
  base <- newSessionMeta paths "anthropic" "m" "web" Nothing
  sid <- either (fail . T.unpack) pure (mkSessionId sidTxt)
  let at = addUTCTime (fromIntegral (negate ago)) (UTCTime (fromGregorian 2026 7 1) 0)
      meta = base { smId = sid, smCreatedAt = at, smLastActive = at }
  saveSessionMeta paths meta
  pure meta

request :: Text -> Int -> SearchRequest
request q n = SearchRequest { _searchRequest_query = q, _searchRequest_limit = n }

field :: Text -> Value -> Maybe Value
field k (Object o) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

results :: Value -> [Value]
results (Array xs) = V.toList xs
results _ = []

sessionIdOf :: Value -> Maybe Value
sessionIdOf r = field "session" r >>= field "id"

spec :: Spec
spec = describe "Seal.Gateway.SessionSearch" $ do
  describe "parseSearchRequest" $ do
    it "reads the text and the limit" $
      parseSearchRequest [("q", Just "  deploy key "), ("limit", Just "5")]
        `shouldBe` Right (request "deploy key" 5)

    it "defaults the limit and clamps it into range" $ do
      parseSearchRequest [("q", Just "x")] `shouldBe` Right (request "x" defaultLimit)
      parseSearchRequest [("q", Just "x"), ("limit", Just "9999")] `shouldBe` Right (request "x" maxLimit)
      parseSearchRequest [("q", Just "x"), ("limit", Just "0")] `shouldBe` Right (request "x" 1)
      parseSearchRequest [("q", Just "x"), ("limit", Just "-3")] `shouldBe` Right (request "x" defaultLimit)
      parseSearchRequest [("q", Just "x"), ("limit", Just "ten")] `shouldBe` Right (request "x" defaultLimit)

    it "treats a missing or blank text as an empty search" $ do
      parseSearchRequest [] `shouldBe` Right (request "" defaultLimit)
      parseSearchRequest [("q", Nothing)] `shouldBe` Right (request "" defaultLimit)

    it "turns control characters into spaces" $
      parseSearchRequest [("q", Just "a\nb\tc")] `shouldBe` Right (request "a b c" defaultLimit)

    it "refuses a text longer than the bound" $ do
      parseSearchRequest [("q", Just (BC.replicate maxQueryLength 'a'))]
        `shouldBe` Right (request (T.replicate maxQueryLength "a") defaultLimit)
      parseSearchRequest [("q", Just (BC.replicate (maxQueryLength + 1) 'a'))]
        `shouldSatisfy` either (const True) (const False)

  describe "excerptAround" $ do
    it "keeps the words around the match on one line, marking cuts" $ do
      let text = T.replicate 30 "lorem " <> "the Deploy\nkey sits here" <> T.replicate 30 " ipsum"
          e = excerptAround "deploy key" text
      e `shouldSatisfy` T.isInfixOf "the Deploy key sits here"
      e `shouldSatisfy` T.isPrefixOf "\x2026"
      e `shouldSatisfy` T.isSuffixOf "\x2026"

    it "is the whole text when it is short" $
      excerptAround "b" "a b c" `shouldBe` "a b c"

    it "starts at the beginning when there is no match" $
      excerptAround "zzz" (T.replicate 200 "a") `shouldBe` T.replicate 120 "a" <> "\x2026"

    it "always contains a match that is in the text, and stays short" $
      property $ forAll (choose (0, 300)) $ \pre -> forAll (choose (0, 300)) $ \post ->
        let e = excerptAround "Needle" (T.replicate pre "x" <> "nEEDLE" <> T.replicate post "y")
        in T.isInfixOf "nEEDLE" e && T.length e <= 122

  describe "runSessionSearch" $ do
    it "finds sessions by message text, open before archived, newest first, with an excerpt" $
      withSystemTempDirectory "seal-search" $ \tmp -> do
        let paths = mkPaths tmp
        older <- session paths "20260701-115000-001" 60
        newer <- session paths "20260701-115900-002" 0
        other <- session paths "20260701-115930-003" 0
        seed paths (smId older) [(User, "hello"), (Assistant, "the unicorn is in the stable")]
        seed paths (smId newer) [(User, "where is the Unicorn?")]
        seed paths (smId other) [(User, "nothing to see")]
        out <- runSessionSearch inMemorySessionSearchBackend paths (request "unicorn" 10)
        map sessionIdOf (results out)
          `shouldBe` map (Just . String . sessionIdText . smId) [newer, older]
        map (field "excerpt") (results out)
          `shouldBe` [Just "where is the Unicorn?", Just "the unicorn is in the stable"]
        map (field "archived") (results out) `shouldBe` [Just (Bool False), Just (Bool False)]

    it "returns at most the limit, and nothing for an empty text" $
      withSystemTempDirectory "seal-search" $ \tmp -> do
        let paths = mkPaths tmp
        a <- session paths "20260701-115000-001" 0
        b <- session paths "20260701-115000-002" 0
        seed paths (smId a) [(User, "same words")]
        seed paths (smId b) [(User, "same words")]
        out <- runSessionSearch inMemorySessionSearchBackend paths (request "same" 1)
        length (results out) `shouldBe` 1
        empty <- runSessionSearch inMemorySessionSearchBackend paths (request "" 10)
        results empty `shouldBe` []
