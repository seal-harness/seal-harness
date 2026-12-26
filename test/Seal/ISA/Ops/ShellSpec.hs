{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.ShellSpec (spec) where
import Control.Monad.IO.Class (liftIO)
import Data.Either (isLeft)
import Data.Maybe (fromMaybe)
import Seal.Tools.Exec.UIO (runUIOWithEnv)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (CloneDeps, stubCloneDeps)
import Data.Aeson (Value (..), object, (.=))
import Data.IORef
import Data.Set qualified as Set
import Data.Text (Text)
import Test.Hspec

import Seal.Core.AllowList (AllowList (..))
import Seal.ISA.Opcode (OpResult (..), Opcode, uoRun, uoAuthorize)
import Seal.ISA.Ops.Shell
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Policy (SecurityPolicy (..), AutonomyLevel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args (textShellCommand)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..), UntrustedErr (..), mkRemoteUntrustedIOStub )
import Seal.Tools.Exec.Types (ExecError (..))
import Seal.Types.App
import Seal.Types.Config
import Seal.Types.Env
import Seal.Logging.Logger (testSealLogger)

-- | Local replacement for the removed uoRunLegacy: runs the opcode's uoRun
-- in a UIOEnv built from the UntrustedIO + optional CloneDeps.
runOp :: UntrustedIO -> Maybe CloneDeps -> Opcode -> Value -> App OpResult
runOp uio mDeps op input =
  liftIO (runUIOWithEnv (mkTestUIOEnv uio (fromMaybe stubCloneDeps mDeps)) (uoRun op input))
runTestApp :: App a -> IO a
runTestApp act = do logger <- testSealLogger; env <- mkEnv logger defaultConfig; runApp env act

-- | A fake 'UntrustedIO' that records the 'ShellCommand' its 'uioShellExec'
-- received and returns a canned stdout. Other methods are the fail-closed
-- stub.
fakeUio :: IORef [Text] -> Text -> UntrustedIO
fakeUio seen canned = mkRemoteUntrustedIOStub
  { uioShellExec = \_sink cmd _cwd -> do
      modifyIORef' seen (++ [textShellCommand cmd])
      pure (Right canned)
  }

-- | A fake 'UntrustedIO' whose 'uioShellExec' returns a fixed 'ExecError'.
failUio :: ExecError -> UntrustedIO
failUio e = mkRemoteUntrustedIOStub
  { uioShellExec = \_sink _ _ -> pure (Left (UeExec e))
  }

spec :: Spec
spec = describe "Seal.ISA.Ops.Shell" $ do

  describe "SHELL_EXEC" $ do

    it "runs a validated shell command via the executor and returns stdout" $ do
      seen <- newIORef []
      let uio = fakeUio seen "hello\n"
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object ["command" .= ("echo hello" :: String)]))
      orIsError r `shouldBe` False
      orParts r `shouldBe` [TrpText "hello\n"]
      readIORef seen `shouldReturn` ["echo hello"]

    it "a non-zero exit is not a failure, and a benign one is explained" $ do
      -- grep's 1 means "no matches": the command ran and answered.
      seen <- newIORef []
      let uio = fakeUio seen "\n[exit code: 1]"
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object ["command" .= ("grep x f" :: String)]))
      orIsError r `shouldBe` False
      orParts r `shouldBe` [TrpText "\nNo matches found (not an error)\n[exit code: 1]"]
      orTail r `shouldBe` "\n[exit code: 1]"

    it "a command that could not run (127) is a failure" $ do
      seen <- newIORef []
      let uio = fakeUio seen "\n[exit code: 127]"
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object ["command" .= ("nosuchcmd" :: String)]))
      orIsError r `shouldBe` True

    it "keeps the exit-code line in orTail as well as orParts" $ do
      seen <- newIORef []
      let uio = fakeUio seen "boom\n[exit code: 2]"
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object ["command" .= ("false" :: String)]))
      orParts r `shouldBe` [TrpText "boom\n[exit code: 2]"]
      orTail r `shouldBe` "\n[exit code: 2]"

    it "three-argument OpResult construction defaults orTail to empty" $
      orTail (OpResult [] False Null) `shouldBe` ""

    it "orRecorded captures the command (secret-free metadata)" $ do
      seen <- newIORef []
      let uio = fakeUio seen "out"
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object ["command" .= ("ls /ws" :: String)]))
      orRecorded r `shouldBe` object ["command" .= ("ls /ws" :: String), "cwd" .= (Nothing :: Maybe String)]

    it "Deny policy -> Denied at the authorize gate (never runs the executor)" $ do
      let op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy (AllowOnly Set.empty) Deny) []
      -- The authorize gate rejects; the dispatcher would never call uoRun.
      uoAuthorize op (object ["command" .= ("rm -rf /" :: String)]) `shouldBe` Left "SHELL_EXEC denied by autonomy policy"

    it "missing command field -> error result, never runs" $ do
      seen <- newIORef []
      let uio = fakeUio seen "x"
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object []))
      orIsError r `shouldBe` True
      readIORef seen `shouldReturn` []

    it "executor failure surfaces as an error result" $ do
      let uio = failUio ExecNotImplemented
          op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      r <- runTestApp (runOp uio Nothing op (object ["command" .= ("false" :: String)]))
      orIsError r `shouldBe` True

    it "gh auth login is blocked at the authorize gate (writes secrets to disk)" $ do
      let op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      uoAuthorize op (object ["command" .= ("gh auth login" :: String)])
        `shouldSatisfy` isLeft

    it "gh auth token is blocked (prints secret to stdout → transcript)" $ do
      let op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      uoAuthorize op (object ["command" .= ("gh auth token" :: String)])
        `shouldSatisfy` isLeft

    it "gh auth setup-git in a compound command is blocked" $ do
      let op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      uoAuthorize op (object ["command" .= ("cd repo && gh auth setup-git && git push" :: String)])
        `shouldSatisfy` isLeft

    it "gh auth status is NOT blocked (read-only, no disk writes)" $ do
      let op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      uoAuthorize op (object ["command" .= ("gh auth status" :: String)])
        `shouldBe` Right ()

    it "non-gh-auth commands are NOT blocked" $ do
      let op = shellExecOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) []
      uoAuthorize op (object ["command" .= ("gh pr create --title test" :: String)])
        `shouldBe` Right ()