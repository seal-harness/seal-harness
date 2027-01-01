{-# LANGUAGE OverloadedStrings #-}
module Seal.TestHelpers.FakeVault
  ( makeFakeVault
  , makeLockedVault
  , makeFakeVaultRuntime
  , makeLockedVaultRuntime
  , vaultRuntimeFromHandle
  , fakeLockedVaultRuntime
  ) where

import Data.ByteString (ByteString)
import Data.IORef (newIORef, readIORef, writeIORef, modifyIORef')
import System.IO.Unsafe (unsafePerformIO)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)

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

makeLockedVault :: IO VaultHandle
makeLockedVault = pure VaultHandle
  { vhInit   = pure (Right ())
  , vhUnlock = pure (Right ())
  , vhLock   = pure ()
  , vhGet    = \_   -> pure (Left VaultLocked)
  , vhPut    = \_ _ -> pure (Left VaultLocked)
  , vhDelete = \_   -> pure (Left VaultLocked)
  , vhList   = pure (Left VaultLocked)
  , vhStatus = pure (VaultStatus True 0 "test")
  , vhRekey  = \_ _ _ -> pure (Left VaultLocked)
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
    testPaths = error "VaultRuntime.vrPaths: test stub (unused by the clone seam)"

makeFakeVaultRuntime :: [(Text, ByteString)] -> IO VaultRuntime
makeFakeVaultRuntime initial = makeFakeVault initial >>= vaultRuntimeFromHandle . Just

makeLockedVaultRuntime :: IO VaultRuntime
makeLockedVaultRuntime = vaultRuntimeFromHandle Nothing

fakeLockedVaultRuntime :: VaultRuntime
fakeLockedVaultRuntime = unsafePerformIO vaultRuntimeFromHandleNothing
  where
    vaultRuntimeFromHandleNothing = vaultRuntimeFromHandle Nothing

{-# NOINLINE fakeLockedVaultRuntime #-}
