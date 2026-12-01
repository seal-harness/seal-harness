{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.ProblemsSpec (spec) where

import Control.Monad (forM_)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Set qualified as Set
import Data.Aeson (Value (..))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import System.Directory (createDirectoryIfMissing, getFileSize)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Config.Paths (SealPaths (..))
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.StreamBroker (BrokerEvent (..), failedSessions, newStreamBroker, subscribe)
import Seal.Cron.Store (memoryCronStore)
import Seal.Gateway.Problems
import Network.HTTP.Types (statusCode)
import Seal.Gateway.AccessControl (RequestCaller (..))
import Seal.Problems (ProblemsHandle, openProblems, problemsLogPath, readProblemsState, recordOccurrence, resolveWorkedAgain)
import Seal.Problems.Model
import Seal.Security.Scrub (scrubDetail)
import Seal.Transcript.TurnFailure (FailureCause (..), TurnFailure (..), classifyProviderError)

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 11 1) 0

pathsIn :: FilePath -> SealPaths
pathsIn dir = SealPaths
  { spHome = dir, spState = dir </> "state", spConfig = dir </> "config"
  , spKeys = dir </> "keys", spCache = dir </> "cache" }

-- | One failure in its own session, @minutes@ after t0.
failureIn :: Text -> Int -> Occurrence
failureIn sid minutes = turnOccurrence Nothing StartedWeb sid "e1"
  (addUTCTime (fromIntegral minutes * 60) t0)
  TurnFailure { tfHeadline = "h", tfCause = CauseNoSpace, tfRef = "r" }

withProblems :: [Occurrence] -> (SealPaths -> ProblemsHandle -> IO a) -> IO a
withProblems occs act = withSystemTempDirectory "gw-problems" $ \dir -> do
  let paths = pathsIn dir
  h <- openProblems (problemsLogPath paths) (\_ -> pure ())
  forM_ occs (recordOccurrence h)
  act paths h

list :: SealPaths -> ProblemsHandle -> [(ByteString, Maybe ByteString)] -> IO Value
list paths h qs = do
  store <- memoryCronStore
  r <- handleProblemsList h paths store qs
  either (fail . T.unpack) pure r

field :: Text -> Value -> Maybe Value
field k (Object o) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

ids :: Value -> [Text]
ids v = case field "items" v of
  Just (Array xs) -> [ t | x <- foldr (:) [] xs, Just (String t) <- [field "id" x] ]
  _ -> []

