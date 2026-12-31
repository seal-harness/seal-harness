{-# LANGUAGE OverloadedStrings #-}
module Seal.Cron.TypesSpec (spec) where

import Data.Aeson (Value (..), decode, encode, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Char (isAsciiLower, isDigit)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.Hspec
import Test.QuickCheck

import Seal.Cron.Types
import Seal.TestHelpers.Arbitrary ()

-- | QuickCheck generator for valid CronJobId characters.
newtype ValidJobIdText = ValidJobIdText Text
  deriving stock (Eq, Show)

instance Arbitrary ValidJobIdText where
  arbitrary = do
    n <- choose (1, 32)
    chars <- vectorOf n (elements (['a'..'z'] ++ ['0'..'9'] ++ "-"))
    pure (ValidJobIdText (T.pack (dropWhile (== '-') chars)))

spec :: Spec
spec = do
  describe "mkCronJobId" $ do
    it "accepts valid ids" $ do
      mkCronJobId "morning-review" `shouldBe` Right (CronJobId "morning-review")
      mkCronJobId "job-1" `shouldBe` Right (CronJobId "job-1")
      mkCronJobId "a" `shouldBe` Right (CronJobId "a")

    it "rejects empty" $
      mkCronJobId "" `shouldSatisfy` isLeft

    it "rejects too long (>64 chars)" $ do
      let longId = T.replicate 65 "a"
      mkCronJobId longId `shouldSatisfy` isLeft

    it "rejects leading dash" $
      mkCronJobId "-job" `shouldSatisfy` isLeft

    it "rejects invalid chars (uppercase, slashes, dots)" $ do
      mkCronJobId "Job" `shouldSatisfy` isLeft
      mkCronJobId "job/id" `shouldSatisfy` isLeft
      mkCronJobId "job.id" `shouldSatisfy` isLeft
      mkCronJobId "job test" `shouldSatisfy` isLeft
      mkCronJobId "../seal" `shouldSatisfy` isLeft

    it "accepts max length (64 chars)" $ do
      let maxId = T.replicate 64 "a"
      mkCronJobId maxId `shouldBe` Right (CronJobId maxId)

  describe "mkCronExpr" $ do
    it "accepts valid 5-field cron expressions" $ do
      mkCronExpr "0 9 * * 1-5" `shouldSatisfy` isRight
      mkCronExpr "*/5 * * * *" `shouldSatisfy` isRight
      mkCronExpr "0 0 1 1 *" `shouldSatisfy` isRight
      mkCronExpr "30 2 * * *" `shouldSatisfy` isRight
      mkCronExpr "0,30 * * * *" `shouldSatisfy` isRight

    it "rejects empty" $
      mkCronExpr "" `shouldSatisfy` isLeft

    it "rejects invalid expressions" $ do
      mkCronExpr "* * * *" `shouldSatisfy` isLeft
      mkCronExpr "* * * * * *" `shouldSatisfy` isLeft
      mkCronExpr "99 * * * *" `shouldSatisfy` isLeft
      mkCronExpr "* 99 * * *" `shouldSatisfy` isLeft
      mkCronExpr "abc * * * *" `shouldSatisfy` isLeft

  describe "mkCronTimeZone" $ do
    it "accepts valid IANA timezones" $ do
      mkCronTimeZone "America/New_York" `shouldSatisfy` isRight
      mkCronTimeZone "Europe/London" `shouldSatisfy` isRight
      mkCronTimeZone "Asia/Tokyo" `shouldSatisfy` isRight
      mkCronTimeZone "US/Pacific" `shouldSatisfy` isRight
      mkCronTimeZone "America/Argentina/Buenos_Aires" `shouldSatisfy` isRight

    it "rejects empty" $
      mkCronTimeZone "" `shouldSatisfy` isLeft

    it "rejects invalid format" $ do
      mkCronTimeZone "UTC" `shouldSatisfy` isLeft
      mkCronTimeZone "New_York" `shouldSatisfy` isLeft
      mkCronTimeZone "/" `shouldSatisfy` isLeft
      mkCronTimeZone "America/" `shouldSatisfy` isLeft

  describe "slugify" $ do
    it "converts to lowercase" $
      slugify "Morning Review" `shouldBe` "morning-review"

    it "replaces non-alphanumeric with dashes" $ do
      slugify "daily code review!" `shouldBe` "daily-code-review"
      slugify "job_1" `shouldBe` "job-1"

    it "collapses consecutive dashes" $
      slugify "a   b" `shouldBe` "a-b"

    it "strips leading/trailing dashes" $
      slugify "---test---" `shouldBe` "test"

    it "truncates to 32 chars" $ do
      let longName = T.replicate 50 "a"
          result = slugify longName
      T.length result `shouldBe` 32

    it "returns 'job' for empty or all-special-chars input" $ do
      slugify "" `shouldBe` "job"
      slugify "!!!" `shouldBe` "job"
      slugify "---" `shouldBe` "job"

    it "is deterministic" $
      slugify "Daily Code Review" `shouldBe` slugify "Daily Code Review"

  describe "computeNextFire" $ do
    it "computes next fire for every-minute schedule" $ do
      let expr = case mkCronExpr "* * * * *" of Right e -> e; Left _ -> error "unreachable"
          refTime = UTCTime (fromGregorian 2026 10 14) (secondsToDiffTime 0)
      result <- computeNextFire expr Nothing refTime
      case result of
        Just nextFire -> nextFire `shouldBe` UTCTime (fromGregorian 2026 10 14) (secondsToDiffTime 60)
        Nothing -> expectationFailure "expected Just, got Nothing"

    it "computes next fire for daily 9am schedule" $ do
      let expr = case mkCronExpr "0 9 * * *" of Right e -> e; Left _ -> error "unreachable"
          refTime = UTCTime (fromGregorian 2026 10 14) (secondsToDiffTime (8 * 3600))
      result <- computeNextFire expr Nothing refTime
      case result of
        Just nextFire -> do
          utctDay nextFire `shouldBe` fromGregorian 2026 10 14
          floor (utctDayTime nextFire) `shouldBe` (9 * 3600 :: Int)
        Nothing -> expectationFailure "expected Just, got Nothing"

    it "computes next fire for weekday schedule (skips weekend)" $ do
      let expr = case mkCronExpr "0 9 * * 1-5" of Right e -> e; Left _ -> error "unreachable"
          refTime = UTCTime (fromGregorian 2026 10 17) (secondsToDiffTime 0)
      result <- computeNextFire expr Nothing refTime
      case result of
        Just nextFire -> do
          utctDay nextFire `shouldBe` fromGregorian 2026 10 19
          floor (utctDayTime nextFire) `shouldBe` (9 * 3600 :: Int)
        Nothing -> expectationFailure "expected Just, got Nothing"

  describe "ToJSON/FromJSON round-trip" $ do
    it "CronJobId round-trips via object" $ do
      let cid = case mkCronJobId "test-job" of Right c -> c; Left _ -> error "unreachable"
      let jsonStr = encode (object ["id" .= cronJobIdText cid])
      decode jsonStr `shouldBe` Just cid

    it "CronExpr round-trips via text" $ do
      let expr = case mkCronExpr "0 9 * * 1-5" of Right e -> e; Left _ -> error "unreachable"
      decode (encode expr) `shouldBe` Just expr

    it "CronRunStatus round-trips" $ do
      decode (encode CrPending) `shouldBe` Just CrPending
      decode (encode CrRunning) `shouldBe` Just CrRunning
      decode (encode CrCompleted) `shouldBe` Just CrCompleted
      decode (encode CrFailed) `shouldBe` Just CrFailed

  describe "QuickCheck properties" $ do
    it "CronJobId round-trip: mkCronJobId (cronJobIdText id) == Right id" $
      property $ \(ValidJobIdText t) ->
        case mkCronJobId t of
          Right cid -> mkCronJobId (cronJobIdText cid) == Right cid
          Left _ -> True  -- generated text might not be valid; skip

    it "CronJobId is path-safe (no slashes, dots, or ..)" $
      property $ \(ValidJobIdText t) ->
        case mkCronJobId t of
          Right cid ->
            let txt = cronJobIdText cid
            in not ("/" `T.isInfixOf` txt)
               && not ("." `T.isInfixOf` txt)
               && not (".." `T.isInfixOf` txt)
          Left _ -> True

    it "slugify is deterministic" $
      property $ \(name :: Text) -> slugify name == slugify name

    it "slugify result contains only [a-z0-9-] or is 'job'" $
      property $ \(name :: Text) ->
        let result = slugify name
        in result == "job" || T.all (\c -> isAsciiLower c || isDigit c || c == '-') result

    it "slugify result is at most 32 chars" $
      property $ \(name :: Text) -> T.length (slugify name) <= 32

  describe "CronJob provider + model" $ do
    it "round-trips provider and model through encode/decode" $ do
      let job = sampleJob { cjProvider = Just "anthropic"
                          , cjModel = Just "claude-opus-4-8" }
      case decode (encode job) :: Maybe CronJob of
        Nothing -> expectationFailure "job did not decode"
        Just back -> do
          cjProvider back `shouldBe` Just "anthropic"
          cjModel back `shouldBe` Just "claude-opus-4-8"

    it "round-trips absent provider and model as Nothing" $ do
      let job = sampleJob { cjProvider = Nothing, cjModel = Nothing }
      case decode (encode job) :: Maybe CronJob of
        Nothing -> expectationFailure "job did not decode"
        Just back -> do
          cjProvider back `shouldBe` Nothing
          cjModel back `shouldBe` Nothing

    -- Backward compatibility: a job file written by the previous build has
    -- none of the new keys. `.:?` must make it decode with both fields unset
    -- rather than failing the whole job (which would silently drop it from
    -- the schedule).
    it "decodes a job written before the fields existed" $ do
      let legacy = object
            [ "id" .= ("legacy-job" :: Text)
            , "name" .= ("Legacy" :: Text)
            , "schedule" .= ("0 9 * * *" :: Text)
            , "prompt" .= ("do things" :: Text)
            , "enabled" .= False
            , "one_shot" .= False
            , "created_at" .= sampleTime
            , "updated_at" .= sampleTime
            , "run_count" .= (0 :: Int)
            ]
      case decode (encode legacy) :: Maybe CronJob of
        Nothing -> expectationFailure "legacy job did not decode"
        Just back -> do
          cjProvider back `shouldBe` Nothing
          cjModel back `shouldBe` Nothing
          cjAgentDefId back `shouldBe` Nothing

    -- ---- CronTask / CronProgram (a schedule that runs a program) ----

  describe "CronTask / CronProgram" $ do
    it "a message job round-trips as CtMessage with its prompt" $ do
      case decode (encode sampleJob) :: Maybe CronJob of
        Nothing -> expectationFailure "message job did not decode"
        Just back -> cjTask back `shouldBe` CtMessage "do things"

    it "a program job round-trips whole" $ do
      case decode (encode programJob) :: Maybe CronJob of
        Nothing -> expectationFailure "program job did not decode"
        Just back -> cjTask back `shouldBe` cjTask programJob

    it "a message job is written with kind=message, prompt and the four program keys" $ do
      case decode (encode sampleJob) :: Maybe Value of
        Nothing -> expectationFailure "message job did not encode"
        Just (Object o) -> do
          KM.lookup "kind" o `shouldBe` Just (String "message")
          KM.lookup "prompt" o `shouldBe` Just (String "do things")
          KM.member "program" o `shouldBe` True
          KM.member "args" o `shouldBe` True
          KM.member "workdir" o `shouldBe` True
          KM.member "message_after" o `shouldBe` True
        Just other -> expectationFailure ("expected an object, got " <> show other)

    it "a pre-change job file (no kind, prompt present) decodes as CtMessage" $ do
      let legacy = object
            [ "id" .= ("legacy-job" :: Text)
            , "name" .= ("Legacy" :: Text)
            , "schedule" .= ("0 9 * * *" :: Text)
            , "prompt" .= ("do things" :: Text)
            , "enabled" .= False
            , "one_shot" .= False
            , "created_at" .= sampleTime
            , "updated_at" .= sampleTime
            , "run_count" .= (0 :: Int)
            ]
      case decode (encode legacy) :: Maybe CronJob of
        Nothing -> expectationFailure "legacy job did not decode"
        Just back -> cjTask back `shouldBe` CtMessage "do things"

    it "decodes kind=program from a flat object" $ do
      let v = object
            [ "id" .= ("prog" :: Text)
            , "name" .= ("Prog" :: Text)
            , "schedule" .= ("* * * * *" :: Text)
            , "kind" .= ("program" :: Text)
            , "prompt" .= ("" :: Text)
            , "program" .= ("/usr/bin/true" :: Text)
            , "args" .= ("a b" :: Text)
            , "workdir" .= (Nothing :: Maybe Text)
            , "message_after" .= False
            , "enabled" .= True
            , "one_shot" .= False
            , "created_at" .= sampleTime
            , "updated_at" .= sampleTime
            , "run_count" .= (0 :: Int)
            ]
      case decode (encode v) :: Maybe CronJob of
        Nothing -> expectationFailure "program job did not decode"
        Just back -> cjTask back `shouldBe`
          CtProgram CronProgram
            { cpProgram = "/usr/bin/true", cpArgs = "a b"
            , cpWorkdir = Nothing, cpMessageAfter = False, cpMessage = "" }

    it "a program job with no prompt, args, workdir or message_after keys decodes with defaults" $ do
      let v = object
            [ "id" .= ("prog" :: Text)
            , "name" .= ("Prog" :: Text)
            , "schedule" .= ("* * * * *" :: Text)
            , "kind" .= ("program" :: Text)
            , "program" .= ("/usr/bin/true" :: Text)
            , "enabled" .= True
            , "one_shot" .= False
            , "created_at" .= sampleTime
            , "updated_at" .= sampleTime
            , "run_count" .= (0 :: Int)
            ]
      case decode (encode v) :: Maybe CronJob of
        Nothing -> expectationFailure "program job did not decode"
        Just back -> case cjTask back of
          CtProgram p -> do
            cpArgs p `shouldBe` ""
            cpWorkdir p `shouldBe` Nothing
            cpMessageAfter p `shouldBe` False
          other -> expectationFailure ("expected CtProgram, got " <> show other)

    it "an unknown kind is refused" $ do
      let v = object
            [ "id" .= ("prog" :: Text)
            , "name" .= ("Prog" :: Text)
            , "schedule" .= ("* * * * *" :: Text)
            , "kind" .= ("nonsense" :: Text)
            , "prompt" .= ("x" :: Text)
            , "enabled" .= True
            , "one_shot" .= False
            , "created_at" .= sampleTime
            , "updated_at" .= sampleTime
            , "run_count" .= (0 :: Int)
            ]
      (decode (encode v) :: Maybe CronJob) `shouldBe` Nothing

  describe "CronRun output fields" $ do
    it "round-trips output and output_chars" $ do
      let run = sampleRun { crOutput = Just "hi", crOutputChars = Just 2 }
      case decode (encode run) :: Maybe CronRun of
        Nothing -> expectationFailure "run did not decode"
        Just back -> do
          crOutput back `shouldBe` Just "hi"
          crOutputChars back `shouldBe` Just 2

    it "decodes a run row written before the output fields existed" $ do
      let legacy = object
            [ "job_id" .= ("sample-job" :: Text)
            , "session_id" .= ("" :: Text)
            , "started_at" .= sampleTime
            , "ended_at" .= (Nothing :: Maybe UTCTime)
            , "status" .= ("completed" :: Text)
            , "error" .= (Nothing :: Maybe Text)
            ]
      case decode (encode legacy) :: Maybe CronRun of
        Nothing -> expectationFailure "legacy run did not decode"
        Just back -> do
          crOutput back `shouldBe` Nothing
          crOutputChars back `shouldBe` Nothing

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

sampleJob :: CronJob
sampleJob = CronJob
  { cjId = case mkCronJobId "sample-job" of
      Right j -> j
      Left _  -> error "unreachable"
  , cjName = "Sample"
  , cjSchedule = case mkCronExpr "0 9 * * *" of
      Right e -> e
      Left _  -> error "unreachable"
  , cjTimezone = Nothing
  , cjTask = CtMessage "do things"
  , cjAgentDefId = Nothing
  , cjProvider = Nothing
  , cjModel = Nothing
  , cjEnabled = False
  , cjOneShot = False
  , cjCreatedAt = sampleTime
  , cjUpdatedAt = sampleTime
  , cjLastFire = Nothing
  , cjRunCount = 0
  , cjConsecutiveFailures = 0
  }

programJob :: CronJob
programJob = sampleJob
  { cjTask = CtProgram CronProgram
      { cpProgram = "~/bin/check-mail"
      , cpArgs = "--newest 5"
      , cpWorkdir = Just "/tmp"
      , cpMessageAfter = True
      , cpMessage = "look at this"
      }
  }

sampleRun :: CronRun
sampleRun = CronRun
  { crJobId = cjId sampleJob
  , crSessionId = ""
  , crStartedAt = sampleTime
  , crEndedAt = Nothing
  , crStatus = CrCompleted
  , crError = Nothing
  , crOutput = Nothing
  , crOutputChars = Nothing
  }

-- | A fixed reference time for the round-trip fixtures.
sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 10 14) (secondsToDiffTime 0)

isLeft :: Either a b -> Bool
isLeft (Left _) = True
isLeft (Right _) = False

isRight :: Either a b -> Bool
isRight (Right _) = True
isRight (Left _) = False
