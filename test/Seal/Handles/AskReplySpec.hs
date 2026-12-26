{-# LANGUAGE OverloadedStrings #-}
module Seal.Handles.AskReplySpec (spec) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Either (isLeft)
import Data.List (nub, uncons)
import Data.Text (Text)
import qualified Data.Text as T
import Test.Hspec
import Test.QuickCheck

import Seal.Core.Types (mkSessionId)
import qualified Seal.Core.Types as CT (SessionId)
import Seal.Handles.AskReply
  ( ApprovalScope (..), AskOutcome (..), AskReply (..), askHuman, askIdText
  , AskKind (..), askGate, parseGateReply, gateDeliveryWord
  , cancelAsk, cancelSessionAsks, deliverAnswer, deliverNextAnswer, lookupAsk
  , newAskReplyStore, parseAskId, pendingForSession
  , QuestionOption (..), validateOptions
  , askHumanWithOptions, PendingQuestionInfo (..), AskId (..)
  , deliverNextAnswerResolved, deliverNextAnswerResolvedAny
  , deliverNextAnswerResolvedId, resolveOptionIndex )

-- | A valid UUID v4 text for tests that need a pre-known id (not minted).
dummyUuidText :: Text
dummyUuidText = "12345678-1234-4234-8234-123456789012"

-- | Extract the first pending question (id, text) from a non-empty list,
-- failing the test if the list is empty.
firstPending :: [PendingQuestionInfo] -> (AskId, Text)
firstPending ps = case uncons ps of
  Just (info, _) -> (pqiId info, pqiQuestion info)
  Nothing -> error "firstPending: empty list (test invariant violation)"

-- | Safe session-id construction for tests (the literal is known-valid).
testSid :: Text -> CT.SessionId
testSid t = case mkSessionId t of
  Right s -> s
  Left _ -> error ("testSid: invalid session id " <> show t)

spec :: Spec
spec = describe "Seal.Handles.AskReply" $ do
  let sid = testSid "test-session"
      sid2 = testSid "other-session"

  describe "askHuman / deliverAnswer roundtrip" $ do
    it "blocks until the answer is delivered, then returns Right answer" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHuman store sid "what is 2+2?" (\_qid -> pure ())
        putMVar done r
      threadDelay 10000
      ps <- pendingForSession store sid
      length ps `shouldBe` 1
      let (qid, question) = firstPending ps
      question `shouldBe` "what is 2+2?"
      accepted <- deliverAnswer store qid (AskReply ScopeOnce "4")
      accepted `shouldBe` True
      result <- takeMVar done
      result `shouldBe` Right "4"

    it "fires the notify callback with the AskId before blocking" $ do
      store <- newAskReplyStore 0
      notifiedRef <- newIORef (Nothing :: Maybe Text)
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid "notify me?" (writeIORef notifiedRef . Just . askIdText)
        putMVar done ()
      threadDelay 10000
      mNotified <- readIORef notifiedRef
      mNotified `shouldSatisfy` \case Just _ -> True; Nothing -> False
      case mNotified of
        Just qidText -> do
          Right qid <- pure (parseAskId qidText)
          _ <- deliverAnswer store qid (AskReply ScopeOnce "ok")
          takeMVar done
        Nothing -> pure ()  -- unreachable: asserted above

  describe "deliverAnswer idempotency" $ do
    it "rejects a second answer to the same question (returns False)" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHuman store sid "once?" (\_ -> pure ())
        putMVar done r
      threadDelay 10000
      ps <- pendingForSession store sid
      let (qid, _) = firstPending ps
      first <- deliverAnswer store qid (AskReply ScopeOnce "first")
      first `shouldBe` True
      second <- deliverAnswer store qid (AskReply ScopeOnce "second")
      second `shouldBe` False
      result <- takeMVar done
      result `shouldBe` Right "first"

    it "returns False for an unknown ask id" $ do
      store <- newAskReplyStore 0
      Right qid <- pure (parseAskId dummyUuidText)
      accepted <- deliverAnswer store qid (AskReply ScopeOnce "anything")
      accepted `shouldBe` False

  describe "timeout" $ do
    it "returns Left AoTimedOut when no answer arrives within the timeout" $ do
      store <- newAskReplyStore 50000  -- 50ms
      r <- askHuman store sid "slow?" (\_ -> pure ())
      r `shouldBe` Left AoTimedOut

    it "returns Right answer when the answer arrives before the timeout" $ do
      store <- newAskReplyStore 1000000  -- 1s
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHuman store sid "fast?" (\_ -> pure ())
        putMVar done r
      threadDelay 10000
      ps <- pendingForSession store sid
      let (qid, _) = firstPending ps
      _ <- deliverAnswer store qid (AskReply ScopeOnce "here")
      result <- takeMVar done
      result `shouldBe` Right "here"

  describe "stranded ask reaping" $ do
    -- A blocking ASK_HUMAN parks its turn on the answer slot. If that turn's
    -- thread dies for any reason OTHER than an orderly answer -- async
    -- exception, turn abort, server shutdown racing the wait -- the entry
    -- 'askHumanCore' inserted must not survive. Otherwise
    -- GET /api/sessions/:id/questions keeps returning a question no turn is
    -- waiting on, and the web UI re-renders an already-resolved question on
    -- every visit to the session (session 20261201-130310-284).
    it "removes the pending entry when the waiting thread is killed" $ do
      store <- newAskReplyStore 0
      started <- newEmptyMVar
      tid <- forkIO $ do
        -- Announce that the ask is registered, then block forever on it.
        _ <- askHuman store sid "nobody will answer?" (\_qid -> putMVar started ())
        pure ()
      takeMVar started
      ps <- pendingForSession store sid
      length ps `shouldBe` 1
      killThread tid
      -- The waiter is gone; the ask must be too.
      deadline <- newIORef (0 :: Int)
      let settle = do
            n <- readIORef deadline
            ps' <- pendingForSession store sid
            case ps' of
              [] -> pure ()
              _
                | n >= 100 -> length ps' `shouldBe` 0
                | otherwise -> do
                    writeIORef deadline (n + 1)
                    threadDelay 1000
                    settle
      settle

  describe "cancelAsk" $ do
    it "unblocks the waiting thread with Left AoCancelled" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHuman store sid "cancel me?" (\_ -> pure ())
        putMVar done r
      threadDelay 10000
      ps <- pendingForSession store sid
      let (qid, _) = firstPending ps
      cancelled <- cancelAsk store qid
      cancelled `shouldBe` True
      result <- takeMVar done
      result `shouldBe` Left AoCancelled

    it "returns False for an unknown ask id" $ do
      store <- newAskReplyStore 0
      Right qid <- pure (parseAskId dummyUuidText)
      cancelled <- cancelAsk store qid
      cancelled `shouldBe` False

  describe "cancelSessionAsks" $ do
    it "cancels all pending questions for a session" $ do
      store <- newAskReplyStore 0
      done1 <- newEmptyMVar
      done2 <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHuman store sid "q1?" (\_ -> pure ())
        putMVar done1 r
      _ <- forkIO $ do
        r <- askHuman store sid "q2?" (\_ -> pure ())
        putMVar done2 r
      threadDelay 10000
      ps <- pendingForSession store sid
      length ps `shouldBe` 2
      cancelSessionAsks store sid
      r1 <- takeMVar done1
      r2 <- takeMVar done2
      r1 `shouldBe` Left AoCancelled
      r2 `shouldBe` Left AoCancelled
      afterCancel <- pendingForSession store sid
      afterCancel `shouldBe` []

    it "does not affect other sessions" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid2 "other?" (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      cancelSessionAsks store sid
      ps <- pendingForSession store sid2
      length ps `shouldBe` 1
      -- Clean up: cancel sid2's question so the forked thread unblocks.
      cancelSessionAsks store sid2
      takeMVar done

  describe "deliverNextAnswer (FIFO inbox-driven delivery)" $ do
    it "delivers to the oldest pending question first" $ do
      store <- newAskReplyStore 0
      done1 <- newEmptyMVar
      done2 <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHuman store sid "first?" (\_ -> pure ())
        putMVar done1 r
      threadDelay 10000
      _ <- forkIO $ do
        r <- askHuman store sid "second?" (\_ -> pure ())
        putMVar done2 r
      threadDelay 10000
      delivered <- deliverNextAnswer store sid "answer-to-first"
      delivered `shouldBe` True
      r1 <- takeMVar done1
      r1 `shouldBe` Right "answer-to-first"
      delivered2 <- deliverNextAnswer store sid "answer-to-second"
      delivered2 `shouldBe` True
      r2 <- takeMVar done2
      r2 `shouldBe` Right "answer-to-second"

    it "returns False when no question is pending (unsolicited message)" $ do
      store <- newAskReplyStore 0
      delivered <- deliverNextAnswer store sid "unsolicited"
      delivered `shouldBe` False

    it "only delivers to the matching session" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid "mine?" (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      delivered <- deliverNextAnswer store sid2 "wrong session"
      delivered `shouldBe` False
      ps <- pendingForSession store sid
      length ps `shouldBe` 1
      delivered2 <- deliverNextAnswer store sid "right session"
      delivered2 `shouldBe` True
      takeMVar done

  describe "pendingForSession" $ do
    it "lists all pending questions for the session" $ do
      store <- newAskReplyStore 0
      d1 <- newEmptyMVar
      d2 <- newEmptyMVar
      d3 <- newEmptyMVar
      -- Three concurrent asks; their createdAt ordering reflects the
      -- registration order (each thread registers before blocking). The
      -- delays (20ms each) ensure the timestamps are far enough apart that
      -- the sortByCreatedAt is deterministic.
      _ <- forkIO $ do _r <- askHuman store sid "q1?" (\_ -> pure ()); putMVar d1 ()
      threadDelay 20000
      _ <- forkIO $ do _r <- askHuman store sid "q2?" (\_ -> pure ()); putMVar d2 ()
      threadDelay 20000
      _ <- forkIO $ do _r <- askHuman store sid "q3?" (\_ -> pure ()); putMVar d3 ()
      threadDelay 20000
      ps <- pendingForSession store sid
      length ps `shouldBe` 3
      -- The questions are all present (the exact order depends on
      -- getCurrentTime resolution; the FIFO delivery test covers ordering
      -- via deliverNextAnswer which is the real consumer).
      map pqiQuestion ps `shouldMatchList` ["q1?", "q2?", "q3?"]
      cancelSessionAsks store sid
      _ <- takeMVar d1 :: IO ()
      _ <- takeMVar d2 :: IO ()
      _ <- takeMVar d3 :: IO ()
      pure ()

  describe "lookupAsk" $ do
    it "returns the session + question for a pending id" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid "lookup?" (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      ps <- pendingForSession store sid
      let (qid, _) = firstPending ps
      mLookup <- lookupAsk store qid
      mLookup `shouldBe` Just (sid, "lookup?")
      _ <- cancelAsk store qid
      takeMVar done

    it "returns Nothing after the question is answered" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid "answered?" (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      ps <- pendingForSession store sid
      let (qid, _) = firstPending ps
      _ <- deliverAnswer store qid (AskReply ScopeOnce "yes")
      takeMVar done
      mLookup <- lookupAsk store qid
      mLookup `shouldBe` Nothing

  describe "parseAskId / askIdText" $ do
    it "round-trips a minted AskId" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid "roundtrip?" (putMVar done . askIdText)
        pure ()
      qidText <- takeMVar done
      Right qid <- pure (parseAskId qidText)
      askIdText qid `shouldBe` qidText

    it "rejects a non-UUID text" $ do
      parseAskId "not-a-uuid" `shouldBe` Left "invalid AskId: not-a-uuid"

    it "rejects an empty string" $ do
      parseAskId "" `shouldBe` Left "invalid AskId: "

  describe "askHumanWithOptions" $ do
    it "registers a pending ask with options surfacing in pendingForSession" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      let opts = [ QuestionOption "main" "the default branch"
                 , QuestionOption "develop" "the integration branch"
                 ]
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      ps <- pendingForSession store sid
      length ps `shouldBe` 1
      case ps of
        [info] -> do
          pqiQuestion info `shouldBe` "which branch?"
          pqiOptions info `shouldBe` opts
          _cancelled <- cancelAsk store (pqiId info)
          pure ()
        _ -> error "expected exactly one pending ask"
      takeMVar done

  describe "QuestionOption validation" $ do
    let genLabel = do
          n <- chooseInt (1, 64)
          chars <- vectorOf n (elements (['a'..'z'] ++ ['A'..'Z'] ++ ['0'..'9'] ++ "-_/."))
          pure (T.pack chars)
        genDesc = do
          chars <- listOf (elements (['a'..'z'] ++ " "))
          pure (T.pack chars)
        genOption = QuestionOption <$> genLabel <*> genDesc
        genOptions = chooseInt (1, 8) >>= \n -> vectorOf n genOption
        genUniqueOptions = genOptions `suchThat` \opts ->
          let labels = map qoLabel opts in length labels == length (nub labels)

    it "accepts a valid non-empty list of unique-label options" $
      property $ forAll genUniqueOptions $ \opts ->
        validateOptions opts == Right opts

    it "rejects an empty list" $
      validateOptions [] `shouldBe` Left "options must be non-empty"

    it "rejects a list longer than 8" $ do
      let opts = [QuestionOption (T.pack ("l" <> show n)) "" | n <- [1 :: Int .. 9]]
      validateOptions opts `shouldSatisfy` isLeft

    it "rejects an empty label" $
      validateOptions [QuestionOption "" "desc"] `shouldSatisfy` isLeft

    it "rejects a label exceeding 64 bytes" $ do
      let longLabel = T.replicate 65 "x"
      validateOptions [QuestionOption longLabel ""] `shouldSatisfy` isLeft

    it "rejects a label whose UTF-8 encoding exceeds 64 bytes (non-ASCII)" $ do
      let longUnicode = T.replicate 33 "é"
      validateOptions [QuestionOption longUnicode ""] `shouldSatisfy` isLeft

    it "rejects duplicate labels (case-sensitive)" $
      validateOptions
        [ QuestionOption "main" "first"
        , QuestionOption "main" "second"
        ]
        `shouldSatisfy` isLeft

    it "rejects a description exceeding 200 chars" $ do
      let longDesc = T.replicate 201 "d"
      validateOptions [QuestionOption "ok" longDesc] `shouldSatisfy` isLeft

  describe "resolveOptionIndex" $ do
    let opts = [ QuestionOption "main" "", QuestionOption "develop" "" ]
    it "resolves a leading-zero number to its option" $
      resolveOptionIndex "01" opts `shouldBe` "main"
    it "leaves zero, huge digits and out-of-range unchanged" $ do
      let huge = T.replicate 100 "9"
      resolveOptionIndex "00" opts `shouldBe` "00"
      resolveOptionIndex huge opts `shouldBe` huge
      resolveOptionIndex "99" opts `shouldBe` "99"
      resolveOptionIndex "my answer" opts `shouldBe` "my answer"

  describe "deliverNextAnswerResolved (FIFO + numeric resolution)" $ do
    let opts = [ QuestionOption "main" "the default branch"
               , QuestionOption "develop" "the integration branch"
               , QuestionOption "release" "the release branch"
               ]

    it "resolves a 1-based numeric index to the option label" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done r
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolved store sid "2"
      accepted `shouldBe` True
      delivered `shouldBe` "develop"
      r <- takeMVar done
      r `shouldBe` Right "develop"

    it "resolves ' 2 ' (whitespace) to the 2nd label after T.strip" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done r
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolved store sid " 2 "
      accepted `shouldBe` True
      delivered `shouldBe` "develop"

    it "resolves '02' (leading zero) to the 2nd label" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolved store sid "02"
      accepted `shouldBe` True
      delivered `shouldBe` "develop"
      takeMVar done

    it "delivers an out-of-range number as-is ('Other')" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolved store sid "99"
      accepted `shouldBe` True
      delivered `shouldBe` "99"
      takeMVar done

    it "delivers non-numeric text as-is ('Other')" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolved store sid "my custom answer"
      accepted `shouldBe` True
      delivered `shouldBe` "my custom answer"
      takeMVar done

    it "delivers text as-is when the ask has no options (open-ended)" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHuman store sid "open?" (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolved store sid "anything"
      accepted `shouldBe` True
      delivered `shouldBe` "anything"
      takeMVar done

    it "returns (body, False) when no question is pending" $ do
      store <- newAskReplyStore 0
      (delivered, accepted) <- deliverNextAnswerResolved store sid "2"
      accepted `shouldBe` False
      delivered `shouldBe` "2"

    -- The gateway's POST /send path resolves a plain reply in one
    -- transaction AND needs the id of the question it answered, so it can
    -- broadcast ask_resolved (dismissing the question in the web UI).
    -- Reading the id first and delivering second would reintroduce the
    -- TOCTOU race the resolved-delivery design exists to remove.
    it "deliverNextAnswerResolvedId returns the id of the ask it answered" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askHumanWithOptions store sid "which branch?" opts
               (\_ -> putMVar registered ())
        putMVar done r
      takeMVar registered
      pendingBefore <- pendingForSession store sid
      mAnswered <- deliverNextAnswerResolvedId store sid "2"
      case mAnswered of
        Just (qid, delivered, accepted) -> do
          accepted `shouldBe` True
          delivered `shouldBe` "develop"
          -- The returned id is the question that was pending.
          map pqiId pendingBefore `shouldBe` [qid]
        Nothing ->
          expectationFailure "expected the pending ask to be resolved"
      takeMVar done `shouldReturn` Right "develop"

    it "deliverNextAnswerResolvedId returns Nothing when nothing is pending" $ do
      store <- newAskReplyStore 0
      deliverNextAnswerResolvedId store sid "2" `shouldReturn` Nothing

  describe "deliverNextAnswerResolvedAny (session-agnostic FIFO + numeric resolution)" $ do
    let opts = [ QuestionOption "main" "default"
               , QuestionOption "develop" "integration"
               ]

    it "resolves a numeric index across all sessions (session-agnostic)" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "which branch?" opts (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolvedAny store "1"
      accepted `shouldBe` True
      delivered `shouldBe` "main"
      takeMVar done

    it "delivers non-numeric text as-is across all sessions" $ do
      store <- newAskReplyStore 0
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid2 "which branch?" opts (\_ -> pure ())
        putMVar done ()
      threadDelay 10000
      (delivered, accepted) <- deliverNextAnswerResolvedAny store "custom"
      accepted `shouldBe` True
      delivered `shouldBe` "custom"
      takeMVar done

    it "returns (body, False) when no question is pending" $ do
      store <- newAskReplyStore 0
      (delivered, accepted) <- deliverNextAnswerResolvedAny store "2"
      accepted `shouldBe` False
      delivered `shouldBe` "2"

  -- ── WU1: ask kinds, the gate delivery grammar, web-surface isolation ──
  -- (plan: docs/superpowers/plans/2026-11-28-approval-gate-core-fix-plan.md)

  describe "askGate / ask kinds" $ do
    it "askGate mints a pending ask tagged AkGate; the reply carries the scope" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow FILE_WRITE {}? [y/N] " Nothing
               (\_ -> putMVar registered ())
        putMVar done r
      takeMVar registered
      ps <- pendingForSession store sid
      case ps of
        [info] -> pqiKind info `shouldBe` AkGate
        _      -> expectationFailure
          ("expected exactly one pending ask, got " <> show (length ps))
      case ps of
        (info : _) -> do
          _ <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "once")
          takeMVar done `shouldReturn` Right (AskReply ScopeOnce "once")
        [] -> pure ()

    it "askHumanWithOptions mints a pending ask tagged AkAskHuman" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "which branch?" []
                (\_ -> putMVar registered ())
        putMVar done ()
      takeMVar registered
      ps <- pendingForSession store sid
      case ps of
        [info] -> do
          pqiKind info `shouldBe` AkAskHuman
          _ <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "main")
          takeMVar done
        _ -> expectationFailure
          ("expected exactly one pending ask, got " <> show (length ps))

  describe "parseGateReply / gateDeliveryWord (pure grammar)" $ do
    it "parseGateReply maps the loop-side union reply set" $ do
      parseGateReply "y" `shouldBe` Just ScopeOnce
      parseGateReply " yes " `shouldBe` Just ScopeOnce
      parseGateReply "Y" `shouldBe` Just ScopeOnce
      parseGateReply "N" `shouldBe` Just ScopeRejected
      parseGateReply "no" `shouldBe` Just ScopeRejected
      parseGateReply "once" `shouldBe` Just ScopeOnce
      parseGateReply "ALLOW ONCE" `shouldBe` Just ScopeOnce
      parseGateReply "for_session" `shouldBe` Just ScopeForSession
      parseGateReply " for session " `shouldBe` Just ScopeForSession
      parseGateReply "allow for session" `shouldBe` Just ScopeForSession
      parseGateReply "always" `shouldBe` Just ScopeAlways
      parseGateReply "allow always" `shouldBe` Just ScopeAlways
      parseGateReply "reject" `shouldBe` Just ScopeRejected
      parseGateReply "rejected" `shouldBe` Just ScopeRejected
      parseGateReply "go ahead" `shouldBe` Nothing
      parseGateReply "" `shouldBe` Nothing

    it "gateDeliveryWord excludes bare y/yes/n/no (button-less grammar only)" $ do
      gateDeliveryWord "y" `shouldBe` Nothing
      gateDeliveryWord "yes" `shouldBe` Nothing
      gateDeliveryWord "n" `shouldBe` Nothing
      gateDeliveryWord "no" `shouldBe` Nothing
      gateDeliveryWord "allow once" `shouldBe` Just ScopeOnce
      gateDeliveryWord " once " `shouldBe` Just ScopeOnce
      gateDeliveryWord "for_session" `shouldBe` Just ScopeForSession
      gateDeliveryWord "allow always" `shouldBe` Just ScopeAlways
      gateDeliveryWord "reject" `shouldBe` Just ScopeRejected
      gateDeliveryWord "rejected" `shouldBe` Just ScopeRejected
      gateDeliveryWord "ok" `shouldBe` Nothing
      gateDeliveryWord "" `shouldBe` Nothing

  describe "web-surface delivery isolation (deliverNextAnswerResolvedId)" $ do
    -- The web composer is a button surface: NO text ever answers a gate —
    -- not arbitrary text, not grammar words. Gates resolve via the
    -- {scope} REST route (approve buttons) or the kind-aware cancel route
    -- (Reject). Any text still answers a pending ASK_HUMAN.
    it "never delivers any text to a pending gate" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow FILE_WRITE {}? [y/N] " Nothing
               (\_ -> putMVar registered ())
        putMVar done r
      takeMVar registered
      deliverNextAnswerResolvedId store sid "go ahead" `shouldReturn` Nothing
      deliverNextAnswerResolvedId store sid "allow once" `shouldReturn` Nothing
      deliverNextAnswerResolvedId store sid "reject" `shouldReturn` Nothing
      deliverNextAnswerResolvedId store sid "yes" `shouldReturn` Nothing
      -- The gate is still pending, untouched.
      ps <- pendingForSession store sid
      case ps of
        (info : _) -> do
          length ps `shouldBe` 1
          pqiKind info `shouldBe` AkGate
          -- Unblock the parked thread.
          _ <- deliverAnswer store (pqiId info) (AskReply ScopeRejected "rejected")
          takeMVar done `shouldReturn` Right (AskReply ScopeRejected "rejected")
        [] -> expectationFailure "expected the gate to still be pending"

    it "delivers ordinary text to a pending ASK_HUMAN even while a gate pends" $ do
      store <- newAskReplyStore 0
      gateRegistered <- newEmptyMVar
      humanRegistered <- newEmptyMVar
      gateDone <- newEmptyMVar
      humanDone <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow SHELL_EXEC {}? [y/N] " Nothing
               (\_ -> putMVar gateRegistered ())
        putMVar gateDone r
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "what next?" []
                (\_ -> putMVar humanRegistered ())
        putMVar humanDone ()
      takeMVar gateRegistered
      takeMVar humanRegistered
      mAnswered <- deliverNextAnswerResolvedId store sid "the blue one"
      case mAnswered of
        Just (_, delivered, accepted) -> do
          accepted `shouldBe` True
          delivered `shouldBe` "the blue one"
        Nothing -> expectationFailure "expected the ASK_HUMAN to be answered"
      takeMVar humanDone
      -- The gate is still pending.
      ps <- pendingForSession store sid
      case [ i | i <- ps, pqiKind i == AkGate ] of
        (info : _) -> do
          _ <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "once")
          takeMVar gateDone `shouldReturn` Right (AskReply ScopeOnce "once")
        [] -> expectationFailure "expected the gate to still be pending"

  describe "button-less delivery (deliverNextAnswerResolvedAny grammar)" $ do
    -- CLI /bg REPL + channel-client surfaces: explicit scope words answer
    -- the oldest pending gate; any other text answers the oldest pending
    -- ASK_HUMAN; bare y/yes/no are NOT gate words.
    it "delivers 'allow once' to a pending gate, resolving ScopeOnce" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow FILE_WRITE {}? [y/N] " Nothing
               (\_ -> putMVar registered ())
        putMVar done r
      takeMVar registered
      (delivered, accepted) <- deliverNextAnswerResolvedAny store "allow once"
      accepted `shouldBe` True
      delivered `shouldBe` "once"
      takeMVar done `shouldReturn` Right (AskReply ScopeOnce "once")

    it "delivers 'reject' to a pending gate, resolving ScopeRejected" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow FILE_WRITE {}? [y/N] " Nothing
               (\_ -> putMVar registered ())
        putMVar done r
      takeMVar registered
      (delivered, accepted) <- deliverNextAnswerResolvedAny store " reject "
      accepted `shouldBe` True
      delivered `shouldBe` "rejected"
      takeMVar done `shouldReturn` Right (AskReply ScopeRejected "rejected")

    it "does NOT deliver bare yes/no or arbitrary text to a gate-only session" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow FILE_WRITE {}? [y/N] " Nothing
               (\_ -> putMVar registered ())
        putMVar done r
      takeMVar registered
      (d1, a1) <- deliverNextAnswerResolvedAny store "yes"
      a1 `shouldBe` False
      d1 `shouldBe` "yes"
      (d2, a2) <- deliverNextAnswerResolvedAny store "go ahead"
      a2 `shouldBe` False
      d2 `shouldBe` "go ahead"
      -- Gate still pending.
      ps <- pendingForSession store sid
      case ps of
        (info : _) -> do
          _ <- deliverAnswer store (pqiId info) (AskReply ScopeOnce "once")
          takeMVar done `shouldReturn` Right (AskReply ScopeOnce "once")
        [] -> expectationFailure "expected the gate to still be pending"

    it "routes gate grammar to the gate and plain text to the ASK_HUMAN when both pend" $ do
      store <- newAskReplyStore 0
      gateRegistered <- newEmptyMVar
      humanRegistered <- newEmptyMVar
      gateDone <- newEmptyMVar
      humanDone <- newEmptyMVar
      _ <- forkIO $ do
        r <- askGate store sid "Allow FILE_WRITE {}? [y/N] " Nothing
               (\_ -> putMVar gateRegistered ())
        putMVar gateDone r
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "what next?" []
                (\_ -> putMVar humanRegistered ())
        putMVar humanDone ()
      takeMVar gateRegistered
      takeMVar humanRegistered
      -- Plain text answers the ASK_HUMAN, not the gate.
      (d1, a1) <- deliverNextAnswerResolvedAny store "sure thing"
      a1 `shouldBe` True
      d1 `shouldBe` "sure thing"
      takeMVar humanDone
      -- Grammar answers the gate.
      (d2, a2) <- deliverNextAnswerResolvedAny store "always"
      a2 `shouldBe` True
      d2 `shouldBe` "always"
      takeMVar gateDone `shouldReturn` Right (AskReply ScopeAlways "always")

    it "answers a pending ASK_HUMAN with bare 'yes' (not a gate word)" $ do
      store <- newAskReplyStore 0
      registered <- newEmptyMVar
      done <- newEmptyMVar
      _ <- forkIO $ do
        _r <- askHumanWithOptions store sid "proceed?" []
                (\_ -> putMVar registered ())
        putMVar done ()
      takeMVar registered
      (delivered, accepted) <- deliverNextAnswerResolvedAny store "yes"
      accepted `shouldBe` True
      delivered `shouldBe` "yes"
      takeMVar done
