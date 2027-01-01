{-# LANGUAGE OverloadedStrings #-}
module Seal.Phase6aSpec (spec) where

import Control.Concurrent.STM (atomically)
import Data.Aeson (Value, object, (.=))
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

import Seal.Handles.Harness (HarnessError (..))
import Seal.Handles.Transcript (IndexedTranscriptHandle, fakeIndexedTranscript)
import Seal.Harness.Id
import Seal.Harness.Reconcile
import Seal.Harness.Registry
import Seal.Harness.Tmux
import Seal.ISA.Dispatch (DispatchError, dispatch)
import Seal.ISA.Opcode (Opcode, OpResult, localBackend, opName)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (stubCloneDeps)
import Seal.Tools.Exec.Abort (AbortFlag, newAbortFlag)
import Seal.Tools.Exec.UntrustedIO (mkRemoteUntrustedIOStub)
import Seal.Tools.Timeout (defaultToolTimeoutConfig)
import Seal.ISA.Ops.Harness
import Seal.ISA.Registry qualified as Registry
import Seal.Session.Kind (HarnessFlavour (..))
import Seal.Types.App (App, runApp)
import Seal.Types.Config (defaultConfig)
import Seal.Types.Env (mkEnv)
import Seal.Logging.Logger (testSealLogger)

testAbortFlag :: AbortFlag
testAbortFlag = unsafePerformIO newAbortFlag
{-# NOINLINE testAbortFlag #-}

mkFakeRunner :: [Text] -> IO (TmuxRunner, IO [[String]])
mkFakeRunner scripted = do
  queueRef <- newIORef scripted
  argsRef <- newIORef []
  let runner = TmuxRunner $ \argv -> do
        modifyIORef' argsRef (argv :)
        qs <- readIORef queueRef
        case qs of
          [] -> pure (Right "")
          (q:rest) -> do
            writeIORef queueRef rest
            if q == "__EXIT__127__"
              then pure (Left HeTmuxMissing)
              else pure (Right q)
      getArgs = reverse <$> readIORef argsRef
  pure (runner, getArgs)

spec :: Spec
spec = describe "Seal.Phase6aSpec" $ do
  it "HARNESS_START → registry has one entry → reconcileTick classifies Thinking → HARNESS_LIST sees it → HARNESS_STOP marks Exited" $ do
    reg <- newHarnessRegistry
    (runner, getArgs) <- mkFakeRunner
      [ "ok"
      , "ok"
      , "ok"
      ]
    let session = right (mkTmuxIdent "seal")
        window  = right (mkTmuxIdent "claude-1")
        mintId = newHarnessId
        startOp = harnessStartOp reg runner session window HfClaudeCode mintId
        listOp  = harnessListOp reg
    logger <- testSealLogger
    appEnv <- mkEnv logger defaultConfig
    (tHandle, _) <- fakeIndexedTranscript

    r1 <- runApp appEnv (dispatchReg tHandle startOp)
    r1 `shouldSatisfy` isRight

    snap0 <- snapshot reg
    let hid = heId (headSafe snap0)
    (runner2, _) <- mkFakeRunner
      [ "@seal_id \"" <> harnessIdToText hid <> "\"\n"
      , "some output\nThinking…"
      , "ok"
      ]
    let stopOp2 = harnessStopOp reg runner2

    snap1 <- snapshot reg
    length snap1 `shouldBe` 1
    fmap heOrigin snap1 `shouldBe` [HoSpawned]
    fmap heLiveness snap1 `shouldBe` [LvIdle]

    snap2 <- reconcileTick reg runner2 session HfClaudeCode defaultOrphanGraceTicks
    length snap2 `shouldBe` 1
    fmap heLiveness snap2 `shouldBe` [LvThinking]

    _r2 <- runApp appEnv (dispatchReg tHandle listOp)
    _r2 `shouldSatisfy` isRight

    r3 <- runApp appEnv (dispatchOp tHandle stopOp2 (object ["id" .= harnessIdToText hid]))
    r3 `shouldSatisfy` isRight
    snap3 <- snapshot reg
    fmap heLiveness snap3 `shouldBe` [LvExited]

    args <- getArgs
    args `shouldSatisfy` any ("new-session" `elem`)
    args `shouldSatisfy` any ("new-window" `elem`)
    args `shouldSatisfy` any ("@seal_id" `elem`)

  it "orphan grace evicts after defaultOrphanGraceTicks + 1 ticks" $ do
    reg <- newHarnessRegistry
    hid <- newHarnessId
    atomically (insert reg (testEntry hid) { heLiveness = LvIdle, heOrphanTicks = 0 })
    _ <- atomically (tickOrphans reg mempty defaultOrphanGraceTicks)
    _ <- atomically (tickOrphans reg mempty defaultOrphanGraceTicks)
    _ <- atomically (tickOrphans reg mempty defaultOrphanGraceTicks)
    snap3 <- snapshot reg
    length snap3 `shouldBe` 1
    evicted <- atomically (tickOrphans reg mempty defaultOrphanGraceTicks)
    length evicted `shouldBe` 1
    snap4 <- snapshot reg
    snap4 `shouldBe` []

dispatchReg :: IndexedTranscriptHandle -> Opcode -> App (Either DispatchError OpResult)
dispatchReg h op = dispatch (Registry.mkRegistry [op]) h localBackend (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps) defaultToolTimeoutConfig testAbortFlag Nothing (opName op) (object [])

dispatchOp :: IndexedTranscriptHandle -> Opcode -> Value -> App (Either DispatchError OpResult)
dispatchOp h op = dispatch (Registry.mkRegistry [op]) h localBackend (mkTestUIOEnv mkRemoteUntrustedIOStub stubCloneDeps) defaultToolTimeoutConfig testAbortFlag Nothing (opName op)

testEntry :: HarnessId -> HarnessEntry
testEntry hid = HarnessEntry
  { heId = hid
  , heLabel = "test"
  , heOrigin = HoSpawned
  , heLiveness = LvIdle
  , heTmuxCoord = Just "seal:claude-1"
  , heFlavour = Just "claude-code"
  , heOrphanTicks = 0
  }

isRight :: Either a b -> Bool
isRight (Right _) = True
isRight (Left _)  = False

headSafe :: [a] -> a
headSafe (x:_) = x
headSafe []    = error "headSafe: empty"

right :: Show e => Either e a -> a
right (Right x) = x
right (Left e)  = error ("expected Right, got Left: " <> show e)