{-# LANGUAGE OverloadedStrings #-}
module Seal.Problems.ModelSpec (spec) where

import Data.Aeson qualified as A
import Data.List (permutations)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Test.Hspec
import Test.QuickCheck

import Seal.Core.ChannelKind (ChannelKind (..))
import Seal.Cron.Types (CronJob (..), CronRun (..), CronRunStatus (..))
import Seal.Cron.Types qualified as Cron
import Seal.Core.Types (SessionId, mkSessionId)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Problems.Model
import Seal.Security.Scrub (scrubDetail, scrubbedText)
import Seal.Transcript.TurnFailure (FailureCause (..), TurnFailure (..), classifyProviderError)

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 11 1) 0

failureOf :: FailureCause -> TurnFailure
failureOf c = TurnFailure { tfHeadline = "h", tfCause = c, tfRef = "abcd1234" }

nightly :: UTCTime -> CronJob
nightly created = case Cron.mkCronJobId "nightly" of
  Left e -> error (T.unpack e)
  Right jid -> CronJob
    { cjId = jid, cjName = "nightly", cjSchedule = sched, cjTimezone = Nothing
    , cjPrompt = "p", cjAgentDefId = Nothing, cjProvider = Nothing, cjModel = Nothing
    , cjEnabled = True, cjOneShot = False, cjCreatedAt = created, cjUpdatedAt = created
    , cjLastFire = Nothing, cjRunCount = 0, cjConsecutiveFailures = 0 }
  where
    sched = case Cron.mkCronExpr "0 3 * * *" of
      Right e -> e
      Left e -> error (T.unpack e)

sidOf :: Text -> SessionId
sidOf t = either (error . T.unpack) id (mkSessionId t)

sessionFailure :: Text -> Text -> Int -> FailureCause -> Occurrence
sessionFailure sid eid minutes c =
  turnOccurrence Nothing StartedWeb sid eid (addUTCTime (fromIntegral minutes * 60) t0) (failureOf c)

