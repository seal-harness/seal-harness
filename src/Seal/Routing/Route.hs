{-# LANGUAGE OverloadedStrings #-}
-- | The Layer-1 terse-grammar routing front-end. @\/N@ switches focus to
-- tab N, @\/N payload@ injects into tab N, a bare @\/tab@ shows the current
-- tab, @\/new [args]@ starts a new tab with a fresh session, @\/<other>…@
-- is deferred to the @\/@-command registry (including @\/tab
-- \u003csubcommand\u003e@), anything else is plain text to the focused tab.
-- The grammar is a first-class synopsis entry in @\/help@ so it's
-- discoverable.
module Seal.Routing.Route
  ( ParseError (..)
  , RoutingDecision (..)
  , route
  , terseSynopsis
  ) where

import Data.Text (Text)
import Data.Text qualified as T

import Seal.Handles.Tab (TabIndex, tabIndexFromText)
import Seal.Tabs.Types (TabSlashCommand (..))

-- | A parse error from the routing grammar.
newtype ParseError = ParseError Text
  deriving stock (Eq, Show)

-- | The Layer-1 routing decision.
data RoutingDecision
  = Focus TabIndex                 -- ^ /N
  | Inject TabIndex Text           -- ^ /N payload
  | Plain Text                     -- ^ plain text to the focused tab
  | TabCommand TabSlashCommand     -- ^ /tab <subcommand> … (reserved; /tab
                                   --   is dispatched via the registry, but
                                   --   this variant is kept for future
                                   --   Layer-1 tab-command routing)
  | CurrentTab                     -- ^ bare /tab — show the current tab
  | NewSession Text                -- ^ /new [args] — start a new tab with a
                                   --   fresh session. The carried 'Text' is
                                   --   the raw argument string (everything
                                   --   after @/new @), empty when bare.
  | SlashCommand Text              -- ^ other /commands (deferred to the registry)
  deriving stock (Eq, Show)

-- | Route one inbound line. The Layer-1 terse grammar:
--
-- * @\/N@          -> 'Focus' N (N is a tab id — one char 0-9a-z, or two
--                   chars with at least one digit — at end-of-string or
--                   followed by a space)
-- * @\/N payload@  -> 'Inject' N payload
-- * @\/tab@        -> 'CurrentTab' (show the current tab)
-- * @\/new [args]@ -> 'NewSession' (start a new tab with a fresh session;
--                   @args@ is the raw text after @/new @, carried for the
--                   handler to parse optional @-p@\/@-m@\/@-r@ flags)
-- * @\/<other>…@   -> 'SlashCommand' (deferred to the registry — this is
--                   multi-char commands like @\/vault@, @\/help@, @\/ping@,
--                   and @\/tab <subcommand>@)
-- * anything else  -> 'Plain'
--
-- The disambiguator: a single tab-char @\/N@ is the tab grammar ONLY when N
-- is alone (end-of-string or followed by a space). @\/vault@ (no space after
-- @v@) is a 'SlashCommand', not @Inject v ault@. A @\/@ followed by a
-- non-tab, non-tab-command char is a 'SlashCommand'.
route :: Text -> Either ParseError RoutingDecision
route t
  | T.null t             = Right (Plain t)
  | T.head t /= '/'      = Right (Plain t)
  | otherwise            =
      let rest = T.drop 1 t  -- drop the leading '/'
          (tok, after) = T.break (== ' ') rest
      in if T.null rest
           then Right (Plain "/")  -- a bare "/" — treat as plain
           else case tabIndexFromText tok of
             Right idx -> Right (focusOrInject idx after)
             -- Not a tab id: the rest of the grammar, unchanged. A
             -- two-letter word is never a tab id (a two-char id always
             -- carries a digit), so no command name can be shadowed.
             Left _ | rest == "tab" ->
                  Right CurrentTab
               | rest == "new" || T.isPrefixOf "new " rest ->
                  Right (NewSession (stripNewPrefix rest))
               | otherwise ->
                  Right (SlashCommand rest)

-- | Extract the argument text from the @new@ prefix. @\"new\"@ yields
-- @\"\"@; @\"new -p anthropic\"@ yields @\"-p anthropic\"@.
stripNewPrefix :: Text -> Text
stripNewPrefix rest =
  if rest == "new"
    then ""
    else T.drop 1 (snd (T.breakOn " " rest))  -- everything after the first space

-- | Given a valid tab index + the text after it: if the rest is empty (or
-- whitespace-only), it's a Focus; otherwise it's an Inject (the payload is
-- the text after the first space, preserving internal spaces verbatim).
focusOrInject :: TabIndex -> Text -> RoutingDecision
focusOrInject idx after
  | T.null (T.strip after) = Focus idx
  | otherwise               =
      let payload = T.drop 1 after  -- everything after the first space
      in Inject idx payload

-- | The terse-grammar synopsis (for /help). One line.
terseSynopsis :: Text
terseSynopsis = "/N [payload]  Switch to tab N (0-9a-z, or two chars with a digit), or inject payload into it"