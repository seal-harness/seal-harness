{-# LANGUAGE OverloadedStrings #-}
-- | Deterministic, model-free conversation compaction.
--
-- Ported from @sting8k\/pi-vcc@ (MIT License, Copyright (c) 2026 sting8k),
-- the algorithmic conversation compactor for Pi. Instead of asking a model
-- for a free-form summary, it extracts the durable facts from the folded
-- history into fixed sections ([Files And Changes], [Commits],
-- [Tracked Commands], [User Messages]) plus a brief transcript whose
-- @(#N)@ refs address the session's global message indices. A previous VCC
-- summary is merged into the new one so repeated compactions do not drift.
--
-- The MIT notice is reproduced in @THIRD_PARTY_NOTICES.md@.
module Seal.Agent.VccCompaction
  ( VccConfig (..)
  , defaultVccConfig
  , vccCompile
  , vccCompaction
  ) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Char (isDigit, isSpace, ord)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isNothing)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Agent.ContextUsage (ImageCostModel (..), TokenCost (..), estimateTokenCount)
import Seal.Agent.Injection (classifyInjected)
import Seal.Attachment (attachmentNote)
import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..) )

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------

-- | Tunables for the VCC compactor. The feature is off unless the runtime
-- config enables it; the defaults match pi-vcc's own defaults.
data VccConfig = VccConfig
  { _vccConfig_keepUserTurns :: !Int
  , _vccConfig_smartKeepTail :: !Bool
  , _vccConfig_trackCommands :: ![Text]
  } deriving stock (Eq, Show)

defaultVccConfig :: VccConfig
defaultVccConfig = VccConfig
  { _vccConfig_keepUserTurns = 1
  , _vccConfig_smartKeepTail = True
  , _vccConfig_trackCommands = []
  }

-- ---------------------------------------------------------------------------
-- Public entry points
-- ---------------------------------------------------------------------------

