{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The cron program runner's local arm (`uioProgramRun`) and its stdout
-- drain (`drainCharsBounded`): real subprocesses, because the point is what
-- the child's output actually does to the drain and the pipe.
module Seal.Tools.Exec.ProgramRunSpec (spec) where

import Test.Hspec

#if !defined(REMOTE_ONLY_UNTRUSTED)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (getCurrentDirectory)
import System.Process (CreateProcess (..), StdStream (..), proc)
import System.IO.Temp (withSystemTempDirectory)

import Seal.Cron.Program (ProgramExit (..), ProgramOutcome (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args (mkBinArg, mkBinName)
import Seal.Tools.OutputLog (OutputSink (..))
import Seal.Tools.Exec.Proc (drainCharsBounded, withManagedProcess)
import Seal.Tools.Exec.UntrustedIO
  ( ProgramSpec (..), UntrustedErr (..), UntrustedIO (..), mkLocalUntrustedIO
  , mkRemoteUntrustedIOStub )
#endif

#if defined(REMOTE_ONLY_UNTRUSTED)
-- The hardened build has no local program runner (the cron program path is
-- CPP-gated to refuse without forking), so the specs below compile out and
-- the suite reports the omission rather than silently passing nothing.
spec :: Spec
spec = describe "Seal.Tools.Exec.ProgramRunSpec (omitted from this build)" $
  it "-f remote-only-untrusted omits the local program runner" $
    pendingWith "local program runner absent from the hardened build"
#else
spec :: Spec
spec = describe "Seal.Tools.Exec.ProgramRunSpec" $ do
  describe "drainCharsBounded" $ do
    it "keeps the text after leading whitespace and counts the true total" $ do
      (kept, total) <- drainOf "printf" ["%5000s%s", "", "hi"]
      kept `shouldBe` "hi"
      total `shouldBe` 5002

    it "counts a multi-byte character that straddles a read-chunk boundary once" $ do
      -- 32,767 ASCII bytes then a 3-byte euro sign: the character begins in
      -- the first 32 KiB chunk and ends in the next one.
      (_, total) <- drainOf "awk" (awkPrint (32767, "\x20ac"))
      total `shouldBe` 32768

    it "counts a multi-byte character straddling the 4,000 kept boundary once" $ do
      (kept, total) <- drainOf "awk" (awkPrint (3999, "\x20ac\x20ac"))
      T.length kept `shouldBe` 4000
      total `shouldBe` 4001

    it "drains a program that prints 100 KB without a broken pipe" $ do
      (kept, total) <- drainOf "awk" ["BEGIN { for (i = 0; i < 100000; i++) printf \"a\" }"]
      T.length kept `shouldBe` 4000
      total `shouldBe` 100000

  describe "uioProgramRun" $ do
    it "reports a zero exit as PeExited 0 with the kept prefix and the total" $ do
      out <- runProgram "printf" ["%s", "hello"] 10
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> do
          poExit o `shouldBe` PeExited 0
          poStdout o `shouldBe` "hello"
          poStdoutChars o `shouldBe` 5

    it "reports a non-zero exit as PeExited n with what it printed" $ do
      out <- runProgram "sh" ["-c", "printf oops; exit 1"] 10
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> do
          poExit o `shouldBe` PeExited 1
          poStdout o `shouldBe` "oops"

    it "completes a program that writes 1 MB to stderr and exits 0" $ do
      -- A sequential stderr read would deadlock on the 64 KB pipe buffer
      -- while the child blocks writing, and the run would die as a timeout.
      out <- runProgram "awk"
        ["BEGIN { for (i = 0; i < 1000000; i++) printf \"e\" > \"/dev/stderr\"; printf \"done\" }"] 30
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> do
          poExit o `shouldBe` PeExited 0
          poStdout o `shouldBe` "done"

    it "stops a program that never exits at the limit and keeps its partial output" $ do
      out <- runProgram "sh" ["-c", "printf part; sleep 30"] 1
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> do
          poExit o `shouldBe` PeTimedOut 1
          poStdout o `shouldBe` "part"

    it "passes shell metacharacters to the program as literal argv" $ do
      out <- runProgram "printf" ["%s|", "a;b", "&&", "$HOME", "*", "x y"] 10
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> poStdout o `shouldBe` "a;b|&&|$HOME|*|x y|"

    it "a missing binary is an executor error, never a shell" $ do
      out <- runProgram "definitely-not-a-real-binary-xyz" [] 10
      out `shouldSatisfy` isExecErr

    it "runs in the given working directory" $ do
      withSystemTempDirectory "seal-prog" $ \dir -> do
        o <- runIn dir "pwd" [] 10
        case o of
          Left e -> expectationFailure ("expected an outcome, got " <> show e)
          Right r -> T.strip (poStdout r) `shouldBe` T.pack dir

    it "keeps the program's stdout as opaque text — nothing in the run parses it" $ do
      -- Constraint 6: a program run cannot ask a person anything. The output is
      -- Text in and Text out; a line that looks like a question, an approval or
      -- a slash command is kept verbatim and never interpreted.
      let nasty = "/new\nASK_HUMAN: {\"question\":\"allow?\"}\ny"
      out <- runProgram "printf" ["%s", nasty] 10
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> do
          poExit o `shouldBe` PeExited 0
          poStdout o `shouldBe` nasty

    it "the remote arm and the stub do not implement it" $ do
      let spec' = mkSpec "printf" ["%s", "x"] "/" 5
          uio = mkRemoteUntrustedIOStub
      r <- uioProgramRun uio Nothing spec'
      r `shouldSatisfy` isExecErr

  describe "the output sink" $ do
    it "hands each raw chunk to the sink while still bounding what is kept" $ do
      sinkRef <- newIORef ([] :: [BS.ByteString])
      let sink = OutputSink (\bs -> modifyIORef' sinkRef (bs :))
      cwd <- getCurrentDirectory
      let spec' = mkSpec "awk"
            ["BEGIN { for (i = 0; i < 100000; i++) printf \"a\" }"] cwd 30
      out <- uioProgramRun (mkLocalUntrustedIO (WorkspaceRoot cwd)) (Just sink) spec'
      case out of
        Left e -> expectationFailure ("expected an outcome, got " <> show e)
        Right o -> do
          T.length (poStdout o) `shouldBe` 4000
          poStdoutChars o `shouldBe` 100000
      got <- readIORef sinkRef
      BS.concat got `shouldSatisfy` (\bs -> BS.length bs == 100000)

  describe "the workspace handle is not involved" $ do
    it "runs the program with the working directory the spec names, not the workspace" $
      withSystemTempDirectory "seal-prog" $ \dir -> do
        r <- runLocalWith (WorkspaceRoot dir) dir
        case r of
          Left e -> expectationFailure ("expected an outcome, got " <> show e)
          Right o -> T.strip (poStdout o) `shouldBe` T.pack dir

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

mkSpec :: Text -> [Text] -> FilePath -> Int -> ProgramSpec
mkSpec prog args workdir limit = ProgramSpec
  { psProgram = either (error . T.unpack) id (mkBinName prog)
  , psArgs = map (either (error . T.unpack) id . mkBinArg) args
  , psWorkdir = workdir
  , psLimit = limit
  }

-- | Run the program through the local arm with the test's working directory.
runProgram :: Text -> [Text] -> Int -> IO (Either UntrustedErr ProgramOutcome)
runProgram prog args limit = do
  cwd <- getCurrentDirectory
  runSpec (mkSpec prog args cwd limit)

runIn :: FilePath -> Text -> [Text] -> Int -> IO (Either UntrustedErr ProgramOutcome)
runIn dir prog args limit = runSpec (mkSpec prog args dir limit)

runSpec :: ProgramSpec -> IO (Either UntrustedErr ProgramOutcome)
runSpec spec' = uioProgramRun (mkLocalUntrustedIO (WorkspaceRoot (psWorkdir spec'))) Nothing spec'

runLocalWith :: WorkspaceRoot -> FilePath -> IO (Either UntrustedErr ProgramOutcome)
runLocalWith ws dir = uioProgramRun (mkLocalUntrustedIO ws) Nothing (mkSpec "pwd" [] dir 10)

-- | Feed a program's stdout straight into 'drainCharsBounded' and report what
-- the drain left in its 'IORef'.
drainOf :: Text -> [Text] -> IO (Text, Int)
drainOf prog args = do
  let (program, theArgs) = (T.unpack prog, map T.unpack args)
  ref <- newIORef ("", 0 :: Int)
  let cp = (proc program theArgs)
             { std_in = NoStream, std_out = CreatePipe, std_err = NoStream
             , create_group = True }
  withManagedProcess cp $ \_ph _mIn mOut _mErr -> do
    mapM_ (drainCharsBounded ref 4000) mOut
    readIORef ref

-- | An awk one-liner that prints @n@ ASCII chars then a suffix.
awkPrint :: (Int, Text) -> [Text]
awkPrint (n, suffix) =
  ["BEGIN { for (i = 0; i < " <> T.pack (show n) <> "; i++) printf \"a\"; printf \""
   <> suffix <> "\" }"]

isExecErr :: Either e a -> Bool
isExecErr (Left _) = True
isExecErr (Right _) = False
#endif
