{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.Untrusted
  ( UntrustedExecBackend
  , mkUntrustedExecBackend
  , UntrustedExecConfig (..)
  , selectUntrustedBackend
  , selectExecBackend
  , enforceRemoteOnly
  ) where

import Data.Text (Text)
import Seal.Tools.Exec.Types

newtype UntrustedExecBackend = UntrustedExecBackend SshConfig
  deriving stock (Eq, Show)

mkUntrustedExecBackend :: TerminalBackend -> Either ExecError UntrustedExecBackend
mkUntrustedExecBackend = \case
  TbSsh cfg       -> Right (UntrustedExecBackend cfg)
  TbLocal         -> Left ExecLocalNotPermittedForUntrusted
  TbTmux _       -> Left ExecNotImplemented
  TbContainer _  -> Left ExecNotImplemented

enforceRemoteOnly :: UntrustedExecConfig -> Either Text ()
enforceRemoteOnly cfg
  | uecAllowLocalhost cfg = Left hardenedBuildMessage
  | otherwise             = Right ()
  where
    hardenedBuildMessage =
      "remote-only-untrusted build: allow_localhost = true is rejected "
        <> "(the local executor is absent from this binary). Set "
        <> "allow_localhost = false in ~/.seal/security.toml, or use a "
        <> "default build."

newtype UntrustedExecConfig = UntrustedExecConfig
  { uecAllowLocalhost :: Bool
  }
  deriving stock (Eq, Show)

-- | The spec's @selectUntrustedBackend@, narrowed to the remote arm.
-- Returns 'Right' ONLY when the backend is an 'Ssh' one. NEVER yields a
-- local-capable backend — the 'UntrustedExecBackend' type is Ssh-only by
-- construction.
--
-- @allow_localhost@ does not gate this function. It is the remote-only
-- selector, so a local handle is never its answer regardless of the flag; the
-- flag's job is to decide whether @MtLocal@ is offered at all, which happens
-- in resolution ('Seal.Config.Machines.resolveMachines') and in the
-- full-sum selector below.
selectUntrustedBackend
  :: UntrustedExecConfig -> TerminalBackend -> Either ExecError UntrustedExecBackend
selectUntrustedBackend _cfg = \case
  TbSsh cfg'     -> mkUntrustedExecBackend (TbSsh cfg')
  TbLocal        -> Left ExecLocalNotPermittedForUntrusted
  TbTmux _       -> Left ExecNotImplemented
  TbContainer _  -> Left ExecNotImplemented

selectExecBackend
  :: UntrustedExecConfig -> TerminalBackend -> Either ExecError ExecBackend
selectExecBackend cfg = \case
  TbLocal        | uecAllowLocalhost cfg -> Right (EbLocal mkLocalExecHandlePlaceholder)
                 | otherwise             -> Left ExecLocalNotPermittedForUntrusted
  TbSsh sshCfg   -> Right (EbRemote sshCfg)
  TbTmux _       -> Left ExecNotImplemented
  TbContainer _  -> Left ExecNotImplemented

