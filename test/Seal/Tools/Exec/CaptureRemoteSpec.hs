{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.CaptureRemoteSpec (spec) where

import Control.Exception (IOException, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (fromRight)
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  (createDirectoryIfMissing, doesFileExist, getFileSize, listDirectory)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files qualified as Posix
import System.Process (readCreateProcessWithExitCode, shell)
import Test.Hspec

import Seal.Tools.Args (BinArg, BinName, mkBinArg, mkBinName)
import Seal.Tools.Exec.Capture
  ( CaptureOutput (..), CaptureResult (..), CaptureSpec (..), ExecOutput (..) )
import Seal.Tools.Exec.Remote
  ( RemoteRunner, mkFakeRemoteRunnerRecording )
import Seal.Tools.Exec.Remote qualified as Remote
import Seal.Tools.Exec.Types
  ( ExecError (..), MachineKey (..), SshConfig (..)
  , formatExitResult, mkRemotePath, mkSshHost, mkSshUser )
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedErr (..), UntrustedIO (..), mkRemoteUntrustedIO, renderUntrustedErr )

testToken :: Text
testToken = "3f9a2b1c"

captureSpec :: CaptureOutput -> CaptureSpec
captureSpec mode = CaptureSpec mode Nothing (Just testToken)

withStdin :: Text -> CaptureSpec -> CaptureSpec
withStdin p cs = cs { csStdin = Just p }

sshCfgAt :: FilePath -> SshConfig
sshCfgAt root = SshConfig
  { scHost       = either (error "fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey        = MkNone
  , scKnownHosts = "/home/agent/.ssh/known_hosts"
  , scWorkspace  = fromRight (error "fixture") (mkRemotePath (T.pack root))
  }

bin :: Text -> BinName
bin = fromRight (error "fixture: bad bin name") . mkBinName

bargs :: [Text] -> [BinArg]
bargs = map (fromRight (error "fixture: bad arg") . mkBinArg)

statusOk :: Text -> Text -> Text -> Either ExecError Text
statusOk code out err =
  Right ("seal-capture status=ok code=" <> code <> " out=" <> out
         <> " err=" <> err <> "\n")

mkLocalShellRunner :: IORef [([String], Maybe ByteString)] -> RemoteRunner
mkLocalShellRunner ref = Remote.RemoteRunner
  { Remote.runRemote      = \_sink argv -> runAndRecord argv Nothing
  , Remote.runRemoteStdin = \_sink argv stdin -> runAndRecord argv (Just stdin)
  , Remote.runRemoteStdinEnv = \_sink _env argv stdin -> runAndRecord argv (Just stdin)
  , Remote.runRemoteEnv   = \_sink _env argv -> runAndRecord argv Nothing
  , Remote.runRemoteBytes = \argv -> do
      r <- runAndRecord argv Nothing
      pure $ case r of
        Left e  -> Left e
        Right t -> Right (TE.encodeUtf8 t, False)
  , Remote.runRemoteStream = \_ _ -> pure (Left ExecRemoteUnreachable)
  }
  where
    runAndRecord argv mStdin = do
      modifyIORef' ref (++ [(argv, mStdin)])
      runIt argv mStdin
    runIt argv mStdin =
      let cmd = case reverse argv of
                  (c : _) -> c
                  []      -> ""
          payload = maybe "" (T.unpack . TE.decodeUtf8Lenient) mStdin
      in do
        r <- try @IOException (readCreateProcessWithExitCode (shell cmd) payload)
        pure $ case r of
          Left _ioErr                     -> Left ExecRemoteUnreachable
          Right (ExitSuccess, out, _)     -> Right (T.pack out)
          Right (ExitFailure 255, _, _)   -> Left ExecRemoteUnreachable
          Right (ExitFailure n, out, err) ->
            Right (formatExitResult n (T.pack out) (T.pack err))

runRemote
  :: Either ExecError Text
  -> CaptureSpec
  -> Text
  -> [Text]
  -> IO ([([String], Maybe ByteString)], Either UntrustedErr ExecOutput)
runRemote canned cs b as = do
  calls <- newIORef []
  let runner = mkFakeRemoteRunnerRecording calls canned
      uio    = mkRemoteUntrustedIO (sshCfgAt "/srv/agent-workspace") runner
  r <- uioBinExec uio Nothing cs (bin b) (bargs as) Nothing
  recorded <- readIORef calls
  pure (recorded, r)

runRemoteReal
  :: FilePath
  -> CaptureSpec
  -> Text
  -> [Text]
  -> Maybe Text
  -> IO ([([String], Maybe ByteString)], Either UntrustedErr ExecOutput)
runRemoteReal root cs b as mCwd = do
  calls <- newIORef []
  let runner = mkLocalShellRunner calls
      uio    = mkRemoteUntrustedIO (sshCfgAt root) runner
      mCwdRp = case mCwd of
                 Nothing -> Nothing
                 Just p  -> Just (fromRight (error "fixture: bad cwd") (mkRemotePath p))
  r <- uioBinExec uio Nothing cs (bin b) (bargs as) mCwdRp
  recorded <- readIORef calls
  pure (recorded, r)

composedOf :: ([String], Maybe ByteString) -> String
composedOf (argv, _) = case reverse argv of
  (c : _) -> c
  []      -> ""

onlyCall :: [([String], Maybe ByteString)] -> ([String], Maybe ByteString)
onlyCall [c] = c
onlyCall cs  = error ("expected exactly one call, got " <> show (length cs))

indexOf :: String -> String -> Maybe Int
indexOf needle = go 0
  where
    go _ [] = Nothing
    go n s@(_ : rest)
      | needle `isPrefixOf` s = Just n
      | otherwise             = go (n + 1) rest

occursBefore :: String -> String -> String -> Expectation
occursBefore a b hay = case (indexOf a hay, indexOf b hay) of
  (Just i, Just j) -> i `shouldSatisfy` (< j)
  (Nothing, _)     -> expectationFailure ("missing " <> show a <> " in:\n" <> hay)
  (_, Nothing)     -> expectationFailure ("missing " <> show b <> " in:\n" <> hay)

fileModeOf :: FilePath -> IO Integer
fileModeOf path = do
  st <- Posix.getFileStatus path
  pure (fromIntegral (Posix.fileMode st) `mod` 0o1000)

spec :: Spec
spec = describe "Seal.Tools.Exec.Capture (remote arm)" $ do

  describe "one SSH call per capture" $ do

    it "makes exactly one call (no pre-flight, no separate size probe)" $ do
      (calls, r) <- runRemote (statusOk "0" "46" "-1")
                             (captureSpec CaptureStdout) "make" ["all"]
      length calls `shouldBe` 1
      r `shouldSatisfy` either (const False) (const True)

    it "keeps host-key pinning in the argv (unchanged by this feature)" $ do
      (calls, _) <- runRemote (statusOk "0" "1" "-1")
                             (captureSpec CaptureStdout) "make" ["all"]
      let (argv, _) = onlyCall calls
      argv `shouldSatisfy` elem "StrictHostKeyChecking=yes"
      argv `shouldSatisfy` any ("UserKnownHostsFile=" `isPrefixOf`)

    it "composes the canonical prefix, byte for byte, for a plain stdout capture" $ do
      (calls, _) <- runRemote (statusOk "0" "46" "-1")
                             (captureSpec CaptureStdout) "make" ["all"]
      composedOf (onlyCall calls) `shouldBe` T.unpack (T.concat
        [ "mkdir -p '/srv/agent-workspace/tmp'"
        , " && R=$(cd -- '/srv/agent-workspace' && pwd -P) || exit 1"
        , " && [ \"$(cd -- '/srv/agent-workspace/tmp' && pwd -P)\" = \"$R/tmp\" ]"
        , " && cd -- \"$R/tmp\" && umask 077 && set -C"
        , " && { if [ -e 'out-3f9a2b1c.log' ]; then printf 'seal-capture status=collision\\n'; exit 0; fi; }"
        , " && { ( cd -- '/srv/agent-workspace' && exec 'make' 'all' </dev/null )"
        , " > 'out-3f9a2b1c.log'; rc=$?; }"
        , " && { o=$(wc -c < 'out-3f9a2b1c.log'); e=-1;"
        , " printf 'seal-capture status=ok code=%s out=%s err=%s\\n' \"$rc\" \"$o\" \"$e\"; }"
        ])

    it "puts set -C and umask in the shell that performs the redirection" $ do
      (calls, _) <- runRemote (statusOk "0" "1" "-1")
                             (captureSpec CaptureStdout) "make" ["all"]
      let cmd = composedOf (onlyCall calls)
      occursBefore "set -C" "( cd -- " cmd
      occursBefore "umask 077" "( cd -- " cmd
      occursBefore "umask 077" "set -C" cmd
      occursBefore "( cd -- " "> 'out-3f9a2b1c.log'" cmd
      cmd `shouldNotSatisfy` isInfixOf "sh -c 'set -C"
      cmd `shouldNotSatisfy` isInfixOf "sh -c 'umask"

    it "creates tmp/ before changing into it (a missing dir is not a refusal)" $ do
      (calls, _) <- runRemote (statusOk "0" "1" "-1")
                             (captureSpec CaptureStdout) "make" ["all"]
      occursBefore "mkdir -p '/srv/agent-workspace/tmp'"
                   "cd -- '/srv/agent-workspace/tmp'" (composedOf (onlyCall calls))

    it "runs the command in a subshell so cwd: survives the redirect" $ do
      (calls, _) <- runRemote (statusOk "0" "1" "-1")
                             (captureSpec CaptureStdout) "make" ["all"]
      let cmd = composedOf (onlyCall calls)
      cmd `shouldSatisfy` isInfixOf "( cd -- '/srv/agent-workspace' && exec "
      occursBefore "( cd -- " "> 'out-3f9a2b1c.log'" cmd


  describe "redirect forms" $ do

    it "both: two files, '> out 2> err'" $ do
      (calls, _) <- runRemote (statusOk "0" "10" "20")
                             (captureSpec CaptureBoth) "make" ["all"]
      let cmd = composedOf (onlyCall calls)
      cmd `shouldSatisfy` isInfixOf "> 'out-3f9a2b1c.log' 2> 'err-3f9a2b1c.log'"
      cmd `shouldNotSatisfy` isInfixOf "2>&1 > "

    it "combined: one file, '> f 2>&1'" $ do
      (calls, _) <- runRemote (statusOk "0" "30" "-1")
                             (captureSpec CaptureBothCombined) "make" ["all"]
      let cmd = composedOf (onlyCall calls)
      cmd `shouldSatisfy` isInfixOf "> 'output-3f9a2b1c.log' 2>&1"
      cmd `shouldNotSatisfy` isInfixOf "2>&1 > 'output-3f9a2b1c.log'"

    it "stderr only: err is redirected, stdout is not" $ do
      (calls, _) <- runRemote (statusOk "0" "-1" "12")
                             (captureSpec CaptureStderr) "make" ["all"]
      let cmd = composedOf (onlyCall calls)
      cmd `shouldSatisfy` isInfixOf "2> 'err-3f9a2b1c.log'"
      cmd `shouldNotSatisfy` isInfixOf "out-3f9a2b1c.log"

    it "the collision guard checks both names before creating either" $ do
      (calls, _) <- runRemote (statusOk "0" "10" "20")
                             (captureSpec CaptureBoth) "make" ["all"]
      let cmd = composedOf (onlyCall calls)
      occursBefore "[ -e 'out-3f9a2b1c.log' ]"
                   "[ -e 'err-3f9a2b1c.log' ]" cmd
      occursBefore "[ -e 'err-3f9a2b1c.log' ]"
                   "> 'out-3f9a2b1c.log'" cmd

  describe "parsing the status line" $ do

    it "ok with one count: stdout captured, stderr not" $ do
      (_, r) <- runRemote (statusOk "0" "46" "-1")
                          (captureSpec CaptureStdout) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr code) -> do
          code `shouldBe` 0
          crMode cr `shouldBe` CaptureStdout
          fmap snd (crOut cr) `shouldBe` Just 46
          crErr cr `shouldBe` Nothing

    it "ok with an err count and out=-1: stderr captured, stdout not" $ do
      (_, r) <- runRemote (statusOk "0" "-1" "12")
                          (captureSpec CaptureStderr) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr _) -> do
          crOut cr `shouldBe` Nothing
          fmap snd (crErr cr) `shouldBe` Just 12

    it "ok with two distinct counts: both captured separately" $ do
      (_, r) <- runRemote (statusOk "0" "10" "20")
                          (captureSpec CaptureBoth) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr _) -> do
          fmap snd (crOut cr) `shouldBe` Just 10
          fmap snd (crErr cr) `shouldBe` Just 20

    it "a non-zero exit code is reported, and the call is a failure" $ do
      (_, r) <- runRemote (statusOk "1" "10" "-1")
                          (captureSpec CaptureStdout) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr code) -> do
          code `shouldBe` 1
          crMode cr `shouldBe` CaptureStdout

    it "collision reports a collision and NEVER a size" $ do
      (_, r) <- runRemote (Right "seal-capture status=collision\n")
                          (captureSpec CaptureStdout) "make" ["all"]
      case r of
        Right (ExecOutput _ cr _) -> do
          crOut cr `shouldBe` Nothing
          crErr cr `shouldBe` Nothing
          expectationFailure "a collision must not be a successful capture"
        Left e ->
          renderUntrustedErr e `shouldSatisfy` T.isInfixOf "collision"

    it "matches the status from the END, so a command printing it cannot confuse the parse" $ do
      let canned = Right (T.concat
            [ "seal-capture status=ok code=99 out=999 err=999\n"
            , "seal-capture status=ok code=0 out=7 err=-1\n" ])
      (_, r) <- runRemote canned (captureSpec CaptureStdout) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr code) -> do
          code `shouldBe` 0
          fmap snd (crOut cr) `shouldBe` Just 7

  describe "reported paths" $ do

    it "are workdir-relative tmp/out-... so FILE_READ can open them" $ do
      (_, r) <- runRemote (statusOk "0" "5" "-1")
                          (captureSpec CaptureStdout) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr _) ->
          fmap fst (crOut cr) `shouldBe` Just "tmp/out-3f9a2b1c.log"

    it "combined names one file, and reports it once" $ do
      (_, r) <- runRemote (statusOk "0" "30" "-1")
                          (captureSpec CaptureBothCombined) "make" ["all"]
      case r of
        Left e -> expectationFailure ("unexpected error: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr _) -> do
          crMode cr `shouldBe` CaptureBothCombined
          fmap fst (crOut cr) `shouldBe` Just "tmp/output-3f9a2b1c.log"

  describe "against a real shell (sizes observed, not pinned)" $ do

    it "reports the captured file's real on-disk length for stdout" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (calls, r) <- runRemoteReal root (captureSpec CaptureStdout)
                                    "sh" ["-c", "printf hello"] Nothing
        length calls `shouldBe` 1
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr code) -> do
            code `shouldBe` 0
            case crOut cr of
              Nothing -> expectationFailure "expected a captured stdout"
              Just (path, n) -> do
                n `shouldBe` 5
                onDisk <- getFileSize (root </> T.unpack path)
                onDisk `shouldBe` n

    it "captures more than 50 KB without truncating" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root (captureSpec CaptureStdout)
                                 "sh" ["-c", "head -c 200000 /dev/zero"] Nothing
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr _) -> case crOut cr of
            Nothing -> expectationFailure "expected a captured stdout"
            Just (path, n) -> do
              n `shouldBe` 200000
              onDisk <- getFileSize (root </> T.unpack path)
              onDisk `shouldBe` n

    it "both: two files, two sizes, contents not swapped" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root (captureSpec CaptureBoth)
                                 "sh" ["-c", "printf OUT; printf ERR >&2"] Nothing
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr _) -> do
            (outPath, outN) <- maybe (expectationFailure "no stdout file" >> undefined)
                                     pure (crOut cr)
            (errPath, errN) <- maybe (expectationFailure "no stderr file" >> undefined)
                                     pure (crErr cr)
            outPath `shouldNotBe` errPath
            outContent <- BS.readFile (root </> T.unpack outPath)
            errContent <- BS.readFile (root </> T.unpack errPath)
            TE.decodeUtf8 outContent `shouldBe` "OUT"
            TE.decodeUtf8 errContent `shouldBe` "ERR"
            outN `shouldBe` 3
            errN `shouldBe` 3

    it "combined: one file holding both streams in the child's write order" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root (captureSpec CaptureBothCombined)
                                 "sh" ["-c", "printf A; printf B >&2; printf C"] Nothing
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr _) -> do
            case crOut cr of
              Nothing -> expectationFailure "expected a combined file"
              Just (path, n) -> do
                content <- BS.readFile (root </> T.unpack path)
                TE.decodeUtf8 content `shouldBe` "ABC"
                n `shouldBe` 3

    it "an empty captured stream still creates the file and reports 0 bytes" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root (captureSpec CaptureStderr)
                                 "true" [] Nothing
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr _) -> case crErr cr of
            Nothing -> expectationFailure "expected a captured stderr"
            Just (path, n) -> do
              n `shouldBe` 0
              exists <- doesFileExist (root </> T.unpack path)
              exists `shouldBe` True
              onDisk <- getFileSize (root </> T.unpack path)
              onDisk `shouldBe` 0

    it "a non-zero exit is still reported and the capture still happens" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root (captureSpec CaptureStdout)
                                 "sh" ["-c", "printf oops; exit 3"] Nothing
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr code) -> do
            code `shouldBe` 3
            fmap snd (crOut cr) `shouldBe` Just 4

  it "cwd: survives the redirect, and the file lands in <workdir>/tmp" $
    withSystemTempDirectory "seal-remote" $ \root -> do
      createDirectoryIfMissing' (root </> "sub")
      writeFile (root </> "sub" </> "only.txt") "here\n"
      (calls, r) <- runRemoteReal root (captureSpec CaptureStdout)
                                  "ls" ["only.txt"] (Just "sub")
      composedOf (onlyCall calls) `shouldSatisfy` isInfixOf ("( cd -- '" <> root <> "/sub'")
      case r of
        Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr code) -> do
          code `shouldBe` 0
          case crOut cr of
            Nothing -> expectationFailure "expected a captured stdout"
            Just (path, n) -> do
              n `shouldBe` 9
              inWorkdir <- doesFileExist (root </> T.unpack path)
              inWorkdir `shouldBe` True
              path `shouldSatisfy` T.isPrefixOf "tmp/"

  it "refuses a symlinked tmp/ before exec, creating nothing outside" $
    withSystemTempDirectory "seal-remote" $ \root ->
      withSystemTempDirectory "seal-outside" $ \outside -> do
        ok <- makeSymlink outside (root </> "tmp")
        if not ok
          then pendingWith "symlink creation unavailable"
          else do
            (_, r) <- runRemoteReal root (captureSpec CaptureStdout)
                                     "sh" ["-c", "printf hi"] Nothing
            case r of
              Right _ -> withCheckpoint
                "a symlinked tmp/ must be refused"
                (expectationFailure "a symlinked tmp/ must be refused")
              Left _  -> pure ()
            leaked <- listDirectory outside
            leaked `shouldBe` []

  it "accepts a workdir root reached through a symlink" $ do
    withSystemTempDirectory "seal-real" $ \real ->
      withSystemTempDirectory "seal-link" $ \linkParent -> do
        let linkRoot = linkParent </> "ws"
        ok <- makeSymlink real linkRoot
        if not ok
          then pendingWith "symlink creation unavailable"
          else do
            (_, r) <- runRemoteReal linkRoot (captureSpec CaptureStdout)
                                     "sh" ["-c", "printf hello"] Nothing
            case r of
              Left e -> expectationFailure
                ("a symlinked workdir root must not be refused: "
                 <> T.unpack (renderUntrustedErr e))
              Right (ExecOutput _ cr code) -> do
                code `shouldBe` 0
                case crOut cr of
                  Nothing -> expectationFailure "expected a captured stdout"
                  Just (path, n) -> do
                    n `shouldBe` 5
                    onDisk <- getFileSize (real </> T.unpack path)
                    onDisk `shouldBe` n

  it "writes the capture file at mode 0600 (umask 077, not the 0644 default)" $
    withSystemTempDirectory "seal-remote" $ \root -> do
      (_, r) <- runRemoteReal root (captureSpec CaptureStdout)
                               "sh" ["-c", "printf hi"] Nothing
      case r of
        Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput _ cr _) -> case crOut cr of
          Nothing -> expectationFailure "expected a captured stdout"
          Just (path, _) -> do
            mode <- fileModeOf (root </> T.unpack path)
            mode `shouldBe` 0o600

  it "a pre-existing name is a collision: refused, unchanged, never sized" $
    withSystemTempDirectory "seal-remote" $ \root -> do
      createDirectoryIfMissing' (root </> "tmp")
      let stale = root </> "tmp" </> "out-3f9a2b1c.log"
      writeFile stale "PREEXISTING"
      (_, r) <- runRemoteReal root (captureSpec CaptureStdout)
                               "sh" ["-c", "printf NEW"] Nothing
      case r of
        Right _ -> expectationFailure "expected a collision refusal"
        Left e  -> renderUntrustedErr e `shouldSatisfy` T.isInfixOf "collision"
      content <- readFile stale
      content `shouldBe` "PREEXISTING"
      names <- listDirectory (root </> "tmp")
      names `shouldBe` ["out-3f9a2b1c.log"]

  it "both: a stale err- name collapses the pair, creating no out-" $
    withSystemTempDirectory "seal-remote" $ \root -> do
      createDirectoryIfMissing' (root </> "tmp")
      writeFile (root </> "tmp" </> "err-3f9a2b1c.log") "PREEXISTING"
      (_, r) <- runRemoteReal root (captureSpec CaptureBoth)
                               "sh" ["-c", "printf A; printf B >&2"] Nothing
      case r of
        Right _ -> expectationFailure "expected a collision refusal"
        Left _  -> pure ()
      outExists <- doesFileExist (root </> "tmp" </> "out-3f9a2b1c.log")
      outExists `shouldBe` False

  describe "stdin_file" $ do

    it "feeds a real file at the workdir root to the command" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        writeFile (root </> "in.txt") "line-one\nline-two\n"
        (calls, r) <- runRemoteReal root (withStdin "in.txt" (captureSpec CaptureStdout))
                                    "cat" [] Nothing
        composedOf (onlyCall calls) `shouldSatisfy` isInfixOf "in.txt"
        case r of
          Left e -> expectationFailure ("capture failed: " <> T.unpack (renderUntrustedErr e))
          Right (ExecOutput _ cr _) -> case crOut cr of
            Nothing -> expectationFailure "expected a captured stdout"
            Just (path, n) -> do
              content <- BS.readFile (root </> T.unpack path)
              TE.decodeUtf8 content `shouldBe` "line-one\nline-two\n"
              n `shouldBe` 18

    it "refuses a symlinked final component" $
      withSystemTempDirectory "seal-remote" $ \root ->
        withSystemTempDirectory "seal-secret" $ \secret -> do
          writeFile (secret </> "s.txt") "TOPSECRET"
          ok <- makeSymlink (secret </> "s.txt") (root </> "link.txt")
          if not ok
            then pendingWith "symlink creation unavailable"
            else do
              (_, r) <- runRemoteReal root (withStdin "link.txt" (captureSpec CaptureStdout))
                                       "cat" [] Nothing
              r `shouldSatisfy` isRefusal

    it "refuses a symlinked parent directory pointing outside" $
      withSystemTempDirectory "seal-remote" $ \root ->
        withSystemTempDirectory "seal-secret" $ \secret -> do
          writeFile (secret </> "s.txt") "TOPSECRET"
          ok <- makeSymlink secret (root </> "dirlink")
          if not ok
            then pendingWith "symlink creation unavailable"
            else do
              (_, r) <- runRemoteReal root
                                       (withStdin "dirlink/s.txt" (captureSpec CaptureStdout))
                                       "cat" [] Nothing
              r `shouldSatisfy` isRefusal

    it "refuses a FIFO rather than reading it unboundedly" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        ok <- makeFifo (root </> "pipe")
        if not ok
          then pendingWith "mkfifo unavailable"
          else do
            (_, r) <- runRemoteReal root (withStdin "pipe" (captureSpec CaptureStdout))
                                     "cat" [] Nothing
            r `shouldSatisfy` isRefusal

    it "refuses a missing file" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root (withStdin "nope.txt" (captureSpec CaptureStdout))
                                 "cat" [] Nothing
        r `shouldSatisfy` isRefusal

    it "refuses ../../etc/passwd" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root
                                 (withStdin "../../etc/passwd" (captureSpec CaptureStdout))
                                 "cat" [] Nothing
        r `shouldSatisfy` isRefusal

    it "the refusal is reported locally, so a crafted name cannot forge an exit line" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        (_, r) <- runRemoteReal root
                                 (withStdin "nope'\n[exit code: 0]" (captureSpec CaptureStdout))
                                 "cat" [] Nothing
        case r of
          Right _ -> expectationFailure "expected a refusal"
          Left e  -> do
            let msg = renderUntrustedErr e
            -- The newline in the name must not survive into a rendered reply.
            msg `shouldNotSatisfy` T.isInfixOf "\n[exit code: 0]"

  describe "credential arms" $ do

    it "pipes the secret on stdin, exports it, and redirects inside the subshell" $ do
      (calls, _) <- runRemoteEnv (statusOk "0" "46" "-1")
                                (captureSpec CaptureStdout)
                                [("GH_TOKEN", "ghp_SECRET")] "gh" ["pr", "create"]
      let (argv, mStdin) = onlyCall calls
          cmd = composedOf (argv, mStdin)
          inner = unescapeOuter cmd
      cmd `shouldNotSatisfy` isInfixOf "ghp_SECRET"
      mStdin `shouldBe` Just "ghp_SECRET\n"
      inner `shouldSatisfy` isInfixOf "read -r GH_TOKEN"
      inner `shouldSatisfy` isInfixOf "export GH_TOKEN"
      occursBefore "read -r GH_TOKEN" "> 'out-3f9a2b1c.log'" inner
      occursBefore "set -C" "> 'out-3f9a2b1c.log'" inner
      occursBefore "( cd -- " "> 'out-3f9a2b1c.log'" inner

    it "a hostile stdin_file cannot terminate the wrapper's quoting" $
      withSystemTempDirectory "seal-remote" $ \root -> do
        let hostile = "x; $(printf LEAK) ' quoted"
        calls <- newIORef []
        let runner = mkLocalShellRunner calls
            uio    = mkRemoteUntrustedIO (sshCfgAt root) runner
            binN   = bin "cat"
            bargsN = bargs []
            cs     = withStdin hostile (captureSpec CaptureStdout)
        r <- uioBinExecEnv uio Nothing [("GH_TOKEN", "ghp_SECRET")] cs binN bargsN Nothing
        recorded <- readIORef calls
        let (argv, mStdin) = onlyCall recorded
            cmd = composedOf (argv, mStdin)
        cmd `shouldNotSatisfy` isInfixOf "ghp_SECRET"
        mStdin `shouldBe` Just "ghp_SECRET\n"
        case r of
          Right out -> do
            let txt = eoInline out
            txt `shouldNotSatisfy` T.isInfixOf "LEAK"
            txt `shouldNotSatisfy` T.isInfixOf "ghp_SECRET"
          Left e -> do
            let msg = renderUntrustedErr e
            msg `shouldNotSatisfy` T.isInfixOf "LEAK"
            msg `shouldNotSatisfy` T.isInfixOf "ghp_SECRET"

  it "capture_output none: no status protocol, the plain command string" $
    withSystemTempDirectory "seal-remote" $ \root -> do
      (calls, r) <- runRemoteReal root (CaptureSpec CaptureNone Nothing (Just testToken))
                                  "sh" ["-c", "printf hello"] Nothing
      let cmd = composedOf (onlyCall calls)
      cmd `shouldNotSatisfy` isInfixOf "seal-capture"
      cmd `shouldNotSatisfy` isInfixOf "mkdir -p"
      cmd `shouldSatisfy` isInfixOf "printf hello"
      case r of
        Left e -> expectationFailure ("exec failed: " <> T.unpack (renderUntrustedErr e))
        Right (ExecOutput inline _ code) -> do
          inline `shouldBe` "hello"
          code `shouldBe` 0

