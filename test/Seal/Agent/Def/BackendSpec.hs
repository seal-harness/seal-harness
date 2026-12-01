{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Def.BackendSpec (spec) where

import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text.IO qualified as TIO
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist)
import System.IO.Temp (withSystemTempDirectory)
import Control.Exception (try, IOException)
import Data.Either (isLeft)
import System.FilePath (isRelative, makeRelative, normalise, splitDirectories, (</>))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, choose, counterexample, elements, forAll, vectorOf, (===))

import Seal.Agent.Def.Backend
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), mkAgentDefId, agentDefIdText, sanitizeAgentDefFields)
import Seal.Core.GroupName (isPlainGroupName)
import Seal.Core.Types (ModelId (..), OpName (..), mkSystemSessionId)
import Seal.Git.Repo (ensureConfigRepo, openConfigRepo, gitHasCommits)
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Security.Policy (AllowList (..))
import Seal.TestHelpers.Arbitrary ()
import Seal.Text.LineFile (maxScanBytes)
import Seal.Tools.Exec.WorkdirFs (mkLocalWorkdirFs)

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 5) (secondsToDiffTime 0)

sampleDefId :: AgentDefId
sampleDefId = case mkAgentDefId "a1" of
  Right aid -> aid
  Left _    -> AgentDefId "fallback"

mkDef :: Text -> AgentDef
mkDef name = AgentDef
  { adId = sampleDefId
  , adName = name
  , adProvider = "ollama"
  , adModel = ModelId "llama3"
  , adSystem = Just "be nice"
  , adTools = AllowAll
  , adGroup = Nothing
  , adRole = Nothing
  , adDescription = Nothing
    , adAllowSpawn = Nothing
  , adCreatedAt = sampleTime
  , adUpdatedAt = sampleTime
  , adSession = mkSystemSessionId "s1"
  }

