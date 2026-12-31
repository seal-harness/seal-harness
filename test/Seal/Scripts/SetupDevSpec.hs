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
import Control.Monad (when)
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
-- | A stub tool (design §10, "stub tools"): an executable that logs its argv,
-- prints its version line and exits 0 — "installed".
data Stub = Stub
  { stName :: Text
  , stLine :: Text
  }

-- | Every stub tool the rows probe (design §10). The versions are fixed
-- there: node inside the lockfile range, ghc 9.12.5, hlint 3.11, cabal
-- 3.16.1.0.
allStubs :: [Stub]
allStubs =
  [ Stub "git" "git version 2.53.0"
  , Stub "ghc" "9.12.5"
  , Stub "hlint" "HLint v3.11, (c) 2024"
  , Stub "cabal" "cabal-install version 3.16.1.0"
  , Stub "node" "v26.15.1"
  , Stub "age" "v1.3.1"
  , Stub "openssl" "OpenSSL 3.6.1"
  , Stub "rg" "ripgrep 15.1.0"
  , Stub "tmux" "tmux 3.6a"
  , Stub "jq" "jq-1.8.1"
  , Stub "sqlite3" "3.51.2"
  , Stub "qrencode" "qrencode version 4.1.1"
  , Stub "gh" "gh version 2.89.0"
  , Stub "rsync" "rsync version 3.4.1"
  , Stub "ssh" "OpenSSH_10.2p1"
  ]

-- | `tar` is a stub that logs argv and exits 0 without printing anything:
-- the fixture tarball body is arbitrary bytes, and a version line on stdout
-- would break the "stdout is empty" run invariant (design §10, M18).
tarStub :: FilePath -> Text
tarStub logPath = T.unlines
  [ "#!/bin/sh"
  , "# stub tool (seal SetupDevSpec): log argv, exit 0, print nothing."
  , "printf 'tar %s\\n' \"$*\" >> '" <> T.pack logPath <> "'"
  , "exit 0"
  ]

-- | The stubs of a world where only these tools are installed.
stubsOnly :: [Text] -> [Stub]
stubsOnly names = [ s | s <- allStubs, stName s `elem` names ]

-- | The policy shims on PATH by default (design §10): commands that would
-- change the machine, so they log argv and do nothing real.
allPolicyShims :: [Text]
allPolicyShims = ["brew", "apt-get", "sudo", "ghcup", "npm", "agent-browser"]

data CaseSpec = CaseSpec
  { csFixture :: Fixture
  , csArgs :: [String]
  , csEnv :: [(String, String)]
  , csStubs :: [Stub]
  -- ^ which stub tools are "installed"
  , csPolicy :: [Text]
  -- ^ which policy shims sit on PATH
  , csKegOnlyGhc :: Bool
  -- ^ whether the keg-only ghc@9.12 prefix holds a bin/ghc
  , csBrewFails :: Bool
  -- ^ make every `brew install` exit 1
  , csRootId :: Bool
  -- ^ make the shim `id -u` report 0 (the Ubuntu e2e sandbox)
  , csHomeDirs :: [FilePath]
  -- ^ directories to pre-create in the temp HOME (e.g. .ghcup/bin)
  }

-- | A case on the macOS fixture (@uname -s@ → @Darwin@).
onMacos :: [String] -> CaseSpec
onMacos = defaultCase darwinFixture

-- | A case on the Ubuntu 24.04 fixture: @uname -s@ → @Linux@ and a temp
-- os-release file with @ID=ubuntu@, @VERSION_ID="24.04"@ (design §10: every
-- Ubuntu case runs with @SEAL_SETUP_OS_RELEASE@ set).
onUbuntu :: [String] -> CaseSpec
onUbuntu = defaultCase ubuntuFixture

-- | A case on a Linux whose os-release is not Ubuntu 24.04.
onDebian :: [String] -> CaseSpec
onDebian = defaultCase debianFixture

-- | A case on a platform the script does not support.
onFreeBsd :: [String] -> CaseSpec
onFreeBsd = defaultCase freebsdFixture

-- | The default world: every probed tool installed, every policy shim
-- present — the "second run" world. A case starting from a fresh machine
-- overrides @csStubs@ (and @csPolicy@ when it needs a missing package
-- manager).
defaultCase :: Fixture -> [String] -> CaseSpec
defaultCase fx args =
  CaseSpec
    { csFixture = fx
    , csArgs = args
    , csEnv = []
    , csStubs = allStubs
    , csPolicy = allPolicyShims
    , csKegOnlyGhc = False
    , csBrewFails = False
    , csRootId = False
    , csHomeDirs = []
    }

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
  , crRootEntries :: [FilePath]
  -- ^ everything the sandbox created at its root — the shim dir, the home, the
  -- log. Anything else is a write that escaped the temp HOME.
  }

