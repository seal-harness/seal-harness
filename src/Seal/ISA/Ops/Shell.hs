{-# LANGUAGE OverloadedStrings #-}
-- | SHELL_EXEC (Untrusted): run a validated shell command via the
-- 'UntrustedIO' capability. The command is a validated 'ShellCommand'
-- (smart-constructed — NUL rejected, option-injection defense at the
-- executor's @\/bin\/sh -c@ single-arg boundary). The cwd is
-- SafePath-confined to the workspace root. The 'SecurityPolicy' gates the
-- call: a 'Deny' autonomy level rejects before any execution.
-- ACK-before-execute is inherited from the dispatcher (the opcode is
-- 'UntrustedOpcode'). All side-effecting IO is funnelled through
-- 'UntrustedIO'; this module never imports 'System.Process'.
module Seal.ISA.Ops.Shell
  ( shellExecOp
  , shellExecSchema
  ) where

import Data.Aeson (Value, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.Text (Text)
import qualified Data.Text as T

import Seal.Config.Machines (Selectable)
import Seal.Core.Types (OpName (..))
import Seal.ISA.Ops.Machine (machinePropertySchema)
import Seal.ISA.Opcode
import Seal.Security.Policy (SecurityPolicy (..), AutonomyLevel (..))
import Seal.Security.Path (WorkspaceRoot (..))
import Seal.Tools.Args (mkShellCommand)
import Seal.Tools.Exec.UIO (renderUntrustedErr, uioShellExec)
import Seal.Tools.Exec.Types (mkRemotePath, shellStatusCommand)
import Seal.Providers.Class (ToolResultPart (..))

-- | @gh auth@ subcommands that write secrets to disk or print them to
-- stdout. @gh auth status@ is read-only and allowed.
dangerousGhAuthCmds :: [Text]
dangerousGhAuthCmds =
  [ "gh auth login"
  , "gh auth token"
  , "gh auth setup-git"
  , "gh auth refresh"
  , "gh auth git-credential"
  ]

-- | SHELL_EXEC opcode: run a validated shell command. Input: @{
-- command: ShellCommand, cwd?: RemotePath }@. Authorize: the
-- 'SecurityPolicy' must not be 'Deny' and the command must parse as a
-- 'ShellCommand'. Run: via 'uioShellExec' (Local or Remote SSH, backend-
-- selected at wiring time). 'orRecorded': the command + cwd (secret-free
-- metadata).
shellExecOp :: WorkspaceRoot -> SecurityPolicy -> [Selectable] -> Opcode
shellExecOp _wsRoot policy selectable = UntrustedOpcode
  { uoName = OpName "SHELL_EXEC"
  , uoDesc = "Run a shell command (validated, SafePath-confined, AuthorizedCommand-gated)."
  , uoInSchema = shellExecSchema selectable
  , uoOutSchema = object []
  , uoAuthorize = \v ->
      case commandField v of
        Nothing -> Left "SHELL_EXEC requires {command:string}"
        Just cmd -> case mkShellCommand cmd of
          Left _err -> Left "SHELL_EXEC: invalid command"
          Right _ -> case spAutonomy policy of
            Deny -> Left "SHELL_EXEC denied by autonomy policy"
            _   -> if any (`T.isInfixOf` cmd) dangerousGhAuthCmds
                     then Left "SHELL_EXEC: `gh auth login/token/setup-git` is blocked — it writes secrets to disk on the untrusted machine (gh auth login stores a token in ~/.config/gh/hosts.yml; gh auth token prints the token to stdout → transcript). The harness injects GH_TOKEN from the vault automatically. Use `gh pr create` / `gh repo clone` / etc. directly."
                     else Right ()
  , uoRun = \v -> do
      let mCmd = commandField v
          mCwd = cwdField v
          recorded = object [ "command" .= (mCmd :: Maybe Text), "cwd" .= mCwd ]
      case mCmd of
        Nothing -> pure (OpResult [TrpText "SHELL_EXEC requires {command:string}"] True recorded)
        Just cmdText ->
          case mkShellCommand cmdText of
            Left err -> pure (OpResult [TrpText ("SHELL_EXEC: invalid command: " <> err)] True recorded)
            Right cmd -> do
              let mCwdPath = case mCwd of
                    Nothing -> Nothing
                    Just t -> case mkRemotePath t of
                      Right rp -> Just rp
                      Left _   -> Nothing
              res <- uioShellExec cmd mCwdPath
              pure $ case res of
                Left err   -> OpResult [TrpText (renderUntrustedErr err)] True recorded
                Right out -> execOpResult (shellStatusCommand cmdText) [TrpText out] recorded out
  }

shellExecSchema :: [Selectable] -> Value
shellExecSchema selectable =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ "command" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The shell command to run (passed as a single arg to /bin/sh -c)." :: Text)
            ]
        , "cwd" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("Optional cwd (workspace-relative, SafePath-confined)." :: Text)
            ]
        , "timeout" .= object
            [ "type" .= ("integer" :: Text)
            , "description" .= ("Per-call timeout in seconds; if the tool doesn't finish in this time, it's killed. Default 120, max 600. For long builds, redirect to a file (e.g. 'build 2>&1 | tee build.log') and FILE_READ the log with pagination." :: Text)
            ]
        , "machine" .= machinePropertySchema selectable
        ]
    , "required" .= (["command"] :: [Text])
    ]

commandField :: Value -> Maybe Text
commandField = parseMaybe (withObject "in" (.: "command"))

cwdField :: Value -> Maybe Text
cwdField v = case parseMaybe (withObject "in" (.:? "cwd")) v :: Maybe (Maybe Text) of
  Just (Just t) -> Just t
  _             -> Nothing