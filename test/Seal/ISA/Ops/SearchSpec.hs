{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.SearchSpec (spec) where
import Control.Monad.IO.Class (liftIO)
import Data.Maybe (fromMaybe)
import Seal.Tools.Exec.UIO (runUIOWithEnv)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (CloneDeps, stubCloneDeps)
import Data.Aeson (Value, object, (.=))
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import Data.Set qualified as Set
import Test.Hspec

import Seal.Core.AllowList (AllowList (..))
import Seal.ISA.Opcode (OpResult (..), Opcode, uoRun, uoAuthorize)
import Seal.ISA.Ops.Search
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Policy (SecurityPolicy (..), AutonomyLevel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args (textSearchPattern)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedIO (..), mkRemoteUntrustedIOStub )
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

-- | A fake 'UntrustedIO' whose 'uioSearchFiles' records the pattern + path
-- and returns canned output.
fakeUio :: IORef [Text] -> Text -> UntrustedIO
fakeUio seen canned = mkRemoteUntrustedIOStub
  { uioSearchFiles = \_sink pat _mPath _limit -> do
      modifyIORef' seen (++ ["rg -n -- " <> textSearchPattern pat <> " ."])
      pure (Right canned)
  }

spec :: Spec
spec = describe "Seal.ISA.Ops.Search" $ do

  describe "SEARCH_FILES" $ do

    it "runs a search via rg and returns matching lines" $ do
      seen <- newIORef []
      let uio = fakeUio seen "src/Foo.hs:1:hello\nsrc/Bar.hs:3:world\n"
          op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 100 []
      r <- runTestApp (runOp uio Nothing op (object
        [ "pattern" .= ("hello" :: String)
        , "path" .= ("src" :: String)
        ]))
      orIsError r `shouldBe` False
      orParts r `shouldSatisfy` \case [TrpText t] -> "hello" `T.isInfixOf` t; _ -> False

    it "rejects a pattern starting with dash (option injection)" $ do
      let op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 100 []
      uoAuthorize op (object ["pattern" .= ("--flag" :: String), "path" .= ("." :: String)])
        `shouldBe` Left "SEARCH_FILES: pattern must not start with '-' (option injection)"

    it "missing pattern field -> error" $ do
      let op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 100 []
      uoAuthorize op (object ["path" .= ("." :: String)])
        `shouldBe` Left "SEARCH_FILES requires {pattern:string}"

    it "orRecorded captures pattern + path + result count (secret-free)" $ do
      seen <- newIORef []
      let uio = fakeUio seen "a.hs:1:foo\nb.hs:2:bar\n"
          op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 100 []
      r <- runTestApp (runOp uio Nothing op (object
        [ "pattern" .= ("foo" :: String)
        , "path" .= ("." :: String)
        ]))
      orRecorded r `shouldBe` object
        [ "pattern" .= ("foo" :: String)
        , "path" .= ("." :: String)
        , "result_count" .= (2 :: Int)
        ]

    it "Deny policy -> Denied" $ do
      let op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy (AllowOnly Set.empty) Deny) 100 []
      uoAuthorize op (object ["pattern" .= ("x" :: String), "path" .= ("." :: String)])
        `shouldBe` Left "SEARCH_FILES denied by autonomy policy"

    it "result count is bounded by the operator ceiling" $ do
      seen <- newIORef []
      let uio = fakeUio seen "a:1:x\nb:2:x\nc:3:x\n"  -- 3 results
          op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 2 []
      r <- runTestApp (runOp uio Nothing op (object
        [ "pattern" .= ("x" :: String)
        , "path" .= ("." :: String)
        ]))
      orRecorded r `shouldBe` object
        [ "pattern" .= ("x" :: String)
        , "path" .= ("." :: String)
        , "result_count" .= (2 :: Int)
        ]

    it "a no-match search is a success, says so, and counts zero results" $ do
      -- rg exits 1 when nothing matched. That is the search succeeding with an
      -- empty answer, not a failed call.
      seen <- newIORef []
      let uio = fakeUio seen "\n[exit code: 1]"
          op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 100 []
      r <- runTestApp (runOp uio Nothing op (object
        [ "pattern" .= ("zzz" :: String)
        , "path" .= ("." :: String)
        ]))
      orIsError r `shouldBe` False
      orParts r `shouldBe` [TrpText "No matches found"]
      orRecorded r `shouldBe` object
        [ "pattern" .= ("zzz" :: String)
        , "path" .= ("." :: String)
        , "result_count" .= (0 :: Int)
        ]

    it "a real rg error (exit 2) is a failure and counts zero results" $ do
      seen <- newIORef []
      let uio = fakeUio seen "rg: regex parse error:\nerror: unclosed group\n[exit code: 2]"
          op = searchFilesOp (WorkspaceRoot "/ws") (SecurityPolicy AllowAll Full) 100 []
      r <- runTestApp (runOp uio Nothing op (object
        [ "pattern" .= ("(unclosed" :: String)
        , "path" .= ("." :: String)
        ]))
      orIsError r `shouldBe` True
      orRecorded r `shouldBe` object
        [ "pattern" .= ("(unclosed" :: String)
        , "path" .= ("." :: String)
        , "result_count" .= (0 :: Int)
        ]