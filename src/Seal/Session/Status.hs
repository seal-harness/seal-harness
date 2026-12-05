{-# LANGUAGE OverloadedStrings #-}
-- | The session-status vocabulary: the four words a person can set on a row of
-- the sidebar, and the codec that maps them to and from disk.
--
-- __Presentation-only invariant.__ A status is a label a person put on a
-- session to find it again. It must never gate authorization, egress, cost or
-- retention: an \"active\" session is not more trusted than a \"canceled\" one,
-- nothing is deleted because it is \"done\", and no budget follows a status.
-- That is what makes the fail-open read safe — if the status file is missing,
-- unreadable or holds a word this version does not know, the session renders as
-- 'StActive' and every capability it had is unchanged. A status that gated
-- anything could not be allowed to fail open.
--
-- The vocabulary lives in its own file (@\<sessionDir\>\/status@) rather than in
-- @session.json@ because the turn engine rewrites @session.json@ whole on every
-- turn; a status stored there would race the turn engine. See
-- 'Seal.Session.Store.readSessionStatus' for the total read and
-- 'Seal.Session.Store.updateSessionStatus' for the single writer.
module Seal.Session.Status
  ( SessionStatus (..)
  , sessionStatusWire
  , parseSessionStatus
  , settableStatuses
  , isParked
  ) where

import Data.Text (Text)

-- | A session's status. 'StActive' is the default and a real stored status (not
-- derived from tab presence): the Active section holds sessions whether or not
-- they have an open tab, and a tab is a badge, never a section.
--
-- The 'Show' instance is for debugging only. The on-disk words come from
-- 'sessionStatusWire' and 'parseSessionStatus' — a hand-written codec, because
-- deriving the wire format from 'Show' would let a constructor rename silently
-- change the file format.
data SessionStatus
  = StActive
  | StBacklog
  | StDone
  | StCanceled
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The word written to the status file. Lowercase, one word, no whitespace —
-- exactly what 'parseSessionStatus' accepts.
sessionStatusWire :: SessionStatus -> Text
sessionStatusWire s = case s of
  StActive   -> "active"
  StBacklog  -> "backlog"
  StDone     -> "done"
  StCanceled -> "canceled"

-- | Parse a status word. Exact and case-sensitive: no trimming at all (the
-- caller strips trailing whitespace first — 'Seal.Session.Store.readSessionStatus'
-- applies 'Data.Text.stripEnd' before calling this, which is the write/read
-- contract). @\"Backlog\"@, @\"BACKLOG\"@, @\" backlog\"@, @\"icebox\"@ and @\"\"@
-- are all 'Nothing'.
parseSessionStatus :: Text -> Maybe SessionStatus
parseSessionStatus t = case t of
  "active"   -> Just StActive
  "backlog"  -> Just StBacklog
  "done"     -> Just StDone
  "canceled" -> Just StCanceled
  _          -> Nothing

-- | The statuses the menu offers, in menu order.
--
-- An explicit list literal, not derived from 'Bounded': the order is a product
-- decision, and deriving it would make a constructor reordering silently
-- reorder the menu. It __includes 'StActive'__ — filtering out a row's own
-- status is the frontend's job, not the vocabulary's.
settableStatuses :: [SessionStatus]
settableStatuses = [StActive, StBacklog, StDone, StCanceled]

-- | Is the session parked (anything other than 'StActive')? Parked sessions
-- leave the working set but stay on disk and stay reachable.
isParked :: SessionStatus -> Bool
isParked s = s /= StActive
