{-# LANGUAGE OverloadedStrings #-}
-- | Recall over the raw session transcript, including messages dropped by
-- compaction.
--
-- Ported from @sting8k\/pi-vcc@ (MIT License, Copyright (c) 2026 sting8k).
-- pi-vcc's recall searches its session JSONL file; Seal's indexed transcript
-- stores the same raw conversation in @conversation.jsonl@, so @#N@ here is
-- the 0-based line index in that file — the same number VCC summaries emit.
--
-- One call does one action, precedence: @#N:path@ drill-down, touched,
-- expand, range, query search, then recent entries. Paging and a 50 KB
-- output cap work for all of them.
module Seal.Agent.VccRecall
  ( RecallRequest (..)
  , defaultRequest
  , RenderedEntry (..)
  , renderConversation
  , runRecall
  ) where

import Data.Aeson (Value (..))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Char (isDigit)
import Data.List qualified as List
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Ord (comparing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE

import Seal.Attachment (attachmentNote)
import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..) )

-- ---------------------------------------------------------------------------
-- Request
-- ---------------------------------------------------------------------------

data RecallRequest = RecallRequest
  { _recallRequest_query :: !(Maybe Text)
  , _recallRequest_range :: !(Maybe (Int, Int))
  , _recallRequest_expand :: ![Int]
  , _recallRequest_page :: !Int
  , _recallRequest_mode :: !(Maybe Text)
  } deriving stock (Eq, Show)

defaultRequest :: RecallRequest
defaultRequest = RecallRequest
  { _recallRequest_query = Nothing
  , _recallRequest_range = Nothing
  , _recallRequest_expand = []
  , _recallRequest_page = 1
  , _recallRequest_mode = Nothing
  }

-- ---------------------------------------------------------------------------
-- Rendering
-- ---------------------------------------------------------------------------

data RenderedEntry = RenderedEntry
  { reIndex :: !Int
  , reRole :: !Text
  , reSummary :: !Text
  , reFiles :: ![Text]
  } deriving stock (Eq, Show)

toolNamesById :: [Message] -> KeyMap.KeyMap Text
toolNamesById msgs =
  KeyMap.fromList
    [ (Key.fromText cidText, name)
    | msg <- msgs
    , CbToolUse (ToolCallId cid) (OpName name) _ <- msgContent msg
    , let cidText = cid
    ]

renderConversation :: [Message] -> [RenderedEntry]
renderConversation msgs = zipWith one [0 ..] msgs
  where
    names = toolNamesById msgs
    one idx msg = case msgRole msg of
      User ->
        let texts = [t | CbText t <- msgContent msg]
        in if not (all (T.null . T.strip) texts)
             then RenderedEntry idx "user" (clip 300 (T.intercalate "\n" texts)) []
             else RenderedEntry idx "tool_result" (renderToolResults names msg) []
      Assistant ->
        let text = T.intercalate "\n" [t | CbText t <- msgContent msg]
            calls = [c | CbToolUse _ (OpName n) input <- msgContent msg, let c = toolLine n input]
            files = concat [extractPaths input | CbToolUse _ _ input <- msgContent msg]
            summary =
              case filter (not . T.null) (calls <> [text]) of
                [] -> ""
                xs -> T.intercalate "\n" xs
        in RenderedEntry idx "assistant" (clip 300 summary) files

renderToolResults :: KeyMap.KeyMap Text -> Message -> Text
renderToolResults names msg =
  T.intercalate "\n" (mapMaybe one (msgContent msg))
  where
    one (CbToolResult (ToolCallId cid) parts isErr) =
      let name = fromMaybe "tool" (KeyMap.lookup (Key.fromText cid) names)
          body = T.intercalate "\n" [p | TrpText p <- parts]
      in Just ("[" <> name <> (if isErr then " error" else "") <> "] " <> clip 200 body)
    one _ = Nothing

toolLine :: Text -> Value -> Text
toolLine name input =
  name <> "(" <> summarizeArgs input <> ")"

summarizeArgs :: Value -> Text
summarizeArgs input =
  case extractPaths input of
    (p : rest) -> "path=" <> p <> if null rest then "" else " +" <> tshow (length rest)
    [] ->
      case firstTextField ["command", "query", "code"] input of
        Just v -> clip 300 v
        Nothing -> case input of
          Object o -> T.intercalate ", " (map Key.toText (KeyMap.keys o))
          _ -> ""

