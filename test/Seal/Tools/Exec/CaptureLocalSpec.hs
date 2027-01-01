{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.CaptureLocalSpec (spec) where

import Test.Hspec

#if !defined(REMOTE_ONLY_UNTRUSTED)
import Control.Exception (IOException, try)
import Data.ByteString qualified as ByteString
import qualified System.Directory
import qualified System.Posix.Files
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  (doesDirectoryExist, doesFileExist, getFileSize, listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args (mkBinArg, mkBinName)
import Seal.Tools.Exec.Capture
import Seal.Tools.Exec.Types (mkRemotePath)
import Seal.Tools.Exec.UntrustedIO
  ( UntrustedErr, UntrustedIO (..), mkLocalUntrustedIO, renderUntrustedErr )
#endif

#if defined(REMOTE_ONLY_UNTRUSTED)
spec :: Spec
spec = describe "Seal.Tools.Exec.CaptureLocal (omitted from this build)" $
  it "-f remote-only-untrusted omits the local executor" $
    pendingWith "local executor absent from the hardened build"
#else
runSh :: FilePath -> CaptureSpec -> String -> IO (Either UntrustedErr ExecOutput)
runSh wsRoot cs script =
  case (mkBinName "sh", traverse mkBinArg ["-c", T.pack script]) of
    (Right n, Right as) ->
      uioBinExec (mkLocalUntrustedIO (WorkspaceRoot wsRoot)) Nothing cs n as Nothing
    _ -> error "unreachable: literal bin/args rejected"

sizeOnDisk :: FilePath -> Text -> IO Integer
sizeOnDisk wsRoot rel = getFileSize (wsRoot </> T.unpack rel)

spec :: Spec
spec = describe "Seal.Tools.Exec.Capture (local arm)" $ do

  describe "stdout capture" $ do

    it "writes stdout to a file and reports its real byte length" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureStdout Nothing Nothing) "printf hello"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr code) -> do
            code `shouldBe` 0
            case crOut cr of
              Nothing -> expectationFailure "expected a captured stdout"
              Just (path, n) -> do
                n `shouldBe` 5
                actual <- sizeOnDisk ws path
                actual `shouldBe` n

    it "captures output larger than the 50 KB inline cap without truncating" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureStdout Nothing Nothing)
                    "head -c 200000 /dev/zero"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr _) ->
            case crOut cr of
              Nothing -> expectationFailure "expected a captured stdout"
              Just (path, n) -> do
                n `shouldBe` 200000
                actual <- sizeOnDisk ws path
                actual `shouldBe` n

  describe "stream selection" $ do

    it "captures stderr and still returns stdout inline" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureStderr Nothing Nothing)
                    "printf out; printf oops >&2"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput inline cr _) -> do
            crOut cr `shouldBe` Nothing
            inline `shouldSatisfy` T.isInfixOf "out"
            case crErr cr of
              Nothing -> expectationFailure "expected a captured stderr"
              Just (path, n) -> do
                n `shouldBe` 4
                actual <- sizeOnDisk ws path
                actual `shouldBe` n
                path `shouldSatisfy` T.isPrefixOf "tmp/err-"

    it "captures both streams to two distinct files, contents not swapped" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureBoth Nothing Nothing)
                    "printf OUT; printf ERR >&2"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr _) ->
            case (crOut cr, crErr cr) of
              (Just (op, on'), Just (ep, en)) -> do
                op `shouldNotBe` ep
                op `shouldSatisfy` T.isPrefixOf "tmp/out-"
                ep `shouldSatisfy` T.isPrefixOf "tmp/err-"
                on' `shouldBe` 3
                en `shouldBe` 3
                outBytes <- TE.decodeUtf8 <$> readFileBS (ws </> T.unpack op)
                errBytes <- TE.decodeUtf8 <$> readFileBS (ws </> T.unpack ep)
                outBytes `shouldBe` "OUT"
                errBytes `shouldBe` "ERR"
              other -> expectationFailure ("expected both captured, got " <> show other)

  describe "combined capture" $ do

    it "puts both streams in one file, in the child's order, with one size" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureBothCombined Nothing Nothing)
                    "echo A; echo B >&2; echo C; echo D >&2"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr _) ->
            case crOut cr of
              Nothing -> expectationFailure "expected a combined capture"
              Just (path, n) -> do
                crErr cr `shouldBe` Just (path, n)
                n `shouldSatisfy` (> 0)
                path `shouldSatisfy` T.isPrefixOf "tmp/output-"
                T.unpack path `shouldSatisfy` \p -> take 3 (drop 11 p) /= ""
                content <- TE.decodeUtf8 <$> readFileBS (ws </> T.unpack path)
                T.lines content `shouldBe` ["A", "B", "C", "D"]
                n `shouldBe` 8
                actual <- sizeOnDisk ws path
                actual `shouldBe` n

    it "does not truncate the combined file to the stderr-only content" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureBothCombined Nothing Nothing)
                    "printf AAAAA; printf BB >&2"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr _) ->
            case crOut cr of
              Nothing -> expectationFailure "expected a combined capture"
              Just (path, n) -> do
                n `shouldBe` 7
                actual <- sizeOnDisk ws path
                actual `shouldBe` n

  it "creates an empty file (0 bytes) for a stream that produced nothing" $
    withSystemTempDirectory "seal-cap" $ \ws -> do
      r <- runSh ws (CaptureSpec CaptureStderr Nothing Nothing) "true"
      case r of
        Left e -> expectationFailure ("capture failed: " <> show e)
        Right (ExecOutput _ cr _) ->
          case crErr cr of
            Nothing -> expectationFailure "expected a captured (empty) stderr"
            Just (path, n) -> do
              n `shouldBe` 0
              exists <- doesFileExist (ws </> T.unpack path)
              exists `shouldBe` True

  describe "stdin_file" $ do

    it "feeds the named file's contents to the command" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        writeFile (ws </> "in.txt") "line-one\nline-two\n"
        r <- runSh ws (CaptureSpec CaptureStdout (Just "in.txt") Nothing) "cat"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr _) ->
            case crOut cr of
              Nothing -> expectationFailure "expected a captured stdout"
              Just (path, _) -> do
                content <- TE.decodeUtf8 <$> readFileBS (ws </> T.unpack path)
                content `shouldBe` "line-one\nline-two\n"

    it "reports a missing stdin_file as a path error, not 'not implemented'" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureStdout (Just "nope.txt") Nothing) "cat"
        case r of
          Right _ -> expectationFailure "expected a refusal for a missing stdin_file"
          Left e -> do
            show e `shouldNotSatisfy` \s -> "ExecNotImplemented" `isInfix` s
            renderUntrustedErr e `shouldSatisfy` \t ->
              "PathDoesNotExist" `T.isInfixOf` t

    it "refuses a FIFO as stdin_file rather than reading it unboundedly" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        let fifo = ws </> "pipe"
        ok <- makeFifo fifo
        if not ok
          then pendingWith "mkfifo unavailable"
          else do
            r <- runSh ws (CaptureSpec CaptureStdout (Just "pipe") Nothing) "cat"
            case r of
              Right _  -> expectationFailure "expected a FIFO to be refused"
              Left _   -> pure ()

  describe "name collision" $ do

    it "refuses on an existing name, leaves it untouched, and does not retry" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        createDirectoryIfMissing' (ws </> "tmp")
        let tok  = "deadbeef"
            path = ws </> "tmp" </> "out-deadbeef.log"
        writeFile path "PREEXISTING"
        r <- runSh ws (CaptureSpec CaptureStdout Nothing (Just tok)) "printf NEW"
        case r of
          Right _ -> expectationFailure "expected a collision refusal"
          Left _  -> pure ()
        content <- readFile path
        content `shouldBe` "PREEXISTING"
        names <- listDirectory (ws </> "tmp")
        names `shouldBe` ["out-deadbeef.log"]

  describe "no capture (requirement 13)" $ do

    it "still truncates at 50 KB with the existing marker" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws noCapture "head -c 200000 /dev/zero"
        case r of
          Left e -> expectationFailure ("exec failed: " <> show e)
          Right (ExecOutput inline _ _code) -> do
            inline `shouldSatisfy` T.isInfixOf "[output truncated at 50000 bytes"

    it "keeps the not-implemented mapping for a missing binary" $
      case mkBinName "definitely-not-a-real-binary-xyz" of
        Left _ -> pendingWith "unreachable"
        Right n -> do
          r <- uioBinExec (mkLocalUntrustedIO (WorkspaceRoot ".")) Nothing noCapture n [] Nothing
          case r of
            Left e -> show e `shouldSatisfy` \s -> "ExecNotImplemented" `isInfix` s
            Right _ -> expectationFailure "expected ExecNotImplemented"

  describe "the tmp/ directory" $ do

    it "is created when absent, so the first capture in a fresh workdir works" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        exists <- doesDirectoryExist (ws </> "tmp")
        exists `shouldBe` False
        r <- runSh ws (CaptureSpec CaptureStdout Nothing Nothing) "printf hi"
        r `shouldSatisfy` \case Left _ -> False; Right _ -> True
        nowThere <- doesDirectoryExist (ws </> "tmp")
        nowThere `shouldBe` True

    it "is refused when it is a symlink to a directory outside the workdir" $
      withSystemTempDirectory "seal-cap" $ \ws ->
        withSystemTempDirectory "seal-outside" $ \outside -> do
          ok <- makeSymlink outside (ws </> "tmp")
          if not ok
            then pendingWith "symlink creation unavailable"
            else do
              r <- runSh ws (CaptureSpec CaptureStdout Nothing Nothing) "printf hi"
              r `shouldSatisfy` \case Left _ -> True; Right _ -> False
              leaked <- listDirectory outside
              leaked `shouldBe` []

    it "writes the capture file at mode 0600" $
      withSystemTempDirectory "seal-cap" $ \ws -> do
        r <- runSh ws (CaptureSpec CaptureStdout Nothing Nothing) "printf hi"
        case r of
          Left e -> expectationFailure ("capture failed: " <> show e)
          Right (ExecOutput _ cr _) ->
            case crOut cr of
              Nothing -> expectationFailure "expected a captured stdout"
              Just (path, _) -> do
                mode <- fileMode (ws </> T.unpack path)
                mode `shouldBe` 0o600

  it "keeps the capture in <workdir>/tmp even when cwd names a subdirectory" $
    withSystemTempDirectory "seal-cap" $ \ws -> do
      createDirectoryIfMissing' (ws </> "sub")
      case (mkBinName "sh", traverse mkBinArg ["-c", "printf hi"]) of
        (Right n, Right as) ->
          case mkRemotePath "sub" of
            Left e -> expectationFailure ("bad path: " <> show e)
            Right cwd -> do
              r <- uioBinExec (mkLocalUntrustedIO (WorkspaceRoot ws)) Nothing
                              (CaptureSpec CaptureStdout Nothing Nothing) n as (Just cwd)
              case r of
                Left e -> expectationFailure ("capture failed: " <> show e)
                Right (ExecOutput _ cr _) ->
                  case crOut cr of
                    Nothing -> expectationFailure "expected a captured stdout"
                    Just (path, _) -> do
                      path `shouldSatisfy` T.isPrefixOf "tmp/"
                      inWorkdir <- doesFileExist (ws </> T.unpack path)
                      inWorkdir `shouldBe` True
                      inSub <- doesDirectoryExist (ws </> "sub" </> "tmp")
                      inSub `shouldBe` False
        _ -> error "unreachable"

  it "refuses a stdin_file whose final component is a symlink" $
    withSystemTempDirectory "seal-cap" $ \ws ->
      withSystemTempDirectory "seal-secret" $ \secret -> do
        writeFile (secret </> "secret.txt") "TOPSECRET"
        ok <- makeSymlink (secret </> "secret.txt") (ws </> "link.txt")
        if not ok
          then pendingWith "symlink creation unavailable"
          else do
            r <- runSh ws (CaptureSpec CaptureStdout (Just "link.txt") Nothing) "cat"
            case r of
              Right _ -> expectationFailure "expected a symlinked stdin_file to be refused"
              Left _  -> pure ()