spec :: Spec
spec = describe "Seal.Gateway.Problems" $ do
  it "returns only problems after since, counts them, and saves nothing" $
    withProblems [failureIn "s1" 0, failureIn "s2" 10, failureIn "s3" 20] $ \paths h -> do
      size <- getFileSize (problemsLogPath paths)
      v <- list paths h [("since", Just (TE.encodeUtf8 "2026-11-01T00:05:00Z"))]
      length (ids v) `shouldBe` 2
      (field "counts" v >>= field "unresolvedSince") `shouldBe` Just (Number 2)
      (field "counts" v >>= field "unresolved") `shouldBe` Just (Number 3)
      getFileSize (problemsLogPath paths) `shouldReturn` size

  it "pages with before through every problem once, newest first" $
    withProblems [ failureIn (T.pack ("s" <> show i)) (i `div` 2) | i <- [1 .. 5 :: Int] ] $ \paths h -> do
      let go cursor acc = do
            v <- list paths h (("limit", Just "2") : maybe [] (\c -> [("before", Just (TE.encodeUtf8 c))]) cursor)
            case field "nextBefore" v of
              Just (String c) -> go (Just c) (acc <> ids v)
              _ -> pure (acc <> ids v)
      all' <- go Nothing []
      everything <- ids <$> list paths h []
      all' `shouldBe` everything
      length all' `shouldBe` 5

  it "with limit=0 returns the version, counts and sources only" $
    withProblems [failureIn "s1" 0] $ \paths h -> do
      v <- list paths h [("limit", Just "0")]
      field "items" v `shouldBe` Nothing
      field "version" v `shouldBe` Just (Number 1)
      field "sources" v `shouldBe` Just (A.toJSON ["session", "schedule" :: Text])

  it "marks a problem whose session is gone as unavailable" $
    withProblems [failureIn "gone" 0, failureIn "here" 1] $ \paths h -> do
      createDirectoryIfMissing True (spState paths </> "sessions" </> "here")
      v <- list paths h []
      let avail = case field "items" v of
            Just (Array xs) -> [ (field "id" x, field "source" x >>= field "available") | x <- foldr (:) [] xs ]
            _ -> []
      map snd avail `shouldBe` [Just (Bool True), Just (Bool False)]

  it "sends approved fields only: no agent, no model, the provider as a type" $
    withProblems [(failureIn "s1" 0) { _occurrence_providerType = Just "custom" }] $ \paths h -> do
      v <- list paths h []
      case field "items" v of
        Just (Array xs) -> forM_ xs $ \x -> do
          let keys = case x of
                Object o -> map Key.toText (KeyMap.keys o)
                _ -> []
          Set.fromList keys `shouldBe` Set.fromList
            [ "id", "state", "source", "cause", "startedBy", "firstAt", "lastAt", "count"
            , "sessionId", "entryId", "ref", "providerType", "detail", "resolved", "reopenedAfter" ]
          field "providerType" x `shouldBe` Just (String "custom")
        other -> expectationFailure ("no items: " <> show other)

  it "serves a problem's cleaned detail, and null when it has none" $
    withProblems
      [ (failureIn "s1" 0) { _occurrence_detail = Just (scrubDetail (Just ["TOPSECRET1"]) "HTTP 400: stream_options TOPSECRET1") }
      , failureIn "s2" 1 ] $ \paths h -> do
        v <- list paths h []
        let details = case field "items" v of
              Just (Array xs) -> [ field "detail" x | x <- foldr (:) [] xs ]
              _ -> []
        details `shouldBe` [Just Null, Just (String "HTTP 400: stream_options [redacted]")]

  it "refuses a query it can't read" $ do
    parseListQuery [("limit", Just "500")] `shouldSatisfy` either (const True) (const False)
    parseListQuery [("state", Just "open")] `shouldSatisfy` either (const True) (const False)
    parseListQuery [("before", Just "junk")] `shouldSatisfy` either (const True) (const False)

  it "never carries a failure's own text" $ property $
    forAll (T.pack <$> resize 30 arbitrary) $ \junk -> ioProperty $ do
      let marker = "MARKER" <> T.filter (/= '|') junk
          failure = TurnFailure { tfHeadline = marker, tfCause = classifyProviderError marker, tfRef = "r" }
          o = turnOccurrence Nothing StartedWeb "s1" "e1" t0 failure
      withProblems [o] $ \paths h -> do
        v <- list paths h []
        pure (not (marker `T.isInfixOf` TE.decodeUtf8 (BL.toStrict (A.encode v))))

  it "tells every browser about a saved change with only the version and counts" $
    withSystemTempDirectory "gw-problems" $ \dir -> do
      broker <- newStreamBroker 8
      events <- newIORef []
      let other = either (error . T.unpack) id (mkSessionId "elsewhere")
      _ <- subscribe broker other (\e -> modifyIORef' events (e :)) (pure ())
      h <- openProblems (problemsLogPath (pathsIn dir)) (announceProblems broker)
      _ <- recordOccurrence h (failureIn "s1" 0)
      _ <- recordOccurrence h (failureIn "s1" 0)
      got <- readIORef events
      [ v | BeProblems v <- got ] `shouldBe`
        [ A.object [ "type" A..= ("problems" :: Text), "version" A..= (1 :: Int)
                   , "counts" A..= A.object [ "unresolved" A..= (1 :: Int), "resolved" A..= (0 :: Int) ] ] ]
      -- Which sessions show as failed follows their last turn, not this list.
      failedSessions broker `shouldReturn` Set.empty

  describe "resolving" $ do
    let resolveAs caller paths h pid = do
          store <- memoryCronStore
          (st, v) <- handleProblemResolve h paths store caller pid (addUTCTime 3600 t0)
          pure (statusCode st, v)
        firstId paths h = do
          v <- list paths h []
          case ids v of
            (pid : _) -> pure pid
            [] -> fail "no problem listed"
    it "lets a signed-in person, or the local app with access control off, resolve" $
      forM_ [CallerSignedIn, CallerLocalOpen] $ \caller ->
        withProblems [failureIn "s1" 0] $ \paths h -> do
          pid <- firstId paths h
          (code, v) <- resolveAs caller paths h pid
          code `shouldBe` 200
          field "already" v `shouldBe` Just (Bool False)
          (field "item" v >>= field "resolved" >>= field "how") `shouldBe` Just (String "marked")
          ids <$> list paths h [] `shouldReturn` []
          ids <$> list paths h [("state", Just "resolved")] `shouldReturn` [pid]
          (field "counts" <$> list paths h [("limit", Just "0")]) `shouldReturn`
            Just (A.object [ "unresolved" A..= (0 :: Int), "resolved" A..= (1 :: Int) ])

    it "answers a second resolve with the first one, not an error" $
      withProblems [failureIn "s1" 0] $ \paths h -> do
        pid <- firstId paths h
        _ <- resolveAs CallerSignedIn paths h pid
        (code, v) <- resolveAs CallerSignedIn paths h pid
        code `shouldBe` 200
        field "already" v `shouldBe` Just (Bool True)

    it "refuses a service token or an unknown caller with a clear code, and saves nothing" $
      forM_ [CallerService, CallerUnknown] $ \caller ->
        withProblems [failureIn "s1" 0] $ \paths h -> do
          pid <- firstId paths h
          size <- getFileSize (problemsLogPath paths)
          (code, v) <- resolveAs caller paths h pid
          code `shouldBe` 403
          field "code" v `shouldBe` Just (String "person_required")
          getFileSize (problemsLogPath paths) `shouldReturn` size

    it "says when there is no such problem" $
      withProblems [failureIn "s1" 0] $ \paths h -> do
        (code, _) <- resolveAs CallerSignedIn paths h "p_unknown_1"
        code `shouldBe` 404

    it "says how a problem was resolved and when a new one happened again after it" $
      withProblems [failureIn "s1" 0] $ \paths h -> do
        _ <- resolveWorkedAgain h [WorkedInSession "s1"] (addUTCTime 600 t0)
        _ <- recordOccurrence h ((failureIn "s1" 20) { _occurrence_record = "again" })
        un <- list paths h []
        res <- list paths h [("state", Just "resolved")]
        let firstItem v = case field "items" v of
              Just (Array xs) | (x : _) <- foldr (:) [] xs -> Just x
              _ -> Nothing
        (firstItem un >>= field "reopenedAfter") `shouldBe` Just (A.toJSON (addUTCTime 600 t0))
        (firstItem res >>= field "resolved" >>= field "how") `shouldBe` Just (String "worked-again")
        (firstItem res >>= field "resolved" >>= field "at") `shouldBe` Just (A.toJSON (addUTCTime 600 t0))
        st <- readProblemsState h
        _problemsState_version st `shouldBe` 3

    it "sends the resolved count in the live frame" $
      withSystemTempDirectory "gw-problems" $ \dir -> do
        broker <- newStreamBroker 8
        events <- newIORef []
        let other = either (error . T.unpack) id (mkSessionId "elsewhere")
        _ <- subscribe broker other (\e -> modifyIORef' events (e :)) (pure ())
        h <- openProblems (problemsLogPath (pathsIn dir)) (announceProblems broker)
        _ <- recordOccurrence h (failureIn "s1" 0)
        _ <- resolveWorkedAgain h [WorkedInSession "s1"] (addUTCTime 60 t0)
        got <- readIORef events
        take 1 [ v | BeProblems v <- got ] `shouldBe`
          [ A.object [ "type" A..= ("problems" :: Text), "version" A..= (2 :: Int)
                     , "counts" A..= A.object [ "unresolved" A..= (0 :: Int), "resolved" A..= (1 :: Int) ] ] ]
