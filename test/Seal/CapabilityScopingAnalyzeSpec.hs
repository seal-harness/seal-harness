{-# LANGUAGE OverloadedStrings #-}
-- | The structural guards for @seal analyze@ (design §8, §9 tests 24–26, 29,
-- 39).
--
-- Mirrors 'Seal.CapabilityScopingWorkdirFsFailSpec': a source-grep test rather
-- than a type-level barrier, because the invariant is about which modules may
-- *import* what, which Haskell cannot express for a plain function.
--
-- This guard is the sole enforcement of the operator's rule-3 ruling: @seal
-- analyze@ is a human-driven CLI subcommand, and it must never become an
-- opcode or be reachable from an agent-driven path. The scan covers all of
-- @src/@ plus @exe/@, excluding only the analysis subsystem and the CLI
-- wiring that names the subcommand.
--
-- **Non-vacuity matters here.** A guard whose grep silently matches nothing
-- passes vacuously — a rename of a path or a marker would disarm it. So:
-- 'readSrc' fails rather than returning @\"\"@, the resolved root is asserted
-- to hold @seal-harness.cabal@, every named module must resolve, and the scan
-- asserts a minimum module count.
module Seal.CapabilityScopingAnalyzeSpec (spec, prime) where

import Control.Exception (IOException, catch, evaluate)
import Data.Char (isDigit, toLower)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf)
import System.Directory
  ( doesDirectoryExist, doesFileExist, getCurrentDirectory, listDirectory )
import System.FilePath (takeDirectory, (</>))
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec

