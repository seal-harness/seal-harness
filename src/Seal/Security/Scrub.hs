{-# LANGUAGE OverloadedStrings #-}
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

newtype Scrubbed = Scrubbed Text
  deriving stock (Eq, Show)

scrubbedText :: Scrubbed -> Text
scrubbedText (Scrubbed t) = t

instance ToJSON Scrubbed where
  toJSON = toJSON . scrubbedText

instance FromJSON Scrubbed where
  parseJSON = withText "Scrubbed" (pure . scrubDetail (Just []))

detailCap :: Int
detailCap = 4096

scrubDetail :: Maybe [Text] -> Text -> Scrubbed
scrubDetail known raw0 =
  let values = sortOn (Down . T.length) (concatMap (filter ((>= minSecretLength) . T.length)) known)
      notes = maybe lockedNote (const "") known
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

minSecretLength :: Int
minSecretLength = 4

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

withheld :: [Text] -> Text
withheld values =
  let msg = "[the detail was withheld: it could not be cleaned of secrets]"
  in if any (`T.isInfixOf` msg) values then "" else msg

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

mark :: String
mark = T.unpack redactedMark

secretFields :: [String]
secretFields =
  [ "api_key", "api-key", "apikey", "access_token", "refresh_token", "auth_token"
  , "id_token", "client_secret", "password", "passwd", "secret", "token" ]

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

    guarded prev r = if boundary prev then r else Nothing

    firstJust = listToMaybe . catMaybes

ciPrefix :: String -> String -> Maybe (String, String)
ciPrefix p s =
  let (h, rest) = splitAt (length p) s
  in if map toLower h == p then Just (h, rest) else Nothing

isBlank :: Char -> Bool
isBlank c = c == ' ' || c == '\t'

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

bearerRule :: String -> Maybe (String, String)
bearerRule s = do
  (b, r0) <- ciPrefix "bearer" s
  let (sp, r1) = span isBlank r0
  if null sp || mark `isPrefixOf` r1
    then Nothing
    else
      let (tok, r2) = break (`elem` (" \t\n\r\"',;)}]<>" :: String)) r1
      in if null tok then Nothing else Just (b ++ sp ++ mark, r2)

tokenRule :: String -> String -> Maybe (String, String)
tokenRule prefix s = do
  (_, r0) <- ciPrefix prefix s
  let (tok, r1) = span isTokenChar r0
  if length tok >= 8 then Just (mark, r1) else Nothing
  where
    isTokenChar c = isAsciiLower c || isAsciiUpper c || isDigit c || c == '-' || c == '_'

urlRule :: String -> Maybe (String, String)
urlRule s = do
  rest <- if "://" `isPrefixOf` s then Just (drop 3 s) else Nothing
  let (info, r1) = break (`elem` ("/?#@ \t\n\r\"'<>" :: String)) rest
  case r1 of
    ('@' : r2) | not (null info) && info /= mark -> Just ("://" ++ mark ++ "@", r2)
    _ -> Nothing