extractPaths :: Value -> [Text]
extractPaths (Object o) =
  case single of
    (p : _) -> [p]
    [] -> case KeyMap.lookup "paths" o of
      Just (Array arr) -> [s | String s <- toList arr, not (T.null s)]
      _ -> []
  where
    single =
      [ s
      | k <- ["path", "file_path", "filePath", "file"]
      , Just (String s) <- [KeyMap.lookup (Key.fromText k) o]
      ]
    toList = foldr (:) []
extractPaths _ = []

firstTextField :: [Text] -> Value -> Maybe Text
firstTextField keys input = case [s | k <- keys, Just s <- [stringField k input]] of
  (s : _) -> Just s
  [] -> Nothing

stringField :: Text -> Value -> Maybe Text
stringField key (Object o) = case KeyMap.lookup (Key.fromText key) o of
  Just (String s) -> Just s
  _ -> Nothing
stringField _ _ = Nothing

-- ---------------------------------------------------------------------------
-- Running a request
-- ---------------------------------------------------------------------------

runRecall :: [Message] -> RecallRequest -> Text
runRecall msgs request =
  capOutput $
    case drillTarget query of
      Just target -> runDrill msgs target
      Nothing
        | normalizeMode (_recallRequest_mode request) == "touched" ->
            runTouched msgs page
        | not (null (_recallRequest_expand request)) ->
            runExpand msgs (_recallRequest_expand request)
        | Just (lo, hi) <- _recallRequest_range request ->
            runRange entries (lo, hi) page
        | Just q <- query, not (T.null (T.strip q)) ->
            runSearch msgs entries (T.strip q) page
        | otherwise ->
            formatEntries "Session history" (takeEndList 25 entries)
  where
    entries = renderConversation msgs
    query = _recallRequest_query request
    page = max 1 (_recallRequest_page request)
    normalizeMode Nothing = "hybrid"
    normalizeMode (Just m) = T.toLower m

runRange :: [RenderedEntry] -> (Int, Int) -> Int -> Text
runRange entries (lo, hi) page
  | lo < 0 || lo > hi =
      "Invalid range: use range:[from, to] with two #N indices, from <= to."
  | otherwise =
      case [e | e <- entries, reIndex e >= lo, reIndex e <= hi] of
        [] -> "No messages #" <> tshow lo <> "..#" <> tshow hi <> " in session history."
        hits ->
          let totalPages = pagesFor 20 (length hits)
              pageHits = pageSlice 20 page hits
              header =
                (if totalPages > 1
                   then "Range #" <> tshow lo <> "..#" <> tshow hi
                     <> ", page " <> tshow page <> "/" <> tshow totalPages
                   else "Range #" <> tshow lo <> "..#" <> tshow hi)
                  <> " (" <> tshow (length hits) <> " messages)"
              footer =
                if page < totalPages
                  then "\n--- Use page:" <> tshow (page + 1) <> " for more results ---"
                  else ""
          in if page > totalPages
               then "Page " <> tshow page <> " is outside the available range 1-"
                 <> tshow totalPages <> "."
               else formatEntries header pageHits <> footer

runExpand :: [Message] -> [Int] -> Text
runExpand msgs indices =
  let entryMap = zip [0 ..] msgs
      found = [(i, lookup i entryMap) | i <- indices]
      invalid = [tshow i | (i, Nothing) <- found]
  in if not (null invalid)
       then "Cannot expand indices outside session history: " <> T.intercalate ", " invalid
       else
         let blocks = [ formatExpanded i msg | (i, Just msg) <- found ]
         in "Expanded " <> T.intercalate ", " (map (\i -> "#" <> tshow i) indices)
              <> "\n\n" <> T.intercalate "\n\n" blocks

formatExpanded :: Int -> Message -> Text
formatExpanded idx msg =
  "#" <> tshow idx <> " [" <> roleText (msgRole msg) <> "] " <> body
  where
    body =
      case msgContent msg of
        [] -> "(empty)"
        blocks -> T.intercalate "\n" (map blockText blocks)
    roleText User = "user"
    roleText Assistant = "assistant"
    blockText (CbText t) = t
    blockText (CbThinking t) = "[thinking]\n" <> t
    blockText (CbToolUse (ToolCallId cid) (OpName n) input) =
      "* " <> n <> " (" <> cid <> ")\n" <> renderValue input
    blockText (CbToolResult (ToolCallId cid) parts isErr) =
      "[tool_result " <> cid <> (if isErr then " error" else "") <> "]\n"
        <> T.intercalate "\n" [p | TrpText p <- parts]
    blockText (CbAttachment ref _) = "[attachment] " <> attachmentNote ref