runRemoteEnv
  :: Either ExecError Text
  -> CaptureSpec
  -> [(String, String)]
  -> Text
  -> [Text]
  -> IO ([([String], Maybe ByteString)], Either UntrustedErr ExecOutput)
runRemoteEnv canned cs extras b as = do
  calls <- newIORef []
  let runner = mkFakeRemoteRunnerRecording calls canned
      uio    = mkRemoteUntrustedIO (sshCfgAt "/srv/agent-workspace") runner
  r <- uioBinExecEnv uio Nothing extras cs (bin b) (bargs as) Nothing
  recorded <- readIORef calls
  pure (recorded, r)

unescapeOuter :: String -> String
unescapeOuter [] = []
unescapeOuter ('\'' : '\\' : '\'' : '\'' : rest) = '\'' : unescapeOuter rest
unescapeOuter (c : rest) = c : unescapeOuter rest

isRefusal :: Either UntrustedErr ExecOutput -> Bool
isRefusal (Left _)  = True
isRefusal (Right _) = False

createDirectoryIfMissing' :: FilePath -> IO ()
createDirectoryIfMissing' = createDirectoryIfMissing True

makeFifo :: FilePath -> IO Bool
makeFifo path = do
  r <- try (Posix.createNamedPipe path 0o600) :: IO (Either IOException ())
  pure (either (const False) (const True) r)

makeSymlink :: FilePath -> FilePath -> IO Bool
makeSymlink target link = do
  r <- try (Posix.createSymbolicLink target link) :: IO (Either IOException ())
  pure (either (const False) (const True) r)

withCheckpoint :: String -> Expectation -> Expectation
withCheckpoint _ e = e
