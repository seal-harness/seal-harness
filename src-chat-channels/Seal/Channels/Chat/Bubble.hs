{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.Bubble
  ( Splice
  , bubbleText
  , formatAsk
  , formatQuestionBody
  , liveAskHint
  , chunkMessage
  , chunkLen
  ) where

import Data.ByteString qualified as BS
import Data.Char (isAsciiUpper)
import Data.List (sortOn)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE

import Seal.Channels.Chat.Class (ChunkUnit (..), QuestionOption (..))

type Splice = (Int, Text)

bubbleText :: [Splice] -> Text -> Text -> Text
bubbleText splices text cursor =
  T.intercalate "\n\n" (filter (not . T.null) blocks) <> cursor
  where
    blocks = go 0 (sortOn fst [ s | s@(_, line) <- splices, not (T.null line) ])

    go consumed [] = [T.drop consumed text]
    go consumed ((rawOffset, line) : more) =
      let offset = max consumed (min rawOffset (T.length text))
          before = T.take (offset - consumed) (T.drop consumed text)
      in before : line : go offset more

formatAsk :: Text -> [QuestionOption] -> Text
formatAsk question opts = formatQuestionBody question opts <> liveAskHint opts

formatQuestionBody :: Text -> [QuestionOption] -> Text
formatQuestionBody question [] = question
formatQuestionBody question opts =
  question
  <> "\n\n"
  <> T.intercalate "\n" (zipWith formatOption [1 :: Int ..] opts)
  where
    formatOption n (QuestionOption lbl desc)
      | T.null desc = T.pack (show n) <> ") " <> lbl
      | otherwise   = T.pack (show n) <> ") " <> lbl <> " \8212 " <> desc

liveAskHint :: [QuestionOption] -> Text
liveAskHint []   = "\n\nReply with your answer."
liveAskHint _    = "\n\nReply with a number or type your own answer."

chunkLen :: ChunkUnit -> Text -> Int
chunkLen ChunkUtf8Bytes  = BS.length . TE.encodeUtf8
chunkLen ChunkUtf16Units = T.foldl' (\n c -> n + codeUnits c) 0
  where
    codeUnits c = if fromEnum c > 0xFFFF then 2 else 1

-- | Split a message into chunks of at most @limit@ @unit@s, breaking at the
-- most natural boundary that fits.
--
-- Platforms inline only the first message and demote the rest to an
-- attachment (or split it themselves at an arbitrary point), so where the
-- split falls is user-visible. Breaking mid-sentence reads as a glitch;
-- breaking at a paragraph break reads as two messages that were always meant
-- to be two. Candidate boundaries, best first:
--
-- 1. paragraph break (@\n\n@)
-- 2. line break (@\n@)
-- 3. sentence end (@.@ @?@ @!@ followed by whitespace, not an abbreviation)
-- 4. clause break (@;@ @:@ @,@ followed by a space)
-- 5. word break (a space)
-- 6. hard split — only when a single token is longer than the whole budget
--
-- Within a class the LATEST boundary that fits wins, so chunks are as full as
-- the class allows rather than as short as possible.
--
-- The separator stays at the END of the chunk it precedes — it is neither
-- dropped nor moved to the front of the next chunk. Keeping it there is what
-- stops a blank line from becoming its own message: the "\n\n" between two
-- paragraphs is consumed by the chunk before it, so the next chunk begins with
-- the following paragraph's text.
--
-- Invariant: @T.concat (chunkMessage u l t)@ equals @t@ modulo TRAILING
-- whitespace. Every non-space character survives, in order, with no separator
-- lost from the middle; only a final all-whitespace remainder is discarded
-- (see 'go').
--
-- Pure. A non-positive @limit@ is treated as "cannot chunk" and returns the
-- text unchanged rather than looping.
chunkMessage :: ChunkUnit -> Int -> Text -> [Text]
chunkMessage unit limit msg
  | limit <= 0 = [msg]
  | chunkLen unit msg <= limit = [msg]
  | otherwise = go msg
  where
    go t
      | T.null t = []
      -- A remainder holding only separators is dropped rather than sent as a
      -- message of its own: a reply ending in a newline would otherwise
      -- deliver a final blank message, which reads as a glitch. Nothing is
      -- lost -- it holds no content, since every non-space character has
      -- already been emitted. The invariant preserved is "no content lost",
      -- not "every byte preserved".
      --
      -- Folding it into the previous chunk instead is not an option: the
      -- remainder is whatever did not fit, so appending it can push that chunk
      -- past the platform limit -- exactly what chunking exists to prevent.
      -- Only a TRAILING all-space remainder is dropped; the
      -- separator-before-content rule in 'naturalCut' already prevents an
      -- INTERIOR blank chunk.
      | T.null (T.strip t) = []
      | chunkLen unit t <= limit = [t]
      | otherwise =
          let (chunk, rest) = splitOne t
          in chunk : go rest

    splitOne t =
      let fitting = takeFitting unit limit t
          cut
            | T.null fitting = 1
            | otherwise      = naturalCut fitting
      in (T.take cut t, T.drop cut t)

takeFitting :: ChunkUnit -> Int -> Text -> Text
takeFitting unit limit t = T.take (fittingChars 0 0) t
  where
    fittingChars n used =
      case T.uncons (T.drop n t) of
        Nothing -> n
        Just (c, _) ->
          let w = chunkLen unit (T.singleton c)
          in if used + w <= limit then fittingChars (n + 1) (used + w) else n

naturalCut :: Text -> Int
naturalCut fitting =
  case catMaybes [paragraphCut, lineCut, sentenceCut, clauseCut, wordCut] of
    (n : _) -> n
    []      -> T.length fitting
  where
    usable n = T.any (not . isSpaceChar) (T.take n fitting)

    latestAfter pat = case [ i + T.length pat
                           | i <- [0 .. T.length fitting - T.length pat]
                           , pat `T.isPrefixOf` T.drop i fitting
                           , i + T.length pat > 0
                           , usable (i + T.length pat) ] of
                        [] -> Nothing
                        ns -> Just (maximum ns)
    paragraphCut = latestAfter "\n\n"
    lineCut      = latestAfter "\n"
    wordCut      = latestAfter " "
    clauseCut    = latestBefore ' '
    sentenceCut  = latestSentence

    latestBefore ch = case [ i + 1
                           | i <- [1 .. T.length fitting - 1]
                           , T.index fitting i == ch
                           , T.index fitting (i - 1) `elem` (";:," :: String)
                           , usable (i + 1) ] of
                        [] -> Nothing
                        ns -> Just (maximum ns)

    latestSentence = case [ i + 1
                          | i <- [0 .. T.length fitting - 1]
                          , T.index fitting i `elem` (".?!" :: String)
                          , endsSentence fitting i
                          , usable (i + 1) ] of
                       [] -> Nothing
                       ns -> Just (maximum ns)

endsSentence :: Text -> Int -> Bool
endsSentence fitting i =
  let after = T.drop (i + 1) fitting
      nextOk = case T.uncons after of
        Nothing     -> True
        Just (c, _) -> c == ' ' || c == '\n' || c == '\t'
      prevToken = T.dropWhileEnd (== '.') (T.takeWhileEnd (/= ' ') (T.take i fitting))
      lowerTok  = T.toLower prevToken
      isAbbrev  = lowerTok `elem`
        [ "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "st", "vs", "etc"
        , "e.g", "i.e", "fig", "no", "vol", "al", "cf", "approx", "inc", "ltd" ]
      isInitial = T.length prevToken == 1 && T.all isAsciiUpper prevToken
  in nextOk && not isAbbrev && not isInitial


isSpaceChar :: Char -> Bool
isSpaceChar c = c == ' ' || c == '\n' || c == '\t' || c == '\r'