createDirectoryIfMissing' :: FilePath -> IO ()
createDirectoryIfMissing' = System.Directory.createDirectoryIfMissing True

readFileBS :: FilePath -> IO ByteString.ByteString
readFileBS = ByteString.readFile

makeFifo :: FilePath -> IO Bool
makeFifo path = do
  r <- try (System.Posix.Files.createNamedPipe path 0o600) :: IO (Either IOException ())
  pure (either (const False) (const True) r)

makeSymlink :: FilePath -> FilePath -> IO Bool
makeSymlink target link = do
  r <- try (System.Posix.Files.createSymbolicLink target link) :: IO (Either IOException ())
  pure (either (const False) (const True) r)

fileMode :: FilePath -> IO Integer
fileMode path = do
  st <- System.Posix.Files.getFileStatus path
  pure (fromIntegral (System.Posix.Files.fileMode st) `mod` 0o1000)

isInfix :: String -> String -> Bool
isInfix needle hay = any (isPrefixOf' needle) (tails' hay)

isPrefixOf' :: Eq a => [a] -> [a] -> Bool
isPrefixOf' [] _ = True
isPrefixOf' _ [] = False
isPrefixOf' (x : xs) (y : ys) = x == y && isPrefixOf' xs ys

tails' :: [a] -> [[a]]
tails' [] = [[]]
tails' l@(_ : xs) = l : tails' xs
#endif
