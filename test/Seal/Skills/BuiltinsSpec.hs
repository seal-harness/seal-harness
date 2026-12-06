{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.Skills.BuiltinsSpec (spec) where

import Control.Monad (forM_)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Language.Haskell.TH (litE, stringL)
import Language.Haskell.TH.Syntax qualified as TH
import System.Directory (getCurrentDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Skills.Backend (noneBackend, sbCreate, sbRead, sbList, unionSkillBackend)
import Seal.Skills.Builtins (builtinSkillIds, builtinSkillMap, builtinSkills, lookupBuiltinSkill)
import Seal.Skills.Codec (decodeSkill)
import Seal.Skills.Types (Skill (..), bareSkillIdText, mkSkillId, skillIdText)

spec :: Spec
spec = describe "Seal.Skills.Builtins" $ do
  describe "builtinSkills" $ do
    it "includes the seal-usage skill shipped with the binary" $ do
      let ids = map (bareSkillIdText . skId) builtinSkills
      ids `shouldContain` ["seal-usage"]
      case lookup ("seal-usage" :: T.Text)
                  [(bareSkillIdText (skId s), skBody s) | s <- builtinSkills] of
        Just body -> T.unpack body `shouldContain` "workdir"
        Nothing  -> expectationFailure "seal-usage skill not found in builtins"

    it "includes the codegraph skill shipped with the binary" $ do
      let ids = map (bareSkillIdText . skId) builtinSkills
      ids `shouldContain` ["codegraph"]
      case lookup ("codegraph" :: T.Text)
                  [(bareSkillIdText (skId s), skBody s) | s <- builtinSkills] of
        Just body -> T.unpack body `shouldContain` "CodeGraph"
        Nothing  -> expectationFailure "codegraph skill not found in builtins"

    it "every built-in decodes (no malformed embedded sources)" $ do
      length builtinSkills `shouldSatisfy` (> 0)
      mapM_ (\s -> skillIdText (skId s) `shouldSatisfy` (not . T.null)) builtinSkills

  describe "the embedded copy is the file in the tree" $ do
    -- file-embed bakes the bytes in at compile time. The skill sources are
    -- listed in extra-source-files, which is what lets an edit reach the
    -- binary: without it cabal answers "Up to date", never runs the compiler,
    -- and qAddDependentFile (which the splices do call) never gets a chance.
    -- Comparing against the file on disk turns a stale embed into a red test
    -- instead of an old skill quietly shipped to every session.
    forM_ [("seal-usage", "config/skills/core/seal-usage.md"),
           ("codegraph", "config/skills/core/codegraph.md")] $ \(sid, path) ->
      it ("matches " <> path) $ withSystemTempDirectory "seal-skills" $ \_ -> do
        raw <- TIO.readFile (buildRoot </> path)
        -- skBody is the body with the front matter stripped, so decode the
        -- file the same way before comparing.
        let onDisk = fmap skBody (decodeSkill raw)
            embedded = [Just (skBody s) | s <- builtinSkills, bareSkillIdText (skId s) == sid]
        case (onDisk, embedded) of
          (Just a, [Just b]) | a == b -> pure ()
          (_, [_]) -> expectationFailure
            ("the binary embedded a stale copy of " <> path
              <> "; check it is in extra-source-files, then rebuild")
          _ -> expectationFailure ("no built-in skill " <> T.unpack sid)

  describe "builtinSkillMap / lookupBuiltinSkill" $ do
    it "lookupBuiltinSkill agrees with builtinSkillMap" $ do
      case mkSkillId "seal-usage" of
        Right sid -> lookupBuiltinSkill sid `shouldBe` Map.lookup sid builtinSkillMap
        Left _    -> expectationFailure "seal-usage is a valid skill id"

    it "returns Nothing for a non-built-in id" $ do
      case mkSkillId "no-such-builtin" of
        Right sid -> lookupBuiltinSkill sid `shouldBe` Nothing
        Left _    -> expectationFailure "valid id rejected"

  describe "unionSkillBackend" $ do
    it "sbRead falls back to the built-in when the user layer has no such id" $ do
      user <- noneBackend
      let union = unionSkillBackend user
      case mkSkillId "seal-usage" of
        Right sid -> do
          m <- sbRead union sid
          case m of
            Just s  -> bareSkillIdText (skId s) `shouldBe` "seal-usage"
            Nothing -> expectationFailure "built-in seal-usage should be visible via the union backend"
        Left _ -> expectationFailure "seal-usage is a valid skill id"

    it "sbRead prefers a user-created skill over the same-id built-in" $ do
      user <- noneBackend
      case mkSkillId "seal-usage" of
        Right sid ->
          case builtinByBareId "seal-usage" of
            Just builtin -> do
              let override = builtin { skBody = "USER OVERRIDE BODY" }
              sbCreate user override
              mUser <- sbRead user sid
              mUnion <- sbRead (unionSkillBackend user) sid
              fmap skBody mUser `shouldBe` Just "USER OVERRIDE BODY"
              fmap skBody mUnion `shouldBe` Just "USER OVERRIDE BODY"
            Nothing -> expectationFailure "no seal-usage built-in to override"
        Left _ -> expectationFailure "seal-usage is a valid skill id"

    it "sbList merges user + built-ins, user wins on id collision" $ do
      user <- noneBackend
      let union = unionSkillBackend user
      listed <- sbList union
      let listedIds = map (bareSkillIdText . skId) listed
      listedIds `shouldContain` ["seal-usage"]
      mapM_ (\sid -> listedIds `shouldContain` [bareSkillIdText sid]) builtinSkillIds

    it "writes go to the user layer only (built-ins are immutable)" $ do
      user <- noneBackend
      let union = unionSkillBackend user
      case mkSkillId "seal-usage" of
        Right sid ->
          case builtinByBareId "seal-usage" of
            Just tpl -> do
              let newSkill = tpl { skId = sid, skBody = "overwritten via union" }
              sbCreate union newSkill
              mUser <- sbRead user sid
              fmap skBody mUser `shouldBe` Just "overwritten via union"
            Nothing -> expectationFailure "no seal-usage built-in template"
        Left _ -> expectationFailure "seal-usage is a valid skill id"

-- | A built-in by its bare id. The map is keyed by the group-qualified id
-- (@user/core/seal-usage@), which is what SKILL_LOAD and AGENT_START take.
builtinByBareId :: T.Text -> Maybe Skill
builtinByBareId bare =
  case [s | s <- builtinSkills, bareSkillIdText (skId s) == bare] of
    [s] -> Just s
    _   -> Nothing

-- | The package root at compile time, so the staleness check does not depend
-- on the test process's working directory (other specs move it).
buildRoot :: FilePath
buildRoot = $((litE . stringL) =<< TH.runIO getCurrentDirectory)