spec :: Spec
spec = describe "Capability scoping — analyze guards (design §8 tests 24-26, 29, 39)" $ do

  describe "the guard resolves the real package root (finding 91)" $ do

    it "the resolved root holds seal-harness.cabal (not '.')" $ do
      let full = packageRoot </> "seal-harness.cabal"
      packageRoot `shouldNotBe` "."
      exists <- doesFileExist full
      exists `shouldBe` True

  describe "the analyze command must never become an opcode (tests 24, 39)" $ do

    it "no module outside the analysis subsystem imports Seal.Analyze* / Seal.Command.Analyze" $ do
      paths <- allHaskellFiles
      let scanned = [ p | p <- paths, not (exemptFromScan p) ]
      length scanned `shouldSatisfy` (> 200)
      hits <- mapM (\p -> do
        body <- readSrc p
        pure [ (p, m) | m <- forbiddenFor p, m `isInfixOf` body ]) scanned
      concat hits `shouldBe` []

    it "non-vacuity: every named analysis module resolves and is non-empty" $ do
      mapM_ (\p -> do
        body <- readSrc p
        length body `shouldSatisfy` (> 500)) analysisModules

    it "the inverse guard (test 39): nothing under src/Seal/ISA/ names analyze" $ do
      isa <- filter ("src/Seal/ISA/" `isPrefixOf`) <$> allHaskellFiles
      length isa `shouldSatisfy` (> 15)
      bodies <- mapM readSrc isa
      let hits = [ p | (p, b) <- zip isa bodies, "analy" `isInfixOf` map toLower b ]
      hits `shouldBe` []

    it "the inverse guard (test 39): no OpName literal spells analyze" $ do
      paths <- allHaskellFiles
      bodies <- mapM readSrc paths
      let hits = [ p | (p, b) <- zip paths bodies
                     , any (`isInfixOf` b) ["OpName \"ANALYZE", "OpName \"PROFILE"] ]
      hits `shouldBe` []
      let opNameFiles = [ () | b <- bodies, "OpName \"" `isInfixOf` b ]
      length opNameFiles `shouldSatisfy` (> 20)

    it "the inverse guard (test 39): Seal.Analyze.Write imports no ISA dispatch" $ do
      w <- readSrc "src/Seal/Analyze/Write.hs"
      w `shouldNotSatisfy` isInfixOf "Seal.ISA"
      w `shouldNotSatisfy` isInfixOf "Seal.Gateway"

  describe "the analysis is pure (test 25)" $ do

    it "every analysis module except Write imports no IO" $ do
      mapM_ (\p -> do
        body <- readSrc p
        length body `shouldSatisfy` (> 500)
        mapM_ (\m -> body `shouldNotSatisfy` isInfixOf m) ioImports) ioFreeModules

    it "the analysis never reaches the vault or the dispatcher" $ do
      mapM_ (\p -> do
        body <- readSrc p
        mapM_ (\m -> body `shouldNotSatisfy` isInfixOf m)
          ["Seal.ISA.Dispatch", "Seal.Security", "Seal.Config.Paths"])
        ioFreeModules

  describe "exactly one module writes (test 26)" $ do

    it "the command and the pure modules import no write functions" $ do
      bodies <- mapM readSrc (commandModule : ioFreeModules)
      let scanned = concat bodies
      mapM_ (\m -> scanned `shouldNotSatisfy` isInfixOf m)
        [ "System.Directory.renameFile"
        , "renameFile "
        , "removeFile "
        , "createDirectory"
        , "openTempFile"
        , "import System.Posix"
        ]

    it "Seal.Analyze.Write is the module that holds the write primitives" $ do
      w <- readSrc "src/Seal/Analyze/Write.hs"
      length w `shouldSatisfy` (> 500)
      w `shouldSatisfy` isInfixOf "openBinaryTempFile"
      w `shouldSatisfy` isInfixOf "renameFile"

    it "Seal.Analyze.Write does not create directories or run processes" $ do
      w <- readSrc "src/Seal/Analyze/Write.hs"
      w `shouldNotSatisfy` isInfixOf "createDirectory"
      w `shouldNotSatisfy` isInfixOf "System.Process"

  describe "every sanitizeField call site takes its bound from boundFor (test 33)" $ do

    it "no src/ call site passes a numeric literal bound" $ do
      paths <- filter ("src/" `isPrefixOf`) <$> allHaskellFiles
      length paths `shouldSatisfy` (> 200)
      bodies <- mapM readSrc paths
      let offences = [ (p, l) | (p, b) <- zip paths bodies
                              , l <- nonCommentLines b
                              , hasLiteralBound l ]
      offences `shouldBe` []
      let named = [ l | b <- bodies, l <- nonCommentLines b
                      , "sanitizeFieldNamed" `isInfixOf` l ]
      named `shouldNotSatisfy` null

  describe "the truncation replay runs the loop's own code (decision 3)" $ do

    it "Seal.Analyze.Context imports Seal.Agent.ContextCompaction and calls planRequest" $ do
      ctx <- readSrc "src/Seal/Analyze/Context.hs"
      ctx `shouldSatisfy` isInfixOf "Seal.Agent.ContextCompaction"
      ctx `shouldSatisfy` isInfixOf "planRequest"
      -- It must not mirror the arithmetic: either the estimate or the
      -- compaction decision re-implemented would pass every behavioural test
      -- while breaking the "the estimate and the decision are the loop's"
      -- invariant.
      ctx `shouldNotSatisfy` isInfixOf "modelContextWindow"
      ctx `shouldNotSatisfy` isInfixOf "truncateMessages"

    it "Context never imports Seal.ISA.RepeatDetect (finding 123)" $ do
      ctx <- readSrc "src/Seal/Analyze/Context.hs"
      ctx `shouldNotSatisfy` isInfixOf "Seal.ISA.RepeatDetect"

    it "Analyse, Context and Render never import Seal.ISA.RepeatDetect" $ do
      mapM_ (\p -> do
        b <- readSrc p
        length b `shouldSatisfy` (> 500)
        b `shouldNotSatisfy` isInfixOf "Seal.ISA.RepeatDetect")
        [ "src/Seal/Analyze/Analyse.hs", "src/Seal/Analyze/Context.hs"
        , "src/Seal/Analyze/Render.hs" ]

  describe "the CSV neutralisation lives in the writer, not the row model" $ do

    it "sanitizeField does not apply csvNeutralise" $ do
      t <- readSrc "src/Seal/Analyze/Types.hs"
      t `shouldSatisfy` (not . null)
      -- sanitizeField's body must not call csvNeutralise; the definition site
      -- of csvNeutralise itself is fine, so look for a call inside the
      -- sanitizeField block.
      body <- sanitizeBody t
      length body `shouldSatisfy` (> 100)
      body `shouldNotSatisfy` isInfixOf "csvNeutralise"

  describe "the renamed subcommand left no stale literal (test 29)" $ do

    it "no non-comment line in src/ spells 'seal profile'" $ do
      paths <- filter ("src/" `isPrefixOf`) <$> allHaskellFiles
      length paths `shouldSatisfy` (> 200)
      bodies <- mapM readSrc paths
      let offences = [ (p, l) | (p, b) <- zip paths bodies
                              , l <- nonCommentLines b
                              , "seal profile" `isInfixOf` l ]
      offences `shouldBe` []
      let anchors = [ p | (p, b) <- zip paths bodies
                        , any ("seal analyze" `isInfixOf`) (nonCommentLines b) ]
      anchors `shouldNotSatisfy` null