renderValue :: Value -> Text
renderValue = TE.decodeUtf8 . BL.toStrict . A.encode

runSearch :: [Message] -> [RenderedEntry] -> Text -> Int -> Text
runSearch msgs entries query page =
  let (hits, totalBeforeCap) = searchEntries msgs entries query
      totalPages = pagesFor 5 (length hits)
      pageHits = pageSlice 5 page hits
      truncNote =
        if totalBeforeCap > length hits
          then " — showing " <> tshow (length hits) <> " of " <> tshow totalBeforeCap
                 <> " matches, refine your query for more precise results"
          else ""
  in if null hits
       then "No matches for \"" <> query <> "\" in session history."
       else if page > totalPages
         then "Page " <> tshow page <> " is outside the available range 1-"
           <> tshow totalPages <> " (" <> tshow (length hits) <> " matches" <> truncNote
           <> "). Use a page between 1 and " <> tshow totalPages <> "."
         else
           let header =
                 (if totalPages > 1
                    then "Page " <> tshow page <> "/" <> tshow totalPages
                      <> " (" <> tshow (length hits) <> " total matches" <> truncNote <> ")"
                    else tshow (length hits) <> " matches" <> truncNote)
               footer =
                 if page < totalPages
                   then "\n--- Use page:" <> tshow (page + 1) <> " for more results ---"
                   else ""
           in formatSearchHits header query pageHits <> footer

data SearchHit = SearchHit
  { _searchHit_entry :: !RenderedEntry
  , _searchHit_snippet :: Maybe Text
  }

searchEntries :: [Message] -> [RenderedEntry] -> Text -> ([SearchHit], Int)
searchEntries msgs entries query =
  let terms = effectiveTerms query
      recapIds = Set.fromList (recallCallIds msgs)
      docs = [searchableText recapIds msg e | (e, msg) <- zip entries msgs]
      n = length docs
      docLens = map wordCount docs
      avgDl = if n == 0 then 1 else fromIntegral (sum docLens) / fromIntegral n
      df = countDocs containedIn terms docs
      scored =
        [ (bm25 terms df n avgDl doc docLen, SearchHit e (snippet doc terms))
        | (e, doc, docLen) <- zip3 entries docs docLens
        , any (`containedIn` doc) terms
        ]
      sorted = List.sortBy (comparing (\(s, h) -> (negate s, reIndex (_searchHit_entry h)))) scored
      floorApplied =
        if length (distinctTerms terms) >= 2
          then case sorted of
            ((topScore, _) : _) -> filter (\(s, _) -> s >= topScore * 0.2) sorted
            [] -> sorted
          else sorted
      capped = take 50 floorApplied
      total = length floorApplied
  in (map snd capped, total)

effectiveTerms :: Text -> [Text]
effectiveTerms q =
  let raw = T.words q
      filtered = [t | t <- raw, T.toLower t `notElem` stopwords, T.length t > 1]
  in if null filtered then raw else filtered

distinctTerms :: [Text] -> [Text]
distinctTerms = foldl' (\acc t -> if T.toLower t `elem` map T.toLower acc then acc else acc <> [t]) []

stopwords :: [Text]
stopwords =
  [ "the", "a", "an", "is", "are", "was", "were", "be", "been", "being"
  , "have", "has", "had", "do", "does", "did", "will", "would", "could"
  , "should", "may", "might", "can", "shall", "of", "in", "to", "for"
  , "with", "on", "at", "from", "by", "as", "into", "through", "during"
  , "before", "after", "above", "below", "between", "out", "off", "over"
  , "under", "again", "further", "then", "once", "here", "there", "when"
  , "where", "why", "how", "all", "both", "each", "few", "more", "most"
  , "other", "some", "such", "no", "nor", "not", "only", "own", "same"
  , "so", "than", "too", "very", "just", "about", "it", "its", "that"
  , "this", "what", "which", "who", "whom", "these", "those"
  ]

