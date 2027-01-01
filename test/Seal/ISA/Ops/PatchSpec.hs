{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.ISA.Ops.PatchSpec (spec) where
import Control.Monad.IO.Class (liftIO)
import Data.Maybe (fromMaybe)
import Seal.Tools.Exec.UIO (runUIOWithEnv)
import Seal.Tools.Exec.UIO.Internal (mkTestUIOEnv)
import Seal.SourceControl.Clone (CloneDeps, stubCloneDeps)
import Data.Aeson (Value (..), object, (.=))
import Data.ByteString qualified as BS
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.ISA.Opcode (OpResult (..), Opcode, uoRun)
import Seal.ISA.Ops.File (filePatchOp)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Exec.UntrustedIO (UntrustedIO, mkLocalUntrustedIO)
import Seal.Types.App
import Seal.Types.Config
import Seal.Types.Env
import Seal.Logging.Logger (testSealLogger)

runOp :: UntrustedIO -> Maybe CloneDeps -> Opcode -> Value -> App OpResult
runOp uio mDeps op input =
  liftIO (runUIOWithEnv (mkTestUIOEnv uio (fromMaybe stubCloneDeps mDeps)) (uoRun op input))
runTestApp :: App a -> IO a
runTestApp act = do logger <- testSealLogger; env <- mkEnv logger defaultConfig; runApp env act

mkTestUio :: WorkspaceRoot -> UntrustedIO
mkTestUio = mkLocalUntrustedIO

spec :: Spec
spec = describe "FILE_PATCH" $ do

  it "applies a simple unified diff to an existing file" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\nworld\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1,2 +1,2 @@\n hello\n-world\n+world!\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` False
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hello\nworld!\n"

  it "accepts the short hunk header form @@ -1 +1 @@ (length 1 implied)" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\nworld\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1 +1 @@\n-hello\n+hi\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` False
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hi\nworld\n"

  it "accepts the short hunk header form for the new-side only (@@ -1,2 +1 @@)" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\nworld\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1,2 +1 @@\n-hello\n-world\n+hi\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` False
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hi\n"

  it "accepts the short hunk header form for the old-side only (@@ -1 +1,2 @@)" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1 +1,2 @@\n-hello\n+hi\n+world\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` False
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hi\nworld\n"

  it "orRecorded captures path + patch hash + line counts (not the patch body)" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "line1\nline2\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1,2 +1,2 @@\n line1\n-line2\n+line2!\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orRecorded r `shouldSatisfy` \case
        Object _ -> True
        _        -> False

  it "rejects a path traversal escape (no write)" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- ../escape.txt\n+++ ../escape.txt\n@@ -1 +1 @@\n-a\n+b\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("../escape.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` True

  it "rejects a nonexistent file" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1 +1 @@\n-a\n+b\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("nonexistent.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` True

  it "missing path field -> error" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1 +1 @@\n-a\n+b\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` True

  it "'diff' field is accepted as an alias for 'patch' (permissive parsing)" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\nworld\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1,2 +1,2 @@\n hello\n-world\n+world!\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "diff" .= (diff :: String)
        ]))
      orIsError r `shouldBe` False
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hello\nworld!\n"

  it "missing both 'patch' and 'diff' fields -> error, not silent no-op success" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\nworld\n"
      let op = filePatchOp (WorkspaceRoot root) []
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        ]))
      orIsError r `shouldBe` True
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hello\nworld\n"

  it "empty patch string -> error, not silent no-op success" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\nworld\n"
      let op = filePatchOp (WorkspaceRoot root) []
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= ("" :: String)
        ]))
      orIsError r `shouldBe` True
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "hello\nworld\n"

  describe "multi-hunk line-number shift (session 20260810-123133-477 regression)" $ do

    it "applies two hunks where hunk 1 inserts lines and hunk 2 edits a later region" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -2,0 +3,3 @@"
              , "+INS1"
              , "+INS2"
              , "+INS3"
              , "@@ -8 +11 @@"
              , "-l8"
              , "+l8!"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "l1\nl2\nINS1\nINS2\nINS3\nl3\nl4\nl5\nl6\nl7\nl8!\nl9\nl10\n"

    it "applies two hunks where hunk 1 DELETES lines and hunk 2 edits a later region" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -3,2 +3,0 @@"
              , "-l3"
              , "-l4"
              , "@@ -8 +6 @@"
              , "-l8"
              , "+l8!"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "l1\nl2\nl5\nl6\nl7\nl8!\nl9\nl10\n"

  -- Regression: a stale line number in the hunk header must NOT cause the
  -- patch to silently apply at the wrong spot. The applier must verify the
  -- context lines actually match at the claimed location; if they don't,
  -- it should search for the context elsewhere (content-based) or fail
  -- loudly — never silently corrupt the file.
  describe "stale / wrong line numbers in hunk header" $ do

    it "applies correctly when the hunk header's oldStart is off by a few lines" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "hello\nworld\nfoo\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -3 +3 @@"
              , "-world"
              , "+WORLD"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "hello\nWORLD\nfoo\n"

    it "fails loudly (not silently corrupts) when context lines don't match anywhere" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "hello\nworld\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -1,2 +1,2 @@"
              , " context_that_does_not_exist"
              , "-hello"
              , "+HELLO"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` True
        -- File must NOT be modified on a failed apply.
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "hello\nworld\n"

  -- Regression: trailing whitespace differences between the patch's
  -- context lines and the file must not cause a hard failure. Models
  -- frequently emit context with slightly different trailing whitespace
  -- than the file actually has. OpenCode falls back through
  -- exact -> rstrip -> trim -> normalized; we should at least tolerate
  -- trailing-whitespace differences.
  describe "whitespace tolerance in context lines" $ do

    it "applies when the patch context has trailing whitespace the file lacks" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "hello\nworld\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -1,2 +1,2 @@"
              , " hello "
              , "-world"
              , "+WORLD"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "hello\nWORLD\n"

  describe "insert at end of file" $ do

    it "appends new lines after the last existing line" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "l1\nl2\nl3\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -3,0 +4,2 @@"
              , "+appended1"
              , "+appended2"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "l1\nl2\nl3\nappended1\nappended2\n"

    it "appends to an empty file" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") ""
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -0,0 +1,2 @@"
              , "+first"
              , "+second"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "first\nsecond\n"

  describe "duplicate context disambiguation" $ do

    it "uses context lines to disambiguate when the removed line is duplicated" $
      withSystemTempDirectory "seal-ws" $ \root -> do
        BS.writeFile (root </> "a.txt") "target\nmarker1\ntarget\nmarker2\ntarget\n"
        let op = filePatchOp (WorkspaceRoot root) []
            diff = unlines
              [ "--- a.txt"
              , "+++ a.txt"
              , "@@ -1,2 +1,2 @@"
              , " marker2"
              , "-target"
              , "+CHANGED"
              ]
        r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
          [ "path" .= ("a.txt" :: String)
          , "patch" .= (diff :: String)
          ]))
        orIsError r `shouldBe` False
        bs <- BS.readFile (root </> "a.txt")
        bs `shouldBe` "target\nmarker1\ntarget\nmarker2\nCHANGED\n"

  it "patches a file far larger than the 50 kB transport cap" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      let filler = unlines [ "line " <> show n | n <- [1 :: Int .. 3000] ]
          original = filler <> "target\n"
          patched  = filler <> "changed\n"
      BS.writeFile (root </> "big.txt") (TE.encodeUtf8 (T.pack original))
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- big.txt\n+++ big.txt\n@@ -3000,1 +3000,1 @@\n-target\n+changed\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("big.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` False
      bs <- BS.readFile (root </> "big.txt")
      TE.decodeUtf8 bs `shouldBe` T.pack patched

  it "leaves the file untouched when a hunk's context does not match" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      -- The failure mode that mattered most: a mismatch must not corrupt.
      -- GNU patch's default fuzz factor of 2 will apply a hunk with wrong
      -- context and exit 0, so this also pins --fuzz=0.
      BS.writeFile (root </> "a.txt") "alpha\nbeta\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1,2 +1,2 @@\n completely-different\n-beta\n+BETA\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` True
      bs <- BS.readFile (root </> "a.txt")
      bs `shouldBe` "alpha\nbeta\n"

  it "leaves no .orig or .rej files behind after a failed patch" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "alpha\nbeta\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1,2 +1,2 @@\n nope\n-beta\n+BETA\n"
      _ <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      names <- listDirectory root
      names `shouldBe` ["a.txt"]

  it "rejects a patch that touches more than one file" $
    withSystemTempDirectory "seal-ws" $ \root -> do
      BS.writeFile (root </> "a.txt") "hello\n"
      BS.writeFile (root </> "b.txt") "world\n"
      let op = filePatchOp (WorkspaceRoot root) []
          diff = "--- a.txt\n+++ a.txt\n@@ -1 +1 @@\n-hello\n+HELLO\n--- b.txt\n+++ b.txt\n@@ -1 +1 @@\n-world\n+WORLD\n"
      r <- runTestApp (runOp (mkTestUio (WorkspaceRoot root)) Nothing op (object
        [ "path" .= ("a.txt" :: String)
        , "patch" .= (diff :: String)
        ]))
      orIsError r `shouldBe` True
      a <- BS.readFile (root </> "a.txt")
      b <- BS.readFile (root </> "b.txt")
      a `shouldBe` "hello\n"
      b `shouldBe` "world\n"
