{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE CPP #-}
-- | The structural guards for @seal profile@ (design §9 tests 27–29b).
--
-- Mirrors 'Seal.CapabilityScopingWorkdirFsFailSpec': a source-grep test rather
-- than a type-level barrier, because the invariant is about which modules may
-- *import* what, which Haskell cannot express for a plain function.
--
-- This guard is the sole enforcement of the operator's rule-3 ruling: @seal
-- profile@ is a human-driven CLI subcommand, and it must never become an
-- opcode or be reachable from an agent-driven path. If a future change wires
-- it into @src/Seal/ISA/@, @src/Seal/Gateway/@ or @src/Seal/Agent/@, this test
-- fails before it ships.
--
-- **Non-vacuity matters here.** The in-repo precedent's @readSrc@ returns "" for
-- a missing file and then asserts "no offenders" — a silent pass when the suite
-- runs outside the package root. For a guard whose whole job is to hold a
-- security line, a silent pass is unacceptable, so every check below first
-- asserts that the enumeration it greps is non-empty.
module Seal.CapabilityScopingProfileSpec (spec, prime) where

import Control.Exception (IOException, catch)
import System.IO.Unsafe (unsafePerformIO)
import Data.List (isInfixOf, isSuffixOf)
import System.Directory (doesDirectoryExist, doesFileExist, getCurrentDirectory, listDirectory)
import System.FilePath (takeDirectory, (</>))
import Test.Hspec

spec :: Spec
spec = describe "Capability scoping — profile guards (design §9 tests 27-29b)" $ do

  describe "the profile command must never become an opcode (test 27)" $ do

    it "no ISA/Gateway/Agent module imports Seal.Command.Profile or Seal.Profile.*" $ do
      offenders <- concat <$> mapM scanForbidden ["src/Seal/ISA", "src/Seal/Gateway", "src/Seal/Agent"]
      -- Non-vacuity: the scan must have actually looked at modules.
      paths <- concat <$> mapM haskellFiles ["src/Seal/ISA", "src/Seal/Gateway", "src/Seal/Agent"]
      let scanned = length paths
      scanned `shouldSatisfy` (> 20)
      offenders `shouldBe` []

  describe "the analysis is pure (test 28)" $ do

    it "Analyse and Render import no IO or path modules" $ do
      a <- readSrc "src/Seal/Profile/Analyse.hs"
      r <- readSrc "src/Seal/Profile/Render.hs"
      a `shouldSatisfy` (not . null)
      r `shouldSatisfy` (not . null)
      mapM_ (\m -> (a <> r) `shouldNotSatisfy` isInfixOf m)
        [ "import System.Directory"
        , "import System.Process"
        , "import System.Posix"
        , "import Seal.Config.Paths"
        ]

  describe "exactly one module writes (tests 29, 29b)" $ do

    it "the command and the pure modules import no write functions" $ do
      c <- readSrc "src/Seal/Command/Profile.hs"
      a <- readSrc "src/Seal/Profile/Analyse.hs"
      r <- readSrc "src/Seal/Profile/Render.hs"
      c `shouldSatisfy` (not . null)
      let scanned = c <> a <> r
      mapM_ (\m -> scanned `shouldNotSatisfy` isInfixOf m)
        [ "System.Directory.renameFile"
        , "renameFile "
        , "removeFile "
        , "createDirectory"
        , "openTempFile"
        , "import System.Posix"
        ]

    it "Seal.Profile.Write is the module that holds the write primitives" $ do
      w <- readSrc "src/Seal/Profile/Write.hs"
      w `shouldSatisfy` (not . null)
      -- The call-site set must be non-empty before we assert anything about it:
      -- a grep matching nothing would satisfy "every matched path is safe".
      w `shouldSatisfy` isInfixOf "openBinaryTempFile"
      w `shouldSatisfy` isInfixOf "renameFile"

    it "Seal.Profile.Write does not create directories or run processes" $ do
      w <- readSrc "src/Seal/Profile/Write.hs"
      w `shouldSatisfy` (not . null)
      w `shouldNotSatisfy` isInfixOf "createDirectory"
      w `shouldNotSatisfy` isInfixOf "System.Process"

  describe "the CSV neutralisation lives in the writer, not the row model" $ do

    it "sanitizeField does not apply csvNeutralise" $ do
      t <- readSrc "src/Seal/Profile/Types.hs"
      t `shouldSatisfy` (not . null)
      -- sanitizeField's body must not call csvNeutralise; the definition site
      -- of csvNeutralise itself is fine, so look for a call inside the
      -- sanitizeField block.
      sanitizeBody t `shouldNotSatisfy` isInfixOf "csvNeutralise"

-- | The text of the @sanitizeField@ definition, up to the next top-level
-- declaration.
sanitizeBody :: String -> String
sanitizeBody src = case dropWhile (not . isInfixOf "sanitizeField ::") (lines src) of
  [] -> ""
  ls -> unlines (takeWhile (not . startsTopLevel) (drop 1 ls))
  where
    startsTopLevel l = case l of
      (c : _) -> c `notElem` (" \t" :: String)
      []      -> False

-- | Every @.hs@ file under a directory, recursively.
haskellFiles :: FilePath -> IO [FilePath]
haskellFiles rel = do
  let dir = packageRoot </> rel
  exists <- doesDirectoryExist dir
  if not exists then pure [] else do
    entries <- listDirectory dir
    concat <$> mapM (\e -> do
      let p = dir </> e
      isDir <- doesDirectoryExist p
      isFile <- doesFileExist p
      if isDir then haskellFiles p
        else pure [ p | isFile, ".hs" `isSuffixOf` p ]) entries

-- | Modules under a directory that import the forbidden targets.
scanForbidden :: FilePath -> IO [FilePath]
scanForbidden dir = do
  fs <- haskellFiles dir
  hits <- mapM (\f -> do
    body <- readSrc f
    pure [ f | any (`isInfixOf` body)
                 [ "Seal.Command.Profile"
                 , "Seal.Profile.Analyse"
                 , "Seal.Profile.Render"
                 , "Seal.Profile.Write"
                 , "Seal.Profile.Types"
                 ] ]) fs
  pure (concat hits)

readSrc :: FilePath -> IO String
readSrc p = readFile (packageRoot </> p) `catch` \(_ :: IOException) -> pure ""

-- | The package root, resolved **once** and cached.
--
-- Resolving per call is not enough: other specs in the suite move the process
-- CWD (a temp-dir cleanup can leave it deleted), so a late guard would resolve
-- from the wrong place and pass vacuously. Capturing the root the first time
-- (from a healthy CWD) makes the guards independent of suite ordering.
packageRoot :: FilePath
packageRoot = unsafePerformIO findRoot
{-# NOINLINE packageRoot #-}

findRoot :: IO FilePath
findRoot = do
  cwd <- getCurrentDirectory `catch` \(_ :: IOException) -> pure "/"
  walk cwd
  where
    walk dir = do
      marker <- doesFileExist (dir </> "seal-harness.cabal")
      present <- doesDirectoryExist (dir </> "src" </> "Seal" </> "Profile")
      if marker && present
        then pure dir
        else do
          let parent = takeDirectory dir
          if parent == dir then pure "." else walk parent

-- | Force the package-root resolution now, while the CWD is still healthy.
-- @Main.hs@ calls this before any spec body runs.
prime :: IO ()
prime = packageRoot `seq` pure ()