-- | Compile one window of the conversation into a VCC summary, merging a
-- previous VCC summary when present. @baseOffset@ is the global index of
-- the first message in the window, so @(#N)@ refs agree with recall.
vccCompile :: VccConfig -> Int -> Maybe Text -> [Message] -> Text
vccCompile config baseOffset previous msgs =
  let blocks = filterNoise (normalize baseOffset msgs)
      fresh = renderSummary config blocks
      merged = maybe fresh (\prev -> mergePrevious (stripRecallNote prev) fresh) previous
  in if T.null (T.strip merged)
       then ""
       else merged <> separator <> recallNote

-- | Select the kept tail, summarize everything before it, and return the
-- summary plus the absolute index where the verbatim tail starts. Returns
-- 'Nothing' when the folded window has nothing renderable.
vccCompaction :: VccConfig -> Int -> Maybe Text -> [Message] -> Maybe (Text, Int)
vccCompaction config baseOffset previous msgs
  | null msgs = Nothing
  | otherwise =
      let cut = chooseCut config msgs
          (prefix, keptFrom) =
            if cut >= length msgs
              then (msgs, baseOffset + length msgs)
              else (take cut msgs, baseOffset + cut)
          folded = vccCompile config baseOffset previous prefix
      in if T.null folded
           then
             let allFolded = vccCompile config baseOffset previous msgs
             in if T.null allFolded
                  then Nothing
                  else Just (allFolded, baseOffset + length msgs)
           else Just (folded, keptFrom)

-- ---------------------------------------------------------------------------
-- Cut selection
-- ---------------------------------------------------------------------------

userTurnIndices :: [Message] -> [Int]
userTurnIndices msgs =
  [ i
  | (i, msg) <- zip [0 ..] msgs
  , isUserTurnMessage msg
  ]

isUserTurnMessage :: Message -> Bool
isUserTurnMessage msg =
  msgRole msg == User && any isHumanText (msgContent msg)
  where
    isHumanText (CbText t) =
      not (T.null (T.strip t)) && isNothing (classifyInjected t)
    isHumanText _ = False

chooseCut :: VccConfig -> [Message] -> Int
chooseCut config msgs =
  let users = userTurnIndices msgs
      total = length users
      requested = max 0 (_vccConfig_keepUserTurns config)
      smart = _vccConfig_smartKeepTail config && requested == 1
      keep = if smart then smartKeep msgs users requested else requested
      totalMsgs = length msgs
      budgetRescue cut =
        case budgetCut msgs 25000 of
          Just c | c > cut -> c
          _ -> totalMsgs
      -- Explicit keep:0 compacts everything and is never rescued.
      normalCut
        | requested == 0 = totalMsgs
        | keep > total = budgetRescue 0
        | otherwise =
            case indexMaybe users (total - keep) of
              Just cutIdx | cutIdx > 0 ->
                -- pi-vcc Case B: a user-anchored tail larger than 2.5x the
                -- keep limit is re-cut by token budget (default path only).
                if smart && suffixTokens msgs cutIdx > 62500
                  then fromMaybe cutIdx (budgetCut msgs 25000)
                  else cutIdx
              _ -> budgetRescue 0
  in normalCut

-- | pi-vcc's smart keep-tail: when the default @keep:1@ tail is under 5k
-- tokens, grow the keep to the largest number of user turns whose tail
-- stays within 25k tokens.
smartKeep :: [Message] -> [Int] -> Int -> Int
smartKeep msgs users baseKeep =
  case indexMaybe users (total - baseKeep) of
    Nothing -> baseKeep
    Just baseCut
      | tokensFrom baseCut > 5000 -> baseKeep
      | otherwise -> grow (baseKeep + 1) baseKeep
  where
    total = length users
    tokensFrom idx = estimateTokenCount vccCost Nothing (drop idx msgs) []
    grow k best
      | k > total = best
      | otherwise =
          case indexMaybe users (total - k) of
            Just cut | tokensFrom cut <= 25000 -> grow (k + 1) k
            _ -> best

indexMaybe :: [a] -> Int -> Maybe a
indexMaybe xs i
  | i < 0 = Nothing
  | otherwise = case drop i xs of
      (x : _) -> Just x
      [] -> Nothing

vccCost :: TokenCost
vccCost = TokenCost ImageCostUnknown True

-- | pi-vcc's token-budget cut: keep the largest suffix that fits the token
-- budget at a boundary that does not split a tool-use/tool-result pair.
budgetCut :: [Message] -> Int -> Maybe Int
budgetCut msgs maxTokens
  | suffixTokens msgs 0 <= maxTokens = Nothing
  | otherwise =
      case [c | c <- safeCutIndices msgs, c > 0, c < length msgs
              , suffixTokens msgs c <= maxTokens] of
        (c : _) -> Just c
        [] -> Nothing

suffixTokens :: [Message] -> Int -> Int
suffixTokens msgs c =
  estimateTokenCount vccCost Nothing (drop c msgs) []

-- | Cut positions that do not split a tool-use/tool-result pair. A cut @c@
-- means the first @c@ messages are before the cut.
safeCutIndices :: [Message] -> [Int]
safeCutIndices msgs =
  [ c
  | c <- [0 .. length msgs]
  , all (\(lo, hi) -> not (lo < c && c <= hi)) spans
  ]
  where
    indexed = zip [0 ..] msgs
    uses =
      [ (cid, i)
      | (i, msg) <- indexed
      , CbToolUse cid _ _ <- msgContent msg
      ]
    results =
      Map.fromList
        [ (cid, i)
        | (i, msg) <- indexed
        , CbToolResult cid _ _ <- msgContent msg
        ]
    spans =
      [ (min useIndex resultIndex, max useIndex resultIndex)
      | (cid, useIndex) <- uses
      , Just resultIndex <- [Map.lookup cid results]
      ]

-- ---------------------------------------------------------------------------
-- Normalization
-- ---------------------------------------------------------------------------

data VccBlock
  = VbUser !Text !Int !Bool
  | VbAssistant !Text !Int
  | VbToolCall !Text !Value !Int !(Maybe VccOutcome)

data VccOutcome = VccOutcome
  { _vccOutcome_text :: !Text
  , _vccOutcome_error :: !Bool
  } deriving stock (Eq, Show)

collectOutcomes :: [Message] -> Map ToolCallId VccOutcome
collectOutcomes msgs =
  Map.fromList
    [ (cid, VccOutcome txt isErr)
    | msg <- msgs
    , CbToolResult cid parts isErr <- msgContent msg
    , let txt = T.intercalate "\n" [p | TrpText p <- parts]
    ]

normalize :: Int -> [Message] -> [VccBlock]
normalize baseOffset msgs = concatMap one (zip [0 ..] msgs)
  where
    outcomes = collectOutcomes msgs
    one (i, msg) =
      let srcIdx = baseOffset + i
      in case msgRole msg of
           User -> userBlocks srcIdx (msgContent msg)
           Assistant -> assistantBlocks outcomes srcIdx (msgContent msg)

userBlocks :: Int -> [ContentBlock] -> [VccBlock]
userBlocks srcIdx blocks =
  let texts = [sanitize t | CbText t <- blocks]
      attachments = [attachmentNote ref | CbAttachment ref _ <- blocks]
      allText = T.intercalate "\n" (filter (not . T.null) (texts <> attachments))
      injected = case classifyInjected allText of
        Just _ -> True
        Nothing -> False
  in [VbUser allText srcIdx injected | not (T.null (T.strip allText))]

assistantBlocks :: Map ToolCallId VccOutcome -> Int -> [ContentBlock] -> [VccBlock]
assistantBlocks outcomes srcIdx = concatMap blockOf
  where
    blockOf (CbText t)
      | T.null (T.strip t) = []
      | otherwise = [VbAssistant (sanitize t) srcIdx]
    blockOf (CbToolUse cid (OpName name) input) =
      [VbToolCall name input srcIdx (Map.lookup cid outcomes)]
    blockOf _ = []

sanitize :: Text -> Text
sanitize =
  T.filter (\c -> c == '\n' || c == '\t' || ord c >= 32)
    . T.replace "\r\n" "\n"
    . T.replace "\r" "\n"

filterNoise :: [VccBlock] -> [VccBlock]
filterNoise = filter keep
  where
    noiseTools = ["TodoWrite", "TodoRead", "ToolSearch", "WebSearch", "AskUser"]
    keep (VbToolCall name _ _ _) = name `notElem` noiseTools
    keep (VbUser t _ injected)
      | injected = not (T.null (T.strip t))
      | otherwise = not (T.null (T.strip t)) && not (isNoiseText t)
    keep _ = True
    noiseStrings =
      [ "Continue from where you left off."
      , "No response requested."
      , "IMPORTANT: TodoWrite was not called yet."
      ]
    isNoiseText t =
      any (`T.isInfixOf` T.strip t) noiseStrings
        || T.null (T.strip (stripXmlWrappers t))

stripXmlWrappers :: Text -> Text
stripXmlWrappers = go
  where
    tags = ["system-reminder", "ide_opened_file", "command-message", "context-window-usage"]
    go t = T.strip (foldl' stripOne t tags)
    stripOne t tag =
      let open = "<" <> tag
      in case T.breakOn open t of
           (_, rest) | T.null rest -> t
           (before, rest) ->
             let afterOpen = T.drop 1 (snd (T.breakOn ">" rest))
                 (_, afterClose) = T.breakOn ("</" <> tag <> ">") afterOpen
             in if T.null afterClose
                  then t
                  else before <> go (T.drop (T.length ("</" <> tag <> ">")) afterClose)

-- ---------------------------------------------------------------------------
-- Summary sections
-- ---------------------------------------------------------------------------

renderSummary :: VccConfig -> [VccBlock] -> Text
renderSummary config blocks =
  let headers =
        filter (not . T.null)
          [ section "Files And Changes" (formatFiles blocks)
          , section "Commits" (formatCommits blocks)
          , section "Tracked Commands" (formatTrackedCommands (_vccConfig_trackCommands config) blocks)
          , section "User Messages" (formatUserMessages blocks)
          ]
      brief = buildBrief blocks
      parts = filter (not . T.null) [T.intercalate "\n\n" headers, brief]
  in T.intercalate separator parts

separator :: Text
separator = "\n\n---\n\n"

recallNote :: Text
recallNote =
  "Use `VCC_RECALL` to search for prior work, decisions, and context from before this summary. "
    <> "Do not redo work already completed."

section :: Text -> [Text] -> Text
section _ [] = ""
section title items = "[" <> title <> "]\n" <> T.intercalate "\n" (map ("- " <>) items)

-- -- Files And Changes ------------------------------------------------------

formatFiles :: [VccBlock] -> [Text]
formatFiles blocks =
  let calls = [(name, input, outcome) | VbToolCall name input _ outcome <- blocks]
      readFiles = filesFor ["FILE_READ"] calls
      modified = filesFor ["FILE_WRITE", "FILE_PATCH"] calls
      created = filesFor ["FILE_WRITE"] calls
      created' = [p | p <- created, p `notElem` modified]
      mkLine cat ps
        | null ps = Nothing
        | otherwise = Just (cat <> ": " <> capItems 10 ", " (dedupOrder ps))
  in catMaybes [mkLine "Modified" modified, mkLine "Created" created', mkLine "Read" readFiles]
  where
    filesFor names calls =
      [ path
      | (name, input, outcome) <- calls
      , name `elem` names
      , not (maybe False _vccOutcome_error outcome)
      , path <- extractPaths input
      ]

dedupOrder :: Eq a => [a] -> [a]
dedupOrder = foldl' step []
  where
    step acc x
      | x `elem` acc = acc
      | otherwise = acc <> [x]

capItems :: Int -> Text -> [Text] -> Text
capItems limit sep items
  | length items <= limit = T.intercalate sep items
  | otherwise =
      "(+" <> tshow (length items - limit) <> " earlier) "
        <> T.intercalate sep (drop (length items - limit) items)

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
      | key <- ["path", "file_path", "filePath", "file"]
      , Just (String s) <- [KeyMap.lookup (Key.fromText key) o]
      ]
    toList = foldr (:) []
extractPaths _ = []

-- -- Commits -----------------------------------------------------------------

formatCommits :: [VccBlock] -> [Text]
formatCommits blocks =
  takeEndList 8 (dedupCommits (concatMap commitsOf shellCalls))
  where
    shellCalls =
      [ (input, outcome)
      | VbToolCall name input _ outcome <- blocks
      , name == "SHELL_EXEC"
      ]

commitsOf :: (Value, Maybe VccOutcome) -> [Text]
commitsOf (input, outcome) =
  let cmd = jsonStringField "command" input
      subjects = maybe [] commitSubjects cmd
      output = maybe "" _vccOutcome_text outcome
      bracket = firstBracketLine output >>= bracketHash
  in case subjects of
       [] -> []
       (subject : _) ->
         let hash = case bracket of
               Just (hashText, shownSubj)
                 | sameSubject shownSubj subject -> Just hashText
               _ -> Nothing
         in [maybe subject (\h -> h <> ": " <> subject) hash]

sameSubject :: Text -> Text -> Bool
sameSubject a b = T.toLower (T.strip a) == T.toLower (T.strip b)

commitSubjects :: Text -> [Text]
commitSubjects cmd =
  case T.breakOn "git commit" cmd of
    (_, rest) | T.null rest -> []
    (_, rest) ->
      let after = T.drop (T.length "git commit") rest
      in case quotedAfterFlag after of
           Just subject | not (T.null (T.strip subject)) -> [T.strip subject]
           _ -> []

quotedAfterFlag :: Text -> Maybe Text
quotedAfterFlag t =
  let (_, afterM) = T.breakOn "-m" t
  in if T.null afterM
       then Nothing
       else
         let trimmed = T.dropWhile isSpace (T.drop 2 afterM)
         in case T.uncons trimmed of
              Just ('"', body) -> Just (T.takeWhile (/= '"') body)
              Just ('\'', body) -> Just (T.takeWhile (/= '\'') body)
              _ -> Nothing

firstBracketLine :: Text -> Maybe Text
firstBracketLine output =
  case [l | l <- T.lines output, "[" `T.isInfixOf` l, "] " `T.isInfixOf` l] of
    (l : _) -> Just l
    [] -> Nothing

bracketHash :: Text -> Maybe (Text, Text)
bracketHash line =
  let afterOpen = snd (T.breakOn "[" line)
      (inside, closeRest) = T.breakOn "]" (T.drop 1 afterOpen)
  in if T.null afterOpen || T.null closeRest
       then Nothing
       else
         let subject = T.strip (T.drop 1 closeRest)
         in case reverse (T.words inside) of
              (candidate : _) | isHash candidate -> Just (candidate, subject)
              _ -> Nothing

isHash :: Text -> Bool
isHash t =
  let n = T.length t
  in n >= 4 && n <= 40 && T.all isHexDigit t

isHexDigit :: Char -> Bool
isHexDigit c =
  isDigit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

dedupCommits :: [Text] -> [Text]
dedupCommits = foldl' step []
  where
    step acc line
      | line `elem` acc = acc
      | otherwise =
          let bare = bareCommit line
              hasHash = bare /= line
          in if hasHash
               then case break (== bare) acc of
                 (before, _ : rest) -> before <> [line] <> rest
                 _ -> acc <> [line]
               else if any (\x -> bareCommit x == bare) acc
                 then acc
                 else acc <> [line]

bareCommit :: Text -> Text
bareCommit line =
  case T.breakOn ": " line of
    (prefix, rest)
      | not (T.null rest), isHash prefix -> T.drop 2 rest
      | otherwise -> line

-- -- Tracked Commands --------------------------------------------------------

formatTrackedCommands :: [Text] -> [VccBlock] -> [Text]
formatTrackedCommands names blocks
  | null names = []
  | otherwise =
      [ name <> ": " <> capItems 10 " | " (dedupMoveEnd (lookupAll name))
      | name <- names
      , not (null (lookupAll name))
      ]
  where
    commands =
      [ cmd
      | VbToolCall tool input _ _ <- blocks
      , tool == "SHELL_EXEC" || tool == "BIN_EXEC"
      , Just cmd <- [commandOf tool input]
      ]
    lookupAll name = concatMap (invocations name) commands

commandOf :: Text -> Value -> Maybe Text
commandOf "SHELL_EXEC" input = jsonStringField "command" input
commandOf "BIN_EXEC" input =
  case jsonStringField "binary" input of
    Nothing -> Nothing
    Just bin ->
      let args = case input of
            Object o -> case KeyMap.lookup "args" o of
              Just (Array arr) -> [s | String s <- foldr (:) [] arr]
              _ -> []
            _ -> []
      in Just (T.unwords (bin : args))
commandOf _ _ = Nothing

invocations :: Text -> Text -> [Text]
invocations name cmd =
  [ T.take 80 (T.strip seg)
  | seg <- splitSegments cmd
  , matchesName name (T.strip seg)
  ]

splitSegments :: Text -> [Text]
splitSegments = map T.pack . finish . scan Nothing [] [] . T.unpack
  where
    scan _ segs cur [] = (segs, reverse cur)
    scan quote segs cur (c : rest)
      | quote == Just '\\' = scan Nothing segs (c : cur) rest
      | Just q <- quote =
          if c == '\\' && q == '"'
            then scan (Just '\\') segs (c : cur) rest
            else if c == q
              then scan Nothing segs (c : cur) rest
              else scan quote segs (c : cur) rest
      | c == '\\' = scan (Just '\\') segs (c : cur) rest
      | c == '\'' || c == '"' = scan (Just c) segs (c : cur) rest
      | c == '\n' || c == ';' || c == '|' || c == '&' = scan Nothing (reverse cur : segs) [] rest
      | otherwise = scan Nothing segs (c : cur) rest
    finish (segs, lastSeg) = reverse (filter (not . null) (lastSeg : segs))

matchesName :: Text -> Text -> Bool
matchesName name seg =
  let toks = T.words (T.map (\c -> if c == ';' || c == '&' || c == '|' then ' ' else c) seg)
  in check toks
  where
    check [] = False
    check (first : rest)
      | first == name = True
      | isWrapperOrAssignment first = check rest
      | otherwise = False
    isWrapperOrAssignment tok =
      tok `elem` ["sudo", "env", "nohup", "time", "command"]
        || ("=" `T.isInfixOf` tok && not ("=" `T.isPrefixOf` tok))

-- -- User Messages ----------------------------------------------------------

formatUserMessages :: [VccBlock] -> [Text]
formatUserMessages blocks =
  keepNewest 15 [line | VbUser t _ injected <- blocks, not injected, Just line <- [userLine t]]

userLine :: Text -> Maybe Text
userLine t =
  let collapsed = T.unwords (T.words t)
  in case T.uncons collapsed of
       Nothing -> Nothing
       Just ('<', _) -> Nothing
       Just _ -> Just (clipChars 300 collapsed)

keepNewest :: Eq a => Int -> [a] -> [a]
keepNewest n = takeEndList n . dedupMoveEnd

dedupMoveEnd :: Eq a => [a] -> [a]
dedupMoveEnd = foldl' step []
  where
    step acc x = filter (/= x) acc <> [x]

takeEndList :: Int -> [a] -> [a]
takeEndList n xs = drop (max 0 (length xs - n)) xs

-- -- Brief transcript -------------------------------------------------------

buildBrief :: [VccBlock] -> Text
buildBrief blocks =
  capBriefLines 120 (T.intercalate "\n" (concatMap renderBlock blocks))

renderBlock :: VccBlock -> [Text]
renderBlock (VbUser t idx _)
  | T.null (T.strip t) = []
  | otherwise = addRef "[user]" idx (briefText 256 t)
renderBlock (VbAssistant t idx)
  | T.null (T.strip t) = []
  | otherwise = addRef "[assistant]" idx (briefText 240 t)
renderBlock (VbToolCall name input idx _) =
  ["* " <> toolLabel name input <> refOf idx]

addRef :: Text -> Int -> [Text] -> [Text]
addRef header idx body =
  case reverse (T.lines (T.intercalate "\n" body)) of
    [] -> [header <> refOf idx]
    (lastLine : restRev) -> reverse (header : restRev) <> [lastLine <> refOf idx]

refOf :: Int -> Text
refOf idx = " (#" <> tshow idx <> ")"

briefText :: Int -> Text -> [Text]
briefText limit t = [clipChars limit (T.unwords (T.words t))]

toolLabel :: Text -> Value -> Text
toolLabel name input =
  case extractPaths input of
    (p : rest) ->
      name <> " \"" <> p <> "\"" <> if null rest then "" else " +" <> tshow (length rest)
    [] ->
      case firstString ["command", "query", "code"] of
        Just s -> name <> " \"" <> clipChars 120 (T.unwords (T.words s)) <> "\""
        Nothing -> name
  where
    firstString ks =
      case [s | k <- ks, Just s <- [jsonStringField k input]] of
        (s : _) -> Just s
        [] -> Nothing

capBriefLines :: Int -> Text -> Text
capBriefLines maxLines txt =
  let ls = T.lines txt
  in if length ls <= maxLines
       then txt
       else
         let omitted = length ls - maxLines
             kept = drop omitted ls
             firstHeader = [i | (i, l) <- zip [0 ..] kept, "[" `T.isPrefixOf` l]
             clean = case firstHeader of
               (i : _) | i > 0 -> drop i kept
               _ -> kept
             omitted' = length ls - length clean
         in "...(" <> tshow omitted' <> " earlier lines omitted)\n\n" <> T.intercalate "\n" clean

-- ---------------------------------------------------------------------------
-- Merging a previous summary
-- ---------------------------------------------------------------------------

stripRecallNote :: Text -> Text
stripRecallNote txt =
  case T.breakOnEnd separator txt of
    (before, after)
      | "VCC_RECALL" `T.isInfixOf` after ->
          T.stripEnd (T.dropEnd (T.length separator) before)
    _ -> T.stripEnd txt

splitSummary :: Text -> (Text, Text)
splitSummary txt
  | not ("[" `T.isPrefixOf` txt) = ("", T.strip txt)
  | otherwise =
      case T.breakOn separator txt of
        (headPart, rest)
          | T.null rest -> (headPart, "")
          | otherwise -> (headPart, T.strip (T.drop (T.length separator) rest))

sectionOf :: Text -> Text -> Text
sectionOf headPart header =
  let ls = T.lines headPart
  in case lookupIndex ("[" <> header <> "]") ls of
       Nothing -> ""
       Just i ->
         let body = takeWhile (not . T.null . T.strip) (drop (i + 1) ls)
         in T.strip (T.intercalate "\n" (("[" <> header <> "]") : body))

lookupIndex :: Eq a => a -> [a] -> Maybe Int
lookupIndex x xs = case [i | (i, y) <- zip [0 ..] xs, y == x] of
  (i : _) -> Just i
  [] -> Nothing

mergePrevious :: Text -> Text -> Text
mergePrevious prev fresh
  | T.null (T.strip fresh) = prev
  | T.null (T.strip prev) = fresh
  | otherwise =
      let (prevHead, prevBrief) = splitSummary prev
          (freshHead, freshBrief) = splitSummary fresh
          headers =
            filter (not . T.null)
              [ mergeHeader "Files And Changes" prevHead freshHead
              , mergeHeader "Commits" prevHead freshHead
              , mergeHeader "Tracked Commands" prevHead freshHead
              , mergeHeader "User Messages" prevHead freshHead
              ]
          mergedBrief = mergeBrief prevBrief freshBrief
          parts = filter (not . T.null) [T.intercalate "\n\n" headers, mergedBrief]
      in T.intercalate separator parts

mergeBrief :: Text -> Text -> Text
mergeBrief prev fresh
  | T.null prev = fresh
  | T.null fresh = prev
  | otherwise = capBriefLines 120 (prev <> "\n\n" <> fresh)

mergeHeader :: Text -> Text -> Text -> Text
mergeHeader header prevHead freshHead =
  let prev = sectionOf prevHead header
      fresh = sectionOf freshHead header
  in case header of
       "Files And Changes" ->
         let merged = mergeCategorized ["Modified", "Created", "Read"] prev fresh ","
             modified = Map.findWithDefault [] "Modified" merged
             created = [p | p <- Map.findWithDefault [] "Created" merged, p `notElem` modified]
             cats =
               [ ("Modified", modified)
               , ("Created", created)
               , ("Read", Map.findWithDefault [] "Read" merged)
               ]
             linesOut =
               [ "- " <> cat <> ": " <> capItems 10 ", " (dedupOrder items)
               | (cat, items) <- cats
               , not (null items)
               ]
         in if null linesOut then "" else "[Files And Changes]\n" <> T.intercalate "\n" linesOut
       "Tracked Commands" ->
         let cats = dedupOrder (categoryNames prev <> categoryNames fresh)
             merged = mergeCategorized cats prev fresh " | "
             linesOut =
               [ "- " <> cat <> ": " <> capItems 10 " | " (dedupOrder items)
               | (cat, items) <- Map.toList merged
               , not (null items)
               ]
         in if null linesOut then "" else "[Tracked Commands]\n" <> T.intercalate "\n" linesOut
       "User Messages" ->
         let linesOut = keepNewest 15 (cleanLines prev <> cleanLines fresh)
         in if null linesOut then "" else "[User Messages]\n" <> T.intercalate "\n" linesOut
       "Commits" ->
         let linesOut = takeEndList 8 (dedupCommits (cleanLines prev <> cleanLines fresh))
         in if null linesOut then "" else "[Commits]\n" <> T.intercalate "\n" linesOut
       _ -> ""

categoryNames :: Text -> [Text]
categoryNames txt =
  [ T.strip prefix
  | l <- T.lines txt
  , "- " `T.isPrefixOf` l
  , let afterDash = T.drop 2 l
  , ":" `T.isInfixOf` afterDash
  , let prefix = fst (T.breakOn ":" afterDash)
  ]

mergeCategorized :: [Text] -> Text -> Text -> Text -> Map Text [Text]
mergeCategorized cats prev fresh sep =
  foldl' addText initial [prev, fresh]
  where
    initial = Map.fromList [(c, []) | c <- cats]
    addText acc txt = foldl' (addLine sep) acc (T.lines txt)
    addLine s acc l =
      case [c | c <- cats, ("- " <> c <> ": ") `T.isPrefixOf` l] of
        (cat : _) ->
          let rest = T.drop (T.length ("- " <> cat <> ": ")) l
              items = map T.strip (T.splitOn s (stripCapMarker rest))
              items' = [i | i <- items, not (T.null i)]
          in Map.update (\old -> Just (dedupMoveEnd (old <> items'))) cat acc
        [] -> acc

stripCapMarker :: Text -> Text
stripCapMarker t =
  case T.stripPrefix "(+" t of
    Nothing -> t
    Just rest ->
      let (_, after) = T.breakOn ") " rest
      in if T.null after then t else T.strip (T.drop 2 after)

cleanLines :: Text -> [Text]
cleanLines txt =
  [ l
  | l <- T.lines txt
  , "- " `T.isPrefixOf` l
  , not ("<skill" `T.isInfixOf` l)
  ]

-- ---------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------

jsonStringField :: Text -> Value -> Maybe Text
jsonStringField key (Object o) =
  case KeyMap.lookup (Key.fromText key) o of
    Just (String s) -> Just s
    _ -> Nothing
jsonStringField _ _ = Nothing

clipChars :: Int -> Text -> Text
clipChars n t
  | T.length t <= n = t
  | otherwise =
      let cut = T.take n t
      in case T.breakOnEnd " " cut of
           ("", _) -> cut
           (prefix, _) | T.length (T.strip prefix) > n * 6 `div` 10 -> T.stripEnd prefix
           _ -> cut

tshow :: Show a => a -> Text
tshow = T.pack . show
