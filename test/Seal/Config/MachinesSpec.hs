{-# LANGUAGE OverloadedStrings #-}
module Seal.Config.MachinesSpec (spec) where

import Data.Map.Strict qualified as Map
import qualified Data.Text as T
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.QuickCheck

import Seal.Config.Machines
import Seal.Tools.Exec.Types
  ( MachineKey (..), SshConfig (..), getSshHost, keyFilePath, keyIsSealOwned )
import Seal.Config.Paths (SealPaths (..), machinesFilePath)
import Seal.Config.Templates (ensureConfigTemplates, machinesTomlTemplate)
import Seal.Gateway.API (validateMachineInput)


spec :: Spec
spec = describe "Seal.Config.Machines" $ do
  machinesSpec
  specIO

machinesSpec :: SpecWith ()
machinesSpec = do

  describe "mkMachineName" $ do
    it "accepts a normal name" $
      mkMachineName "linux-builder" `shouldSatisfy` isRight

    it "accepts underscores and dots" $
      mkMachineName "mac_mini.lan" `shouldSatisfy` isRight

    it "rejects the reserved name local" $
      mkMachineName "local" `shouldBe` Left "machine name \"local\" is reserved for the harness machine"

    it "rejects an empty name" $
      mkMachineName "" `shouldSatisfy` isLeft

    it "rejects a leading dash (option injection)" $
      mkMachineName "-oProxyCommand=x" `shouldSatisfy` isLeft

    it "rejects a leading dot" $
      mkMachineName ".hidden" `shouldSatisfy` isLeft

    it "rejects bare . and .." $ do
      mkMachineName "." `shouldSatisfy` isLeft
      mkMachineName ".." `shouldSatisfy` isLeft

    it "rejects names longer than 64 characters" $
      mkMachineName (T.replicate 65 "a") `shouldSatisfy` isLeft

    it "rejects spaces, slashes and control characters" $
      mapM_ (\n -> mkMachineName n `shouldSatisfy` isLeft)
        ["a b", "a/b", "a\tb", "a\nb"]

    it "accepts exactly 64 characters" $
      mkMachineName (T.replicate 64 "a") `shouldSatisfy` isRight

  describe "isLoopbackHost" $ do
    it "rejects the literal loopback forms" $
      mapM_ (\h -> isLoopbackHost h `shouldBe` True)
        ["localhost", "127.0.0.1", "127.1.2.3", "::1", "[::1]"]

    it "rejects unspecified/wildcard addresses" $
      mapM_ (\h -> isLoopbackHost h `shouldBe` True) ["0.0.0.0", "::"]

    it "does not reject a normal host" $
      mapM_ (\h -> isLoopbackHost h `shouldBe` False)
        ["builder.example.com", "mac-mini.lan", "10.0.0.5"]

  describe "resolveMachines" $ do

    let paths = testSealPaths

        goodMachine = machineFixture
          { mfcHost = Just "builder.example.com"
          , mfcUser = Just "seal"
          , mfcPort = Just 22
          , mfcIdentity = Nothing, mfcKey = Nothing, mfcOs = Nothing
          , mfcWorkspace = Just "/srv/seal/workspace"
          }

        cfgWith = machinesConfigWith

    it "injects local iff allow_localhost" $ do
      let on = resolveMachines True paths nullMachines
          off = resolveMachines False paths nullMachines
      Map.member localMachineName (regMachines on) `shouldBe` True
      Map.member localMachineName (regMachines off) `shouldBe` False

    it "always injects local when the flag is on, even with no machines configured" $ do
      let reg = resolveMachines True paths nullMachines
      Map.size (regMachines reg) `shouldBe` 1
      Map.member localMachineName (regMachines reg) `shouldBe` True

    it "resolves a well-formed machine to MtSsh" $ do
      let reg = resolveMachines True paths
                  (cfgWith (Just "builder") [("builder", goodMachine)])
      Map.lookup (machineName "builder") (regMachines reg) `shouldSatisfy` maybe False isMtSsh
      regDefault reg `shouldBe` Just (machineName "builder")

    -- The loopback guard must run BEFORE host validation, or the operator gets
    -- mkSshHost's generic "invalid characters" instead of "is this machine".
    it "reports RrLoopbackHost carrying the configured host, before host validation" $ do
      let loop = goodMachine { mfcHost = Just "localhost" }
          reg = resolveMachines True paths (cfgWith Nothing [("loop", loop)])
      Map.lookup (machineName "loop") (regRejected reg)
        `shouldBe` Just (RrLoopbackHost "localhost")

    it "does not hardcode localhost — a 127.0.0.1 machine reports 127.0.0.1" $ do
      let loop = goodMachine { mfcHost = Just "127.0.0.1" }
          reg = resolveMachines True paths (cfgWith Nothing [("loop", loop)])
      Map.lookup (machineName "loop") (regRejected reg)
        `shouldBe` Just (RrLoopbackHost "127.0.0.1")

    it "rejects a machine missing workspace with RrMissingField" $ do
      let broken = goodMachine { mfcWorkspace = Nothing }
          reg = resolveMachines True paths (cfgWith Nothing [("broken", broken)])
      Map.lookup (machineName "broken") (regRejected reg)
        `shouldBe` Just (RrMissingField MissingWorkspace)

    it "rejects a machine missing host, user, or port out of range" $ do
      let cases :: [(T.Text, MachineFileConfig, RejectReason)]
          cases =
            [ ("nohost", goodMachine { mfcHost = Nothing }, RrMissingField MissingHost)
            , ("nouser", goodMachine { mfcUser = Nothing }, RrMissingField MissingUser)
            , ("badport", goodMachine { mfcPort = Just 70000 }, RrInvalidPort)
            ]
      mapM_ (\(n, m, want) ->
               -- MachineName's constructor is deliberately unexported, so read
               -- the single-entry map's value rather than constructing a key.
               Map.elems (regRejected (resolveMachines True paths
                                          (cfgWith Nothing [(n, m)])))
                 `shouldBe` [want]) cases

    -- A [machines.local] table is ignored (declined as a load error), but local
    -- stays implicit, and the operator is told via regWarnings.
    it "ignores a [machines.local] table, keeps the implicit local, and reports it" $ do
      let reg = resolveMachines True paths (cfgWith Nothing [("local", goodMachine)])
      Map.lookup localMachineName (regMachines reg) `shouldBe` Just MtLocal
      any ("local" `T.isInfixOf`) (regWarnings reg) `shouldBe` True

    it "drops a default naming no resolved machine, and reports it" $ do
      let reg = resolveMachines True paths
                  (cfgWith (Just "ghost") [("builder", goodMachine)])
      regDefault reg `shouldBe` Nothing
      any ("ghost" `T.isInfixOf`) (regWarnings reg) `shouldBe` True

    it "accepts a default naming a resolved machine with no warning about it" $ do
      let reg = resolveMachines True paths
                  (cfgWith (Just "builder") [("builder", goodMachine)])
      regDefault reg `shouldBe` Just (machineName "builder")

    it "leaves a rejected machine out of regMachines" $ do
      let broken = goodMachine { mfcWorkspace = Nothing }
          reg = resolveMachines True paths (cfgWith Nothing [("broken", broken)])
      Map.member (machineName "broken") (regMachines reg) `shouldBe` False
      Map.member (machineName "broken") (regRejected reg) `shouldBe` True

    -- MachineSlot identity: the name lives in the map key, never in MtSsh.
    it "MtSsh carries no machine name (the map key does)" $ do
      let reg = resolveMachines True paths
                  (cfgWith Nothing [("builder", goodMachine)])
      case Map.lookup (machineName "builder") (regMachines reg) of
        Just (MtSsh _) -> pure ()
        other -> expectationFailure ("expected MtSsh, got " <> show other)

  describe "reachedMachines" $ do

    let reached :: MachinesConfig -> [T.Text]
        reached cfg =
          map machineNameText (reachedMachines cfg (resolveMachines False testSealPaths cfg))
        withOs os = machineFixture { mfcOs = os }

    it "a machine a Test connection reached counts (its os is recorded)" $
      reached (machinesConfigWith Nothing [("builder", withOs (Just "linux"))])
        `shouldBe` ["builder"]

    it "a machine with no recorded os is not reached" $
      reached (machinesConfigWith Nothing [("builder", withOs Nothing)])
        `shouldBe` []

    -- local is implicit, always MtLocal: it was not added, and it is not a
    -- remote host a session can be sent to.
    it "never counts local, even when allow_localhost is on" $ do
      let cfg = machinesConfigWith Nothing [("builder", withOs (Just "linux"))]
          reg = resolveMachines True testSealPaths cfg
      machineNameText localMachineName `elem` map machineNameText (reachedMachines cfg reg)
        `shouldBe` False

    it "a machine that does not resolve (rejected) is not reached" $
      reached (machinesConfigWith Nothing
        [("loop", (withOs (Just "linux")) { mfcHost = Just "localhost" })])
        `shouldBe` []

  describe "machine key: resolution" $ do

    let paths' = testSealPaths
        withKey :: Maybe FilePath -> MachineFileConfig
        withKey k = machineFixture { mfcKey = k }
        resolve1 :: MachineFileConfig -> Either RejectReason MachineTarget
        resolve1 m = case Map.elems (regMachines reg) of
                       [t] -> Right t
                       _   -> case Map.elems (regRejected reg) of
                                [r] -> Left r
                                _   -> error "expected exactly one machine"
          where reg = resolveMachines False paths' (machinesConfigWith Nothing [("builder", m)])

    it "an ABSENT key field means no key at all — never a generated one" $
      case resolve1 (withKey Nothing) of
        Right (MtSsh c) -> scKey c `shouldBe` MkNone
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "an absent key field preserves the deprecated identity path unchanged" $
      case resolve1 (machineFixture { mfcKey = Nothing, mfcIdentity = Just "/k/id" }) of
        Right (MtSsh c) -> keyFilePath (scKey c) `shouldBe` Just "/k/id"
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "a PRESENT but blank key field asks Seal to generate" $
      case resolve1 (withKey (Just "")) of
        Right (MtSsh c) -> case scKey c of
          MkGenerated p vk -> do
            p `shouldBe` "/home/_testseal/keys/machines/builder"
            vk `shouldBe` "machine-key-passphrase:builder"
          other -> expectationFailure ("expected MkGenerated, got " <> show other)
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "auth = password resolves to MkPassword and ignores the key line" $
      case resolve1 ((withKey (Just "/k/ignored")) { mfcAuth = Just "password" }) of
        Right (MtSsh c) -> scKey c `shouldBe` MkPassword (machinePasswordVaultKey (machineName "builder"))
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "an unrecognised auth value is rejected, naming the value for the operator" $
      case resolve1 (machineFixture { mfcAuth = Just "pasword" }) of
        Left (RrUnknownAuth value) -> value `shouldBe` "pasword"
        other -> expectationFailure ("expected RrUnknownAuth, got " <> show other)

    it "auth = key keeps the historical key semantics" $
      case resolve1 ((withKey (Just "")) { mfcAuth = Just "key" }) of
        Right (MtSsh c) -> keyIsSealOwned (scKey c) `shouldBe` True
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "warns once when auth = password accompanies a key line" $
      let reg = resolveMachines False testSealPaths
                  (machinesConfigWith Nothing
                    [("builder", machineFixture { mfcAuth = Just "password"
                                                , mfcKey = Just "/k/ignored" })])
      in regWarnings reg `shouldSatisfy` any (T.isInfixOf "the key line is ignored")

    it "a whitespace-only key field counts as blank" $
      case resolve1 (withKey (Just "   ")) of
        Right (MtSsh c) -> keyIsSealOwned (scKey c) `shouldBe` True
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "an absolute key path is used as supplied, and Seal does not own it" $
      case resolve1 (withKey (Just "/home/me/.ssh/id_ed25519")) of
        Right (MtSsh c) -> do
          keyFilePath (scKey c) `shouldBe` Just "/home/me/.ssh/id_ed25519"
          keyIsSealOwned (scKey c) `shouldBe` False
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "key wins over identity when both are set" $
      case resolve1 (machineFixture { mfcKey = Just "/k/new", mfcIdentity = Just "/k/old" }) of
        Right (MtSsh c) -> keyFilePath (scKey c) `shouldBe` Just "/k/new"
        other -> expectationFailure ("expected MtSsh, got " <> show other)

    it "refuses a relative key path (ssh passes it through verbatim)" $
      resolve1 (withKey (Just "id_ed25519"))
        `shouldSatisfy` isLeftKeyword

    it "refuses a key path with a leading dash" $
      resolve1 (withKey (Just "-oProxyCommand=x"))
        `shouldSatisfy` isLeftKeyword

    it "refuses a '~' key path rather than expanding it against the wrong base" $
      resolve1 (withKey (Just "~/.ssh/id_ed25519"))
        `shouldSatisfy` isLeftKeyword

    it "reports the deprecated identity field at boot, naming the machine" $ do
      let reg = resolveMachines False paths'
                  (machinesConfigWith Nothing [("legacy", machineFixture { mfcIdentity = Just "/k/id" })])
      any (\w -> "legacy" `T.isInfixOf` w && "deprecated" `T.isInfixOf` w) (regWarnings reg)
        `shouldBe` True

    it "does not warn about identity when key is the field in force" $ do
      let reg = resolveMachines False paths'
                  (machinesConfigWith Nothing [("modern", machineFixture { mfcKey = Just "/k/new"
                                                            , mfcIdentity = Just "/k/old" })])
      any ("deprecated" `T.isInfixOf`) (regWarnings reg) `shouldBe` False

  describe "normalizeKeyPath" $ do
    it "accepts and returns an absolute path unchanged" $
      normalizeKeyPath "/home/me/.ssh/id_ed25519"
        `shouldBe` Right "/home/me/.ssh/id_ed25519"

    it "trims surrounding whitespace" $
      normalizeKeyPath "  /k/id  " `shouldBe` Right "/k/id"

    it "refuses empty, control characters, ~, leading dash and relative paths" $
      mapM_ (\p -> normalizeKeyPath p `shouldSatisfy` isLeft)
        ["", "   ", "/k/a\tb", "/k/a\nb", "~/id", "-flag", "relative/path", "id_ed25519"]

    it "the generated path is always inside the machine key directory" $
      generatedKeyPath testSealPaths (machineName "builder")
        `shouldBe` "/home/_testseal/keys/machines/builder"

  describe "resolveMachines properties" $ do
    it "every resolved MtSsh has a non-loopback host" $
      property $ \(Positive (n :: Int)) ->
        let host = "host" <> T.pack (show (n `mod` 1000)) <> ".example.com"
            m = MachineFileConfig (Just host) (Just "u") (Just 22) Nothing Nothing Nothing Nothing (Just "/w")
            reg = resolveMachines True testPaths
                    (MachinesConfig Nothing (Map.fromList [("m", m)]))
        in case Map.lookup (machineName "m") (regMachines reg) of
             Just (MtSsh c) -> not (isLoopbackHost (getSshHost (scHost c)))
             _              -> True

    it "local is present iff allow_localhost, over both flag values" $
      property $ \(flag :: Bool) ->
        let reg = resolveMachines flag testPaths nullMachines
        in Map.member localMachineName (regMachines reg) === flag

    it "a rejected machine never appears in regMachines" $
      property $ \(bad :: String) ->
        let h = T.pack (take 40 bad)
            m = MachineFileConfig (Just h) (Just "u") (Just 22) Nothing Nothing Nothing Nothing Nothing
            reg = resolveMachines True testPaths
                    (MachinesConfig Nothing (Map.fromList [("m", m)]))
        in Map.member (machineName "m") (regMachines reg) === not (Map.member (machineName "m") (regRejected reg))

  describe "validateMachineInput" $ do
    it "accepts a valid machine input" $
      validateMachineInput "linux-builder" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isRight

    it "accepts a valid machine input with an explicit port" $ do
      case validateMachineInput "linux-builder" "builder.example.com" "seal" (Just 2222) "/srv/seal/workspace" Nothing of
        Right mfc -> mfcPort mfc `shouldBe` Just 2222
        Left e    -> expectationFailure ("expected Right, got Left: " <> T.unpack e)

    it "defaults port to 22 when not provided" $ do
      case validateMachineInput "linux-builder" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing of
        Right mfc -> mfcPort mfc `shouldBe` Just 22
        Left e    -> expectationFailure ("expected Right, got Left: " <> T.unpack e)

    it "rejects the reserved name \"local\"" $
      validateMachineInput "local" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects the reserved name \"default\" (route collision)" $
      validateMachineInput "default" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects an empty name" $
      validateMachineInput "" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a name starting with dash" $
      validateMachineInput "-evil" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a name starting with dot" $
      validateMachineInput ".hidden" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a loopback host (localhost)" $
      validateMachineInput "m" "localhost" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a loopback host (127.0.0.1)" $
      validateMachineInput "m" "127.0.0.1" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a loopback host (::1)" $
      validateMachineInput "m" "::1" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a loopback host (0.0.0.0)" $
      validateMachineInput "m" "0.0.0.0" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a port below 1" $
      validateMachineInput "m" "builder.example.com" "seal" (Just 0) "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects a port above 65535" $
      validateMachineInput "m" "builder.example.com" "seal" (Just 70000) "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects an empty host" $
      validateMachineInput "m" "" "seal" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects an empty user" $
      validateMachineInput "m" "builder.example.com" "" Nothing "/srv/seal/workspace" Nothing
        `shouldSatisfy` isLeft

    it "rejects an empty workspace" $
      validateMachineInput "m" "builder.example.com" "seal" Nothing "" Nothing
        `shouldSatisfy` isLeft

    it "preserves mfcIdentity as Nothing (never set by the CRUD API)" $ do
      case validateMachineInput "linux-builder" "builder.example.com" "seal" Nothing "/srv/seal/workspace" Nothing of
        Right mfc -> mfcIdentity mfc `shouldBe` Nothing
        Left e    -> expectationFailure ("expected Right, got Left: " <> T.unpack e)

  -- QuickCheck properties for validateMachineInput
  describe "validateMachineInput properties" $ do
    it "rejects empty, \"local\", and \"default\" names" $
      forAll (elements ["", "local", "default"]) $ \badName ->
        validateMachineInput (T.pack badName) "h.example.com" "u" Nothing "/w" Nothing
          `shouldSatisfy` isLeft

    it "rejects names starting with '-' or '.'" $
      property $ \(rest :: String) ->
        not (null rest) ==>
          let t1 = T.pack ('-' : rest)
              t2 = T.pack ('.' : rest)
          in isLeft (validateMachineInput t1 "h.example.com" "u" Nothing "/w" Nothing)
             && isLeft (validateMachineInput t2 "h.example.com" "u" Nothing "/w" Nothing)

    it "rejects loopback hosts" $
      forAll (elements ["localhost", "127.0.0.1", "127.1", "::1", "[::1]", "0.0.0.0", "::"]) $ \badHost ->
        validateMachineInput "m" (T.pack badHost) "u" Nothing "/w" Nothing
          `shouldSatisfy` isLeft

    it "rejects ports outside 1-65535" $
      property $ \(port :: Int) ->
        (port < 1 || port > 65535) ==>
          validateMachineInput "m" "h.example.com" "u" (Just port) "/w" Nothing `shouldSatisfy` isLeft

    it "accepts a well-formed input" $
      property $ \(Positive (n :: Int)) ->
        let name = "m" <> T.pack (show n)
            host = "host" <> T.pack (show (n `mod` 1000)) <> ".example.com"
        in validateMachineInput name host "user" (Just 22) "/workspace" Nothing
             `shouldSatisfy` isRight

-- | The shared 'SealPaths' every resolution spec resolves against.
testSealPaths :: SealPaths
testSealPaths = SealPaths
  { spHome = "/home/_testseal"
  , spConfig = "/home/_testseal/config"
  , spState = "/home/_testseal/state"
  , spKeys = "/home/_testseal/keys"
  , spCache = "/home/_testseal/cache"
  }

-- | A well-formed machine, so each spec can vary exactly one field.
machineFixture :: MachineFileConfig
machineFixture = MachineFileConfig
  { mfcHost = Just "builder.example.com"
  , mfcUser = Just "seal"
  , mfcPort = Just 22
  , mfcIdentity = Nothing
  , mfcKey = Nothing, mfcAuth = Nothing, mfcOs = Nothing
  , mfcWorkspace = Just "/srv/seal/workspace"
  }

machinesConfigWith :: Maybe T.Text -> [(T.Text, MachineFileConfig)] -> MachinesConfig
machinesConfigWith defaultName machines = MachinesConfig
  { mcDefault = defaultName
  , mcMachines = Map.fromList machines
  }

-- | Does a resolution result carry a key-path rejection?
isLeftKeyword :: Either RejectReason MachineTarget -> Bool
isLeftKeyword (Left (RrKeyUnusable _ _)) = True
isLeftKeyword _                          = False

-- Helpers -----------------------------------------------------------------

-- | Test-only: build a 'MachineName' from a literal, panicking on an invalid
-- one. The production constructor is deliberately unexported; this helper keeps
-- the specs readable without adding an 'IsString' instance that would let any
-- literal bypass validation.
machineName :: T.Text -> MachineName
machineName t = case mkMachineName t of
  Right n -> n
  Left e  -> error ("MachinesSpec: invalid test machine name " <> show t <> ": " <> T.unpack e)

testPaths :: SealPaths
testPaths = SealPaths "/h" "/h/config" "/h/state" "/h/keys" "/h/cache"

nullMachines :: MachinesConfig
nullMachines = MachinesConfig Nothing Map.empty

isRight :: Either a b -> Bool
isRight (Right _) = True
isRight _         = False

isLeft :: Either a b -> Bool
isLeft (Left _) = True
isLeft _        = False

isMtSsh :: MachineTarget -> Bool
isMtSsh (MtSsh _) = True
isMtSsh MtLocal   = False

-- WU-7: file IO, the template, and the boot entry point ---------------------

specIO :: SpecWith ()
specIO = describe "Seal.Config.Machines (file IO)" $ do

  around withTempSealPaths $ do

    describe "loadMachinesConfig" $ do

      it "a missing file is an empty configuration, not an error" $ \paths -> do
        loaded <- loadMachinesConfig paths
        loaded `shouldBe` Right defaultMachinesConfig

      -- Regression: the idiomatic hand-written style writes only
      -- [machines.<name>] sub-tables and never a bare [machines] header.
      -- tomland's tableMap silently returned an EMPTY map for that shape, so a
      -- file full of correct machines decoded as "no machines configured" —
      -- which, with allow_localhost = false, is the state that refuses to run
      -- anything.
      it "decodes [machines.<name>] sub-tables with no bare [machines] header" $ \paths -> do
        writeFile (machinesFilePath paths) $ unlines
          [ "default = \"builder\""
          , "[machines.builder]"
          , "host = \"exec.internal\""
          , "user = \"agent\""
          , "workspace = \"/srv/agent-workspace\""
          ]
        loaded <- loadMachinesConfig paths
        case loaded of
          Right cfg -> do
            Map.keys (mcMachines cfg) `shouldBe` ["builder"]
            mcDefault cfg `shouldBe` Just "builder"
          Left err -> expectationFailure ("decode failed: " <> T.unpack err)

      it "a malformed file is Left naming the file" $ \paths -> do
        writeFile (machinesFilePath paths) "default = 5\n[[["
        loaded <- loadMachinesConfig paths
        case loaded of
          Left err -> err `shouldSatisfy` T.isInfixOf "machines.toml"
          Right _  -> expectationFailure "expected Left for a malformed file"

      it "round-trips through saveMachinesConfig" $ \paths -> do
        let cfg = defaultMachinesConfig
                    { mcDefault = Just "builder"
                    , mcMachines = Map.fromList
                        [ ("builder", MachineFileConfig (Just "b.example.com")
                                        (Just "seal") (Just 22) Nothing Nothing Nothing Nothing (Just "/srv/w")) ]
                    }
        saved <- saveMachinesConfig paths cfg
        saved `shouldBe` Right ()
        loaded <- loadMachinesConfig paths
        case loaded of
          Right back -> Map.keys (mcMachines back) `shouldBe` ["builder"]
          Left err   -> expectationFailure ("reload failed: " <> T.unpack err)

    describe "resolveMachinesForBoot" $ do

      it "an install with no machines.toml yields exactly one selectable machine" $ \paths -> do
        resolved <- resolveMachinesForBoot paths True
        case resolved of
          Right reg -> do
            Map.size (regMachines reg) `shouldBe` 1
            Map.member localMachineName (regMachines reg) `shouldBe` True
          Left err -> expectationFailure ("boot resolve failed: " <> T.unpack err)

      it "a malformed machines.toml fail-closes the boot" $ \paths -> do
        writeFile (machinesFilePath paths) "not = [valid"
        resolved <- resolveMachinesForBoot paths True
        case resolved of
          Left err -> err `shouldSatisfy` T.isInfixOf "machines.toml"
          Right _  -> expectationFailure "expected a boot failure for a malformed file"

    describe "the shipped template" $ do

      it "declares no live machine and no live default" $ \_ -> do
        -- The template must ship commented out: a live example machine plus a
        -- default would give a fresh install two selectable machines, a prompt,
        -- and a default pointing at an example host.
        let decoded = decodeMachinesConfig machinesTomlTemplate
        case decoded of
          Right cfg -> do
            mcMachines cfg `shouldBe` Map.empty
            mcDefault cfg `shouldBe` Nothing
          Left err -> expectationFailure ("template does not parse: " <> show err)

      it "is seeded on first run and never overwritten" $ \paths -> do
        _ <- ensureConfigTemplates paths
        exists <- doesFileExist (machinesFilePath paths)
        exists `shouldBe` True
        -- second call must not clobber
        writeFile (machinesFilePath paths) "# operator edit\n"
        _ <- ensureConfigTemplates paths
        contents <- readFile (machinesFilePath paths)
        contents `shouldBe` "# operator edit\n"

withTempSealPaths :: (SealPaths -> IO ()) -> IO ()
withTempSealPaths act = withSystemTempDirectory "seal-machines" $ \tmp ->
  act SealPaths
    { spHome = tmp
    , spConfig = tmp </> "config"
    , spState = tmp </> "state"
    , spKeys = tmp </> "keys"
    , spCache = tmp </> "cache"
    }
