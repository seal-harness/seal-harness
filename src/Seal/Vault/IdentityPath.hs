{-# LANGUAGE OverloadedStrings #-}
-- | A validated path to an age identity file.
--
-- The value travels to a subprocess argv (@age --decrypt --identity=\<path\>@)
-- and is stored in @security.toml@, so it is a smart-constructed newtype rather
-- than raw 'FilePath' (AGENTS.md invariant 2). The constructor is deliberately
-- not exported: the ONLY way to obtain a 'VaultIdentityPath' is
-- 'mkVaultIdentityPath', so no code path can hand @age@ an unvalidated path.
--
-- This module imports neither "Seal.Vault.Provision" nor "Seal.Vault.Backend"
-- nor "Seal.Config.Security", which is what lets all three depend on it without
-- an import cycle.
module Seal.Vault.IdentityPath
  ( VaultIdentityPath
  , mkVaultIdentityPath
  , vaultIdentityPathText
  , vaultIdentityPathDisplay
  ) where

import Control.Exception (IOException, try)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesFileExist)
import System.FilePath (isAbsolute, takeFileName)

newtype VaultIdentityPath = VaultIdentityPath FilePath
  deriving stock (Eq, Show)

mkVaultIdentityPath :: FilePath -> IO (Either Text VaultIdentityPath)
mkVaultIdentityPath raw
  | null raw = pure (Left "identity path is empty")
  | any isControlChar raw =
      pure (Left "identity path contains a control character")
  | "-" `isPrefix` raw =
      pure (Left "identity path must not start with '-'")
  | not (isAbsolute raw) =
      pure (Left "identity path must be absolute")
  | otherwise = do
      exists <- doesFileExist raw
      if not exists
        then pure (Left ("identity file does not exist: " <> T.pack raw))
        else do
          regular <- try @IOException (doesFileExist raw)
          pure $ case regular of
            Left err  -> Left ("identity path is not readable: " <> T.pack (show err))
            Right ok
              | ok        -> Right (VaultIdentityPath raw)
              | otherwise -> Left ("identity path is not a regular file: " <> T.pack raw)
  where
    isPrefix prefix s = take (length prefix) s == prefix
    isControlChar c = c < ' ' || c == '\DEL'

vaultIdentityPathText :: VaultIdentityPath -> FilePath
vaultIdentityPathText (VaultIdentityPath p) = p

vaultIdentityPathDisplay :: VaultIdentityPath -> Text
vaultIdentityPathDisplay (VaultIdentityPath p) = T.pack (takeFileName p)
