{-# LANGUAGE OverloadedStrings #-}
-- | An in-memory 'VaultRuntime' for test gateways.
--
-- It stands in for the key material a test cannot have — not for a chat
-- platform. The real vault would need a keyfile, a passphrase and a disk;
-- this one is an 'IORef' over a 'Map', with the same Either-VaultError
-- contract as the real handle and no crypto at all.
--
-- The 'SealPaths' inside the runtime are placeholders: the only field the
-- clone seam reads is 'vrHandleRef' (see
-- @test/Seal/TestHelpers/FakeVault.hs@).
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

-- | An unlocked in-memory 'VaultHandle' seeded with the given name-value
-- pairs. Reads, writes, deletes and listing all act on an 'IORef' 'Map';
-- rekey is a no-op (there is nothing to re-encrypt).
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

-- | Wrap a (maybe) live handle in a 'VaultRuntime'.
vaultRuntimeFromHandle :: Maybe VaultHandle -> IO VaultRuntime
vaultRuntimeFromHandle mh = do
  ref <- newIORef mh
  pure VaultRuntime
    { vrPaths      = testPaths
    , vrConfigPath = "<test>"
    , vrHandleRef  = ref
    }
  where
    -- Only 'vrHandleRef' is read by the seam these tests exercise. The
    -- paths point at an absolute location that cannot be created, so a
    -- caller that does reach for them fails loudly (EACCES) rather than
    -- silently making a placeholder directory in the process cwd.
    testPaths :: SealPaths
    testPaths = SealPaths
      { spHome   = "/nonexistent/seal-test-support"
      , spConfig = "/nonexistent/seal-test-support/config"
      , spState  = "/nonexistent/seal-test-support/state"
      , spKeys   = "/nonexistent/seal-test-support/keys"
      , spCache  = "/nonexistent/seal-test-support/cache"
      }

-- | An unlocked 'VaultRuntime' seeded with the given name-value pairs.
makeFakeVaultRuntime :: [(Text, ByteString)] -> IO VaultRuntime
makeFakeVaultRuntime initial = makeFakeVault initial >>= vaultRuntimeFromHandle . Just

-- | A locked 'VaultRuntime': the handle is 'Nothing', so every accessor
-- fails closed to 'VaultLocked'.
makeLockedVaultRuntime :: IO VaultRuntime
makeLockedVaultRuntime = vaultRuntimeFromHandle Nothing