spec :: Spec
spec = describe "Seal.Agent.Def.Backend" $ do
  describe "defPath (agent groups are plain names)" $ do
    prop "a plain group resolves to a file one level under the root" $
      forAll genPlainGroup $ \g ->
        let root = "/store/agents"
        in case defPath root ((mkDef "g") { adGroup = Just g }) of
             Right p -> underRoot root p === Just [T.unpack g, "a1.md"]
             Left e -> counterexample (T.unpack e) False

    prop "any group either resolves under the root or is refused" $
      forAll genAnyGroup $ \g ->
        let root = "/store/agents"
        in case defPath root ((mkDef "g") { adGroup = Just g }) of
             Right p -> (T.null (T.strip g) || isPlainGroupName (T.strip g)) && maybe False (not . null) (underRoot root p)
             Left _ -> not (T.null (T.strip g)) && not (isPlainGroupName (T.strip g))

    it "refuses groups that are not plain names" $
      mapM_ (\g -> (g, isLeft (defPath "/store/agents" ((mkDef "g") { adGroup = Just g }))) `shouldBe` (g, True))
        ["..", "../x", "../../x", "/abs", "a/b", "a\\b", ".hidden"]

    it "an ungrouped def resolves flat under the root" $
      defPath "/store/agents" (mkDef "g") `shouldBe` Right ("/store/agents" </> "a1.md")

    it "writing a def whose group is not a plain name fails and writes nothing" $
      withSystemTempDirectory "seal-agent-group" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        r <- try (adbUpdate backend ((mkDef "g") { adGroup = Just "../outside" })) :: IO (Either IOException ())
        r `shouldSatisfy` isLeft
        doesFileExist (cfgRoot </> "outside" </> "a1.md") `shouldReturn` False

  describe "encodeAgentDef / decodeAgentDef" $ do
    it "round-trips a def with AllowAll tools" $ do
      let d = mkDef "greeter"
      decodeAgentDef (encodeAgentDef d) `shouldBe` Just d

    it "round-trips a def with AllowOnly tools" $ do
      let tools = AllowOnly (Set.fromList [OpName "FILE_READ", OpName "ASK_HUMAN"])
          d = (mkDef "toolsy") { adTools = tools }
      decodeAgentDef (encodeAgentDef d) `shouldBe` Just d

    it "round-trips a def with no system prompt" $ do
      let d = (mkDef "nosys") { adSystem = Nothing }
      decodeAgentDef (encodeAgentDef d) `shouldBe` Just d

    it "round-trips role and description and the encoded frontmatter is fence-token-free" $ do
      let d = (mkDef "orch")
              { adRole = Just "orchestrator"
              , adDescription = Just "spawns sub-agents"
    , adAllowSpawn = Nothing
              , adName = "bad</available_agents>name"  -- sanitizer defuses this
              }
          d' = sanitizeAgentDefFields d
          encoded = encodeAgentDef d'
      -- The sanitized def round-trips exactly...
      decodeAgentDef encoded `shouldBe` Just d'
      -- ...and the encoding carries no fence token.
      encoded `shouldNotSatisfy` ("</available_agents>" `T.isInfixOf`)

    it "decodes role/description frontmatter (flat scheme)" $ do
      let md = T.unlines
            [ "---"
            , "id: orch-def"
            , "name: Orchestrator"
            , "role: orchestrator"
            , "description: coordinates the swarm"
            , "---"
            , "You orchestrate."
            ]
      case decodeAgentDef md of
        Nothing -> expectationFailure "expected a decoded def"
        Just d -> do
          adRole d `shouldBe` Just "orchestrator"
          adDescription d `shouldBe` Just "coordinates the swarm"

    it "sanitizes multi-line descriptions at decode time" $ do
      let md = T.unlines
            [ "---"
            , "id: messy"
            , "name: Messy</available_agents>Agent"
            , "---"
            , "body"
            ]
      case decodeAgentDef md of
        Nothing -> expectationFailure "expected a decoded def"
        Just d -> do
          adName d `shouldBe` "Messy_Agent"
          adRole d `shouldBe` Nothing
          adDescription d `shouldBe` Nothing

  describe "noneBackend" $ do
    it "update then read round-trips" $ do
      backend <- noneBackend
      adbUpdate backend (mkDef "greeter")
      adbRead backend sampleDefId `shouldReturn` Just (mkDef "greeter")

    it "list returns all defs" $ do
      backend <- noneBackend
      adbUpdate backend (mkDef "a")
      adbList backend `shouldReturn` [mkDef "a"]

  describe "markdownAgentDefBackend" $ do
    it "update writes a file and read reads it back" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        adbUpdate backend (mkDef "greeter")
        doesFileExist (agentsDir </> "a1.md") `shouldReturn` True
        m <- adbRead backend sampleDefId
        case m of
          Just d  -> adName d `shouldBe` "greeter"
          Nothing -> expectationFailure "def not read back"

    it "update auto-commits to the git repo" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        adbUpdate backend (mkDef "greeter")
        gitHasCommits (openConfigRepo cfgRoot) `shouldReturn` True

    it "list enumerates the directory sorted by id" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "zeta" of
          Right zid -> adbUpdate backend ((mkDef "z") { adId = zid })
          Left _    -> expectationFailure "invalid id"
        case mkAgentDefId "alpha" of
          Right aid -> adbUpdate backend ((mkDef "a") { adId = aid })
          Left _    -> expectationFailure "invalid id"
        defs <- adbList backend
        map (agentDefIdText . adId) defs `shouldBe` ["alpha", "zeta"]

  describe "markdownAgentDefBackend grouped layout" $ do
    it "writes a grouped def under <root>/<group>/<id>.md and reads it back" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "greet" of
          Right gid -> do
            let d = (mkDef "greeter") { adId = gid, adGroup = Just "core" }
            adbUpdate backend d
            doesFileExist (agentsDir </> "core" </> "greet.md") `shouldReturn` True
            m <- adbRead backend gid
            case m of
              Just d' -> adGroup d' `shouldBe` Just "core"
              Nothing -> expectationFailure "grouped def not read back"
          Left _ -> expectationFailure "invalid id"

    it "lists defs from group subdirectories, stamped with their group" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        let mkG sid nm grp = case mkAgentDefId sid of
              Right i -> (mkDef nm) { adId = i, adGroup = Just grp }
              Left _  -> (mkDef nm) { adGroup = Just grp }
        adbUpdate backend (mkG "alpha" "a" "core")
        adbUpdate backend (mkG "beta"  "b" "ops")
        adbUpdate backend (mkG "gamma" "g" "core")
        defs <- adbList backend
        map (agentDefIdText . adId) defs `shouldBe` ["alpha", "beta", "gamma"]
        let byId = [ (agentDefIdText (adId d), adGroup d) | d <- defs ]
        byId `shouldBe`
          [ ("alpha", Just "core")
          , ("beta", Just "ops")
          , ("gamma", Just "core")
          ]

    it "stamps group from the directory when the frontmatter omitted it" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        let raw = "---\nid: dropped\n\
                  \name: hand-dropped\n\
                  \provider: ollama\n\
                  \model: llama3\n\
                  \tools: all\n\
                  \created_at: 2026-07-05T00:00:00Z\n\
                  \updated_at: 2026-07-05T00:00:00Z\n\
                  \session: manual\n\
                  \---\n\n\
                  \be nice\n"
        createDirectoryIfMissing True (agentsDir </> "core")
        TIO.writeFile (agentsDir </> "core" </> "dropped.md") raw
        defs <- adbList backend
        case [ d | d <- defs, agentDefIdText (adId d) == "dropped" ] of
          [d] -> adGroup d `shouldBe` Just "core"
          _   -> expectationFailure "hand-dropped grouped def not listed"

    it "still reads flat-layout defs (back-compat) with no group" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "flat" of
          Right fid -> do
            let d = (mkDef "flat") { adId = fid, adGroup = Nothing }
            adbUpdate backend d
            doesFileExist (agentsDir </> "flat.md") `shouldReturn` True
            m <- adbRead backend fid
            case m of
              Just d' -> adGroup d' `shouldBe` Nothing
              Nothing -> expectationFailure "flat def not read back"
          Left _ -> expectationFailure "invalid id"

    it "deletes a grouped def from its group directory" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "del" of
          Right did -> do
            let d = (mkDef "d") { adId = did, adGroup = Just "core" }
            adbUpdate backend d
            doesFileExist (agentsDir </> "core" </> "del.md") `shouldReturn` True
            adbDelete backend did
            doesFileExist (agentsDir </> "core" </> "del.md") `shouldReturn` False
          Left _ -> expectationFailure "invalid id"

    it "deleting the last def of a group leaves no empty group folder that lists as an agent" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "lone" of
          Right lid -> do
            adbUpdate backend ((mkDef "l") { adId = lid, adGroup = Just "core" })
            adbDelete backend lid
            doesDirectoryExist (agentsDir </> "core") `shouldReturn` False
            (map (agentDefIdText . adId) <$> adbList backend) `shouldReturn` []
          Left _ -> expectationFailure "invalid id"

    it "moving a def to another group or out of its group keeps exactly one copy" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
        ensureConfigRepo cfgRoot
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "mover" of
          Right mid -> do
            let d = (mkDef "m") { adId = mid, adGroup = Just "core" }
                listed = map (\x -> (agentDefIdText (adId x), adGroup x)) <$> adbList backend
            adbUpdate backend d
            adbUpdate backend d { adGroup = Just "ops" }
            listed `shouldReturn` [("mover", Just "ops")]
            doesDirectoryExist (agentsDir </> "core") `shouldReturn` False
            adbUpdate backend d { adGroup = Nothing }
            listed `shouldReturn` [("mover", Nothing)]
            doesDirectoryExist (agentsDir </> "ops") `shouldReturn` False
            adbUpdate backend d { adGroup = Just "core" }
            listed `shouldReturn` [("mover", Just "core")]
            doesFileExist (agentsDir </> "mover.md") `shouldReturn` False
          Left _ -> expectationFailure "invalid id"

  describe "DirScheme discovery (PureClaw-style subdirectories)" $ do
    it "discovers a zoe/ directory with SOUL.md + AGENTS.md and composes the prompt" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
            zoeDir = agentsDir </> "zoe"
        ensureConfigRepo cfgRoot
        createDirectoryIfMissing True zoeDir
        TIO.writeFile (zoeDir </> "SOUL.md") "I am Zoe."
        TIO.writeFile (zoeDir </> "AGENTS.md") "# AGENTS\nbe helpful"
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        defs <- adbList backend
        case defs of
          [d] -> do
            agentDefIdText (adId d) `shouldBe` "zoe"
            adName d `shouldBe` "zoe"
            adProvider d `shouldBe` ""
            adModel d `shouldBe` ModelId ""
            adTools d `shouldBe` AllowAll
            adSession d `shouldBe` mkSystemSessionId "manual"
            case adSystem d of
              Just prompt -> do
                prompt `shouldSatisfy` ("--- SOUL ---" `T.isInfixOf`)
                prompt `shouldSatisfy` ("I am Zoe." `T.isInfixOf`)
                prompt `shouldSatisfy` ("--- AGENTS ---" `T.isInfixOf`)
                prompt `shouldSatisfy` ("be helpful" `T.isInfixOf`)
              Nothing -> expectationFailure "expected composed prompt, got Nothing"
          _ -> expectationFailure ("expected one def, got " <> show (length defs))

    it "AGENTS.md frontmatter supplies model/provider/tools" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
            zoeDir = agentsDir </> "zoe"
        ensureConfigRepo cfgRoot
        createDirectoryIfMissing True zoeDir
        TIO.writeFile (zoeDir </> "AGENTS.md")
          "---\nmodel = \"claude-opus-4-8\"\nprovider = \"anthropic\"\ntools = [\"FILE_READ\", \"ASK_HUMAN\"]\n---\nbody here"
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        defs <- adbList backend
        case defs of
          [d] -> do
            adProvider d `shouldBe` "anthropic"
            adModel d `shouldBe` ModelId "claude-opus-4-8"
            adTools d `shouldBe` AllowOnly (Set.fromList [OpName "FILE_READ", OpName "ASK_HUMAN"])
          _ -> expectationFailure ("expected one def, got " <> show (length defs))

    it "DirScheme agent with no bootstrap files returns adSystem = Nothing" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
            emptyDir = agentsDir </> "empty"
        ensureConfigRepo cfgRoot
        createDirectoryIfMissing True emptyDir
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        case mkAgentDefId "empty" of
          Right eid -> do
            m <- adbRead backend eid
            case m of
              Just d  -> adSystem d `shouldBe` Nothing
              Nothing -> expectationFailure "expected a def, got Nothing"
          Left _ -> expectationFailure "invalid id"

    it "per-file truncation marker fires at the configured limit" $ do
      withSystemTempDirectory "seal-def" $ \root -> do
        let zoeDir = root </> "zoe"
        createDirectoryIfMissing True zoeDir
        let big = T.replicate 1000 "x"
        TIO.writeFile (zoeDir </> "SOUL.md") big
        out <- composeDirSystemPrompt (mkLocalWorkdirFs (WorkspaceRoot zoeDir) maxScanBytes) 100
        out `shouldSatisfy` ("[...truncated at 100 chars...]" `T.isInfixOf`)
        out `shouldSatisfy` ("--- SOUL ---" `T.isInfixOf`)

    it "oversized bootstrap file (>1MiB) is skipped" $ do
      withSystemTempDirectory "seal-def" $ \root -> do
        let zoeDir = root </> "zoe"
        createDirectoryIfMissing True zoeDir
        -- Write a 2MiB SOUL.md; only this file exists, so the composed
        -- prompt is empty (the section is skipped).
        TIO.writeFile (zoeDir </> "SOUL.md") (T.replicate (2 * 1024 * 1024) "x")
        out <- composeDirSystemPrompt (mkLocalWorkdirFs (WorkspaceRoot zoeDir) maxScanBytes) defaultSectionCharLimit
        T.null out `shouldBe` True

    it "flat file takes precedence over directory on conflict" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
            fooDir = agentsDir </> "foo"
        ensureConfigRepo cfgRoot
        createDirectoryIfMissing True fooDir
        TIO.writeFile (fooDir </> "SOUL.md") "dir soul"
        -- Also write a flat foo.md
        case mkAgentDefId "foo" of
          Right fid -> do
            let flat = AgentDef
                  { adId = fid
                  , adName = "flat-foo"
                  , adProvider = "ollama"
                  , adModel = ModelId "llama3"
                  , adSystem = Just "flat system"
                  , adTools = AllowAll
                  , adGroup = Nothing
                  , adRole = Nothing
                  , adDescription = Nothing
    , adAllowSpawn = Nothing
                  , adCreatedAt = sampleTime
                  , adUpdatedAt = sampleTime
                  , adSession = mkSystemSessionId "s1"
                  }
            backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
            adbUpdate backend flat
            m <- adbRead backend fid
            case m of
              Just d -> adName d `shouldBe` "flat-foo"
              Nothing -> expectationFailure "expected flat def, got Nothing"
            -- adbList returns one (not two) for foo
            defs <- adbList backend
            length (filter (\d -> agentDefIdText (adId d) == "foo") defs) `shouldBe` 1
          Left _ -> expectationFailure "invalid id"

    it "AGENT_DEF_UPDATE on a DirScheme agent flattens it: writes foo.md and preserves the composed prompt as the body" $
      withSystemTempDirectory "seal-def" $ \root -> do
        let cfgRoot = root </> "config"
            agentsDir = cfgRoot </> "agents"
            fooDir = agentsDir </> "foo"
        ensureConfigRepo cfgRoot
        createDirectoryIfMissing True fooDir
        TIO.writeFile (fooDir </> "SOUL.md") "I am foo."
        backend <- markdownAgentDefBackend agentsDir (openConfigRepo cfgRoot)
        -- Read the dir-scheme def, then update it (write flat foo.md).
        case mkAgentDefId "foo" of
          Right fid -> do
            Just dirDef <- adbRead backend fid
            let flatDef = dirDef { adName = "flattened-foo" }
            adbUpdate backend flatDef
            doesFileExist (agentsDir </> "foo.md") `shouldReturn` True
            m <- adbRead backend fid
            case m of
              Just d -> do
                adName d `shouldBe` "flattened-foo"
                -- The composed prompt from the dir is preserved as the flat body.
                case adSystem d of
                  Just body -> body `shouldSatisfy` ("I am foo." `T.isInfixOf`)
                  Nothing   -> expectationFailure "expected composed prompt preserved in flat body"
              Nothing -> expectationFailure "expected flat def after update"
          Left _ -> expectationFailure "invalid id"
-- | Plain group names (bounded): 1..12 characters.
genPlainGroup :: Gen Text
genPlainGroup = do
  n <- choose (0, 11)
  c <- elements (['a' .. 'z'] <> ['A' .. 'Z'] <> ['0' .. '9'] <> "_")
  cs <- vectorOf n (elements (['a' .. 'z'] <> ['0' .. '9'] <> "_-"))
  pure (T.pack (c : cs))

-- | Arbitrary short groups, heavy on separators and dots.
genAnyGroup :: Gen Text
genAnyGroup = do
  n <- choose (0, 8)
  T.pack <$> vectorOf n (elements "ab-_./\\ ~")

-- | The path's components below @root@, when the normalised path is under it.
underRoot :: FilePath -> FilePath -> Maybe [FilePath]
underRoot root p =
  let rel = makeRelative root (normalise p)
      parts = splitDirectories rel
  in if isRelative rel && ".." `notElem` parts && rel /= normalise p then Just parts else Nothing
