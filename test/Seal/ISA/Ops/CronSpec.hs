{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.CronSpec (spec) where

import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text qualified as DT
import Data.Text (Text)
import Data.IORef
import Test.Hspec

import Seal.Core.Types (SessionId, mkSystemSessionId)
import Seal.ISA.Opcode
import Seal.ISA.Ops.Cron
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Cron.Store
import Seal.Cron.Types
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Logging.Logger (testSealLogger)

runTestApp :: App a -> IO a
runTestApp act = do
  logger <- testSealLogger
  env <- mkEnv logger defaultConfig
  runApp env act

sampleSession :: SessionId
sampleSession = mkSystemSessionId "test-cron"

spec :: Spec
spec = describe "Seal.ISA.Ops.Cron" $ do
  describe "CRON_MANAGE create" $ do
    it "creates a job with slugified id and returns next_fire" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Morning Review" :: Text)
        , "schedule" .= ("0 9 * * 1-5" :: Text)
        , "prompt" .= ("Review yesterday's commits" :: Text)
        ]))
      orIsError r `shouldBe` False
      case orParts r of
        [TrpText msg] -> msg `shouldSatisfy` isInText "morning-review"
        _ -> expectationFailure "expected TrpText"

    it "sets enabled=false by default" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test Job" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      jobs <- csList store False
      length jobs `shouldBe` 1
      cjEnabled (case jobs of (j:_) -> j; [] -> error "unreachable") `shouldBe` False

    it "deduplicates slug with numeric suffix" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
          createJob nm = runTestApp (opRun op localBackend (object
            [ "action" .= ("create" :: Text)
            , "name" .= (nm :: Text)
            , "schedule" .= ("0 9 * * *" :: Text)
            , "prompt" .= ("test" :: Text)
            ]))
      _ <- createJob "Daily Review"
      _ <- createJob "Daily Review"
      jobs <- csList store False
      length jobs `shouldBe` 2
      let ids = map (cronJobIdText . cjId) jobs
      ids `shouldContain` ["daily-review"]
      ids `shouldContain` ["daily-review-2"]

    it "rejects missing required fields" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        ]))
      orIsError r `shouldBe` True

  describe "CRON_MANAGE read" $ do
    it "reads an existing job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("read" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      orIsError r `shouldBe` False

    it "returns error for non-existent job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("read" :: Text)
        , "id" .= ("nonexistent" :: Text)
        ]))
      orIsError r `shouldBe` True

  describe "CRON_MANAGE list" $ do
    it "lists all jobs" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Job A" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("a" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("list" :: Text)
        ]))
      orIsError r `shouldBe` False

    it "lists empty store" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("list" :: Text)
        ]))
      orIsError r `shouldBe` False

  describe "CRON_MANAGE delete" $ do
    it "deletes an existing job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("delete" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      orIsError r `shouldBe` False

    it "delete is idempotent for non-existent job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("delete" :: Text)
        , "id" .= ("nonexistent" :: Text)
        ]))
      orIsError r `shouldBe` False

  describe "CRON_MANAGE enable/disable" $ do
    it "enables a disabled job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("enable" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      orIsError r `shouldBe` False
      jobs <- csList store True
      length jobs `shouldBe` 1

    it "disables an enabled job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        , "enabled" .= True
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("disable" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      orIsError r `shouldBe` False
      enabled <- csList store True
      length enabled `shouldBe` 0

  describe "CRON_MANAGE trigger" $ do
    it "returns error when no fire delegate" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("trigger" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      orIsError r `shouldBe` True

    it "fires via trigger when a fire delegate is wired" $ do
      store <- memoryCronStore
      fired <- newIORef ([] :: [Text])
      let delegate _job _now = do
            modifyIORef' fired (++ ["fired"])
            pure (Right (CronSessionStarted (mkSystemSessionId "cron-triggered")))
          op = cronManageOp (Just delegate) store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("trigger" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      orIsError r `shouldBe` False
      calls <- readIORef fired
      length calls `shouldBe` 1
      case orParts r of
        [TrpText msg] -> msg `shouldSatisfy` isInText "triggered"
        _ -> expectationFailure "expected TrpText"

  describe "CRON_MANAGE update" $ do
    it "updates schedule on existing job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("update" :: Text)
        , "id" .= ("test" :: Text)
        , "schedule" .= ("0 10 * * *" :: Text)
        ]))
      orIsError r `shouldBe` False
      mJob <- csRead store (case mkCronJobId "test" of Right j -> j; Left _ -> error "u")
      case mJob of
        Just job -> cronExprText (cjSchedule job) `shouldBe` "0 10 * * *"
        Nothing -> False `shouldBe` True

    it "returns error for non-existent job" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("update" :: Text)
        , "id" .= ("nonexistent" :: Text)
        , "schedule" .= ("0 10 * * *" :: Text)
        ]))
      orIsError r `shouldBe` True

  describe "CRON_MANAGE program schedules" $ do
    it "creates a program schedule with only a program (no prompt)" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Check mail" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "kind" .= ("program" :: Text)
        , "program" .= ("/usr/local/bin/check-mail" :: Text)
        , "args" .= ("--quiet -n 5" :: Text)
        , "workdir" .= ("~/work" :: Text)
        , "message_after" .= True
        ]))
      orIsError r `shouldBe` False
      jobs <- csList store False
      case jobs of
        [j] -> cjTask j `shouldBe`
          CtProgram (CronProgram "/usr/local/bin/check-mail" "--quiet -n 5" (Just "~/work") True "")
        other -> expectationFailure ("expected one job, got " <> show (length other))

    it "refuses a create with neither a prompt nor a program" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Bad" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        ]))
      orIsError r `shouldBe` True

    it "authorizes a program-only create" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
          input = object [ "action" .= ("create" :: Text)
                         , "name" .= ("Check mail" :: Text)
                         , "schedule" .= ("0 9 * * *" :: Text)
                         , "kind" .= ("program" :: Text)
                         , "program" .= ("/usr/local/bin/check-mail" :: Text) ]
      toAuthorize op input `shouldBe` Right ()

    it "reads a program schedule with its kind and program lines" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Check mail" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "kind" .= ("program" :: Text)
        , "program" .= ("/usr/local/bin/check-mail" :: Text)
        , "args" .= ("--quiet" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("read" :: Text)
        , "id" .= ("check-mail" :: Text)
        ]))
      case orParts r of
        [TrpText msg] -> do
          msg `shouldSatisfy` isInText "kind: program"
          msg `shouldSatisfy` isInText "program: /usr/local/bin/check-mail"
          msg `shouldSatisfy` isInText "args: --quiet"
          msg `shouldSatisfy` isInText "workdir: (home directory)"
          msg `shouldSatisfy` isInText "message_after: false"
          msg `shouldSatisfy` isInText "prompt: (none)"
        _ -> expectationFailure "expected TrpText"

    it "leaves a message schedule's read without the program lines" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("hello" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("read" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      case orParts r of
        [TrpText msg] -> do
          msg `shouldSatisfy` isInText "prompt: hello"
          msg `shouldSatisfy` not . isInText "program:"
          msg `shouldSatisfy` not . isInText "kind:"
        _ -> expectationFailure "expected TrpText"

    it "lists a program row with 'runs a program' and a kinds map" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Check mail" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "kind" .= ("program" :: Text)
        , "program" .= ("/usr/local/bin/check-mail" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("list" :: Text) ]))
      case orParts r of
        [TrpText msg] -> msg `shouldSatisfy` isInText "runs a program"
        _ -> expectationFailure "expected TrpText"
      case orRecorded r of
        A.Object o -> case KeyMap.lookup "kinds" o of
          Just _ -> pure ()
          Nothing -> expectationFailure "expected a kinds map"
        _ -> expectationFailure "expected an object"

    it "triggers a program schedule through the guarded fire" $ do
      store <- memoryCronStore
      started <- newIORef ([] :: [Text])
      let delegate _job _now = do
            modifyIORef' started (++ ["started"])
            pure (Right CronProgramStarted)
          op = cronManageOp (Just delegate) store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Check mail" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "kind" .= ("program" :: Text)
        , "program" .= ("/usr/local/bin/check-mail" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("trigger" :: Text)
        , "id" .= ("check-mail" :: Text)
        ]))
      orIsError r `shouldBe` False
      readIORef started `shouldReturn` ["started"]
      case orParts r of
        [TrpText msg] -> msg `shouldSatisfy` isInText "program '/usr/local/bin/check-mail'"
        _ -> expectationFailure "expected TrpText"
      -- A run row was recorded and left Running (the program is in flight).
      runs <- csListRuns store (case mkCronJobId "check-mail" of Right j -> j; Left _ -> error "u") 1
      case runs of
        (run:_) -> crStatus run `shouldBe` CrRunning
        [] -> expectationFailure "expected a run row"

    it "rejects an unknown kind" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "kind" .= ("shell" :: Text)
        , "prompt" .= ("x" :: Text)
        ]))
      orIsError r `shouldBe` True

  describe "CRON_MANAGE provider + model" $ do
    it "stores provider and model on create and echoes them on read" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        , "provider" .= ("anthropic" :: Text)
        , "model" .= ("claude-opus-4-8" :: Text)
        ]))
      mJob <- csRead store (case mkCronJobId "test" of Right j -> j; Left _ -> error "u")
      case mJob of
        Just job -> do
          cjProvider job `shouldBe` Just "anthropic"
          cjModel job `shouldBe` Just "claude-opus-4-8"
        Nothing -> expectationFailure "job not stored"
      -- `read` renders the job; the fields must be visible to the agent.
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("read" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      case orParts r of
        [TrpText msg] -> do
          msg `shouldSatisfy` isInText "provider: anthropic"
          msg `shouldSatisfy` isInText "model: claude-opus-4-8"
        _ -> expectationFailure "expected TrpText"

    it "omits provider and model from read when unset" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("read" :: Text)
        , "id" .= ("test" :: Text)
        ]))
      case orParts r of
        [TrpText msg] -> do
          msg `shouldSatisfy` isInText "provider: (configured default)"
          msg `shouldSatisfy` isInText "model: (configured default)"
        _ -> expectationFailure "expected TrpText"

    it "rejects an injection-shaped provider on create" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        , "provider" .= ("../seal" :: Text)
        ]))
      orIsError r `shouldBe` True

    it "sets provider and model on update" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("update" :: Text)
        , "id" .= ("test" :: Text)
        , "provider" .= ("ollama" :: Text)
        , "model" .= ("llama3.2" :: Text)
        ]))
      orIsError r `shouldBe` False
      mJob <- csRead store (case mkCronJobId "test" of Right j -> j; Left _ -> error "u")
      case mJob of
        Just job -> do
          cjProvider job `shouldBe` Just "ollama"
          cjModel job `shouldBe` Just "llama3.2"
        Nothing -> expectationFailure "job not stored"

    it "clears provider and model on update with an empty string" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        , "provider" .= ("anthropic" :: Text)
        , "model" .= ("claude-opus-4-8" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("update" :: Text)
        , "id" .= ("test" :: Text)
        , "provider" .= ("" :: Text)
        , "model" .= ("" :: Text)
        ]))
      orIsError r `shouldBe` False
      mJob <- csRead store (case mkCronJobId "test" of Right j -> j; Left _ -> error "u")
      case mJob of
        Just job -> do
          cjProvider job `shouldBe` Nothing
          cjModel job `shouldBe` Nothing
        Nothing -> expectationFailure "job not stored"

    it "rejects an injection-shaped provider on update" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
      _ <- runTestApp (opRun op localBackend (object
        [ "action" .= ("create" :: Text)
        , "name" .= ("Test" :: Text)
        , "schedule" .= ("0 9 * * *" :: Text)
        , "prompt" .= ("test" :: Text)
        ]))
      r <- runTestApp (opRun op localBackend (object
        [ "action" .= ("update" :: Text)
        , "id" .= ("test" :: Text)
        , "provider" .= ("../seal" :: Text)
        ]))
      orIsError r `shouldBe` True

    -- An update whose ONLY field is provider must pass the "at least one
    -- field to update" authorization check.
    it "authorizes an update whose only field is provider" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
          input = object [ "action" .= ("update" :: Text)
                         , "id" .= ("test" :: Text)
                         , "provider" .= ("ollama" :: Text) ]
      toAuthorize op input `shouldBe` Right ()

    it "still rejects an update with no fields at all" $ do
      store <- memoryCronStore
      let op = cronManageOp Nothing store sampleSession
          input = object [ "action" .= ("update" :: Text)
                         , "id" .= ("test" :: Text) ]
      toAuthorize op input `shouldSatisfy` isLeft'

isInText :: Text -> Text -> Bool
isInText needle haystack = needle `DT.isInfixOf` haystack

isLeft' :: Either a b -> Bool
isLeft' (Left _) = True
isLeft' (Right _) = False
