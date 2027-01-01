{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.Machine
  ( MachineRouting
  , mkMachineRouting
  , rtResolve
  , rtSession
  , UnusableReason (..)
  , rtSelectable
  , resolveRegistryTarget
  , seedRouting
  , mkStaticRouting
  , MachineSlot (..)
  , MachineError (..)
  , UnreachableReason (..)
  , renderUnreachableReason
  ) where

import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.Map.Strict (Map)
import Data.Text (Text)
import Data.Text qualified as T

import Data.Map.Strict qualified as Map
import Seal.Config.Machines
  ( MachineName, MachineRegistry (..), MachineTarget (..), Selectable (..)
  , localMachineName )
import Seal.SourceControl.Clone (CloneDeps)
import Seal.Tools.Exec.UntrustedIO (UntrustedIO)

data MachineSlot
  = SlotReady !UntrustedIO !CloneDeps
  | SlotFailed !MachineError

instance Show MachineSlot where
  show (SlotReady _ _) = "SlotReady <handle> <deps>"
  show (SlotFailed e)  = "SlotFailed " <> show e

instance Eq MachineSlot where
  SlotReady _ _ == SlotReady _ _ = True
  SlotFailed a  == SlotFailed b  = a == b
  _             == _             = False

data MachineError
  = MachineUnknown !Text ![MachineName]
  | MachineUnusable !MachineName !UnusableReason
  | MachineGone !MachineName
  | MachineNotPermitted !MachineName
  | MachineDefaultUnset
  | NoMachineSelected
  | MachineUnreachable !MachineName !UnreachableReason
  | MachineHostKeyChanged !MachineName
  | MachineHostKeyNotTrusted !MachineName
  deriving stock (Eq, Show)

data UnusableReason
  = UrrMissingHost
  | UrrMissingUser
  | UrrMissingWorkspace
  | UrrLoopbackHost
  | UrrInvalidHost
  | UrrInvalidWorkspace
  | UrrInvalidPort
  | UrrReservedName
  | UrrInvalidName
  | UrrInvalidKey
  | UrrUnknownAuth
  deriving stock (Eq, Show)

data UnreachableReason
  = UrConnectFailed
  | UrAuthRejected
  | UrBootstrapFailed
  | UrHostKeyUnknown
  | UrSelfKeyRefused
  | UrHostKeyNotRecorded
  | UrProbeFailed
  deriving stock (Eq, Show)

renderUnreachableReason :: UnreachableReason -> Text
renderUnreachableReason = \case
  UrConnectFailed        -> "could not connect"
  UrAuthRejected         -> "the machine refused our SSH key"
  UrBootstrapFailed      -> "could not prepare the workspace"
  UrHostKeyUnknown       -> "its host key is not confirmed. Confirm it from an interactive session"
  UrSelfKeyRefused       -> "its host key is this machine's own key"
  UrHostKeyNotRecorded   -> "its host key could not be recorded"
  UrProbeFailed          -> "its host key could not be probed"

data MachineRouting = MachineRouting
  { _mrResolve    :: !(MachineName -> IO (Either MachineError (UntrustedIO, CloneDeps)))
  , _mrSession    :: !MachineName
  , _mrSelectable :: ![Selectable]
  , _mrSeed       :: !(MachineName -> MachineSlot -> IO ())
  }

mkMachineRouting
  :: MachineName
  -> [Selectable]
  -> (MachineName -> CloneDeps -> IO (Either MachineError (UntrustedIO, CloneDeps)))
  -> CloneDeps
  -> IO MachineRouting
mkMachineRouting session selectable bootstrap baseDeps = do
  cache <- newIORef (Map.empty :: Map MachineName MachineSlot)
  pure MachineRouting
    { _mrResolve = \name -> resolveVia cache name bootstrap baseDeps
    , _mrSession = session
    , _mrSelectable = selectable
    , _mrSeed = \name slot ->
        atomicModifyIORef' cache (\m -> (Map.insert name slot m, ()))
    }

resolveVia
  :: IORef (Map MachineName MachineSlot)
  -> MachineName
  -> (MachineName -> CloneDeps -> IO (Either MachineError (UntrustedIO, CloneDeps)))
  -> CloneDeps
  -> IO (Either MachineError (UntrustedIO, CloneDeps))
resolveVia cache name bootstrap baseDeps = do
  existing <- atomicModifyIORef' cache (\m -> (m, Map.lookup name m))
  case existing of
    Just (SlotReady uio deps) -> pure (Right (uio, deps))
    Just (SlotFailed err)     -> pure (Left err)
    Nothing -> do
      outcome <- bootstrap name baseDeps
      case outcome of
        Right (uio, deps) -> do
          atomicModifyIORef' cache (\m -> (Map.insert name (SlotReady uio deps) m, ()))
          pure (Right (uio, deps))
        Left err -> do
          atomicModifyIORef' cache (\m -> (Map.insert name (SlotFailed err) m, ()))
          pure (Left err)

resolveRegistryTarget
  :: MachineRegistry -> Maybe MachineName -> Either MachineError (MachineName, MachineTarget)
resolveRegistryTarget reg mNamed =
  case mNamed of
    Just name -> case Map.lookup name (regMachines reg) of
      Just target -> Right (name, target)
      Nothing     -> Left (MachineGone name)
    Nothing -> case regDefault reg of
      Just d -> case Map.lookup d (regMachines reg) of
        Just target -> Right (d, target)
        Nothing -> localOrNothing
      Nothing -> localOrNothing
  where
    localOrNothing = case Map.lookup localMachineName (regMachines reg) of
      Just target -> Right (localMachineName, target)
      Nothing     -> Left NoMachineSelected

rtSession :: MachineRouting -> MachineName
rtSession = _mrSession

rtSelectable :: MachineRouting -> [Selectable]
rtSelectable = _mrSelectable

rtResolve
  :: MachineRouting
  -> MachineName
  -> IO (Either MachineError (UntrustedIO, CloneDeps))
rtResolve = _mrResolve

seedRouting
  :: MachineRouting
  -> [(MachineName, UntrustedIO, CloneDeps)]
  -> IO MachineRouting
seedRouting routing entries = do
  mapM_ (\(n, uio, deps) -> _mrSeed routing n (SlotReady uio deps)) entries
  pure routing

mkStaticRouting
  :: MachineName
  -> [(MachineName, UntrustedIO, CloneDeps)]
  -> MachineRouting
mkStaticRouting session entries =
  MachineRouting
    { _mrResolve = \name -> pure $ case lookup name static of
        Just (uio, deps) -> Right (uio, deps)
        Nothing          -> Left (MachineUnknown (T.pack (show name)) [])
    , _mrSession = session
    , _mrSelectable = map (SelMachine . fst) static
    , _mrSeed = \_ _ -> pure ()
    }
  where
    static = [ (n, (uio, deps)) | (n, uio, deps) <- entries ]

