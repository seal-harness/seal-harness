{-# LANGUAGE OverloadedStrings #-}
-- | Guards @scripts/setup-dev.sh@ — the non-Nix developer setup script.
--
-- Two techniques, the ones the shell specs here already use
-- ('Seal.Scripts.InstallScriptSpec', 'Seal.Scripts.MakefileSpec'):
--
-- * __Textual pins.__ The script is bash and cannot be imported, so the
--   properties that must not silently disappear (the closed tag vocabulary, the
--   pinned unsupported-platform message, the @PATH0@ snapshot) are pinned as
--   source text. The first pin is anti-vacuity: the file must exist, be
--   non-empty, and carry the shebang and the @SEAL_SETUP_OS_RELEASE@ seam —
--   without it every "does not contain" pin below would pass over @""@ when
--   the file is missing.
--
-- * __Sandboxed runs.__ The script runs under a real bash with a @PATH@ that is
--   nothing but a shim directory, a temp @HOME@ and a shim log. The shims are
--   the fixtures a case needs (@uname@ for the platform, @sudo@ as a policy
--   shim that logs its argv and always fails) and, once the tool rows exist,
--   pass-through wrappers for every coreutil the script calls and stubs for the
--   tools it probes. A missed shim fails the case at once instead of reaching
--   the developer's machine.
--
-- The script in this unit (@WU-5a@) ships the CLI, the platform detection and
-- the output protocol but no tool rows yet, so the cases here assert the CLI
-- and the platform gates. The @[skip] … found <what> at <path>@ behaviour
-- needs the rows (WU-5b/5c) and the export block / @--with@ extras need WU-5d.
module Seal.Scripts.SetupDevSpec (spec) where

import Control.Concurrent.Async (concurrently)
import Control.Exception (IOException, catch)
import Data.ByteString qualified as BS
import Data.Char (isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory
  ( createDirectoryIfMissing
  , doesFileExist
  , findExecutable
  , getPermissions
  , listDirectory
  , setOwnerExecutable
  , setPermissions
  )
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process
  ( CreateProcess (..)
  , StdStream (..)
  , proc
  , readProcessWithExitCode
  , waitForProcess
  , withCreateProcess
  )
import Test.Hspec

import Seal.TestHelpers.SourceTree qualified as SourceTree

-- ---------------------------------------------------------------------------
-- Textual pins
-- ---------------------------------------------------------------------------

-- | The shell rc files the script must never write to (design §10).
rcNames :: [Text]
rcNames = ["bashrc", "zshrc", "profile", "bash_profile"]

-- | Does the line write to a file? @>@ covers @>>@ and @2>@.
writesToFile :: Text -> Bool
writesToFile ln = any (`T.isInfixOf` ln) [">", "sed -i", "tee -a"]

-- | A line that names the os-release file or the seam that selects it.
mentionsOsRelease :: Text -> Bool
mentionsOsRelease ln = any (`T.isInfixOf` ln) ["OS_RELEASE", "os-release"]

-- | The words of a shell line, split on whitespace and the shell's own
-- punctuation, so a @.@ or @source@ command is spotted wherever it sits on the
-- line and not only at its start.
shellWords :: Text -> [Text]
shellWords = filter (not . T.null) . T.split isWordBreak
  where
    isWordBreak c = isSpace c || c `elem` (";|&()`" :: String)

-- | Does the line invoke the shell's @source@ builtin (or its @.@ alias)?
--
-- The os-release file is parsed, never sourced: sourcing it would execute
-- whatever it contains, so this pin keeps the read path from turning into an
-- eval (design §8.2).
runsSource :: Text -> Bool
runsSource ln = any (`elem` [".", "source"]) (shellWords ln)

-- | Every tag of the closed vocabulary (design §8.4). @[would]@ is the
-- @--print@ form of a step.
tagVocabulary :: [Text]
tagVocabulary =
  [ "[skip]"
  , "[brew]"
  , "[apt]"
  , "[ghcup]"
  , "[node]"
  , "[npm]"
  , "[with]"
  , "[note]"
  , "[fail]"
  , "[would]"
  ]

-- ---------------------------------------------------------------------------
-- Sandbox fixtures
-- ---------------------------------------------------------------------------

-- | What a case's world looks like: what @uname@ reports, and the os-release
-- body when the case is a Linux one.
data Fixture = Fixture
  { fxUname :: Text
  -- ^ what @uname -s@ prints
  , fxMachine :: Text
  -- ^ what @uname -m@ prints
  , fxOsRelease :: Maybe Text
  -- ^ the os-release file's body, written to a temp file and pointed at with
  -- @SEAL_SETUP_OS_RELEASE@
  }

-- | A realistic Ubuntu 24.04 os-release. The quotes, the @ID_LIKE@ line and the
-- codename are all there so the parser has to pick the right fields rather
-- than matching any line that holds @ID@.
ubuntuOsRelease :: Text
ubuntuOsRelease = T.unlines
  [ "PRETTY_NAME=\"Ubuntu 24.04.1 LTS\""
  , "NAME=\"Ubuntu\""
  , "VERSION_ID=\"24.04\""
  , "VERSION=\"24.04.1 LTS (Noble Numbat)\""
  , "ID=ubuntu"
  , "ID_LIKE=debian"
  , "UBUNTU_CODENAME=noble"
  ]

-- | A Linux that is not Ubuntu 24.04, in the shape the pinned message quotes:
-- @ID=debian@ and @VERSION_ID="12"@.
debianOsRelease :: Text
debianOsRelease = T.unlines
  [ "PRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\""
  , "ID=debian"
  , "VERSION_ID=\"12\""
  ]

darwinFixture :: Fixture
darwinFixture = Fixture { fxUname = "Darwin", fxMachine = "arm64", fxOsRelease = Nothing }

ubuntuFixture :: Fixture
ubuntuFixture =
  Fixture { fxUname = "Linux", fxMachine = "aarch64", fxOsRelease = Just ubuntuOsRelease }

debianFixture :: Fixture
debianFixture =
  Fixture { fxUname = "Linux", fxMachine = "aarch64", fxOsRelease = Just debianOsRelease }

freebsdFixture :: Fixture
freebsdFixture = Fixture { fxUname = "FreeBSD", fxMachine = "amd64", fxOsRelease = Nothing }

-- | One sandboxed run: the fixtures, the script's argv, and the extra
-- environment variables the case exports on top of @PATH@ and @HOME@.
data CaseSpec = CaseSpec
  { csFixture :: Fixture
  , csArgs :: [String]
  , csEnv :: [(String, String)]
  }

-- | A case on the macOS fixture (@uname -s@ → @Darwin@).
onMacos :: [String] -> CaseSpec
onMacos args = CaseSpec { csFixture = darwinFixture, csArgs = args, csEnv = [] }

-- | A case on the Ubuntu 24.04 fixture: @uname -s@ → @Linux@ and a temp
-- os-release file with @ID=ubuntu@, @VERSION_ID="24.04"@ (design §10: every
-- Ubuntu case runs with @SEAL_SETUP_OS_RELEASE@ set).
onUbuntu :: [String] -> CaseSpec
onUbuntu args = CaseSpec { csFixture = ubuntuFixture, csArgs = args, csEnv = [] }

-- | A case on a Linux whose os-release is not Ubuntu 24.04.
onDebian :: [String] -> CaseSpec
onDebian args = CaseSpec { csFixture = debianFixture, csArgs = args, csEnv = [] }

-- | A case on a platform the script does not support.
onFreeBsd :: [String] -> CaseSpec
onFreeBsd args = CaseSpec { csFixture = freebsdFixture, csArgs = args, csEnv = [] }

-- | What one sandboxed run produced, collected before the temp tree goes away.
data CaseResult = CaseResult
  { crExit :: Int
  , crOut :: Text
  -- ^ stdout — asserted empty by 'everyRunInvariants'
  , crErr :: Text
  -- ^ the report
  , crLog :: [Text]
  -- ^ the shim log, one line per logged invocation
  , crHomeEntries :: [FilePath]
  -- ^ the temp @HOME@'s entries
  }

-- | The @sudo@ attempts the shim recorded. The shim always fails, so a single
-- entry is a run that tried to reach a real elevated command.
crSudoCalls :: CaseResult -> [Text]
crSudoCalls r = [ ln | ln <- crLog r, "sudo " `T.isPrefixOf` ln ]

-- | Any rc file in the temp @HOME@ — the behavioural half of "never edits a
-- shell rc file" (design §8.5 §10). The textual half is 'writesToFile' above.
crRcFiles :: CaseResult -> [FilePath]
crRcFiles r = [ n | n <- crHomeEntries r, T.pack (dropWhile (== '.') n) `elem` rcNames ]

-- | The invariants every sandboxed run must hold: the report is on stderr and
-- stdout is empty, no rc file appears in the temp @HOME@, and @sudo@ was never
-- invoked.
everyRunInvariants :: CaseResult -> Expectation
everyRunInvariants r = do
  crOut r `shouldBe` ""
  crErr r `shouldSatisfy` (not . T.null)
  crSudoCalls r `shouldBe` []
  crRcFiles r `shouldBe` []

-- ---------------------------------------------------------------------------
-- The shims
-- ---------------------------------------------------------------------------

-- | The coreutils the script calls directly and that therefore need a
-- pass-through wrapper in the shim dir (design §10).
--
-- WU-5a's script calls none: the program name comes from @${0##*/}@, the
-- os-release file is parsed in pure bash, every message is a @printf@ builtin,
-- and the only external command it runs is @uname@, which is a fixture. The
-- wrapper list grows with the rows: @grep sed head mkdir mv rm cat ln env
-- mktemp …@ as WU-5b/5c start calling them.
coreutilsUsed :: [FilePath]
coreutilsUsed = []

-- | The @uname@ fixture: the platform and machine this case simulates.
--
-- It logs nothing on purpose. Platform detection itself calls @uname@, and the
-- cases assert the shim log is empty when the script rejects a platform.
unameFixture :: Fixture -> Text
unameFixture fx = T.unlines
  [ "#!/bin/sh"
  , "# fixture (seal SetupDevSpec): the platform this case runs as. Does not log."
  , "case \"$1\" in"
  , "  -s) printf '%s\\n' '" <> fxUname fx <> "' ;;"
  , "  -m) printf '%s\\n' '" <> fxMachine fx <> "' ;;"
  , "  *)  printf '%s\\n' '" <> fxUname fx <> "' ;;"
  , "esac"
  ]

-- | The @sudo@ policy shim: it logs its argv and fails unconditionally, so a
-- sandboxed run can never reach a real elevated command — not even in
-- @--print@ (design §10).
sudoShim :: FilePath -> Text
sudoShim logPath = T.unlines
  [ "#!/bin/sh"
  , "# policy shim (seal SetupDevSpec): log the attempt, then refuse."
  , "printf 'sudo %s\\n' \"$*\" >> '" <> T.pack logPath <> "'"
  , "exit 1"
  ]

-- | A pass-through wrapper for one coreutil: it logs its argv and then execs
-- the real binary. The real path is resolved here, at shim-generation time,
-- with @command -v -p@ — never a hard-coded @/usr/bin@, because macOS keeps
-- @mkdir@/@chmod@/@mv@/@rm@/@cat@/@ln@ in @/bin@ while Ubuntu 24.04 merges
-- @/usr@.
writeWrapper :: FilePath -> FilePath -> FilePath -> IO ()
writeWrapper shim logPath tool = do
  real <- realPathOf tool
  writeExecutable
    (shim </> tool)
    ( T.unlines
        [ "#!/bin/sh"
        , "# pass-through wrapper (seal SetupDevSpec): log argv, then exec the real tool."
        , "printf '%s %s\\n' '" <> T.pack tool <> "' \"$*\" >> '" <> T.pack logPath <> "'"
        , "exec '" <> T.pack real <> "' \"$@\""
        ]
    )

-- | Where the real binary for a wrapper lives, asked of bash's @command -v -p@.
realPathOf :: FilePath -> IO FilePath
realPathOf tool = do
  (ec, out, _) <- readProcessWithExitCode "bash" ["-c", "command -v -p " <> tool] ""
  case (ec, lines out) of
    (ExitSuccess, l : _) -> pure l
    _ -> fail ("SetupDevSpec: no real " <> tool <> " on PATH for its shim wrapper")

-- | Write a fixture or shim and make it executable.
--
-- Bytes rather than 'TIO.writeFile': the encoding must not depend on the
-- suite's locale.
writeExecutable :: FilePath -> Text -> IO ()
writeExecutable path body = do
  BS.writeFile path (TE.encodeUtf8 body)
  perms <- getPermissions path
  setPermissions path (setOwnerExecutable True perms)

-- | Read a file, fail-soft to @""@ when it is absent (so the anti-vacuity pin
-- reports a real assertion failure instead of an IO error). The path comes from
-- the package source tree, not the process CWD: another spec in this suite
-- leaves the CWD in a temporary directory it then deletes.
readSrc :: FilePath -> IO Text
readSrc path = do
  exists <- doesFileExist path
  if not exists
    then pure ""
    else do
      bs <- BS.readFile path `catch` \(_ :: IOException) -> pure BS.empty
      pure (TE.decodeUtf8Lenient bs)

-- ---------------------------------------------------------------------------
-- Running one case
-- ---------------------------------------------------------------------------

-- | Run the script once in a fresh sandbox.
--
-- The environment is minimal on purpose — @PATH@ is the shim dir alone and
-- @HOME@ the temp dir, and nothing else is inherited. An operator's exported
-- proxy variable, or their own @SEAL_SETUP_OS_RELEASE@, therefore cannot
-- change what a case sees; a case that wants a variable sets it in 'csEnv'.
runCase :: FilePath -> FilePath -> CaseSpec -> IO CaseResult
runCase bashPath scriptPath cs =
  withSystemTempDirectory "seal-setup-dev" $ \root -> do
    let shim = root </> "shim"
        logPath = root </> "shim.log"
        home = root </> "home"
    createDirectoryIfMissing True shim
    createDirectoryIfMissing True home
    writeExecutable (shim </> "uname") (unameFixture (csFixture cs))
    writeExecutable (shim </> "sudo") (sudoShim logPath)
    mapM_ (writeWrapper shim logPath) coreutilsUsed
    osReleaseEnv <- case fxOsRelease (csFixture cs) of
      Nothing -> pure []
      Just body -> do
        let p = root </> "os-release"
        BS.writeFile p (TE.encodeUtf8 body)
        pure [("SEAL_SETUP_OS_RELEASE", p)]
    let env =
          [("PATH", shim), ("HOME", home)]
            <> osReleaseEnv
            <> csEnv cs
        cp =
          (proc bashPath (scriptPath : csArgs cs))
            { cwd = Just root
            , env = Just env
            , std_out = CreatePipe
            , std_err = CreatePipe
            }
    (outBs, errBs, ec) <- withCreateProcess cp $ \_ mOut mErr ph ->
      case (mOut, mErr) of
        (Just hOut, Just hErr) -> do
          (o, e) <- concurrently (BS.hGetContents hOut) (BS.hGetContents hErr)
          code <- waitForProcess ph
          pure (o, e, code)
        _ -> fail "SetupDevSpec: could not capture the child's output"
    logLines <- readLog logPath
    homeEntries <- listDirectory home
    pure
      CaseResult
        { crExit = case ec of
            ExitSuccess -> 0
            ExitFailure n -> n
        , crOut = TE.decodeUtf8Lenient outBs
        , crErr = TE.decodeUtf8Lenient errBs
        , crLog = logLines
        , crHomeEntries = homeEntries
        }

-- | The shim log's lines, or @[]@ when no shim logged anything.
readLog :: FilePath -> IO [Text]
readLog logPath = do
  exists <- doesFileExist logPath
  if not exists
    then pure []
    else do
      bs <- BS.readFile logPath
      pure (T.lines (TE.decodeUtf8Lenient bs))

-- ---------------------------------------------------------------------------
-- The spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Seal.Scripts.SetupDevSpec" $ do
  root <- runIO (SourceTree.sourceRootFor "Seal.Scripts.SetupDevSpec")
  let scriptPath = root </> "scripts/setup-dev.sh"
  script <- runIO (readSrc scriptPath)

  describe "the shipped script (textual pins)" $ do
    it "exists and is non-empty, with the shebang and the os-release seam (anti-vacuity)" $ do
      -- Without this first pin every "does not contain" assertion below would
      -- pass over "" when the file is missing.
      T.length script `shouldSatisfy` (> 1000)
      T.takeWhile (/= '\n') script `shouldBe` "#!/usr/bin/env bash"
      "SEAL_SETUP_OS_RELEASE" `T.isInfixOf` script `shouldBe` True
      "SEAL_SETUP_OS_RELEASE:-/etc/os-release" `T.isInfixOf` script `shouldBe` True

    it "is strict: `set -euo pipefail`" $
      "set -euo pipefail" `T.isInfixOf` script `shouldBe` True

    it "snapshots the inherited PATH as PATH0 before anything prepends to it" $
      "PATH0=\"$PATH\"" `T.isInfixOf` script `shouldBe` True

    it "names the whole closed tag vocabulary (design §8.4)" $ do
      let missing = [ t | t <- tagVocabulary, not (t `T.isInfixOf` script) ]
      missing `shouldBe` []

    it "carries the pinned unsupported-platform message (design §8.2)" $ do
      "unsupported platform:" `T.isInfixOf` script `shouldBe` True
      "Nothing was changed." `T.isInfixOf` script `shouldBe` True
      "This script supports macOS (with Homebrew) and Ubuntu 24.04."
        `T.isInfixOf` script
        `shouldBe` True
      "install the tools by hand" `T.isInfixOf` script `shouldBe` True
      "https://nixos.org/download" `T.isInfixOf` script `shouldBe` True

    it "carries both summary shapes (design §8.4)" $ do
      "Installed %d, skipped %d, failed %d." `T.isInfixOf` script `shouldBe` True
      "Dry run — nothing was installed. skipped %d." `T.isInfixOf` script `shouldBe` True
      "Failed:" `T.isInfixOf` script `shouldBe` True
      "(see the output above)" `T.isInfixOf` script `shouldBe` True

    it "never says a tool is `already on PATH` (design §8.4)" $
      -- The skip reason is `found <what> at <path>`: the keg-only GHC is found
      -- through `brew --prefix`, not on PATH, so the phrase is false there.
      "already on PATH" `T.isInfixOf` script `shouldBe` False

    it "never sources the os-release file" $ do
      let offenders = [ ln | ln <- T.lines script, mentionsOsRelease ln, runsSource ln ]
      offenders `shouldBe` []

    it "no line writes to a shell rc file (`>`/`>>`/`sed -i`/`tee -a` with an rc name)" $ do
      -- The textual half of design §10's rc-file pin; the behavioural half is
      -- 'crRcFiles' in every sandboxed run below.
      let offenders =
            [ ln
            | ln <- T.lines script
            , any (`T.isInfixOf` ln) rcNames
            , writesToFile ln
            ]
      offenders `shouldBe` []

  describe "a sandboxed run (the shim dir is the whole PATH)" $ do
    mBash <- runIO (findExecutable "bash")
    scriptExists <- runIO (doesFileExist scriptPath)
    case (mBash, scriptExists) of
      (Nothing, _) ->
        it "needs a real bash (design §10)" $ pendingWith "bash not found on PATH"
      (_, False) ->
        it "needs scripts/setup-dev.sh to exist" $
          pendingWith "scripts/setup-dev.sh does not exist yet"
      (Just bash, True) -> do
        describe "--help" $ do
          it "exits 0, prints the usage on stderr, and runs no command" $ do
            r <- runCase bash scriptPath (onMacos ["--help"])
            crExit r `shouldBe` 0
            crLog r `shouldBe` []
            crErr r `shouldSatisfy` T.isInfixOf "Usage: setup-dev.sh"
            crErr r `shouldSatisfy` T.isInfixOf "--with"
            everyRunInvariants r

        describe "platform detection" $ do
          it "an unknown uname exits 1, runs nothing, and names what it detected" $ do
            r <- runCase bash scriptPath (onFreeBsd [])
            crExit r `shouldBe` 1
            crLog r `shouldBe` []
            crErr r `shouldSatisfy` T.isInfixOf "setup-dev.sh: unsupported platform: FreeBSD"
            crErr r `shouldSatisfy` T.isInfixOf "Nothing was changed."
            crErr r `shouldSatisfy` T.isInfixOf "https://nixos.org/download"
            everyRunInvariants r

          it "a non-24.04 os-release exits 1, runs nothing, and names ID/VERSION_ID" $ do
            r <- runCase bash scriptPath (onDebian [])
            crExit r `shouldBe` 1
            crLog r `shouldBe` []
            crErr r
              `shouldSatisfy` T.isInfixOf
                "setup-dev.sh: unsupported platform: Linux (ID=debian, VERSION_ID=\"12\")"
            crErr r `shouldSatisfy` T.isInfixOf "Nothing was changed."
            everyRunInvariants r

          it "accepts the Ubuntu 24.04 fixture and prints the summary" $ do
            r <- runCase bash scriptPath (onUbuntu [])
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed 0, skipped 0, failed 0."
            everyRunInvariants r

        describe "--with validation" $ do
          it "an unknown name exits 1, names the allowed set, and runs nothing" $ do
            r <- runCase bash scriptPath (onMacos ["--with", "nope"])
            crExit r `shouldBe` 1
            crLog r `shouldBe` []
            crErr r `shouldSatisfy` T.isInfixOf "nope"
            crErr r
              `shouldSatisfy` T.isInfixOf
                "allowed: ollama, agent-browser, engram, codegraph"
            everyRunInvariants r

          it "is validated BEFORE platform detection" $ do
            -- On an unsupported platform the --with error is what comes back,
            -- not the unsupported-platform message.
            r <- runCase bash scriptPath (onFreeBsd ["--with", "nope"])
            crExit r `shouldBe` 1
            crLog r `shouldBe` []
            crErr r `shouldSatisfy` T.isInfixOf "unknown --with name: nope"
            crErr r `shouldSatisfy` (not . T.isInfixOf "unsupported platform")
            everyRunInvariants r

          it "is validated before any Ubuntu step (log stays empty)" $ do
            -- SEAL_SETUP_OS_RELEASE points at a real Ubuntu 24.04 file here,
            -- so the only reason the run stops is the unknown name.
            r <- runCase bash scriptPath (onUbuntu ["--with", "nope"])
            crExit r `shouldBe` 1
            crLog r `shouldBe` []
            crErr r `shouldSatisfy` T.isInfixOf "unknown --with name: nope"
            crErr r `shouldSatisfy` (not . T.isInfixOf "unsupported platform")
            everyRunInvariants r

          it "accepts a comma-separated list of known names" $ do
            r <- runCase bash scriptPath (onMacos ["--with", "ollama,agent-browser"])
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed 0, skipped 0, failed 0."
            everyRunInvariants r

          it "tolerates duplicates and leading/trailing whitespace" $ do
            r <-
              runCase bash scriptPath $
                onMacos ["--with", "  ollama , ollama ,agent-browser  "]
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed 0, skipped 0, failed 0."
            everyRunInvariants r

          it "an empty --with value is a usage error" $ do
            r <- runCase bash scriptPath (onMacos ["--with", ""])
            crExit r `shouldBe` 1
            crErr r `shouldSatisfy` T.isInfixOf "--with"
            crErr r
              `shouldSatisfy` T.isInfixOf
                "allowed: ollama, agent-browser, engram, codegraph"
            everyRunInvariants r

          it "an unknown option is a usage error" $ do
            r <- runCase bash scriptPath (onMacos ["--bogus"])
            crExit r `shouldBe` 1
            crLog r `shouldBe` []
            crErr r `shouldSatisfy` T.isInfixOf "--bogus"
            everyRunInvariants r

        describe "the report" $ do
          it "a normal run's summary reads `Installed N, skipped M, failed K.`" $ do
            r <- runCase bash scriptPath (onMacos [])
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed 0, skipped 0, failed 0."
            everyRunInvariants r

          it "--print's summary reads `Dry run — nothing was installed. skipped N.`" $ do
            r <- runCase bash scriptPath (onMacos ["--print"])
            crExit r `shouldBe` 0
            crErr r
              `shouldSatisfy` T.isInfixOf
                "Dry run — nothing was installed. skipped 0."
            crErr r `shouldSatisfy` (not . T.isInfixOf "Installed")
            everyRunInvariants r

          it "--print on the Ubuntu path also ends in the dry-run summary" $ do
            r <- runCase bash scriptPath (onUbuntu ["--print"])
            crExit r `shouldBe` 0
            crErr r
              `shouldSatisfy` T.isInfixOf
                "Dry run — nothing was installed. skipped 0."
            everyRunInvariants r