spec :: Spec
spec = describe "Seal.Problems.Model" $ do
  it "groups two failures of one schedule into one problem that happened twice" $ do
    let job = nightly t0
        night n eid = turnOccurrence (Just job) StartedSchedule ("s" <> eid) eid
          (addUTCTime (n * 86400) t0) (failureOf CauseProviderTimeout)
        st = replayOccurrences [night 1 "e1", night 2 "e2"]
    case problemsNewestFirst st of
      [p] -> do
        _problem_count p `shouldBe` 2
        _problemSource_kind (_problem_source p) `shouldBe` SourceSchedule
        _problem_entryId p `shouldBe` Just "e2"
        _problem_firstAt p `shouldBe` addUTCTime 86400 t0
      other -> expectationFailure ("expected one problem, got " <> show (length other))

  it "keeps a new schedule that reuses a deleted one's id apart from it" $ do
    let old = turnOccurrence (Just (nightly t0)) StartedSchedule "s1" "e1" t0 (failureOf CauseNoSpace)
        new = turnOccurrence (Just (nightly (addUTCTime 3600 t0))) StartedSchedule "s2" "e2"
                (addUTCTime 7200 t0) (failureOf CauseNoSpace)
    length (problemsNewestFirst (replayOccurrences [old, new])) `shouldBe` 2

  it "counts a source record once" $ do
    let o = sessionFailure "s1" "e1" 0 CauseNoSpace
        st = replayOccurrences [o, o { _occurrence_imported = True }]
    _problemsState_version st `shouldBe` 1
    map _problem_count (problemsNewestFirst st) `shouldBe` [1]

  it "drops an internal error's type name from its code" $
    problemCodeWire (turnFailureCode (CauseOther "IOError")) `shouldBe` "other"

  it "records a run that could not start, or was cut off, but not one whose turn failed" $ do
    let job = nightly t0
        run sid err = CronRun { crJobId = cjId job, crSessionId = sid, crStartedAt = t0
                              , crEndedAt = Just t0, crStatus = CrFailed, crError = Just err, crChangeId = Nothing }
        code = fmap _occurrence_code
    code (runOccurrence "cut off" job (run "" "no deps")) `shouldBe` Just ScheduleStartFailed
    code (runOccurrence "cut off" job (run "s1" "cut off")) `shouldBe` Just ScheduleInterrupted
    code (runOccurrence "cut off" job (run "s1" "Turn failed")) `shouldBe` Nothing
    code (runOccurrence "cut off" job ((run "" "x") { crStatus = CrCompleted })) `shouldBe` Nothing

  it "says how a turn was started only from what is recorded" $ do
    startedByFor True (Just Web) "web" `shouldBe` StartedSchedule
    startedByFor False (Just Web) "web" `shouldBe` StartedWeb
    startedByFor False (Just Telegram) "telegram" `shouldBe` StartedChannel
    startedByFor False Nothing "bg" `shouldBe` StartedBackground
    startedByFor False Nothing "web" `shouldBe` StartedUnknown

  it "records a scheduled turn's failure against its schedule, and no entry when none was saved" $ do
    let meta = SessionMeta (sidOf "s1") "ollama" "m" "cron" Nothing Nothing Nothing
                 Nothing Nothing True Nothing Nothing Nothing t0 t0
        notice saved = TurnFailureNotice
          { _turnFailureNotice_meta = meta, _turnFailureNotice_source = Nothing
          , _turnFailureNotice_entryId = "e1", _turnFailureNotice_at = t0
          , _turnFailureNotice_saved = saved, _turnFailureNotice_failure = failureOf CauseNoSpace
          , _turnFailureNotice_detail = Nothing }
        o = noticeOccurrence (Just (nightly t0)) (notice True)
    _problemSource_kind (_occurrence_source o) `shouldBe` SourceSchedule
    _occurrence_startedBy o `shouldBe` StartedSchedule
    _occurrence_entryId o `shouldBe` Just "e1"
    _occurrence_providerType o `shouldBe` Just "ollama"
    _occurrence_entryId (noticeOccurrence Nothing (notice False)) `shouldBe` Nothing
    _problemSource_kind (_occurrence_source (noticeOccurrence Nothing (notice True))) `shouldBe` SourceSession

  it "keeps a reported failure's cleaned detail on its occurrence and problem" $ do
    let meta = SessionMeta (sidOf "s1") "openai" "m" "web" Nothing Nothing Nothing
                 Nothing Nothing True Nothing Nothing Nothing t0 t0
        detail = scrubDetail (Just ["KEY-123456"]) "HTTP 400: unknown field stream_options (KEY-123456)"
        notice at d = TurnFailureNotice
          { _turnFailureNotice_meta = meta, _turnFailureNotice_source = Nothing
          , _turnFailureNotice_entryId = "e" <> T.pack (show at), _turnFailureNotice_at = addUTCTime at t0
          , _turnFailureNotice_saved = True, _turnFailureNotice_failure = failureOf CauseProviderError
          , _turnFailureNotice_detail = d }
        o = noticeOccurrence Nothing (notice 0 (Just detail))
    fmap scrubbedText (_occurrence_detail o)
      `shouldBe` Just "HTTP 400: unknown field stream_options ([redacted])"
    -- The newest occurrence's detail is the problem's.
    let st = replayOccurrences [o, noticeOccurrence Nothing (notice 60 Nothing)]
    map _problem_detail (problemsNewestFirst st) `shouldBe` [Nothing]
    let st' = replayOccurrences [noticeOccurrence Nothing (notice (-60) Nothing), o]
    map _problem_detail (problemsNewestFirst st') `shouldBe` [Just detail]

  it "reads back a line with a detail, and an older line without one" $ do
    let o = (sessionFailure "s1" "e1" 3 CauseProviderError)
              { _occurrence_detail = Just (scrubDetail (Just []) "HTTP 400: Bearer abcdef123456 bad") }
    A.decode (A.encode o) `shouldBe` Just o
    let bare = sessionFailure "s1" "e1" 3 CauseProviderError
    A.encode bare `shouldSatisfy` (not . T.isInfixOf "detail" . T.pack . show)
    fmap _occurrence_detail (A.decode (A.encode bare) :: Maybe Occurrence) `shouldBe` Just Nothing

  it "names a built-in provider by its type and any other provider custom" $ do
    providerTypeOf "ollama-cloud" `shouldBe` "ollama-cloud"
    providerTypeOf "my-work-llm" `shouldBe` "custom"

  it "reads back every line it writes" $ do
    let o = sessionFailure "s1" "e1" 3 CauseProviderRateLimited
    A.decode (A.encode o) `shouldBe` Just o

  it "never puts provider text into a code or headline" $ property $
    forAll (T.pack <$> resize 40 arbitrary) $ \junk ->
      let marker = "MARKER" <> junk
          c = turnFailureCode (classifyProviderError marker)
      in not (marker `T.isInfixOf` (problemCodeWire c <> problemHeadline c))

  it "builds the same list whatever order the lines come in" $ property $
    forAll (resize 5 (listOf genOccurrence)) $ \occs ->
      let lists = map (Map.elems . _problemsState_problems . replayOccurrences) (take 24 (permutations occs))
      in case lists of
           [] -> True
           (x : _) -> all (== x) lists

genOccurrence :: Gen Occurrence
genOccurrence = do
  -- A source record always says the same thing, as on disk.
  i <- choose (0, 5 :: Int)
  let sid = if even i then "s1" else "s2"
      cause = if i < 3 then CauseNoSpace else CauseProviderTimeout
  pure (sessionFailure sid (T.pack ("e" <> show i)) (i `mod` 2) cause)