-- | The @sudo@ attempts the shim recorded. The shim always fails, so a single
-- entry is a run that tried to reach a real elevated command.
crSudoCalls :: CaseResult -> [Text]
crSudoCalls r = [ ln | ln <- crLog r, "sudo " `T.isPrefixOf` ln ]

-- | Any rc file in the temp @HOME@ — the behavioural half of "never edits a
-- shell rc file" (design §8.5 §10). The textual half is 'writesToFile' above.
crRcFiles :: CaseResult -> [FilePath]
crRcFiles r = [ n | n <- crHomeEntries r, T.pack (dropWhile (== '.') n) `elem` rcNames ]

-- | Everything a sandboxed run is allowed to have created at its root: the
-- shim dir, the temp HOME, the shim log and (Ubuntu) the temp os-release file.
-- Anything else is a write that escaped the temp HOME (design §10 C6).
allowedRootEntries :: [FilePath]
allowedRootEntries = ["shim", "home", "shim.log", "os-release"]

-- | Assert nothing was created outside the temp HOME in a sandbox root.
nothingEscapedHome :: CaseResult -> Expectation
nothingEscapedHome r =
  [ e | e <- crRootEntries r, e `notElem` allowedRootEntries ] `shouldBe` []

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

-- | The pass-through wrappers the sandbox always installs (design §10):
-- the coreutils the script calls itself, plus @env@ and @sh@ (the GHCup
-- bootstrap pipe runs @env -i … sh@). The script is audited for bare
-- commands: no awk/cut/tr, grep/sed only.
wrapperTools :: [FilePath]
wrapperTools =
  [ "env", "mktemp", "grep", "sed", "basename", "dirname", "head"
  , "chmod", "mkdir", "mv", "rm", "cat", "ln", "sh"
  ]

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

-- | A stub tool (design §10, "stub tools"): logs its argv, prints its
-- version line and exits 0. Its log line makes the "no installer call" and
-- "the probe ran" assertions possible.
stubShim :: FilePath -> Stub -> Text
stubShim logPath s = T.unlines
  [ "#!/bin/sh"
  , "# stub tool (seal SetupDevSpec): log argv, print a version, exit 0."
  , "printf '%s %s\\n' '" <> stName s <> "' \"$*\" >> '" <> T.pack logPath <> "'"
  , "printf '%s\\n' '" <> stLine s <> "'"
  , "exit 0"
  ]

-- | A policy shim (design §10): logs its argv and exits 0. For @brew@ it
-- also answers @--prefix ghc@9.12@ with a path under the temp @HOME@ and
-- records a successful install as a marker file there, so a stateful second
-- run can see what run 1 installed.
policyShim :: FilePath -> FilePath -> FilePath -> Text -> Bool -> Text
policyShim shim home logPath name brewFails
  | name == "brew" =
      T.unlines (brewHead ++ brewBody ++ ["fi", "exit 0"])
  | name == "npm" =
      T.unlines
        [ "#!/bin/sh"
        , "# policy shim (seal SetupDevSpec): log argv; `prefix -g` answers with a"
        , "# directory under the temp HOME."
        , "printf 'npm %s\\n' \"$*\" >> '" <> T.pack logPath <> "'"
        , "if [ \"$1\" = 'prefix' ]; then"
        , "  printf '%s\\n' '" <> T.pack home <> "/npm-global'"
        , "  exit 0"
        , "fi"
        , "if [ \"$1\" = 'install' ] && [ \"$3\" = 'agent-browser' ]; then"
        , "  printf '#!/bin/sh\\nprintf \"agent-browser %%s\\\\n\" \"$*\" >> \"%s\"\\nprintf \"agent-browser 0.23.3\\\\n\"\\n' '" <> T.pack logPath <> "' > '" <> T.pack shim <> "/agent-browser'"
        , "  chmod +x '" <> T.pack shim <> "/agent-browser'"
        , "fi"
        , "exit 0"
        ]
  | otherwise =
      T.unlines
        [ "#!/bin/sh"
        , "# policy shim (seal SetupDevSpec): log argv, exit 0."
        , "printf '%s %s\\n' '" <> name <> "' \"$*\" >> '" <> T.pack logPath <> "'"
        , "exit 0"
        ]
  where
    brewHead =
      [ "#!/bin/sh"
      , "# policy shim (seal SetupDevSpec): log argv; --prefix answers; a"
      , "# successful install writes a stub into the shim dir, so a second run"
      , "# sees the tool (design §10, the stateful second run)."
      , "printf 'brew %s\\n' \"$*\" >> '" <> T.pack logPath <> "'"
      , "if [ \"$1\" = '--prefix' ]; then"
      , "  printf '%s\\n' '" <> T.pack home <> "/opt/ghc@9.12'"
      , "  exit 0"
      , "fi"
      , "if [ \"$1\" = 'install' ]; then"
      ]
    brewBody
      | brewFails = ["  exit 1"]
      | otherwise =
          [ "  case \"$2\" in"
          , "    ghc@9.12)      b=ghc;      line='9.12.5' ;;"
          , "    cabal-install) b=cabal;    line='cabal-install version 3.16.1.0' ;;"
          , "    hlint)         b=hlint;    line='HLint v3.11, (c) 2024' ;;"
          , "    node)          b=node;     line='v26.15.1' ;;"
          , "    ripgrep)       b=rg;       line='ripgrep 15.1.0' ;;"
          , "    sqlite)        b=sqlite3;  line='3.51.2' ;;"
          , "    openssl@3)     b=openssl;  line='OpenSSL 3.6.1' ;;"
          , "    agent-browser) b=agent-browser; line='agent-browser 0.23.3' ;;"
          , "    *)             b=\"$2\";     line=\"$2 version 1.0\" ;;"
          , "  esac"
          , "  printf '#!/bin/sh\\nprintf \"%s %%s\\\\n\" \"$*\" >> \"%s\"\\nprintf \"%s\\\\n\"\\n' \"$b\" '" <> T.pack logPath <> "' \"$line\" > '" <> T.pack shim <> "/'\"$b\""
          , "  chmod +x '" <> T.pack shim <> "/'\"$b\""
          , "  exit 0"
          ]

