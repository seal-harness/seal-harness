{-# LANGUAGE OverloadedStrings #-}
-- | Cleaning an error text of secrets before it is kept anywhere new.
--
-- A failure's own text (a provider's answer, an exception's message) is what
-- a person needs to find out what went wrong, but it can carry a secret: a
-- provider that echoes the request, a URL with a password in it, a header
-- copied into a message. 'scrubDetail' is the only way to make a 'Scrubbed'
-- value, so code that keeps a detail can only keep a cleaned one.
--
-- What is removed, in order:
--
-- 1. every known secret value (the vault's values, which include the
--    providers' API keys), wherever it sits;
-- 2. the value after an @Authorization@ header, a @Bearer@ token, and the
--    value of fields like @api_key@, @access_token@, @password@ or @secret@
--    (as @name=value@, @name: value@ or JSON);
-- 3. tokens that announce themselves by a prefix (@sk-@, @ghp_@, @xoxb-@,
--    @glpat-@ and the like);
-- 4. the user and password in a URL (@https://user:pass\@host@).
--
-- Each is replaced by @[redacted]@. The result is at most 'detailCap'
-- characters; a longer text is cut on a character boundary and ends with
-- @(cut)@. When the vault's values are not known (the vault is locked or not
-- open), only the patterns are removed, and the text says so.
--
-- Pure and total: the values to remove are plain inputs, so this module needs
-- no access to the vault or to any secret type.
module Seal.Security.Scrub
  ( Scrubbed
  , scrubbedText
  , scrubDetail
  , detailCap
  ) where

import Data.Aeson (FromJSON (..), ToJSON (..), withText)
import Data.Char (isAlphaNum, isAsciiLower, isAsciiUpper, isDigit, toLower)
import Data.List (isPrefixOf, sortOn)
import Data.Maybe (catMaybes, fromMaybe, listToMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T

-- | A text that went through 'scrubDetail'.
newtype Scrubbed = Scrubbed Text
  deriving stock (Eq, Show)

scrubbedText :: Scrubbed -> Text
scrubbedText (Scrubbed t) = t

instance ToJSON Scrubbed where
  toJSON = toJSON . scrubbedText

-- | Read back as stored, then cleaned of the patterns again: a line read from
-- disk is never trusted to have been cleaned.
instance FromJSON Scrubbed where
  parseJSON = withText "Scrubbed" (pure . scrubDetail (Just []))

-- | The longest detail kept, in characters.
detailCap :: Int
detailCap = 4096

-- | Clean @raw@. @Just values@ are the known secret values to remove;
-- 'Nothing' means they could not be read (a locked vault), and the result
-- says so.
scrubDetail :: Maybe [Text] -> Text -> Scrubbed
scrubDetail known raw0 =
  let values = sortOn (Down . T.length) (concatMap (filter ((>= minSecretLength) . T.length)) known)
      notes = maybe lockedNote (const "") known
      -- Cleaned before with the values unknown: the note is added once.
      raw = case known of
        Nothing -> fromMaybe raw0 (T.stripSuffix lockedNote raw0)
        Just _ -> raw0
      longest = maybe 0 T.length (listToMaybe values)
      bounded
        | T.length raw > inputLimit =
            T.dropEnd (longest + 128) (T.take inputLimit raw)
        | otherwise = raw
      replaced = foldl' (\t v -> T.replace v redactedMark t) bounded values
      cleaned = T.pack (scanPatterns (T.unpack replaced))
      out = capWith notes cleaned
  in Scrubbed (if any (`T.isInfixOf` out) values then withheld values else out)

-- | A value shorter than this is not looked for: it would mangle ordinary
-- words and could not be told from them anyway.
minSecretLength :: Int
minSecretLength = 4

-- | How much of a very long text is looked at. The end of what is looked at
-- is dropped by the longest secret's length, so no part of a secret is cut in
-- half there.
inputLimit :: Int
inputLimit = 65536

redactedMark :: Text
redactedMark = "[redacted]"

cutNote :: Text
cutNote = "\n(cut)"

lockedNote :: Text
lockedNote =
  "\n(Seal could not read the vault's values, so only key and token \
  \patterns were removed.)"

-- | When a known value survived (it is part of the marker itself), keep
-- nothing of the text.
withheld :: [Text] -> Text
withheld values =
  let msg = "[the detail was withheld: it could not be cleaned of secrets]"
  in if any (`T.isInfixOf` msg) values then "" else msg

-- | Fit @t@ and @notes@ into 'detailCap', cutting @t@ when needed. A cut
-- never leaves part of a @[redacted]@ marker behind.
capWith :: Text -> Text -> Text
capWith notes t
  | T.length t + T.length notes <= detailCap = t <> notes
  | otherwise =
      let room = detailCap - T.length cutNote - T.length notes
      in dropPartialMark (T.take room t) <> cutNote <> notes

dropPartialMark :: Text -> Text
dropPartialMark t =
  case [ i | i <- [T.length redactedMark - 1, T.length redactedMark - 2 .. 1]
           , T.takeEnd i t == T.take i redactedMark ] of
    (i : _) -> T.dropEnd i t
    [] -> t

-- ---------------------------------------------------------------------------
-- Patterns
-- ---------------------------------------------------------------------------

mark :: String
mark = T.unpack redactedMark

-- | Field names whose value is a secret.
secretFields :: [String]
secretFields =
  [ "api_key", "api-key", "apikey", "access_token", "refresh_token", "auth_token"
  , "id_token", "client_secret", "password", "passwd", "secret", "token" ]

-- | Prefixes that mark a token by themselves.
tokenPrefixes :: [String]
tokenPrefixes =
  [ "sk-", "sk_", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_"
  , "xoxb-", "xoxp-", "xoxa-", "glpat-" ]

scanPatterns :: String -> String
scanPatterns = go Nothing
  where
    go _ [] = []
    go prev s@(c : cs)
      | mark `isPrefixOf` s = mark ++ go (Just ']') (drop (length mark) s)
      | Just (out, rest) <- firstRule prev s = out ++ go (lastOf out) rest
      | otherwise = c : go (Just c) cs

    lastOf out = case reverse out of
      (x : _) -> Just x
      [] -> Nothing

    boundary = maybe True (not . isAlphaNum)

    firstRule prev s = listToMaybe (catMaybes
      [ fieldRule True "authorization" s
      , guarded prev (firstJust [ fieldRule False f s | f <- secretFields ])
      , guarded prev (bearerRule s)
      , guarded prev (firstJust [ tokenRule p s | p <- tokenPrefixes ])
      , urlRule s
      ])

    -- A field name, @Bearer@ or a token prefix counts only at the start of
    -- a word.
    guarded prev r = if boundary prev then r else Nothing

    firstJust = listToMaybe . catMaybes

-- | Case-insensitive prefix: the prefix as it is in @s@, and the rest.
ciPrefix :: String -> String -> Maybe (String, String)
ciPrefix p s =
  let (h, rest) = splitAt (length p) s
  in if map toLower h == p then Just (h, rest) else Nothing

isBlank :: Char -> Bool
isBlank c = c == ' ' || c == '\t'

-- | @name@, an optional closing quote, @:@ or @=@, then the value. The value
-- of a header (@wholeLine@) runs to the end of the line; any other unquoted
-- value ends at a space or a delimiter. A quoted value ends at its quote.
fieldRule :: Bool -> String -> String -> Maybe (String, String)
fieldRule wholeLine name s = do
  (n, r0) <- ciPrefix name s
  let (q, r1) = case r0 of
        (x : xs) | x == '"' || x == '\'' -> ([x], xs)
        _ -> ([], r0)
      (sp1, r2) = span isBlank r1
  (sep, r3) <- case r2 of
    (x : xs) | x == ':' || x == '=' -> Just (x, xs)
    _ -> Nothing
  let (sp2, r4) = span isBlank r3
      lead = n ++ q ++ sp1 ++ [sep] ++ sp2
  case r4 of
    (qc : r5) | qc == '"' || qc == '\'' ->
      let (v, r6) = break (== qc) r5
      in if null v || v == mark then Nothing else Just (lead ++ [qc] ++ mark, r6)
    _ | mark `isPrefixOf` r4 -> Nothing
    _ ->
      let ends c = if wholeLine then c == '\n' || c == '\r' else isValueEnd c
          (v, r5) = break ends r4
      in if null v
           then Nothing
           else Just (lead ++ mark, r5)
  where
    isValueEnd c = c `elem` (" \t\n\r&,;}])\"'<>" :: String)

-- | @Bearer@, blanks, then a token.
bearerRule :: String -> Maybe (String, String)
bearerRule s = do
  (b, r0) <- ciPrefix "bearer" s
  let (sp, r1) = span isBlank r0
  if null sp || mark `isPrefixOf` r1
    then Nothing
    else
      let (tok, r2) = break (`elem` (" \t\n\r\"',;)}]<>" :: String)) r1
      in if null tok then Nothing else Just (b ++ sp ++ mark, r2)

-- | A self-announcing token: its prefix and at least 8 token characters.
tokenRule :: String -> String -> Maybe (String, String)
tokenRule prefix s = do
  (_, r0) <- ciPrefix prefix s
  let (tok, r1) = span isTokenChar r0
  if length tok >= 8 then Just (mark, r1) else Nothing
  where
    isTokenChar c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '-' || c == '_'

-- | @://user:pass\@@ or @://token\@@: the part before the @\@@.
urlRule :: String -> Maybe (String, String)
urlRule s = do
  rest <- if "://" `isPrefixOf` s then Just (drop 3 s) else Nothing
  let (info, r1) = break (`elem` ("/?#@ \t\n\r\"'<>" :: String)) rest
  case r1 of
    ('@' : r2) | not (null info) && info /= mark -> Just ("://" ++ mark ++ "@", r2)
    _ -> Nothing
