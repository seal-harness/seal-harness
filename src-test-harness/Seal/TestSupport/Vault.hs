{-# LANGUAGE OverloadedStrings #-}
module Seal.TestSupport.Vault
  ( makeFakeVault
  , makeFakeVaultRuntime
  , makeLockedVaultRuntime
  , vaultRuntimeFromHandle
  ) where

import Data.ByteString (ByteString)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)

import Seal.Config.Paths (SealPaths (..))
import Seal.Security.Vault (VaultHandle (..), VaultStatus (..))
import Seal.Security.Vault.Age (VaultError (..))
import Seal.Vault.Commands (VaultRuntime (..))

makeFakeVault :: [(Text, ByteString)] -> IO VaultHandle
makeFakeVault initial = do
  ref <- newIORef (Map.fromList initial :: Map Text ByteString)
  pure VaultHandle
    { vhInit   = pure (Right ())
    , vhUnlock = pure (Right ())
    , vhLock   = pure ()
    , vhGet    = \k -> maybe (Left (VaultKeyNotFound k)) Right . Map.lookup k <$> readIORef ref
    , vhPut    = \k v -> modifyIORef' ref (Map.insert k v) >> pure (Right ())
    , vhDelete = \k -> do
        m <- readIORef ref
        if Map.member k m
          then writeIORef ref (Map.delete k m) >> pure (Right ())
          else pure (Left (VaultKeyNotFound k))
    , vhList   = Right . Map.keys <$> readIORef ref
    , vhStatus = do
        m <- readIORef ref
        pure (VaultStatus False (Map.size m) "test")
    , vhRekey  = \_ _ _ -> pure (Right ())
    }

vaultRuntimeFromHandle :: Maybe VaultHandle -> IO VaultRuntime
vaultRuntimeFromHandle mh = do
  ref <- newIORef mh
  pure VaultRuntime
    { vrPaths      = testPaths
    , vrConfigPath = "<test>"
    , vrHandleRef  = ref
    }
  where
    testPaths :: SealPaths
    testPaths = SealPaths
      { spHome   = "/nonexistent/seal-test-support"
      , spConfig = "/nonexistent/seal-test-support/config"
      , spState  = "/nonexistent/seal-test-support/state"
      , spKeys   = "/nonexistent/seal-test-support/keys"
      , spCache  = "/nonexistent/seal-test-support/cache"
      }

makeFakeVaultRuntime :: [(Text, ByteString)] -> IO VaultRuntime
makeFakeVaultRuntime initial = makeFakeVault initial >>= vaultRuntimeFromHandle . Just

makeLockedVaultRuntime :: IO VaultRuntime
makeLockedVaultRuntime = vaultRuntimeFromHandle Nothing