containedIn :: Text -> Text -> Bool
containedIn term doc = T.toLower term `T.isInfixOf` T.toLower doc

countDocs :: (Text -> Text -> Bool) -> [Text] -> [Text] -> Map Text Int
countDocs contains terms = foldl' (one terms) Map.empty
  where
    one ts acc doc =
      foldl' (\a t -> if contains t doc then Map.insertWith (+) (T.toLower t) 1 a else a) acc ts

bm25 :: [Text] -> Map Text Int -> Int -> Double -> Text -> Int -> Double
bm25 terms df n avgDl doc docLen =
  sum [ score t | t <- terms, tfOf t > 0 ]
  where
    lower = T.toLower doc
    tfOf t = T.count (T.toLower t) lower
    dfOf t = Map.findWithDefault 0 (T.toLower t) df
    score t =
      let tf = tfOf t
          d = fromIntegral (dfOf t)
          idf = log ((fromIntegral n - d + 0.5) / (d + 0.5) + 1)
          tfNorm =
            (fromIntegral tf * 2.2)
              / (fromIntegral tf + 1.2 * (1 - 0.75 + 0.75 * fromIntegral docLen / max 1 avgDl))
      in idf * tfNorm

wordCount :: Text -> Int
wordCount = length . T.words

snippet :: Text -> [Text] -> Maybe Text
snippet doc terms =
  let lowerDoc = T.toLower doc
      offsets =
        [ T.length before
        | t <- terms
        , not (T.null (T.toLower t))
        , let (before, after) = T.breakOn (T.toLower t) lowerDoc
        , not (T.null after)
        ]
  in case offsets of
       [] -> Nothing
       _ ->
         let i = minimum offsets
             start = max 0 (i - 60)
             end = min (T.length doc) (i + 120)
         in Just ((if start > 0 then "..." else "")
             <> T.take (end - start) (T.drop start doc)
             <> (if end < T.length doc then "..." else ""))

searchableText :: Set ToolCallId -> Message -> RenderedEntry -> Text
searchableText recapIds msg entry =
  let blocks = msgContent msg
      textParts =
        [ t | CbText t <- blocks ]
          <> [ t | CbThinking t <- blocks ]
          <> [ unwordsText parts | CbToolResult cid parts _ <- blocks, cid `notElem` recapIds ]
          <> [ argsText input | CbToolUse _ (OpName name) input <- blocks, name /= "VCC_RECALL" ]
          <> [ "[attachment] " <> attachmentNote ref | CbAttachment ref _ <- blocks ]
      body = T.intercalate "\n" textParts
      full = if T.null body then reSummary entry else body
  in reRole entry <> " " <> full <> " " <> T.unwords (reFiles entry)
  where
    unwordsText parts = T.intercalate "\n" [p | TrpText p <- parts]

recallCallIds :: [Message] -> [ToolCallId]
recallCallIds msgs =
  [ cid
  | msg <- msgs
  , CbToolUse cid (OpName "VCC_RECALL") _ <- msgContent msg
  ]

argsText :: Value -> Text
argsText = go
  where
    go (String s) = s
    go (Array arr) = T.intercalate "\n" (map go (foldr (:) [] arr))
    go (Object o) = T.intercalate "\n" (map go (KeyMap.elems o))
    go _ = ""

-- ---------------------------------------------------------------------------
-- Drill-down: #N:path[:full|:offset[:limit]]
-- ---------------------------------------------------------------------------

data DrillTarget = DrillTarget
  { _drillTarget_index :: !Int
  , _drillTarget_path :: !Text
  , _drillTarget_full :: !Bool
  , _drillTarget_offset :: !(Maybe Int)
  , _drillTarget_limit :: !(Maybe Int)
  } deriving stock (Eq, Show)

