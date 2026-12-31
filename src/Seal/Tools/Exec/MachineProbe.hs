{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Reaching a machine: does it answer, what is its key, and what is it running?
--
-- This is the module behind the machines page's __Test connection__, and it is
-- deliberately outside the untrusted-execution path. It is called by a human
-- pressing a button, never by an opcode, and it touches nothing inside a
-- session's workdir.
--
-- == What a test actually establishes
--
-- A connection test is a claim about a /specific/ thing, and the point of
-- typing the result is that the caller can report it honestly rather than
-- collapsing everything into "failed":
--
--   * the host answered but its key is not pinned yet. This is the state a
--     brand-new machine is in, and it is what the human must resolve first.
--   * a rejected key — the machine answered and refused our key, which says the
--     key Seal has is not in that machine's @authorized_keys@;
--   * unreachable — nothing answered at all.
--
-- Those three are different operator actions, so they are different sentences.
--
-- == Operating system
--
-- The OS is discovered here rather than asked of the operator, because it is a
-- fact the machine already knows and a person would have to look up. It is
-- recorded on the machine so anything that wants to reason about the platform —
-- a shell, a package manager, a path separator — has an answer without a round
-- trip.
module Seal.Tools.Exec.MachineProbe
  ( ConnectionTest (..)
  , MachineOs (..)
  , osText
  , renderConnectionFailure
  , probeOperatingSystem
  , probeCommand
  , parseOsProbe
  , probeMachineConnection
  ) where

import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Katip qualified as K (ls)
import Katip (Severity (..))

import Seal.Logging.Global (globalLogIO)
import Seal.Tools.Exec.HostKeyAdoption (PinLookup (..), queryPinnedHost)
import Seal.Tools.Exec.Remote (RemoteRunner (..), runRemoteShell)
import Seal.Tools.Exec.Types
  ( ExecError (..), MachineKey (..), SshConfig (..), getSshHost, getSshUser )
import Seal.Tools.Args (mkShellCommand)

-- | The operating system a machine is running, as far as the harness needs to
-- know. Deliberately coarse: the useful distinctions for anything an agent does
-- are "which shell, which package manager, which path style", and every extra
-- family is one more thing to keep right.
--
-- 'OsOther' exists so an unrecognised answer is recorded rather than mislabelled
-- or dropped. A BSD or an illumos box is not Linux, and pretending otherwise
-- would produce confidently wrong behaviour later.
data MachineOs
  = OsLinux
  | OsDarwin
  | OsOther Text
    -- ^ The @uname -s@ answer, carried verbatim.
  deriving stock (Eq, Show)

osText :: MachineOs -> Text
osText = \case
  OsLinux     -> "linux"
  OsDarwin    -> "darwin"
  OsOther raw -> raw

-- | The result of pressing Test connection.
data ConnectionTest = ConnectionTest
  { ctOk       :: !Bool
    -- ^ Did a command actually run on the machine and answer?
  , ctOs       :: !(Maybe MachineOs)
    -- ^ Discovered during the test, never asked of the operator.
  , ctFailure  :: !(Maybe Text)
    -- ^ Why not, as a sentence for the operator. Empty on success.
  }
  deriving stock (Eq, Show)

-- | One shell command that answers "what is this machine", in a form that works
-- on anything POSIX-shaped.
--
-- @uname -s@ alone is not enough to be useful, so the answer is a single line of
-- @key=value@ pairs: the operating system, the machine hardware name, and the
-- kernel release. Anything that cannot be read is simply absent from the line
-- rather than failing the whole probe — a machine that answers @uname@ but not
-- @/etc/os-release@ is still perfectly usable.
probeCommand :: Text
probeCommand = T.unwords
  [ "printf 'os=%s\\n' \"$(uname -s)\";"
  , "printf 'arch=%s\\n' \"$(uname -m)\";"
  , "printf 'release=%s\\n' \"$(uname -r)\";"
  , "printf 'distro=%s\\n' \"$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '\\\"' | head -n1)\""
  ]

-- | Parse the @key=value@ line produced by 'probeCommand' into an OS.
--
-- @uname -s@ is the source of truth for the family: @Darwin@ is macOS, @Linux@
-- is Linux, anything else is carried through as 'OsOther' rather than guessed
-- at. The distro string is not folded into the family — "Ubuntu" is not an
-- operating system, and a consumer that wants it can read it from the same
-- recorded line.
parseOsProbe :: Text -> Maybe MachineOs
parseOsProbe out =
  case fmap T.toLower (lookup "os" (pairs out)) of
    -- Lower-cased on both sides: the probe records @uname -s@ ("Darwin",
    -- "Linux"), while 'osText' writes the lower-case wire form. Recognising only
    -- the uname spelling meant a recorded value did not survive being read back.
    Nothing          -> Nothing
    Just "darwin"    -> Just OsDarwin
    Just "linux"     -> Just OsLinux
    Just "windows_nt" -> Just (OsOther "Windows_NT")
    Just other       -> Just (OsOther (original other))
  where
    -- The value as written, for the case that is carried through verbatim.
    original k = fromMaybe k (lookup "os" (pairs out))

    pairs :: Text -> [(Text, Text)]
    pairs = map pair . filter (not . T.null) . map T.strip . T.lines
    pair l = case T.breakOn "=" l of
      (k, rest) | not (T.null rest) -> (T.strip k, T.strip (T.drop 1 rest))
                 | otherwise        -> (l, "")

-- | Ask the machine what it is running. 'Nothing' when it did not answer or
-- answered something unreadable — never a guess.
probeOperatingSystem :: RemoteRunner -> SshConfig -> IO (Maybe MachineOs)
probeOperatingSystem runner cfg =
  case mkShellCommand probeCommand of
    Left _    -> pure Nothing
    Right cmd -> do
      res <- runRemoteShell Nothing runner cfg cmd
      pure $ case res of
        Left _    -> Nothing
        Right out -> parseOsProbe out

-- | The operator-facing sentence for a failed test. Kept here rather than in a
-- renderer so the wording lives next to the classification that produces it.
renderConnectionFailure :: SshConfig -> ConnectionTest -> Text
renderConnectionFailure cfg ct = case ctFailure ct of
  Just msg -> msg
  Nothing
    | ctOk ct   -> ""
    | otherwise -> "the machine did not answer"
  where
    _ = cfg

-- | Test one machine and report what was learned.
--
-- Order matters, and it is the order a person would try things in:
--
--   1. Is the host key pinned? If not, nothing else can be trusted, and the
--      answer is "confirm this machine's host key" rather than a connection
--      error. Testing from the machines page is exactly where a new machine is
--      first reached, so this is the common case, not an edge one.
--   2. Did a command run? If the transport failed, report unreachable.
--   3. If it failed and the key is at issue, say so specifically.
--   4. Finally, record the OS.
--
-- The pin check is deliberately not followed by adoption here: pinning a host
-- key is a trust decision with a human in the loop. This reports the unpinned
-- state; the gateway's Test handler asks the UI for the fingerprint and pins it
-- only when the operator confirms that exact fingerprint. A "test" button that
-- silently trusted a new key would be a footgun with a friendly label.
probeMachineConnection :: RemoteRunner -> SshConfig -> IO ConnectionTest
probeMachineConnection runner cfg = do
  globalLogIO NoticeS (K.ls ("[machine probe] testing " <> describeProbeTarget cfg))
  pinned <- queryPinnedHost cfg
  globalLogIO DebugS (K.ls
    ("[machine probe] host key lookup for " <> destination <> ": pin=" <> describePinLookup pinned))
  case pinned of
    NoPins -> do
      let ct = ConnectionTest
            { ctOk = False
            , ctOs = Nothing
            , ctFailure = Just (unpinnedMessage cfg)
            }
      logProbeOutcome pinned ct "reason=unpinned host key"
      pure ct
    Pinned _ -> runProbe pinned
    LookupFailed -> runProbe pinned
  where
    runProbe pinState = do
      res <- runProbeCommand
      case res of
        Right out -> case parseOsProbe out of
          Just o -> do
            let ct = ConnectionTest { ctOk = True, ctOs = Just o, ctFailure = Nothing }
            logProbeOutcome pinState ct ("os=" <> osText o)
            pure ct
          -- A command ran but said nothing we could read. The machine is
          -- reachable, so this is not a connection failure; say what happened.
          Nothing -> do
            let ct = ConnectionTest
                  { ctOk = True, ctOs = Nothing, ctFailure = Nothing }
            logProbeOutcome pinState ct "output=unreadable"
            pure ct
        Left err -> do
          let ct = ConnectionTest
                { ctOk = False
                , ctOs = Nothing
                , ctFailure = Just (explain err)
                }
          logProbeOutcome pinState ct ("error=" <> T.pack (show err))
          pure ct

    logProbeOutcome pinState ct detail =
      globalLogIO (if ctOk ct then NoticeS else WarningS) $ K.ls
        ( "[machine probe] result for " <> destination
          <> ": ok=" <> T.pack (show (ctOk ct))
          <> "; pin=" <> describePinLookup pinState
          <> "; " <> detail
          <> maybe "" ("; message=" <>) (ctFailure ct) )

    describeProbeTarget c =
      destination
        <> "; port=" <> T.pack (show (scPort c))
        <> "; key=" <> describeKey (scKey c)
        <> "; known_hosts=" <> T.pack (scKnownHosts c)

    describeKey = \case
      MkNone          -> "none"
      MkGenerated p _ -> "generated(" <> T.pack p <> ")"
      MkSupplied p _  -> "supplied(" <> T.pack p <> ")"
      MkPassword _    -> "password"

    describePinLookup = \case
      NoPins      -> "NoPins"
      Pinned _    -> "Pinned"
      LookupFailed -> "LookupFailed"

    runProbeCommand =
      case mkShellCommand probeCommand of
        Left e    -> pure (Left (ExecNotImplementedReason e))
        Right cmd -> runRemoteShell Nothing runner cfg cmd

    -- ssh's own reason, when we have it. This is the sentence the operator
    -- actually needs: "Permission denied (publickey)" says the host is up and
    -- the key is wrong, which is a completely different action from "the
    -- network is down".
    explain = \case
      ExecAuthFailed why ->
        "the machine answered but refused Seal's key (" <> why <> "). The public "
          <> "half of this key must be in " <> destination <> "'s authorized_keys."
      ExecHostKeyUnknown ->
        "the host key of " <> getSshHost (scHost cfg) <> " is not confirmed yet, so "
          <> "Seal will not trust it. Open a session on this machine once to "
          <> "compare and pin its fingerprint."
      ExecHostKeyMismatch ->
        "the host key of " <> getSshHost (scHost cfg) <> " has changed since it was "
          <> "pinned. Seal will not connect: this is the signature of a "
          <> "man-in-the-middle, or of a machine that was rebuilt."
      ExecRemoteUnreachable ->
        "could not reach " <> destination <> ". Nothing answered on port "
          <> T.pack (show (scPort cfg)) <> "."
      other -> "the connection test failed: " <> T.pack (show other)

    destination = getSshUser (scUser cfg) <> "@" <> getSshHost (scHost cfg)

    unpinnedMessage c =
      "the host key of " <> getSshHost (scHost c) <> " is not confirmed yet, so Seal "
        <> "will not trust it. Open a session on this machine once to compare and "
        <> "pin its fingerprint."
