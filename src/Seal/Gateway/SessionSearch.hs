{-# LANGUAGE OverloadedStrings #-}
-- | @GET /api/sessions/search?q=…&limit=…@: the sessions whose messages
-- contain a text, for the web app's "Jump to" dialog.
--
-- Read-only. The query and the number of results are bounded here, before
-- any search runs. Matching uses the given 'SessionSearchBackend' (the one
-- the gateway's runtime resolved, as the session search opcode does); the
-- excerpt is cut from the first message text that contains the query, so it
-- shows the words around the match whichever backend found the session.
module Seal.Gateway.SessionSearch
  ( SearchRequest (..)
  , parseSearchRequest
  , maxQueryLength
  , defaultLimit
  , maxLimit
  , excerptAround
  , runSessionSearch
  ) where

import Control.Monad (join)
import Data.Aeson (Value (..), object, (.=))
import Data.ByteString (ByteString)
import Data.Char (isControl)
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Data.Text.Read (decimal)
import Data.Vector qualified as V

import Seal.Config.Paths (SealPaths)
import Seal.Gateway.SessionJson (sessionInfoJsonWithSnippet)
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Search (SessionSearchBackend (..), firstMatchingText)

-- | A checked search: the text to find (trimmed, may be empty) and how
-- many sessions to return at most.
data SearchRequest = SearchRequest
  { _searchRequest_query :: !Text
  , _searchRequest_limit :: !Int
  }
  deriving stock (Eq, Show)

-- | Longer queries are refused.
maxQueryLength :: Int
maxQueryLength = 200

defaultLimit, maxLimit :: Int
defaultLimit = 20
maxLimit = 50

-- | Read @q@ and @limit@ from a request's query string. A missing or blank
-- @q@ is an empty search; control characters become spaces; a query
-- longer than 'maxQueryLength' is refused. @limit@ is clamped to
-- @[1, maxLimit]@ and defaults to 'defaultLimit' when absent or unreadable.
parseSearchRequest :: [(ByteString, Maybe ByteString)] -> Either Text SearchRequest
parseSearchRequest qs
  | T.length query > maxQueryLength =
      Left ("the search text is longer than " <> T.pack (show maxQueryLength) <> " characters")
  | otherwise = Right SearchRequest { _searchRequest_query = query, _searchRequest_limit = limit }
  where
    param k = maybe "" (TE.decodeUtf8With TEE.lenientDecode) (join (lookup k qs))
    query = T.strip (T.map (\c -> if isControl c then ' ' else c) (param "q"))
    limit = case decimal (param "limit") of
      Right (n, rest) | T.null rest -> max 1 (min maxLimit n)
      _ -> defaultLimit

-- | Characters an excerpt keeps before the match, and at most in all.
before, total :: Int
before = 40
total = 120

-- | A short, single-line piece of @text@ around the first case-insensitive
-- occurrence of @query@, with an ellipsis where it was cut. Without an
-- occurrence it is the start of the text.
excerptAround :: Text -> Text -> Text
excerptAround query text =
  let flat = T.unwords (T.words text)
      q = T.toCaseFold (T.strip query)
      n = T.length (T.strip query)
      at = if T.null q then Nothing else matchAt q n flat
      start = maybe 0 (\i -> max 0 (i - before)) at
      piece = T.take total (T.drop start flat)
      cutStart = start > 0
      cutEnd = start + T.length piece < T.length flat
  in (if cutStart then "\x2026" else "") <> piece <> (if cutEnd then "\x2026" else "")

-- | The character index where @q@ (case-folded, @n@ characters long before
-- folding) first occurs in @t@, comparing folded slices so the index is in
-- the original text.
matchAt :: Text -> Int -> Text -> Maybe Int
matchAt q n = go 0
  where
    go i rest
      | T.null rest = Nothing
      | T.toCaseFold (T.take n rest) == q = Just i
      | otherwise = go (i + 1) (T.drop 1 rest)

-- | Run the search: open sessions first, then archived ones, newest first
-- within each, at most the limit. Each result is
-- @{"session": <session info>, "archived": bool, "excerpt": text}@.
runSessionSearch :: SessionSearchBackend -> SealPaths -> SearchRequest -> IO Value
runSessionSearch backend paths req
  | T.null query = pure (Array V.empty)
  | otherwise = do
      open <- ssbSearch backend paths query False
      archived <- if length open >= limit then pure [] else ssbSearch backend paths query True
      let picked = take limit
            (  [ (m, s, False) | (m, s) <- newest open ]
            <> [ (m, s, True) | (m, s) <- newest archived ] )
      Array . V.fromList <$> mapM result picked
  where
    query = _searchRequest_query req
    limit = _searchRequest_limit req
    newest = sortOn (Down . smLastActive . fst)
    result (meta, snippet, isArchived) = do
      info <- sessionInfoJsonWithSnippet paths meta
      found <- firstMatchingText paths (smId meta) query
      pure (object
        [ "session" .= info
        , "archived" .= isArchived
        , "excerpt" .= excerptAround query (fromMaybe snippet found)
        ])