-- | The @curl@ fixture (design §10): a fixture, not a stub — URL-aware so the
-- Node tarball's two fetches answer correctly. The @SHASUMS256.txt@ URL prints
-- one line @<hash>  <tarball name>@ for the case's machine; a tarball URL
-- writes a body; anything else prints a neutral body. Every call logs its argv
-- and the environment it saw.
curlFixture :: FilePath -> Text -> Text
curlFixture logPath arch = T.unlines
  [ "#!/bin/sh"
  , "# fixture (seal SetupDevSpec): URL-aware. Logs argv, plus the two hostile"
  , "# variables so a case can assert env -i kept them out."
  , "printf 'curl %s\\n' \"$*\" >> '" <> T.pack logPath <> "'"
  , "printf 'curl-env https_proxy=[%s] SSL_CERT_FILE=[%s]\\n' \"${https_proxy-}\" \"${SSL_CERT_FILE-}\" >> '" <> T.pack logPath <> "'"
  , "case \"$*\" in"
  , "  *SHASUMS256.txt*)"
  , "    printf '%s  node-v26.15.1-linux-" <> arch <> ".tar.xz\\n' '" <> fixtureHash <> "'"
  , "    exit 0 ;;"
  , "esac"
  , "printf '# fixture body\\n'"
  , "exit 0"
  ]

-- | @uname -m@ -> the Node dist's arch name (design §10: the artifact name).
nodeArchOf :: Text -> Text
nodeArchOf m
  | m `elem` ["x86_64", "amd64"] = "x64"
  | m `elem` ["aarch64", "arm64"] = "arm64"
  | otherwise = "x64"

-- | The fake digest the @shasum@/@sha256sum@ fixtures print, and the curl
-- fixture puts in SHASUMS256.txt (design §10: the same hash).
fixtureHash :: Text
fixtureHash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

-- | The @id@ fixture: by default the user is not root, so apt goes through
-- sudo (which always fails). On the Ubuntu e2e sandbox a case sets uid 0.
idFixture :: Bool -> Text
idFixture isRoot = T.unlines
  [ "#!/bin/sh"
  , "# fixture (seal SetupDevSpec): the user id this case runs as."
  , "if [ \"$1\" = '-u' ]; then printf '%s\\n' '" <> (if isRoot then "0" else "1000") <> "'; exit 0; fi"
  , "printf '%s\\n' 'uid=1000'"
  , "exit 0"
  ]

