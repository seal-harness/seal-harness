{-# LANGUAGE OverloadedStrings #-}
module Seal.Problems.ModelSpec (spec) where

import Data.Aeson qualified as A
import Data.List (permutations)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set qualified as Set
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

  resolveSpec

  it "builds the same list whatever order the lines come in" $ property $
    forAll (resize 5 (listOf genOccurrence)) $ \occs ->
      let lists = map (Map.elems . _problemsState_problems . replayOccurrences) (take 24 (permutations occs))
      in case lists of
           [] -> True
           (x : _) -> all (== x) lists

-- | Resolve a problem by hand at @at@.
byHand :: Text -> UTCTime -> ProblemsState -> ProblemsState
byHand pid at = applyResolve (ResolveLine pid at ResolvedByPerson)

onlyProblem :: ProblemsState -> Problem
onlyProblem st = case problemsNewestFirst st of
  [p] -> p
  other -> error ("expected one problem, got " <> show (length other))

resolveSpec :: Spec
resolveSpec = describe "resolving" $ do
  it "marks a problem resolved and counts the line" $ do
    let st = replayOccurrences [sessionFailure "s1" "e1" 0 CauseNoSpace]
        p = onlyProblem st
        st' = byHand (_problem_id p) (addUTCTime 600 t0) st
    _problem_resolved (onlyProblem st') `shouldBe` Just (Resolution (addUTCTime 600 t0) ResolvedByPerson)
    _problemsState_version st' `shouldBe` 2
    map _problem_id (unresolvedNewestFirst st') `shouldBe` []
    map _problem_id (resolvedNewestFirst st') `shouldBe` [_problem_id p]

  it "changes nothing for an unknown problem" $ do
    let st = replayOccurrences [sessionFailure "s1" "e1" 0 CauseNoSpace]
    byHand "p_nothing_1" t0 st `shouldBe` st

  it "is the same whether a problem is resolved once or many times" $ property $
    forAll (resize 5 (listOf1 genOccurrence)) $ \occs -> forAll (choose (1, 4 :: Int)) $ \n ->
      let st = replayOccurrences occs
          at = addUTCTime 3600 t0
          single = foldr (\p -> byHand (_problem_id p) at) st (problemsNewestFirst st)
          resolveAll s = foldr (\p -> byHand (_problem_id p) (addUTCTime 60 at)) s (problemsNewestFirst st)
          many = foldl' (\s _ -> resolveAll s) single [1 .. n]
      in many == single && all (isJust . _problem_resolved) (problemsNewestFirst single)

  it "starts a new problem when the same failure happens after it was resolved" $ property $
    forAll genOccurrence $ \o -> forAll (resize 5 (listOf genOccurrence)) $ \occs -> forAll (choose (1, 1000 :: Int)) $ \later ->
      let st = replayOccurrences (o : occs)
          at = addUTCTime 3600 t0
          resolved = foldr (\p -> byHand (_problem_id p) at) st (problemsNewestFirst st)
          -- The same failure as one already resolved, from a new record.
          repeated = o { _occurrence_record = "again", _occurrence_at = addUTCTime (fromIntegral later) at }
          afterwards = applyOccurrence repeated resolved
          fresh = unresolvedNewestFirst afterwards
          earlier = Map.elems (_problemsState_problems resolved)
      in case fresh of
           [p] -> _problem_reopenedAfter p == Just at
                    && _problem_count p == 1
                    && _problem_id p `notElem` map _problem_id earlier
                    -- The resolved ones stay as they were.
                    && all (\q -> Map.lookup (_problem_id q) (_problemsState_problems afterwards) == Just q) earlier
           _ -> False

  it "counts a failure from before the resolve into the resolved problem" $ do
    let st = replayOccurrences [sessionFailure "s1" "e1" 0 CauseNoSpace]
        p = onlyProblem st
        st' = byHand (_problem_id p) (addUTCTime 600 t0) st
        late = applyOccurrence (sessionFailure "s1" "e2" 5 CauseNoSpace) st'
    map _problem_count (problemsNewestFirst late) `shouldBe` [2]
    unresolvedNewestFirst late `shouldBe` []

  it "reads back a resolve line, and a problems file line of either kind" $ do
    let l = ResolveLine "p_x_1" t0 ResolvedWorkedAgain
        o = sessionFailure "s1" "e1" 0 CauseNoSpace
    A.decode (A.encode l) `shouldBe` Just l
    A.decode (A.encode l) `shouldBe` Just (LineResolved l)
    A.decode (A.encode o) `shouldBe` Just (LineOccurred o)

  describe "when the same thing works again" $ do
    let providerFailure sid eid minutes cause provider =
          (sessionFailure sid eid minutes cause) { _occurrence_providerKey = Just (providerKeyOf provider) }
        workedAgain w at st = map _problem_id (problemsWorkedAgain w at st)
    it "picks the session's problems when a later turn there works" $ do
      let st = replayOccurrences [sessionFailure "s1" "e1" 0 CauseNoSpace, sessionFailure "s2" "e1" 0 CauseNoSpace]
          s1 = [ _problem_id p | p <- problemsNewestFirst st, _problemSource_id (_problem_source p) == "s1" ]
      workedAgain (WorkedInSession "s1") (addUTCTime 600 t0) st `shouldBe` s1
      -- Not one whose last failure is later than the turn that worked.
      workedAgain (WorkedInSession "s1") (addUTCTime (-60) t0) st `shouldBe` []

    it "picks a provider's failures anywhere when it works again, but not other failures" $ do
      let st = replayOccurrences
            [ providerFailure "s1" "e1" 0 CauseProviderKeyRejected "work-llm"
            , providerFailure "s2" "e1" 0 CauseProviderUnreachable "work-llm"
            , providerFailure "s3" "e1" 0 CauseProviderUnreachable "other-llm"
            , providerFailure "s4" "e1" 0 CauseNoSpace "work-llm" ]
          picked = [ _problemSource_id (_problem_source p)
                   | p <- problemsWorkedAgain (WorkedOnProvider (providerKeyOf "work-llm")) (addUTCTime 600 t0) st ]
      Set.fromList picked `shouldBe` Set.fromList ["s1", "s2"]

    it "picks a schedule's failures when a later run of the same schedule works" $ do
      let job = nightly t0
          o = turnOccurrence (Just job) StartedSchedule "s1" "e1" t0 (failureOf CauseProviderTimeout)
          st = replayOccurrences [o]
      length (workedAgain (WorkedInSchedule "nightly" t0) (addUTCTime 60 t0) st) `shouldBe` 1
      -- A new schedule that reuses the id is a different schedule.
      workedAgain (WorkedInSchedule "nightly" (addUTCTime 1 t0)) (addUTCTime 60 t0) st `shouldBe` []

    it "never picks a resolved problem" $ do
      let st = replayOccurrences [sessionFailure "s1" "e1" 0 CauseNoSpace]
          st' = byHand (_problem_id (onlyProblem st)) (addUTCTime 60 t0) st
      workedAgain (WorkedInSession "s1") (addUTCTime 600 t0) st' `shouldBe` []

genOccurrence :: Gen Occurrence
genOccurrence = do
  -- A source record always says the same thing, as on disk.
  i <- choose (0, 5 :: Int)
  let sid = if even i then "s1" else "s2"
      cause = if i < 3 then CauseNoSpace else CauseProviderTimeout
  pure (sessionFailure sid (T.pack ("e" <> show i)) (i `mod` 2) cause)
