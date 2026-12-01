{-# LANGUAGE OverloadedStrings #-}
-- | Stateful, injectable host-key adoption (test seams + single-flight).
--
-- Opcode modules may not import this module (capability-scoping guard).
module Seal.Tools.Exec.HostKeyAdoption.Internal
  ( AdoptionState
  , newAdoptionState
  , HostKeyAdoptionConfig (..)
  , newHostKeyAdoption
  , cliHostKeyAdoptionConfig
  ) where

import Control.Concurrent.MVar
  ( MVar, modifyMVar, modifyMVar_, newEmptyMVar, newMVar, readMVar
  , tryPutMVar )
import Control.Exception (IOException, onException, try)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Config.Machines (MachineName)
import Seal.Core.Types (SessionId)
import Seal.Tools.Exec.HostKeyAdoption
  ( AdoptionOutcome (..)
  , ConfirmOutcome (..)
  , HostKeyAdoption
  , HostKeyInfo (..)
  , PinLookup (..)
  , appendKeyToKnownHosts
  , buildAdoptionPrompt
  , defaultHostKeyPaths
  , isSelfKeyBlob
  , mkHostKeyAdoptionFromAction
  , probeHostKey
  , queryPinnedHost
  )
import Seal.Tools.Exec.Types (SshConfig (..), getSshHost)

data AdoptionTables = AdoptionTables
  { tInflight :: Map FlightKey (MVar AdoptionOutcome)
  , tOutcomes :: Map (SessionId, MachineName) AdoptionOutcome
  }

-- | Process-lifetime state. Construct once per process and share.
newtype AdoptionState = AdoptionState { asTables :: MVar AdoptionTables }

type FlightKey = (MachineName, Text, Int)

newAdoptionState :: IO AdoptionState
newAdoptionState = AdoptionState <$> newMVar (AdoptionTables Map.empty Map.empty)

-- | The medium-supplied callbacks plus the injectable production seams.
data HostKeyAdoptionConfig = HostKeyAdoptionConfig
  { hkcProbe     :: SshConfig -> IO (Either Text HostKeyInfo)
  , hkcPinLookup :: SshConfig -> IO PinLookup
  , hkcSelfKey   :: Text -> IO Bool
  , hkcConfirm   :: SessionId -> Text -> IO ConfirmOutcome
  , hkcNotify    :: SessionId -> MachineName -> IO ()
  }

-- | Build a handle bound to the human-facing session @hsid@.
newHostKeyAdoption
  :: AdoptionState -> SessionId -> HostKeyAdoptionConfig -> HostKeyAdoption
newHostKeyAdoption st hsid cfg =
  mkHostKeyAdoptionFromAction (adopt st hsid cfg)

-- | The CLI config: real probe/pin/self-key, medium-supplied confirm/notify.
cliHostKeyAdoptionConfig
  :: (SessionId -> Text -> IO ConfirmOutcome)
  -> (SessionId -> MachineName -> IO ())
  -> HostKeyAdoptionConfig
cliHostKeyAdoptionConfig confirm notify = HostKeyAdoptionConfig
  { hkcProbe     = probeHostKey
  , hkcPinLookup = queryPinnedHost
  , hkcSelfKey   = isSelfKeyBlob defaultHostKeyPaths
  , hkcConfirm   = confirm
  , hkcNotify    = notify
  }

adopt
  :: AdoptionState -> SessionId -> HostKeyAdoptionConfig
  -> SessionId -> MachineName -> SshConfig -> IO AdoptionOutcome
adopt st hsid cfg _execSid name sshCfg = do
  mStored <- readStored st (hsid, name)
  case mStored of
    Just o  -> pure o
    Nothing -> do
      (isLeader, slot) <- modifyMVar (asTables st) $ \t ->
        case Map.lookup (flightKey name sshCfg) (tInflight t) of
          Just mv -> pure (t, (False, mv))
          Nothing -> do
            mv <- newEmptyMVar
            pure ( t { tInflight = Map.insert (flightKey name sshCfg) mv (tInflight t) }
                 , (True, mv) )
      if isLeader
        then do
          mNow <- readStored st (hsid, name)
          case mNow of
            Just o -> do complete st hsid name sshCfg slot o; pure o
            Nothing -> do
              outcome <- runChecks cfg hsid name sshCfg
                           `onException` complete st hsid name sshCfg slot ProbeFailed
              complete st hsid name sshCfg slot outcome
              pure outcome
        else do
          outcome <- readMVar slot
          recordTerminal st hsid name outcome
          pure outcome

complete
  :: AdoptionState -> SessionId -> MachineName -> SshConfig
  -> MVar AdoptionOutcome -> AdoptionOutcome -> IO ()
complete st hsid name sshCfg slot outcome = do
  modifyMVar_ (asTables st) $ \t ->
    pure t
      { tInflight = Map.delete (flightKey name sshCfg) (tInflight t)
      , tOutcomes =
          if terminal outcome
            then Map.insert (hsid, name) outcome (tOutcomes t)
            else tOutcomes t
      }
  _ <- tryPutMVar slot outcome
  pure ()

runChecks
  :: HostKeyAdoptionConfig -> SessionId -> MachineName -> SshConfig
  -> IO AdoptionOutcome
runChecks cfg hsid name sshCfg = do
  pin <- hkcPinLookup cfg sshCfg
  case pin of
    LookupFailed -> pure ProbeFailed
    Pinned pinnedLines
      | any isRevoked pinnedLines -> pure DifferentKey
      | otherwise -> do
          eInfo <- hkcProbe cfg sshCfg
          case eInfo of
            Left _ -> pure ProbeFailed
            Right info ->
              if hkiKeyBlob info `elem` mapMaybe pinnedBlob pinnedLines
                then selfGuard (hkiKeyBlob info)
                else pure DifferentKey
    NoPins -> do
      eInfo <- hkcProbe cfg sshCfg
      case eInfo of
        Left _ -> pure ProbeFailed
        Right info0 -> do
          let info = info0 { hkiMachine = Just name }
          self <- hkcSelfKey cfg (hkiKeyBlob info)
          if self
            then pure SelfKeyRefused
            else do
              answer <- hkcConfirm cfg hsid (buildAdoptionPrompt info)
              case answer of
                Confirmed -> do
                  eAppend <- try (appendKeyToKnownHosts (scKnownHosts sshCfg) (hkiKeyLine info))
                             :: IO (Either IOException (Either Text ()))
                  case eAppend of
                    Left _  -> pure AppendFailed
                    Right (Left _) -> pure AppendFailed
                    Right (Right _) -> do
                      _ <- try (hkcNotify cfg hsid name) :: IO (Either IOException ())
                      pure Adopted
                Rejected        -> pure Declined
                ConfirmTimedOut -> pure TimedOut
  where
    selfGuard blob = do
      self <- hkcSelfKey cfg blob
      pure (if self then SelfKeyRefused else Adopted)

readStored :: AdoptionState -> (SessionId, MachineName) -> IO (Maybe AdoptionOutcome)
readStored st k = Map.lookup k . tOutcomes <$> readMVar (asTables st)

recordTerminal :: AdoptionState -> SessionId -> MachineName -> AdoptionOutcome -> IO ()
recordTerminal st hsid name o
  | terminal o =
      modifyMVar_ (asTables st) $ \t ->
        pure t { tOutcomes = Map.insert (hsid, name) o (tOutcomes t) }
  | otherwise = pure ()

terminal :: AdoptionOutcome -> Bool
terminal o = o `elem` [Declined, TimedOut, DifferentKey, SelfKeyRefused]

flightKey :: MachineName -> SshConfig -> FlightKey
flightKey name sshCfg = (name, getSshHost (scHost sshCfg), scPort sshCfg)

isRevoked :: Text -> Bool
isRevoked l = "@revoked" `T.isPrefixOf` T.strip l

pinnedBlob :: Text -> Maybe Text
pinnedBlob line =
  case T.words (T.strip line) of
    (_host : keyType : blob : _)
      | looksLikeKeyType keyType -> Just blob
    (keyType : blob : _)
      | looksLikeKeyType keyType -> Just blob
    _ -> Nothing

looksLikeKeyType :: Text -> Bool
looksLikeKeyType t = any (`T.isPrefixOf` t)
  ["ssh-", "ecdsa-", "sk-", "rsa-"]