drillTarget :: Maybe Text -> Maybe DrillTarget
drillTarget Nothing = Nothing
drillTarget (Just q) =
  let trimmed = T.strip q
  in if not ("#" `T.isPrefixOf` trimmed)
       then Nothing
       else
         let afterHash = T.drop 1 trimmed
             (numText, rest0) = T.breakOn ":" afterHash
         in if T.null rest0 || T.null numText || not (T.all isDigit numText)
              then Nothing
              else
                let restPath = T.drop 1 rest0
                    (pathPart, suffixRest) = T.breakOn ":" restPath
                    suffixes =
                      if T.null suffixRest
                        then []
                        else T.splitOn ":" (T.drop 1 suffixRest)
                in if T.null pathPart
                     then Nothing
                     else parseSuffix (readInt numText) pathPart suffixes
  where
    parseSuffix idx path rest =
      case rest of
        [] -> Just (DrillTarget idx path False Nothing Nothing)
        ["full"] -> Just (DrillTarget idx path True Nothing Nothing)
        [off] | T.all isDigit off ->
          Just (DrillTarget idx path False (Just (readInt off)) Nothing)
        [off, lim] | T.all isDigit off && T.all isDigit lim ->
          Just (DrillTarget idx path False (Just (readInt off)) (Just (readInt lim)))
        _ -> Nothing

readInt :: Text -> Int
readInt = foldl' (\acc c -> acc * 10 + (fromEnum c - fromEnum '0')) 0 . T.unpack

runDrill :: [Message] -> DrillTarget -> Text
runDrill msgs target =
  let idx = _drillTarget_index target
  in case [msg | (i, msg) <- zip [0 ..] msgs, i == idx] of
       [] -> "Entry #" <> tshow idx <> " not found in session history."
       (msg : _) ->
         let calls = contentBearingCalls msg
             matching = [c | c <- calls, _drillTarget_path target `T.isInfixOf` _drillPath c]
             chosen = if _drillTarget_path target == "file" then calls else matching
         in case chosen of
              [] -> "No file content found in entry #" <> tshow idx <> "."
              (c : _) -> formatCallContent c target

data ContentCall = ContentCall
  { _drillPath :: !Text
  , _drillTool :: !Text
  , _drillBody :: !Text
  }

contentBearingCalls :: Message -> [ContentCall]
contentBearingCalls msg =
  [ ContentCall path name body
  | CbToolUse _ (OpName name) input <- msgContent msg
  , Just body <- [contentBody input]
  , path <- extractPaths input
  ]

contentBody :: Value -> Maybe Text
contentBody input =
  case stringField "content" input of
    Just c | not (T.null c) -> Just c
    _ ->
      case stringField "patch" input of
        Just p -> Just p
        Nothing ->
          case (stringField "oldText" input, stringField "newText" input) of
            (Just o, Just n) -> Just ("--- old ---\n" <> o <> "\n--- new ---\n" <> n)
            _ -> Nothing

formatCallContent :: ContentCall -> DrillTarget -> Text
formatCallContent call target =
  let body = _drillBody call
      allLines = T.lines body
      total = length allLines
      previewLimit = 30
      header = "File: " <> _drillPath call <> "\nTool: " <> _drillTool call <> "\n\n"
  in if _drillTarget_full target
       then header <> body
       else case _drillTarget_offset target of
         Just off ->
           let start = max 0 off
               lim = fromMaybe 30 (_drillTarget_limit target)
               visible = take lim (drop start allLines)
               end = min total (start + lim)
           in if null visible
                then "Offset " <> tshow start <> " is beyond file length " <> tshow total <> "."
                else
                  "File: " <> _drillPath call <> "\nTool: " <> _drillTool call
                    <> "\nLines " <> tshow (start + 1) <> "-" <> tshow end
                    <> " (of " <> tshow total <> "):\n\n" <> T.intercalate "\n" visible
                    <> if end < total
                         then "\n\n--- Use #" <> tshow (_drillTarget_index target) <> ":"
                           <> _drillPath call <> ":" <> tshow end <> " for next lines ---"
                         else ""
         Nothing ->
           if total > previewLimit
             then header <> T.intercalate "\n" (take previewLimit allLines)
               <> "\n\n...(" <> tshow (total - previewLimit) <> " more lines — use #"
               <> tshow (_drillTarget_index target) <> ":" <> _drillPath call
               <> ":full for complete content)"
             else header <> body

-- ---------------------------------------------------------------------------
-- Touched files
-- ---------------------------------------------------------------------------

data FileTouch = FileTouch
  { _fileTouch_index :: !Int
  , _fileTouch_tool :: !Text
  } deriving stock (Eq, Show)

data TouchedFile = TouchedFile
  { _touchedFile_path :: !Text
  , _touchedFile_entries :: ![FileTouch]
  } deriving stock (Eq, Show)

