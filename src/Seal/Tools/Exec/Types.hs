{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The @TerminalBackend@ family — the typed selector for *where* a tool
-- call runs ('Local' / 'Tmux' / 'Ssh' / 'Container'). This is the
-- tool-call-execution counterpart to the tmux-only harness backend fixed
-- in Phase 6a: distinct concern, distinct type.
--
-- This module is the shared home of the executor-layer types that
-- 'Seal.Tools.Exec.Untrusted' and 'Seal.Tools.Exec.Local' both import
-- (breaking what would otherwise be a mutual-import cycle — see the Phase
-- 4 plan 4b-T1 "Import-cycle resolution"). It holds:
--
--   * 'TerminalBackend' — the selector ADT
--   * 'TmuxConfig' / 'SshConfig' / 'ContainerSpec' / 'ContainerTarget' —
--     the per-variant config
--   * 'SshHost' / 'SshUser' / 'RemotePath' — validated argv/path newtypes
--     (option-injection defense, Invariant 2)
--   * 'ExecError' — the executor-layer error ADT
--   * 'LocalExecHandle' — the local-executor handle (TYPE and CONSTRUCTOR,
--     both in this module per Haskell's rule that a type and its
--     constructors must be co-located). 4a ships an opaque placeholder
--     (no exported constructors); 4b-T1 widens this declaration to the real
--     record of IO actions. The constructor stays here; the smart
--     constructor 'mkLocalExecHandle' lands in 'Seal.Tools.Exec.Local'.
--   * 'ExecBackend' — the sum the dispatcher consumes. Added in 4a-T2.
module Seal.Tools.Exec.Types
  ( TerminalBackend (..)
  , TmuxConfig (..)
  , SshConfig (..)
  , MachineKey (..)
  , keyFilePath
  , mkVaultKeyName
  , keyIsSealOwned
  , machineNeedsVaultSecret
  , authOptions
  , ContainerSpec (..)
  , ContainerTarget
  , mkContainerTarget
  , getContainerTarget
  , SshHost
  , mkSshHost
  , getSshHost
  , SshUser
  , mkSshUser
  , getSshUser
  , RemotePath
  , mkRemotePath
  , getRemotePath
  , ExecError (..)
  , LocalExecHandle (..)
  , mkLocalExecHandlePlaceholder
  , ExecBackend (..)
  , formatExitResult
  , exitCodeAt
  , toolFailureCode
  , exitCodeNote
  , shellStatusCommand
  , insertExitNote
  ) where

import Data.Char (isControl)
import Data.Text (Text)
import Data.Text qualified as T
import Text.Read (readMaybe)
import GHC.Generics (Generic)

import Seal.Tools.Args (BinName, BinArg, ShellCommand)

data TerminalBackend
  = TbLocal
  | TbTmux TmuxConfig
  | TbSsh SshConfig
  | TbContainer ContainerSpec
  deriving stock (Eq, Show)

data TmuxConfig = TmuxConfig
  deriving stock (Eq, Show)

data SshConfig = SshConfig
  { scHost       :: SshHost
  , scUser       :: SshUser
  , scPort       :: Int
  , scKey        :: MachineKey
  , scKnownHosts :: FilePath
  , scWorkspace  :: RemotePath
  }
  deriving stock (Eq, Show)

data MachineKey
  = MkNone
  | MkGenerated FilePath Text
  | MkSupplied FilePath (Maybe Text)
  | MkPassword Text
  deriving stock (Eq, Show)

mkVaultKeyName :: MachineKey -> Maybe Text
mkVaultKeyName = \case
  MkNone                  -> Nothing
  MkGenerated _ vk        -> Just vk
  MkSupplied  _ Nothing   -> Nothing
  MkSupplied  _ (Just vk) -> Just vk
  MkPassword vk           -> Just vk

-- | The key file to pass to @-i@, when there is one. 'Nothing' means "do not
-- name a key" — ssh then uses its defaults, which is the pre-existing
-- behaviour and must stay reachable.
keyFilePath :: MachineKey -> Maybe FilePath
keyFilePath = \case
  MkNone              -> Nothing
  MkGenerated p _     -> Just p
  MkSupplied  p _     -> Just p
  MkPassword _        -> Nothing

keyIsSealOwned :: MachineKey -> Bool
keyIsSealOwned = \case
  MkNone          -> False
  MkGenerated _ _ -> True
  MkSupplied  _ _ -> False
  MkPassword _    -> False

machineNeedsVaultSecret :: MachineKey -> Bool
machineNeedsVaultSecret = \case
  MkNone          -> False
  MkGenerated _ _ -> True
  MkSupplied  _ _ -> True
  MkPassword _    -> True

authOptions :: MachineKey -> [(String, String)]
authOptions = \case
  MkNone          -> [("BatchMode", "yes")]
  MkGenerated _ _ -> [("BatchMode", "yes")]
  MkSupplied  _ _ -> [("BatchMode", "yes")]
  MkPassword  _   ->
    [ ("BatchMode", "no")
    , ("PreferredAuthentications", "password")
    , ("PubkeyAuthentication", "no")
    , ("NumberOfPasswordPrompts", "1")
    , ("IdentitiesOnly", "yes")
    , ("IdentityAgent", "none")
    ]

data ContainerSpec = ContainerSpec
  { csTarget :: ContainerTarget
  , csImage  :: Text
  }
  deriving stock (Eq, Show, Generic)

-- ---------------------------------------------------------------------------
-- Validated newtypes (Invariant 2 — type-guaranteed argument sanitization)
-- ---------------------------------------------------------------------------

newtype ContainerTarget = ContainerTarget Text
  deriving stock (Eq, Show)

mkContainerTarget :: Text -> Either Text ContainerTarget
mkContainerTarget t
  | T.null t              = Left "container target is empty"
  | T.head t == '-'       = Left "container target must not start with '-'"
  | T.any isBad t         = Left "container target has invalid characters"
  | otherwise             = Right (ContainerTarget t)
  where
    isBad c = c == '/' || c == '\\' || c == ':' || isControl c

getContainerTarget :: ContainerTarget -> Text
getContainerTarget (ContainerTarget t) = t

newtype SshHost = SshHost Text
  deriving stock (Eq, Show)

mkSshHost :: Text -> Either Text SshHost
mkSshHost t
  | T.null t        = Left "ssh host is empty"
  | T.any isBad t   = Left "ssh host has invalid characters"
  | otherwise       = Right (SshHost t)
  where
    isBad c = isControl c || c == ' ' || c == ':'

getSshHost :: SshHost -> Text
getSshHost (SshHost t) = t

newtype SshUser = SshUser Text
  deriving stock (Eq, Show)

mkSshUser :: Text -> Either Text SshUser
mkSshUser t
  | T.null t        = Left "ssh user is empty"
  | T.any isBad t   = Left "ssh user has invalid characters"
  | otherwise       = Right (SshUser t)
  where
    isBad c = isControl c || c == ' ' || c == ':'

getSshUser :: SshUser -> Text
getSshUser (SshUser t) = t

newtype RemotePath = RemotePath Text
  deriving stock (Eq, Ord, Show)

mkRemotePath :: Text -> Either Text RemotePath
mkRemotePath t
  | T.null t              = Left "remote path is empty"
  | T.head t == '-'       = Left "remote path must not start with '-'"
  | T.any isControl t     = Left "remote path has control characters"
  | otherwise             = Right (RemotePath t)

getRemotePath :: RemotePath -> Text
getRemotePath (RemotePath t) = t

data ExecError
  = ExecNotAllowed
  | ExecLocalNotPermittedForUntrusted
  | ExecRemoteRequired
  | ExecRemoteUnreachable
  | ExecHostKeyMismatch
  | ExecHostKeyUnknown
  | ExecAuthFailed Text
  | ExecNotImplemented
  | ExecNotImplementedReason Text
  deriving stock (Eq, Show)

data LocalExecHandle = LocalExecHandle
  { lehExecShell :: ShellCommand -> Maybe RemotePath -> IO (Either ExecError Text)
  , lehExecBin :: BinName -> [BinArg] -> Maybe RemotePath
                 -> IO (Either ExecError Text)
  }

mkLocalExecHandlePlaceholder :: LocalExecHandle
mkLocalExecHandlePlaceholder = LocalExecHandle
  { lehExecShell = \_ _ -> pure (Right "")
  , lehExecBin = \_ _ _ -> pure (Right "")
  }

data ExecBackend
  = EbLocal LocalExecHandle
  | EbRemote SshConfig

instance Show ExecBackend where
  show (EbLocal _) = "EbLocal <local executor>"
  show (EbRemote c) = "EbRemote " <> show c

instance Eq ExecBackend where
  EbLocal _ == EbLocal _ = True
  EbRemote a == EbRemote b = a == b
  _ == _ = False

formatExitResult :: Int -> Text -> Text -> Text
formatExitResult n out err =
  let parts = [ t | t <- [out, err], not (T.null (T.strip t)) ]
      body  = if null parts then "" else T.intercalate "\n" parts
  in body <> "\n[exit code: " <> T.pack (show n) <> "]"

exitCodeAt :: Text -> Maybe Int
exitCodeAt text =
  case reverse (filter (not . T.null) (map T.strip (T.lines text))) of
    (lastLine : _) -> readCode lastLine
    [] -> Nothing
  where
    readCode line = case T.stripPrefix "[exit code:" line >>= T.stripSuffix "]" of
      Nothing -> Nothing
      Just digits -> readMaybe (T.unpack (T.strip digits))

insertExitNote :: Text -> Text -> Text
insertExitNote note out
  | T.null (T.strip note) = out
  | otherwise =
      let (before, after) = T.breakOnEnd "\n" out
          lastLine = T.stripEnd after
      in if "[exit code: " `T.isPrefixOf` lastLine && "]" `T.isSuffixOf` lastLine
           then (if T.null before then "" else before) <> note <> "\n" <> after
           else out

toolFailureCode :: Int -> Bool
toolFailureCode n = n == 126 || n == 127

exitCodeNote :: Text -> Int -> Maybe Text
exitCodeNote cmd code
  | code == 0 = Nothing
  | otherwise = case lookup cmd table of
      Just byCode -> lookup code byCode
      Nothing -> Nothing
  where
    table =
      [ ("grep",  [(1, "No matches found (not an error)")])
      , ("egrep", [(1, "No matches found (not an error)")])
      , ("fgrep", [(1, "No matches found (not an error)")])
      , ("rg",    [(1, "No matches found (not an error)")])
      , ("diff",  [(1, "Files differ (expected, not an error)")])
      , ("find",  [(1, "Some directories were inaccessible (partial results may still be valid)")])
      , ("test",  [(1, "Condition evaluated to false (expected, not an error)")])
      , ("git",   [(1, "Often normal — `git diff` and `git grep` exit 1 when they find nothing")])
      , ("curl",  [ (6,  "Could not resolve host")
                  , (7,  "Failed to connect to host")
                  , (22, "HTTP response code indicated an error (e.g. 404, 500)")
                  , (28, "Operation timed out") ])
      ]

shellStatusCommand :: Text -> Text
shellStatusCommand line =
  let segments = filter (not . T.null) (map T.strip (T.split (\c -> c == '|' || c == ';' || c == '&') line))
      lastSeg = case reverse segments of
        (x : _) -> x
        [] -> line
      wordsOf = T.words lastSeg
      named = [ w | w <- wordsOf, not (isEnvAssignment w) ]
  in case named of
       (w : _) -> basenameOf w
       [] -> ""
  where
    isEnvAssignment w = "=" `T.isInfixOf` w && not ("-" `T.isPrefixOf` w)
    basenameOf w = case reverse (T.splitOn "/" w) of
      (b : _) -> b
      [] -> w
