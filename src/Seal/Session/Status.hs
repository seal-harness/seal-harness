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
  , shouldTabForStatus
  , isRecentListStatus
  , isDecidedStatus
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

-- | Whether a session appears in the Recent Sessions list.
--
-- Recent is not a status the user chooses — it is the union of the two decided
-- end states, 'StFinished' and 'StCanceled', plus sessions that have not been
-- decided yet ('StRecent'). Every session therefore always appears somewhere:
-- a decided-but-unresolved session is never lost between statuses.
isRecentListStatus :: SessionStatus -> Bool
isRecentListStatus s = case s of
  StRecent   -> True
  StFinished -> True
  StCanceled -> True
  _          -> False

-- | Whether the operator has made an explicit decision about this session.
-- Such a session shows its own icon in Recent Sessions (finished vs canceled);
-- an undecided one shows none.
isDecidedStatus :: SessionStatus -> Bool
isDecidedStatus = (/= StRecent)

-- | Whether a session in this status should get a tab automatically.
--
-- @backlog@ and @icebox@ are the two statuses whose entire purpose is to get
-- work OUT of the active tab strip, so a background turn (a cron job, a
-- delegation worker, a channel message) must not drag the session back in —
-- that would make those statuses impossible to hold.
--
-- Everything else tabs normally. @finished@ / @canceled@ / @archived@ record
-- an END state rather than suppressing the tab, and @archived@ already hides
-- the session from the sidebar; @recent@ is the ordinary case.
--
-- This gates only AUTOMATIC tabbing. A turn the user starts still pulls the
-- session into Active Tabs — that is the explicit "I want to work on this"
-- signal, and it is what makes the backlog browsable and resumable.
shouldTabForStatus :: SessionStatus -> Bool
shouldTabForStatus s = case s of
  StBacklog -> False
  StIcebox  -> False
  _         -> True

-- | Every status the operator can CHOOSE, in the order the sidebar menu
-- renders them.
--
-- 'StRecent' is deliberately absent: it is the default "no decision yet" value,
-- not a choice. Recent Sessions is the union of the two decided end states
-- ('StFinished', 'StCanceled') plus undecided sessions, and a decided session
-- stays in Recent carrying its own icon — so there is nothing for a "Recent"
-- menu item to mean.
--
-- Order keeps the original menu order minus Recent: the parked statuses first
-- (the common intent), 'StArchived' last (its section is last).
--
-- Deliberately an explicit list rather than @[minBound .. maxBound]@: both the
-- membership and the order are product decisions.
settableStatuses :: [SessionStatus]
settableStatuses =
  [ StBacklog, StIcebox, StFinished, StCanceled, StArchived ]