ioFreeModules :: [FilePath]
ioFreeModules =
  [ "src/Seal/Analyze/Types.hs"
  , "src/Seal/Analyze/Analyse.hs"
  , "src/Seal/Analyze/Render.hs"
  , "src/Seal/Analyze/Context.hs"
  , "src/Seal/Agent/ContextUsage.hs"
  , "src/Seal/Agent/ContextCompaction.hs"
  ]

analysisModules :: [FilePath]
analysisModules =
  [ "src/Seal/Analyze/Types.hs"
  , "src/Seal/Analyze/Analyse.hs"
  , "src/Seal/Analyze/Render.hs"
  , "src/Seal/Analyze/Context.hs"
  , "src/Seal/Analyze/Write.hs"
  , "src/Seal/Command/Analyze.hs"
  ]

commandModule :: FilePath
commandModule = "src/Seal/Command/Analyze.hs"

exemptFromScan :: FilePath -> Bool
exemptFromScan p =
  ("src/Seal/Analyze/" `isPrefixOf` p)
    || p == commandModule

forbiddenFor :: FilePath -> [String]
forbiddenFor p
  | p `elem` cliWiring = ["Seal.Analyze"]
  | otherwise = ["Seal.Analyze", "Seal.Command.Analyze"]

cliWiring :: [FilePath]
cliWiring = ["src/Seal/AppMain.hs"]

-- | Import substrings that must not appear in an IO-free module (finding 125).
ioImports :: [String]
ioImports =
  [ "import System.IO"
  , "System.IO.Unsafe"
  , "unsafePerformIO"
  , "System.Environment"
  , "Network"
  , "Data.IORef"
  , "Control.Concurrent"
  , "Debug.Trace"
  , "Data.Text.IO"
  , "Data.ByteString.IO"
  , "System.Directory"
  , "System.Process"
  , "System.Posix"
  , "Unsafe.Coerce"
  ]

nonCommentLines :: String -> [String]
nonCommentLines = filter (not . isComment) . lines
  where
    isComment l = "--" `isPrefixOf` dropWhile (`elem` (" \t" :: String)) l

sanitizeBody :: String -> IO String
sanitizeBody src = case dropWhile (not . isInfixOf "sanitizeField ::") (lines src) of
  [] -> fail "guard: sanitizeField :: not found in src/Seal/Analyze/Types.hs"
  (sig : rest) -> case dropWhile (not . definesSanitize) rest of
    [] -> fail "guard: sanitizeField's definition line not found"
    (def : rest') -> pure (unlines (sig : def : takeWhile indented rest'))
  where
    definesSanitize l = "sanitizeField " `isPrefixOf` l
    indented l = case l of
      (c : _) -> c `elem` (" \t" :: String)
      []      -> False

hasLiteralBound :: String -> Bool
hasLiteralBound l = any (\i ->
    let rest = drop i l
    in "sanitizeField " `isInfixOf` take 14 rest
         && case dropWhile (== ' ') (drop 14 rest) of
              (c : _) -> isDigit c
              []      -> False)
  [ j | (j, _) <- zip [0 ..] l, "sanitizeField " `isInfixOf` take 14 (drop j l) ]

allHaskellFiles :: IO [FilePath]
allHaskellFiles = concat <$> mapM haskellFiles ["src", "exe"]

haskellFiles :: FilePath -> IO [FilePath]
haskellFiles = go
  where
    go r = do
      let dir = packageRoot </> r
      exists <- doesDirectoryExist dir
      if not exists then pure [] else do
        entries <- listDirectory dir
        concat <$> mapM (\e -> do
          let r' = r </> e
              p = packageRoot </> r'
          isDir <- doesDirectoryExist p
          isFile <- doesFileExist p
          if isDir then go r'
            else pure [ r' | isFile, ".hs" `isSuffixOf` r' ]) entries

readSrc :: FilePath -> IO String
readSrc p = do
  let full = packageRoot </> p
  exists <- doesFileExist full
  if not exists
    then fail ("guard: source file not found: " <> full)
    else do
      s <- readFile full `catch` \(e :: IOException) ->
             fail ("guard: cannot read " <> full <> ": " <> show e)
      _ <- evaluate (length s)
      pure s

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
      present <- doesDirectoryExist (dir </> "src" </> "Seal" </> "Analyze")
      if marker && present
        then pure dir
        else do
          let parent = takeDirectory dir
          if parent == dir then pure "." else walk parent

prime :: IO ()
prime = packageRoot `seq` pure ()