-- | The @sha256sum@/@shasum@ fixture: prints the fixture hash, so the checksum
-- matches what the curl fixture served.
sha256Fixture :: FilePath -> Text -> Text
sha256Fixture logPath name = T.unlines
  [ "#!/bin/sh"
  , "# fixture (seal SetupDevSpec): a matching digest."
  , "printf '%s %s\\n' '" <> name <> "' \"$*\" >> '" <> T.pack logPath <> "'"
  , "printf '%s  %s\\n' '" <> fixtureHash <> "' \"${2:-file}\""
  , "exit 0"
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
    env <- buildWorld root cs
    (out, err, code, logged, home, rootEntries) <-
      runOnce bashPath scriptPath root env (csArgs cs)
    pure (CaseResult code out err logged home rootEntries)

-- | Run the script TWICE in ONE world — the world persists between the runs,
-- so a shim that "installs" (a stub written into the shim dir) is visible to
-- the second run. That is the stateful second run of design §10: the case
-- that catches a probe which cannot see what run 1 installed.
--
-- Returns the two results plus the log the second run alone produced.
runCaseTwice :: FilePath -> FilePath -> CaseSpec -> IO (CaseResult, CaseResult)
runCaseTwice bashPath scriptPath cs =
  withSystemTempDirectory "seal-setup-dev-twice" $ \root -> do
    env <- buildWorld root cs
    (o1, e1, c1, l1, h1, r1e) <- runOnce bashPath scriptPath root env (csArgs cs)
    -- Truncate the shim log so the second run's lines are its own.
    writeFileOrEmpty (root </> "shim.log")
    (o2, e2, c2, l2, h2, r2e) <- runOnce bashPath scriptPath root env (csArgs cs)
    pure
      ( CaseResult c1 o1 e1 l1 h1 r1e
      , CaseResult c2 o2 e2 l2 h2 r2e
      )

-- | Build the sandbox world under @root@ and return the child's environment.
buildWorld :: FilePath -> CaseSpec -> IO [(String, String)]
buildWorld root cs = do
  let shim = root </> "shim"
      logPath = root </> "shim.log"
      home = root </> "home"
  createDirectoryIfMissing True shim
  createDirectoryIfMissing True home
  mapM_ (createDirectoryIfMissing True . (home </>)) (csHomeDirs cs)
  writeExecutable (shim </> "uname") (unameFixture (csFixture cs))
  mapM_ (writeWrapper shim logPath) wrapperTools
  -- Policy shims: log argv, exit 0. `sudo` is the exception — it logs and
  -- always fails, so a sandboxed run can never reach a real elevated command
  -- (design §10).
  mapM_
    (\(n, body) -> writeExecutable (shim </> n) body)
    [ ( T.unpack n
      , if n == "sudo"
          then sudoShim logPath
          else policyShim shim home logPath n (csBrewFails cs)
      )
    | n <- csPolicy cs
    ]
  -- curl is a fixture (design §10): the tools it stands for are probed, and on
  -- Ubuntu its body is what the Node fetch reads.
  writeExecutable (shim </> "curl")
    (curlFixture logPath (nodeArchOf (fxMachine (csFixture cs))))
  writeExecutable (shim </> "id") (idFixture (csRootId cs))
  writeExecutable (shim </> "sha256sum")
    (sha256Fixture logPath "sha256sum")
  writeExecutable (shim </> "shasum")
    (sha256Fixture logPath "shasum")
  -- The keg-only ghc@9.12 prefix: a bin/ghc reporting 9.12.5 when the case
  -- has one installed there (design §10, the keg-only GHC probe).
  when (csKegOnlyGhc cs) $ do
    let ghcDir = home </> "opt" </> "ghc@9.12" </> "bin"
    createDirectoryIfMissing True ghcDir
    writeExecutable (ghcDir </> "ghc")
      ( T.unlines
          [ "#!/bin/sh"
          , "printf '%s\\n' '9.12.5'"
          , "exit 0"
          ]
      )
  -- Stub tools: the world's "installed" tools (design §10).
  mapM_
    (\s -> writeExecutable (shim </> T.unpack (stName s)) (stubShim logPath s))
    (csStubs cs)
  -- tar is a logging stub with no output (design §10, M18); it is present
  -- in every world so the Node unpack never reaches a real tar.
  writeExecutable (shim </> "tar") (tarStub logPath)
  osReleaseEnv <- case fxOsRelease (csFixture cs) of
    Nothing -> pure []
    Just body -> do
      let p = root </> "os-release"
      BS.writeFile p (TE.encodeUtf8 body)
      pure [("SEAL_SETUP_OS_RELEASE", p)]
  pure ([("PATH", shim), ("HOME", home)] <> osReleaseEnv <> csEnv cs)

-- | One run of the script in a built world.
runOnce
  :: FilePath -> FilePath -> FilePath -> [(String, String)] -> [String]
  -> IO (Text, Text, Int, [Text], [FilePath], [FilePath])
runOnce bashPath scriptPath root env args = do
  let cp =
        (proc bashPath (scriptPath : args))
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
  logLines <- readLog (root </> "shim.log")
  homeEntries <- listDirectory (root </> "home")
  rootEntries <- listDirectory root
  pure
    ( TE.decodeUtf8Lenient outBs
    , TE.decodeUtf8Lenient errBs
    , case ec of
        ExitSuccess -> 0
        ExitFailure n -> n
    , logLines
    , homeEntries
    , rootEntries
    )

-- | Empty a file (or create it empty) — used to give the second run its own log.
writeFileOrEmpty :: FilePath -> IO ()
writeFileOrEmpty p = BS.writeFile p BS.empty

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
            -- uid 0 so apt-get runs directly and the sudo shim (which always
            -- fails) is not invoked — the Ubuntu e2e world (design §10).
            let cs = (onUbuntu []) { csRootId = True }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed "
            crErr r `shouldSatisfy` T.isInfixOf "failed 0."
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
            crErr r `shouldSatisfy` T.isInfixOf "Installed "
            crErr r `shouldSatisfy` T.isInfixOf "failed 0."
            everyRunInvariants r

          it "tolerates duplicates and leading/trailing whitespace" $ do
            r <-
              runCase bash scriptPath $
                onMacos ["--with", "  ollama , ollama ,agent-browser  "]
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed "
            crErr r `shouldSatisfy` T.isInfixOf "failed 0."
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

        describe "the macOS branch (the tool table, design §8.3)" $ do
          it "a fresh `--print` prints the brew plan and installs nothing" $ do
            let cs = (onMacos ["--print"]) { csStubs = stubsOnly ["curl", "rsync", "ssh"] }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "[would] ghc@9.12"
            crErr r `shouldSatisfy` T.isInfixOf "brew install ghc@9.12"
            crErr r `shouldSatisfy` T.isInfixOf "[would] node"
            crErr r `shouldSatisfy` T.isInfixOf "brew install node"
            crErr r `shouldSatisfy` T.isInfixOf "Dry run"
            [ ln | ln <- crLog r, "brew install" `T.isPrefixOf` ln ] `shouldBe` []
            everyRunInvariants r

          it "a second run (everything present) is all [skip] and installs nothing" $ do
            r <- runCase bash scriptPath (onMacos [])
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed 0, skipped"
            crErr r `shouldSatisfy` T.isInfixOf "failed 0."
            crErr r `shouldSatisfy` not . T.isInfixOf "[brew]"
            crErr r `shouldSatisfy` not . T.isInfixOf "[node]"
            [ ln | ln <- crLog r, "brew install" `T.isPrefixOf` ln ] `shouldBe` []
            everyRunInvariants r

          it "a stateful second run: run 1 installs, run 2 reports them present" $ do
            -- The brew shim writes a stub into the shim dir when it installs,
            -- so the same world's second run probes it and installs nothing —
            -- the case that catches a probe that cannot see run 1's install.
            let cs = (onMacos []) { csStubs = stubsOnly ["curl","rsync","ssh"] }
            (r1, r2) <- runCaseTwice bash scriptPath cs
            crExit r1 `shouldBe` 0
            (r2 `seq` crExit r2) `shouldBe` 0
            crErr r1 `shouldSatisfy` T.isInfixOf "[node]  node"
            [ ln | ln <- crLog r2, "brew install" `T.isPrefixOf` ln ] `shouldBe` []
            crErr r2 `shouldSatisfy` T.isInfixOf "found node v26.15.1"

          it "the keg-only GHC probe: a prefix with bin/ghc 9.12.5 is [skip]" $ do
            -- No ghc on PATH; the keg-only prefix has one.
            let cs = (onMacos []) { csStubs = stubsOnly
                                       ["git","cabal","hlint","node","age","openssl"
                                       ,"rg","tmux","jq","sqlite3","qrencode","gh"
                                       ,"curl","rsync","ssh"]
                                   , csKegOnlyGhc = True }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "[skip]"
            crErr r `shouldSatisfy` T.isInfixOf "ghc 9.12.5"
            [ ln | ln <- crLog r, "brew install ghc@9.12" `T.isPrefixOf` ln ]
              `shouldBe` []
            everyRunInvariants r

          it "an old GHC (9.4.7) is a [note] and the step is [brew], not [skip]" $ do
            let oldGhc = Stub "ghc" "9.4.7"
                cs = (onMacos ["--print"])
                       { csStubs = oldGhc : stubsOnly
                           ["git","cabal","hlint","node","age","openssl","rg"
                           ,"tmux","jq","sqlite3","qrencode","gh","curl","rsync","ssh"] }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "[note]"
            crErr r `shouldSatisfy` T.isInfixOf "found ghc 9.4.7"
            crErr r `shouldSatisfy` T.isInfixOf "[would] ghc@9.12"
            crErr r `shouldSatisfy` T.isInfixOf "brew install ghc@9.12"
            everyRunInvariants r

          it "hlint 3.11 is [skip] plus the skew [note]; hlint 3.10 is [skip], no note" $ do
            let withHlint line = (onMacos [])
                  { csStubs = Stub "hlint" line : stubsOnly
                      ["git","ghc","cabal","node","age","openssl","rg","tmux"
                      ,"jq","sqlite3","qrencode","gh","curl","rsync","ssh"] }
            r311 <- runCase bash scriptPath (withHlint "HLint v3.11, (c) 2024")
            crExit r311 `shouldBe` 0
            crErr r311 `shouldSatisfy` T.isInfixOf "found hlint 3.11 at "
            crErr r311 `shouldSatisfy` T.isInfixOf "the Nix dev shell has 3.10"
            r310 <- runCase bash scriptPath (withHlint "HLint v3.10, (c) 2024")
            crExit r310 `shouldBe` 0
            crErr r310 `shouldSatisfy` T.isInfixOf "found hlint 3.10 at "
            crErr r310 `shouldSatisfy` not . T.isInfixOf "the Nix dev shell has 3.10"
            everyRunInvariants r311
            everyRunInvariants r310

          it "a failing brew: exit 1, a [fail] line, Failed: block, later steps still run" $ do
            let cs = (onMacos []) { csStubs = stubsOnly ["curl","rsync","ssh"]
                                   , csBrewFails = True }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 1
            crErr r `shouldSatisfy` T.isInfixOf "[fail]"
            crErr r `shouldSatisfy` T.isInfixOf "Failed:"
            crErr r `shouldSatisfy` T.isInfixOf "exited 1"
            -- the following steps still ran: a later row's line appears
            crErr r `shouldSatisfy` T.isInfixOf "curl"
            everyRunInvariants r

          it "a missing brew: the pinned [fail] line, exit 1, no brew call" $ do
            let cs = (onMacos []) { csPolicy = ["sudo"] }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 1
            crErr r `shouldSatisfy` T.isInfixOf "not found — https://brew.sh"
            [ ln | ln <- crLog r, "brew" `T.isPrefixOf` ln ] `shouldBe` []
            everyRunInvariants r

        describe "the Ubuntu branch (the tool table, design §8.3)" $ do
          let noGhcCabal = stubsOnly
                ["git","hlint","node","age","openssl","rg","tmux","jq","sqlite3"
                ,"qrencode","gh","rsync","ssh","tar"]

          it "a fresh `--print` prints the apt + GHCup plan and the summary" $ do
            let cs = (onUbuntu ["--print"])
                       { csStubs = stubsOnly ["git","curl","rsync","ssh","tar"] }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "apt-get update"
            crErr r `shouldSatisfy` T.isInfixOf "apt-get install -y hlint"
            crErr r `shouldSatisfy` T.isInfixOf "[would] ghc"
            crErr r `shouldSatisfy` T.isInfixOf "ghcup install ghc 9.12.5 --set"
            crErr r `shouldSatisfy` T.isInfixOf "Dry run — nothing was installed. skipped"
            everyRunInvariants r

          it "an Ubuntu e2e run reaches `failed 0.` and the apt step really ran" $ do
            let cs = (onUbuntu [])
                     { csStubs = stubsOnly
                         ["git","curl","rsync","ssh","tar","age","openssl","rg"
                         ,"tmux","jq","sqlite3","qrencode","gh"]
                     , csRootId = True }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed "
            crErr r `shouldSatisfy` T.isInfixOf "failed 0."
            [ ln | ln <- crLog r, "apt-get" `T.isPrefixOf` ln ] `shouldSatisfy` (not . null)
            everyRunInvariants r

          it "a hostile environment does not reach the fetches (env -i on both)" $ do
            let cs = (onUbuntu [])
                       { csStubs = stubsOnly
                           ["git","curl","rsync","ssh","tar","age","openssl","rg"
                           ,"tmux","jq","sqlite3","qrencode","gh"]
                       , csRootId = True
                       , csEnv = [("https_proxy","http://127.0.0.1:9")
                                 ,("SSL_CERT_FILE","/nonexistent")] }
            r <- runCase bash scriptPath cs
            let curlEnv = [ ln | ln <- crLog r, "curl-env" `T.isPrefixOf` ln ]
            curlEnv `shouldSatisfy` (not . null)
            -- every curl saw neither hostile variable
            [ ln | ln <- curlEnv
                 , "https_proxy=[]" `T.isInfixOf` ln
                 , "SSL_CERT_FILE=[]" `T.isInfixOf` ln ]
              `shouldSatisfy` \ok -> length ok == length curlEnv
            -- the bootstrap arrived at sh
            let shLogs = [ ln | ln <- crLog r, "sh " `T.isPrefixOf` ln ]
            shLogs `shouldSatisfy` (not . null)
            everyRunInvariants r

          it "a missing apt-get is a [fail] and exit 1" $ do
            let cs = (onUbuntu []) { csPolicy = ["sudo"] }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 1
            crErr r `shouldSatisfy` T.isInfixOf "apt-get"
            crErr r `shouldSatisfy` T.isInfixOf "not found"
            everyRunInvariants r

          it "an old ghc on Ubuntu is a [note] and the step is [ghcup]" $ do
            let cs = (onUbuntu ["--print"])
                       { csStubs = Stub "ghc" "9.4.7" : noGhcCabal }
            r <- runCase bash scriptPath cs
            crErr r `shouldSatisfy` T.isInfixOf "found ghc 9.4.7"
            crErr r `shouldSatisfy` T.isInfixOf "[would] ghc"
            crErr r `shouldSatisfy` T.isInfixOf "ghcup install ghc 9.12.5 --set"
            everyRunInvariants r

          it "the curl textual pin: every curl-invoking line carries env -i and -q" $ do
            -- The two exempt lines (design §10 rev 24 L1): the apt package list
            -- and the printed ollama hint. Every other line invoking curl must
            -- carry env -i and -q.
            let isCurlInvoke ln = ("curl " `T.isInfixOf` ln || "curl\t" `T.isInfixOf` ln)
                                && not ("curl rsync" `T.isInfixOf` ln)
                                && not ("ollama.com/install.sh" `T.isInfixOf` ln)
                isComment ln = "#" `T.isPrefixOf` T.stripStart ln
                bad = [ ln | ln <- T.lines script
                           , not (isComment ln)
                           , isCurlInvoke ln
                           , not ("env -i" `T.isInfixOf` ln && " curl -q" `T.isInfixOf` ln) ]
            bad `shouldBe` []

        describe "the --with extras, closing notes and export block" $ do
          it "--with ollama on macOS is [with] brew install ollama" $ do
            let cs = (onMacos ["--with", "ollama"])
                       { csPolicy = allPolicyShims
                       , csStubs = stubsOnly
                           ["git","ghc","cabal","hlint","node","age","openssl","rg"
                           ,"tmux","jq","sqlite3","qrencode","gh","curl","rsync","ssh"] }
            r <- runCase bash scriptPath cs
            crErr r `shouldSatisfy` T.isInfixOf "[with]  ollama"
            crErr r `shouldSatisfy` T.isInfixOf "brew install ollama"
            [ ln | ln <- crLog r, "brew install ollama" `T.isPrefixOf` ln ]
              `shouldSatisfy` (not . null)
            everyRunInvariants r

          it "--with ollama on Ubuntu is a [note], not a [with] line, and counts skipped" $ do
            let cs = (onUbuntu ["--with", "ollama", "--print"]) { csRootId = True }
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "https://ollama.com/download"
            crErr r `shouldSatisfy` not . T.isInfixOf "[with]  ollama"
            crErr r `shouldSatisfy` T.isInfixOf "curl -fsSL https://ollama.com/install.sh"
            -- counted as one skipped: the 16 skips of the default world plus this
            crErr r `shouldSatisfy` T.isInfixOf "skipped 17."
            everyRunInvariants r

          it "--with engram is a [note] that counts as one skipped (no [with] line)" $ do
            let cs = onMacos ["--with", "engram", "--print"]
            r <- runCase bash scriptPath cs
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "[note]  engram"
            crErr r `shouldSatisfy` not . T.isInfixOf "[with]  engram"
            -- the counting exception: a --with request answered by a [note]
            -- counts as one skipped, so the summary must show 17 not 16
            crErr r `shouldSatisfy` T.isInfixOf "skipped 17."
            everyRunInvariants r

          it "--with agent-browser on macOS logs brew install and agent-browser install" $ do
            let cs = (onMacos ["--with", "agent-browser"])
                       { csPolicy = ["brew","apt-get","sudo","ghcup","npm"]
                       , csStubs = stubsOnly
                           ["git","ghc","cabal","hlint","node","age","openssl","rg"
                           ,"tmux","jq","sqlite3","qrencode","gh","curl","rsync","ssh"] }
            r <- runCase bash scriptPath cs
            crErr r `shouldSatisfy` T.isInfixOf "brew install agent-browser"
            [ ln | ln <- crLog r, "agent-browser install" `T.isPrefixOf` ln ]
              `shouldSatisfy` (not . null)
            everyRunInvariants r

          it "--with agent-browser on Ubuntu logs npm install -g and agent-browser install" $ do
            let cs = (onUbuntu ["--with", "agent-browser"])
                       { csRootId = True
                       , csPolicy = ["brew","apt-get","sudo","ghcup","npm"]
                       , csStubs = stubsOnly
                           ["git","curl","rsync","ssh","age","openssl","rg","tmux"
                           ,"jq","sqlite3","qrencode","gh"] }
            r <- runCase bash scriptPath cs
            crErr r `shouldSatisfy` T.isInfixOf "npm install -g agent-browser"
            [ ln | ln <- crLog r, "agent-browser install" `T.isPrefixOf` ln ]
              `shouldSatisfy` (not . null)
            everyRunInvariants r

          it "the rc-file textual pin: no line writes a shell rc file" $ do
            let hits = [ ln | ln <- T.lines script
                       , any (`T.isInfixOf` ln) rcNames
                       , any (`T.isInfixOf` ln) [">", ">>", "sed -i", "tee -a"] ]
            hits `shouldBe` []

          it "never leaves an rc file in the temp HOME after a run" $ do
            r <- runCase bash scriptPath (onMacos ["--print"])
            crRcFiles r `shouldBe` []

          it "the export block is printed in --print mode (Ubuntu: ghcup + local bin)" $ do
            let cs = (onUbuntu ["--print"])
                       { csRootId = True
                       , csHomeDirs = [".ghcup/bin", ".local/bin"] }
            r <- runCase bash scriptPath cs
            crErr r `shouldSatisfy` T.isInfixOf "Add to your shell config"
            crErr r `shouldSatisfy` T.isInfixOf "export PATH=\"$HOME/.ghcup/bin:$PATH\""
            everyRunInvariants r

          it "the PATH snapshot: .ghcup/bin is exported even though the script prepended it" $ do
            -- The shim PATH does not contain ~/.ghcup/bin; the script prepends it
            -- to its own PATH to run ghcup, and the report still prints the
            -- export line — the check is against PATH0, not the live PATH.
            let cs = (onUbuntu ["--print"])
                       { csRootId = True
                       , csHomeDirs = [".ghcup/bin"] }
            r <- runCase bash scriptPath cs
            crErr r `shouldSatisfy` T.isInfixOf "export PATH=\"$HOME/.ghcup/bin:$PATH\""
            everyRunInvariants r

          it "nothing is created outside the temp HOME (design §10 C6)" $ do
            -- Every write the script makes lands under the temp $HOME; a missed
            -- shim would land in the developer's real home instead.
            r <- runCase bash scriptPath
                   ((onUbuntu ["--with", "ollama,agent-browser"]) { csRootId = True })
            nothingEscapedHome r
            -- and the macOS path too
            r2 <- runCase bash scriptPath (onMacos ["--with", "agent-browser"])
            nothingEscapedHome r2

          it "the sudo log stays empty after every sandboxed run" $ do
            r <- runCase bash scriptPath (onMacos ["--with", "ollama"])
            crSudoCalls r `shouldBe` []

        describe "the report" $ do
          it "a normal run's summary reads `Installed N, skipped M, failed K.`" $ do
            r <- runCase bash scriptPath (onMacos [])
            crExit r `shouldBe` 0
            crErr r `shouldSatisfy` T.isInfixOf "Installed 0, skipped"
            crErr r `shouldSatisfy` T.isInfixOf "failed 0."
            everyRunInvariants r

          it "--print's summary reads `Dry run — nothing was installed. skipped N.`" $ do
            r <- runCase bash scriptPath (onMacos ["--print"])
            crExit r `shouldBe` 0
            crErr r
              `shouldSatisfy` T.isInfixOf
                "Dry run — nothing was installed. skipped "
            crErr r `shouldSatisfy` (not . T.isInfixOf "Installed")
            everyRunInvariants r

          it "--print on the Ubuntu path also ends in the dry-run summary" $ do
            r <- runCase bash scriptPath (onUbuntu ["--print"])
            crExit r `shouldBe` 0
            crErr r
              `shouldSatisfy` T.isInfixOf
                "Dry run — nothing was installed. skipped "
            everyRunInvariants r
