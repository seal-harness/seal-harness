{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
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

data MachineOs
  = OsLinux
  | OsDarwin
  | OsOther Text
  deriving stock (Eq, Show)

osText :: MachineOs -> Text
osText = \case
  OsLinux     -> "linux"
  OsDarwin    -> "darwin"
  OsOther raw -> raw

data ConnectionTest = ConnectionTest
  { ctOk       :: !Bool
  , ctOs       :: !(Maybe MachineOs)
  , ctFailure  :: !(Maybe Text)
  }
  deriving stock (Eq, Show)

probeCommand :: Text
probeCommand = T.unwords
  [ "printf 'os=%s\\n' \"$(uname -s)\";"
  , "printf 'arch=%s\\n' \"$(uname -m)\";"
  , "printf 'release=%s\\n' \"$(uname -r)\";"
  , "printf 'distro=%s\\n' \"$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '\\\"' | head -n1)\""
  ]

parseOsProbe :: Text -> Maybe MachineOs
parseOsProbe out =
  case fmap T.toLower (lookup "os" (pairs out)) of
    Nothing          -> Nothing
    Just "darwin"    -> Just OsDarwin
    Just "linux"     -> Just OsLinux
    Just "windows_nt" -> Just (OsOther "Windows_NT")
    Just other       -> Just (OsOther (original other))
  where
    original k = fromMaybe k (lookup "os" (pairs out))

    pairs :: Text -> [(Text, Text)]
    pairs = map pair . filter (not . T.null) . map T.strip . T.lines
    pair l = case T.breakOn "=" l of
      (k, rest) | not (T.null rest) -> (T.strip k, T.strip (T.drop 1 rest))
                 | otherwise        -> (l, "")

probeOperatingSystem :: RemoteRunner -> SshConfig -> IO (Maybe MachineOs)
probeOperatingSystem runner cfg =
  case mkShellCommand probeCommand of
    Left _    -> pure Nothing
    Right cmd -> do
      res <- runRemoteShell Nothing runner cfg cmd
      pure $ case res of
        Left _    -> Nothing
        Right out -> parseOsProbe out

renderConnectionFailure :: SshConfig -> ConnectionTest -> Text
renderConnectionFailure cfg ct = case ctFailure ct of
  Just msg -> msg
  Nothing
    | ctOk ct   -> ""
    | otherwise -> "the machine did not answer"
  where
    _ = cfg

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
