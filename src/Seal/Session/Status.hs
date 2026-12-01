{-# LANGUAGE OverloadedStrings #-}
-- | A session's parking status — the operator's intent for it, not its
-- liveness. Distinct from 'Seal.Handles.Tab.TabStatus', which is harness
-- liveness (@running@ / @idle@ / @exited@ / @orphaned@) and is a different
-- type on a different object.
--
-- The status is stored as a small marker file in the session directory (see
-- 'Seal.Config.Paths.sessionStatusPath'), not as a field in @session.json@:
-- that file is rewritten whole by the turn engine on every turn, so a status
-- written into it by read-modify-write would be clobbered by (or would
-- clobber) a concurrent turn's update. A separate file has exactly one writer.
--
-- The 'active' area of the sidebar is deliberately NOT a constructor here: it
-- is derived from whether a session has an open tab, and is therefore never
-- settable.
module Seal.Session.Status
  ( SessionStatus (..)
  , sessionStatusWire
  , parseSessionStatus
  , settableStatuses
  ) where

import Data.Text (Text)

-- | A session's parking status. 'Enum' + 'Bounded' are derived so tests and
-- callers can enumerate the closed vocabulary ('settableStatuses' is the
-- ordered projection the menu renders).
data SessionStatus
  = StRecent
  -- ^ The default. No explicit choice made; the session sits in Recent
  -- Sessions.
  | StBacklog
  -- ^ Parked — the operator intends to work on it.
  | StIcebox
  -- ^ Parked indefinitely — not being worked on.
  | StFinished
  -- ^ Done.
  | StCanceled
  -- ^ Deliberately abandoned.
  | StArchived
  -- ^ Hidden from every other section.
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The on-disk / on-wire word for a status. Lowercase, stable, and part of
-- the public API — the @status@ file contains exactly this text, and the
-- gateway emits it as @sessionStatus@.
--
-- Hand-written rather than derived from 'Show' (house rule: 'Show' is for
-- debugging, not serialization).
sessionStatusWire :: SessionStatus -> Text
sessionStatusWire s = case s of
  StRecent   -> "recent"
  StBacklog  -> "backlog"
  StIcebox   -> "icebox"
  StFinished -> "finished"
  StCanceled -> "canceled"
  StArchived -> "archived"

-- | Parse a wire word. Exact and lowercase — no case folding, no trimming.
-- 'Nothing' for anything outside the closed vocabulary, including the derived
-- @active@, which is never a settable status.
parseSessionStatus :: Text -> Maybe SessionStatus
parseSessionStatus t = case t of
  "recent"   -> Just StRecent
  "backlog"  -> Just StBacklog
  "icebox"   -> Just StIcebox
  "finished" -> Just StFinished
  "canceled" -> Just StCanceled
  "archived" -> Just StArchived
  _          -> Nothing

-- | Every status the operator can choose, in the order the sidebar menu
-- renders them. 'StRecent' is first because it is how a session returns to the
-- ordinary recent list; 'StArchived' is last because its section is last.
--
-- Deliberately an explicit list rather than @[minBound .. maxBound]@: the
-- display order is a product decision, not an accident of constructor order.
settableStatuses :: [SessionStatus]
settableStatuses =
  [ StRecent, StBacklog, StIcebox, StFinished, StCanceled, StArchived ]