getTouchedFiles :: [Message] -> [TouchedFile]
getTouchedFiles msgs =
  foldl' addMsg [] (zip [0 ..] msgs)
  where
    addMsg acc (idx, msg) =
      foldl' (addCall idx) acc
        [ (name, path)
        | CbToolUse _ (OpName name) input <- msgContent msg
        , path <- extractPaths input
        ]
    addCall idx acc (name, path) =
      let touch = FileTouch idx name
      in case break (\tf -> _touchedFile_path tf == path) acc of
           (_, []) -> acc <> [TouchedFile path [touch]]
           (before, tf : after) ->
             before <> [tf { _touchedFile_entries = _touchedFile_entries tf <> [touch] }] <> after

runTouched :: [Message] -> Int -> Text
runTouched msgs page =
  let touched = getTouchedFiles msgs
  in if null touched
       then "No file operations found in session history."
       else
         let totalPages = pagesFor 5 (length touched)
             pageFiles = pageSlice 5 page touched
             header =
               if totalPages > 1
                 then "Page " <> tshow page <> "/" <> tshow totalPages
                   <> " (" <> tshow (length touched) <> " total files)"
                 else tshow (length touched) <> " files touched"
             linesOut =
               [ "  " <> shortPath (_touchedFile_path tf) <> "    "
                   <> T.intercalate ", " [ "#" <> tshow (_fileTouch_index e)
                                         <> " (" <> _fileTouch_tool e <> ")"
                                         | e <- _touchedFile_entries tf ]
               | tf <- pageFiles
               ]
             footer =
               if page < totalPages
                 then "\n\n--- Use page:" <> tshow (page + 1) <> " for more results ---"
                 else ""
         in if page > totalPages
              then "Page " <> tshow page <> " is outside the available range 1-"
                <> tshow totalPages <> "."
              else header <> ":\n\n" <> T.intercalate "\n" linesOut <> footer

shortPath :: Text -> Text
shortPath p =
  let parts = T.splitOn "/" (T.replace "\\" "/" p)
  in if length parts > 3 then ".../" <> T.intercalate "/" (drop (length parts - 3) parts) else p

-- ---------------------------------------------------------------------------
-- Formatting and output cap
-- ---------------------------------------------------------------------------

formatEntries :: Text -> [RenderedEntry] -> Text
formatEntries header entries =
  if null entries
    then "No entries in session history."
    else header <> " (" <> tshow (length entries) <> " entries):\n\n"
      <> T.intercalate "\n\n" (map one entries)
  where
    one e =
      "#" <> tshow (reIndex e) <> " [" <> reRole e <> "]"
        <> (if null (reFiles e) then "" else " files:[" <> T.intercalate ", " (reFiles e) <> "]")
        <> " " <> reSummary e

formatSearchHits :: Text -> Text -> [SearchHit] -> Text
formatSearchHits header query hits =
  header <> " for \"" <> query <> "\":\n\n"
    <> T.intercalate "\n\n" (map one hits)
  where
    one h =
      let e = _searchHit_entry h
      in "#" <> tshow (reIndex e) <> " [" <> reRole e <> "]"
           <> (if null (reFiles e) then "" else " files:[" <> T.intercalate ", " (reFiles e) <> "]")
           <> " " <> fromMaybe (reSummary e) (_searchHit_snippet h)

pagesFor :: Int -> Int -> Int
pagesFor size total = max 1 ((total + size - 1) `div` size)

pageSlice :: Int -> Int -> [a] -> [a]
pageSlice size page = take size . drop ((max 1 page - 1) * size)

takeEndList :: Int -> [a] -> [a]
takeEndList n xs = drop (max 0 (length xs - n)) xs

capOutput :: Text -> Text
capOutput text
  | T.length text <= cap = text
  | otherwise =
      "Warning: output clipped at 50000 of " <> tshow (T.length text)
        <> " chars (one recall result is capped at 50 KB). Ask for less at once: fewer expand indices, a narrower query, or a line range for file content ('#N:path:offset:limit').\n\n"
        <> T.take cap text
        <> "\n...[clipped at 50 KB]"
  where
    cap = 50000

clip :: Int -> Text -> Text
clip n t
  | T.length t <= n = t
  | otherwise = T.take n t <> "…"

tshow :: Show a => a -> Text
tshow = T.pack . show

