{-# LANGUAGE OverloadedStrings #-}
-- | Textual pins on the developer-path entry points that cannot be imported.
--
-- The non-Nix developer path rests on a few files that are not Haskell and are
-- not type-checked: the e2e launcher (@frontend/e2e/global-setup.ts@ — the
-- frontend's @tsconfig.json@ includes only @src/@), the Makefile, and the
-- walkthrough shell script. None of them can be exercised from the test suite
-- cheaply, so each is pinned by the source text it must still contain. That is
-- the technique 'Seal.Scripts.InstallScriptSpec' and
-- 'Seal.Tools.Exec.HardenedBuildSpec' already use, and it is what turns a
-- silently re-introduced Nix dependency into a red test.
--
-- The files are read from the package source tree resolved by
-- 'Seal.TestHelpers.SourceTree.sourceRootFor', never from the process CWD:
-- another spec in this suite leaves the CWD in a temporary directory that it
-- then deletes, and the fallback for a build layout with no tree names the fix
-- instead of returning @\"\"@ and letting a "must not contain" pin pass
-- vacuously.
--
-- Sections: the Makefile parser and the four assertions that keep the recipes
-- free of Nix, the e2e launcher's cabal probe, and the walkthrough's cabal
-- preference.
module Seal.Scripts.MakefileSpec (spec, MakeTarget (..), parseMakefile) where

import Data.Char
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.FilePath ((</>))
import Test.Hspec

import Seal.TestHelpers.SourceTree qualified as SourceTree

-- | One target of a Makefile, as the parser below sees it.
data MakeTarget = MakeTarget
  { mtName :: Text
  -- ^ the part before the first @:@
  , mtPrereqs :: [Text]
  -- ^ the whitespace-separated words after the @:@, up to a @##@ comment
  , mtRecipe :: [Text]
  -- ^ the tab-indented lines that follow, each with its tab and trailing
  -- whitespace removed
  }
  deriving stock (Eq, Show)

-- | Parse the targets out of a Makefile's text.
--
-- Deliberately a small line-based reader rather than a Make implementation: the
-- spec needs to ask "which recipe lines belong to which target", and the rules
-- below are enough for this repo's Makefile. The rules:
--
--   * a target header is a line that does not start with a tab, has a @:@,
--     and whose pre-colon part is non-empty, holds no whitespace and no @=@,
--     and does not start with @.@. That admits @build:@, @check-agents:@ and
--     @frontend\/node_modules\/.package-lock.json:@, and rejects @NIX := …@,
--     @ARGS ?=@, @.DEFAULT_GOAL := help@, @.PHONY: …@ and comment lines;
--   * a recipe is the lines immediately after a header that start with a tab,
--     plus the continuation lines (the previous recipe line ended with @\\@)
--     that follow them;
--   * everything else is skipped.
parseMakefile :: Text -> [MakeTarget]
parseMakefile = go . T.lines
  where
    go [] = []
    go (ln : rest)
      | isTargetHeader ln =
          let (name, prereqs) = headerParts ln
              (recipe, remaining) = takeRecipe rest
          in MakeTarget { mtName = name, mtPrereqs = prereqs, mtRecipe = recipe }
               : go remaining
      | otherwise = go rest

-- | A line that opens a target rule (or names a special target).
isTargetHeader :: Text -> Bool
isTargetHeader ln
  | "\t" `T.isPrefixOf` ln = False
  | T.null namePart = False
  | T.null colonPart = False
  | T.any isSpace namePart = False
  | T.any (== '=') namePart = False
  | "." `T.isPrefixOf` namePart = False
  | otherwise = True
  where
    -- Not before/after: hspec exports both, and -Wname-shadowing is on.
    (namePart, colonPart) = T.breakOn ":" ln

-- | The target's name and its prerequisites.
headerParts :: Text -> (Text, [Text])
headerParts ln =
  let (name, fromColon) = T.breakOn ":" ln
      -- `## …` is the help text, not prerequisites.
      noComment = fst (T.breakOn "##" (T.drop 1 fromColon))
  in (name, T.words noComment)

-- | The recipe belonging to the header just seen, and the lines left over.
takeRecipe :: [Text] -> ([Text], [Text])
takeRecipe = collect [] False
  where
    collect acc _ [] = (reverse acc, [])
    collect acc continued (ln : rest)
      -- A tab starts a recipe line; a `continued` flag carries one that only
      -- continues the previous line.
      | "\t" `T.isPrefixOf` ln || continued =
          collect (content ln : acc) (continuedLine ln) rest
      | otherwise = (reverse acc, ln : rest)

    -- A `\` at the end continues the recipe on the next line, which need not
    -- carry its own tab.
    continuedLine ln = "\\" `T.isSuffixOf` T.stripEnd ln

    content ln
      | "\t" `T.isPrefixOf` ln = T.stripEnd (T.drop 1 ln)
      | otherwise = T.stripEnd ln

-- | Does a line assign the @NIX@ make variable?
--
-- Make accepts leading whitespace on an assignment, so a column-0 check would
-- let a re-added @  NIX := …@ through. A recipe line cannot assign, so it is
-- skipped rather than scanned.
assignsNix :: Text -> Bool
assignsNix ln
  | "\t" `T.isPrefixOf` ln = False
  | otherwise = scan ln
  where
    scan t =
      let rest = snd (T.breakOn "NIX" t)
      in not (T.null rest)
           && ( isAssignOp (T.dropWhile (== ' ') (T.drop 3 rest))
                  || scan (T.drop 3 rest)
              )
    isAssignOp t = any (`T.isPrefixOf` t) ["=", ":=", "?=", "+="]

-- | Does a line reference the @NIX@ make variable?
--
-- Covers @$(NIX)@, @${NIX}@ and @$NIX@ — all three split back into the
-- identifier @NIX@ — and @NIX@ written bare, but not @NIX_ARGS@ and not the
-- plain word @nix@. A re-introduced @$(NIX)@ prefix holds no lower-case @nix@,
-- so the substring check in assertion 2 cannot be the only guard.
mentionsNixVariable :: Text -> Bool
mentionsNixVariable ln = "NIX" `elem` T.split (not . isIdentChar) ln
  where
    isIdentChar c = isAlphaNum c || c == '_'

-- | Every recipe line of the named target (all of them, if it appears twice).
recipeOf :: Text -> [MakeTarget] -> [Text]
recipeOf name = concatMap mtRecipe . filter ((== name) . mtName)

-- | The prerequisites of the named target.
prereqsOf :: Text -> [MakeTarget] -> [Text]
prereqsOf name = concatMap mtPrereqs . filter ((== name) . mtName)

-- | A Makefile fragment that holds just the shapes the parser's rules name: a
-- header with prerequisites, a recipe, a continuation line, a variable, a
-- @.PHONY@ line, and a comment with a colon in it.
sampleMakefile :: Text
sampleMakefile =
  T.unlines
    [ "VAR := x"
    , ".PHONY: build prep"
    , "# a comment with a colon: and more words"
    , "build: prep ## Build it: all of it"
    , "\tcabal build all"
    , "\t@echo second \\"
    , "still-the-same-recipe"
    , ""
    , "prep:"
    , "\t@echo prep"
    , ""
    , "frontend/node_modules/.package-lock.json: frontend/package-lock.json"
    , "\t@echo install"
    ]

-- | Targets the real Makefile is known to declare. Anti-vacuity for assertion
-- 1: a parser that returned @[]@ must fail, not pass assertion 2 vacuously.
expectedTargets :: [Text]
expectedTargets =
  [ "build"
  , "test"
  , "lint"
  , "check"
  , "hardened"
  , "shell"
  , "dist"
  , "package"
  , "static"
  , "frontend-test"
  , "frontend-install"
  , "frontend-build"
  , "check-agents"
  , "run"
  , "serve"
  , "tui"
  , "ghci"
  , "clean"
  , "coverage"
  , "dev-backend"
  , "dev-frontend"
  , "e2e"
  ]

-- | The targets that are Nix by definition and keep calling @nix@ directly.
nixOnlyTargets :: [Text]
nixOnlyTargets = ["shell", "dist", "package", "static"]

-- | The prerequisites @check@ must keep: the full local gate.
checkPrereqsExpected :: [Text]
checkPrereqsExpected = ["build", "test", "lint", "frontend-test", "check-agents"]

spec :: Spec
spec = describe "Seal.Scripts.MakefileSpec" $ do
  root <- runIO (SourceTree.sourceRootFor "Seal.Scripts.MakefileSpec")

  describe "parseMakefile" $ do
    -- The parser's rules, pinned on a string that holds nothing else, so a rule
    -- change cannot hide behind the real file's shape.
    let parsed = parseMakefile sampleMakefile

    it "finds the target headers and cuts a ## comment off the prerequisites" $ do
      -- `VAR := x`, `.PHONY: …` and the comment with a colon are all absent.
      map mtName parsed
        `shouldBe` ["build", "prep", "frontend/node_modules/.package-lock.json"]
      map mtPrereqs parsed
        `shouldBe` [["prep"], [], ["frontend/package-lock.json"]]

    it "collects each recipe, including a continuation line carrying no tab" $
      map mtRecipe parsed
        `shouldBe` [ [ "cabal build all"
                     , "@echo second \\"
                     , "still-the-same-recipe"
                     ]
                   , ["@echo prep"]
                   , ["@echo install"]
                   ]

  describe "the raw-file scans" $ do
    -- Assertion 3 and half of assertion 2 scan the file's lines rather than the
    -- parse, so their edges are pinned here too.
    it "an indented NIX := is still an assignment" $
      assignsNix "  NIX := $(if $(IN_NIX_SHELL),,nix develop --command)"
        `shouldBe` True

    it "a recipe line is not an assignment" $
      assignsNix "\tNIX := x" `shouldBe` False

    it "names every spelling of the variable, and no lookalike" $ do
      mentionsNixVariable "$(NIX) cabal build all" `shouldBe` True
      mentionsNixVariable "${NIX} cabal build all" `shouldBe` True
      mentionsNixVariable "$NIX cabal build all" `shouldBe` True
      mentionsNixVariable "cabal build NIX=yes" `shouldBe` True
      mentionsNixVariable "cabal build all" `shouldBe` False
      mentionsNixVariable "nix develop" `shouldBe` False
      mentionsNixVariable "NIX_ARGS=x cabal build" `shouldBe` False

  describe "the Makefile runs the tools on PATH, not through Nix" $ do
    makefile <- runIO (readTreeFile root "Makefile")
    let targets = parseMakefile makefile

    it "1. parses the targets the file is known to have (anti-vacuity)" $ do
      -- A parser that returned [] must fail here rather than pass every
      -- "contains no nix" assertion below it.
      let names = map mtName targets
      [ n | n <- expectedTargets, n `notElem` names ] `shouldBe` []

    it "2. no target outside the Nix-only ones mentions nix or the NIX variable" $ do
      -- `$(NIX)` holds no lower-case `nix`, and `${NIX}` / `$NIX` would expand
      -- from the environment, so this is the decision's wording — not a list of
      -- `nix <subcommand>` patterns.
      let offenders =
            [ (mtName t, ln)
            | t <- targets
            , mtName t `notElem` nixOnlyTargets
            , ln <- mtRecipe t
            , "nix" `T.isInfixOf` ln || mentionsNixVariable ln
            ]
      offenders `shouldBe` []

    it "3. no non-recipe line assigns NIX" $
      [ ln | ln <- T.lines makefile, assignsNix ln ] `shouldBe` []

    it "4. the recipes really invoke the tools" $ do
      let invokes needle name = any (needle `T.isInfixOf`) (recipeOf name targets)
      invokes "cabal build" "build" `shouldBe` True
      invokes "cabal test" "test" `shouldBe` True
      invokes "hlint" "lint" `shouldBe` True
      let checkPrereqs = Set.fromList (prereqsOf "check" targets)
      [ p | p <- checkPrereqsExpected, not (Set.member p checkPrereqs) ]
        `shouldBe` []

  describe "the e2e launcher is not tied to the Nix shell" $ do
    -- `IN_NIX_SHELL` is set only inside `nix develop`, so consulting it made
    -- the launcher Nix-only: a developer with cabal installed but no Nix got
    -- `nix: command not found`. The replacement probes `cabal` on PATH and
    -- falls back to `nix develop` (design §5), which needs `spawnSync`.
    launcher <- runIO (readTreeFile root "frontend/e2e/global-setup.ts")

    it "the launcher was actually read (anti-vacuity)" $
      T.length launcher `shouldSatisfy` (> 500)

    it "no longer consults IN_NIX_SHELL" $
      "IN_NIX_SHELL" `T.isInfixOf` launcher `shouldBe` False

    it "its node:child_process import line names spawnSync" $ do
      -- Pinned because nothing type-checks this file: a missing import would
      -- otherwise pass a textual check on `IN_NIX_SHELL` alone.
      let importLines =
            [ ln | ln <- T.lines launcher, "node:child_process" `T.isInfixOf` ln ]
      any ("spawnSync" `T.isInfixOf`) importLines `shouldBe` True

  describe "the setup walkthrough prefers cabal on PATH" $ do
    -- WU-1's switch: the walkthrough used to shell out through `nix develop`
    -- unconditionally. `$CABAL` is intentionally unquoted at the call site so
    -- the two-word fallback splits; the value is a constant in the script.
    walkthrough <- runIO (readTreeFile root "scripts/setup-walkthrough.sh")

    it "the walkthrough was actually read (anti-vacuity)" $
      T.length walkthrough `shouldSatisfy` (> 1000)

    it "probes for cabal on PATH" $
      "command -v cabal" `T.isInfixOf` walkthrough `shouldBe` True

    it "keeps the nix develop --command cabal fallback" $
      "nix develop --command cabal" `T.isInfixOf` walkthrough `shouldBe` True

    it "never invokes nix develop --command cabal run directly" $
      -- The invocation goes through `$CABAL`, which is `cabal` when there is
      -- one on PATH. A literal `nix develop --command cabal run` line would
      -- put the Nix-only path back without touching the probe above.
      [ ln | ln <- T.lines walkthrough, "nix develop --command cabal run" `T.isInfixOf` ln ]
        `shouldBe` []

-- | Read a file from the package source tree.
--
-- Deliberately not the fail-soft @readSrc@ the other script specs use: a
-- missing tree must fail this spec loudly rather than hand back @\"\"@ and let
-- the "must not contain" pins pass vacuously.
readTreeFile :: FilePath -> FilePath -> IO Text
readTreeFile root rel = TIO.readFile (root </> rel)
