{-# LANGUAGE OverloadedStrings #-}
module Seal.Store.Markdown
  ( Frontmatter
  , parseFrontmatter
  , renderFrontmatter
  , fmLookup
  , fmLookupList
  , splitFrontmatter
  , splitFrontmatterRaw
  , encodeDoc
  , decodeDoc
  ) where

import Data.Aeson (Value (..), decode)
import Data.Foldable (toList)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE

type Frontmatter = Map Text Text

splitFrontmatter :: Text -> (Frontmatter, Text)
splitFrontmatter content =
  case T.stripPrefix "---" (T.dropWhile (== '\r') content) of
    Nothing -> (Map.empty, content)
    Just afterOpen ->
      case T.uncons afterOpen of
        Just ('\n', rest) -> goBody rest
        Just ('\r', rest) -> goBody (T.drop 1 rest)
        _                 -> (Map.empty, content)
  where
    goBody rest =
      case T.breakOn "\n---" rest of
        (fmRaw, afterBreak) ->
          let fm = parseFrontmatter fmRaw
              body = case T.stripPrefix "\n---" afterBreak of
                Nothing   -> afterBreak
                Just after -> T.dropWhile (== '\n') after
          in (fm, body)

splitFrontmatterRaw :: Text -> (Maybe Text, Text)
splitFrontmatterRaw input =
  case T.stripPrefix "---\n" input of
    Nothing -> (Nothing, input)
    Just rest ->
      case T.breakOn "\n---\n" rest of
        (_, "") -> (Nothing, input)
        (inner, afterBreak) ->
          let body = T.drop (T.length ("\n---\n" :: Text)) afterBreak
          in (Just inner, body)

parseFrontmatter :: Text -> Frontmatter
parseFrontmatter block =
  Map.fromList
    [ (T.strip k, T.strip v)
    | line <- T.lines block
    , not (T.null (T.strip line))
    , not ("#" `T.isPrefixOf` T.strip line)
    , let (k, v) = case T.breakOn ": " line of
            (kk, vv) | T.null vv -> (kk, "")
                     | otherwise -> (kk, T.drop 2 vv)
    ]

renderFrontmatter :: Frontmatter -> Text
renderFrontmatter fm =
  T.unlines (["---"] <> [k <> ": " <> v | (k, v) <- Map.toAscList fm] <> ["---"])

fmLookup :: Text -> Frontmatter -> Maybe Text
fmLookup = Map.lookup

fmLookupList :: Text -> Frontmatter -> Maybe [Text]
fmLookupList key fm = case Map.lookup key fm of
  Nothing  -> Nothing
  Just raw -> case decode (BL.fromStrict (TE.encodeUtf8 raw)) of
    Just (Array xs) -> Just [ t | String t <- toList xs ]
    _               -> Nothing

encodeDoc :: Frontmatter -> Text -> Text
encodeDoc fm body = renderFrontmatter fm <> "\n" <> body

decodeDoc :: Text -> (Frontmatter, Text)
decodeDoc = splitFrontmatter

