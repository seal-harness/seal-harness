{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.LastRender
  ( lastHelp
  , isLastHelpArg
  , LastArgs (..)
  , LastError (..)
  , parseLastArgs
  , renderLastError
  , EntryFacts (..)
  , ToolName (..)
  , extractEntry
  , safeOpLabel
  , isLegacyPayload
  , ToolState (..)
  , ToolOutcome (..)
  , AssistantItem (..)
  , assistantItems
  , TabHeading (..)
  , PendingQuestion (..)
  , LastView (..)
  , ResolveInput (..)
  , resolveLast
  , viewTag
  , renderedTools
  , mostRecentToolLine
  , renderLast
  , quoteBody
  , singleLine
  ) where

import Data.Char (isDigit)
import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V

import Seal.Channels.Chat.Class (QuestionOption (..))
import Seal.Channels.Chat.ToolRender (opEmoji)
import Seal.Gateway.Types.Tab
  ( TabIndex, tabIndexFromText, tabIndexToText )

data LastArgs = LastArgs
  { laTab   :: Maybe TabIndex
  , laCount :: Int
  } deriving stock (Eq, Show)

data LastError
  = LENoSuchTab Text
  | LEBadCount Text
  | LENoSession Text
  | LENoCurrentTab
  | LETabs
  | LETranscript Text
  | LEQuestions Text
  deriving stock (Eq, Show)

parseLastArgs :: Text -> Either LastError LastArgs
parseLastArgs raw =
  case T.words (T.strip raw) of
    [] -> Right (LastArgs Nothing 1)
    [tabTok] -> LastArgs <$> (Just <$> tabOf tabTok) <*> pure 1
    (tabTok : countTok : _) ->
      LastArgs <$> (Just <$> tabOf tabTok) <*> countOf countTok
  where
    tabOf tok = either (const (Left (LENoSuchTab tok))) Right (tabIndexFromText tok)

    countOf tok
      | T.null t || not (T.all isDigit t) = Left (LEBadCount tok)
      | otherwise = Right (clamp (T.foldl' step 0 t))
      where
        t = T.strip tok
        step acc c = acc * 10 + (fromEnum c - fromEnum '0')

clamp :: Int -> Int
clamp = max 1 . min 5

isLastHelpArg :: Text -> Bool
isLastHelpArg raw = T.strip raw `elem` ["-h", "--help"]

lastHelp :: Text
lastHelp = T.unlines
  [ "Show a tab's last message without switching to it"
  , ""
  , "Usage: /last [tab] [n]"
  , ""
  , "  tab     A tab (0-9a-z, or two chars with a digit). Defaults to the tab"
  , "          you are on."
  , "  n       How many messages, 1-5. Defaults to 1."
  , ""
  , "The first argument is always the tab, so /last 3 means tab 3, not"
  , "three messages."
  , ""
  , "/last never changes the tab you are focused on."
  , ""
  , "If the tab is waiting on a question, /last shows it. Answer it with"
  , "/N <answer> - for example /b 1 or /b yes - which goes to that tab"
  , "without switching to it."
  , ""
  , "Options:"
  , "  -h, --help  Show this help"
  ]

-- | Render an error for display on the channel.
--
-- The four strings the requirements specify are used verbatim; errors the
-- requirements do not cover follow the same @last failed:@ shape as the
-- existing @focus failed:@ / @inject failed:@ / @tab list failed:@ family.
renderLastError :: LastError -> Text
renderLastError err = case err of
  LENoSuchTab t   -> "last failed: no such tab " <> singleLine t <> " \8212 /tab list"
  LEBadCount t    -> "last failed: \"" <> singleLine t
                     <> "\" isn't a number \8212 use /last <tab> 1-5"
  LENoSession t   -> "last failed: tab " <> t
                     <> " has no session (harness tab)"
  LENoCurrentTab  -> "last failed: no current tab"
  LETabs          -> "last failed: couldn't read the tab list \8212 try again in a moment"
  LETranscript t  -> "last failed: couldn't read tab " <> t
                     <> "'s transcript \8212 try again in a moment"
  LEQuestions t   -> "last failed: couldn't read tab " <> t
                     <> "'s question \8212 try again in a moment"

singleLine :: Text -> Text
singleLine t =
  let flattened = T.unwords (T.words (T.map newlineToSpace t))
  in if T.length flattened > 16
       then T.take 16 flattened <> "\8230"
       else flattened
  where
    newlineToSpace c = if c == '\n' || c == '\r' || c == '\t' then ' ' else c

data ToolName = ToolName
  { tnId   :: Text
  , tnName :: Maybe Text
  } deriving stock (Eq)

data EntryFacts = EntryFacts
  { lefText    :: Text
  , lefTools   :: [ToolName]
  , lefResults :: [(Text, Bool)]
  , lefLegacy  :: Bool
  } deriving stock (Eq)

safeOpLabel :: Text -> Maybe Text
safeOpLabel t
  | T.null t = Nothing
  | T.length t > 32 = Nothing
  | otherwise =
      let (h, rest) = T.splitAt 1 t
      in if T.all isUpperish h && T.all isNameChar rest then Just t else Nothing
  where
    isUpperish c = c >= 'A' && c <= 'Z'
    isNameChar c = isUpperish c || (c >= '0' && c <= '9') || c == '_'

extractEntry :: Value -> EntryFacts
extractEntry val =
  case val of
    Object o ->
      let dir = strField "direction" o
          payload = fromMaybe Null (KeyMap.lookup (Key.fromText "payload") o)
          legacy = isLegacyPayload val
      in case dir of
           Just "response" -> EntryFacts
             { lefText = textOf payload
             , lefTools = toolsOf payload
             , lefResults = []
             , lefLegacy = legacy
             }
           Just "request" -> EntryFacts "" [] (resultsOf payload) legacy
           _ -> EntryFacts "" [] [] legacy
    _ -> EntryFacts "" [] [] False

isLegacyPayload :: Value -> Bool
isLegacyPayload val = case val of
  Object o -> case KeyMap.lookup (Key.fromText "payload") o of
    Just (Object p) ->
      not (KeyMap.member (Key.fromText "content") p)
        && not (KeyMap.member (Key.fromText "messages") p)
    _ -> False
  _ -> False

textOf :: Value -> Text
textOf payload = case blockArray payload of
  Just blocks -> T.intercalate "\n\n"
    [ t | b <- blocks, blockType b == Just "text"
        , Just t <- [strField "text" =<< asObject b] ]
  Nothing -> ""

toolsOf :: Value -> [ToolName]
toolsOf payload = case blockArray payload of
  Just blocks ->
    [ ToolName (fromMaybe "" tid) (safeOpLabel raw)
    | b <- blocks
    , blockType b == Just "tool_use"
    , Object bo <- [b]
    , let raw = fromMaybe "" (strField "name" bo)
    , let tid = strField "id" bo
    ]
  Nothing -> []

resultsOf :: Value -> [(Text, Bool)]
resultsOf payload =
  case KeyMap.lookup (Key.fromText "messages") =<< asObject payload of
    Just (Array msgs) -> concatMap fromMessage (V.toList msgs)
    _ -> []
  where
    fromMessage (Object m) = case KeyMap.lookup (Key.fromText "content") m of
      Just (Array blocks) -> mapMaybe fromBlock (V.toList blocks)
      _ -> []
    fromMessage _ = []
    fromBlock (Object b)
      | blockType (Object b) == Just "tool_result"
      , Just tid <- strField "tool_use_id" b =
          Just (tid, fromMaybe False (boolField "is_error" b))
      | otherwise = Nothing
    fromBlock _ = Nothing

blockArray :: Value -> Maybe [Value]
blockArray payload = case KeyMap.lookup (Key.fromText "content") =<< asObject payload of
  Just (Array arr) -> Just (V.toList arr)
  _ -> Nothing

blockType :: Value -> Maybe Text
blockType b = strField "type" =<< asObject b

asObject :: Value -> Maybe (KeyMap.KeyMap Value)
asObject (Object o) = Just o
asObject _ = Nothing

strField :: Text -> KeyMap.KeyMap Value -> Maybe Text
strField k o = case KeyMap.lookup (Key.fromText k) o of
  Just (String t) -> Just t
  _ -> Nothing

boolField :: Text -> KeyMap.KeyMap Value -> Maybe Bool
boolField k o = case KeyMap.lookup (Key.fromText k) o of
  Just (Bool b) -> Just b
  _ -> Nothing

data ToolState = LtsOk | LtsFailed | LtsUnfinished
  deriving stock (Eq, Show)

data ToolOutcome = ToolOutcome
  { lsaName  :: Maybe Text
  , lsaState :: !ToolState
  } deriving stock (Eq)

data AssistantItem
  = LriText Text
  | LriToolOnly ToolOutcome
  deriving stock (Eq)

assistantItems :: [Value] -> [AssistantItem]
assistantItems entries = mapMaybe toItem facts
  where
    facts = map extractEntry entries
    results = concatMap lefResults facts

    toItem f
      | not (T.null (lefText f)) = Just (LriText (lefText f))
      | (t : _) <- lefTools f = Just (LriToolOnly (outcome t))
      | otherwise = Nothing

    outcome t = ToolOutcome (tnName t) (stateOf (tnId t))
    stateOf tid = case lookup tid results of
      Just True  -> LtsFailed
      Just False -> LtsOk
      Nothing    -> LtsUnfinished

data TabHeading = TabHeading
  { lthIndex :: TabIndex
  , lthTitle :: Maybe Text
  } deriving stock (Eq)

data PendingQuestion = PendingQuestion
  { lqText    :: Text
  , lqOptions :: [QuestionOption]
  } deriving stock (Eq)

data LastView
  = LastMessages TabHeading [AssistantItem]
  | LastQuestion TabHeading PendingQuestion
  | LastWorking  TabHeading (Maybe ToolOutcome)
  | LastEmpty    TabHeading
  deriving stock (Eq)

data ResolveInput = ResolveInput
  { lriHeading   :: TabHeading
  , lriItems     :: [AssistantItem]
  , lriThinking  :: Bool
  , lriQuestion  :: Maybe PendingQuestion
  , lriCount     :: Int
  , lriLegacy    :: Bool
  } deriving stock (Eq)

resolveLast :: ResolveInput -> LastView
resolveLast ri
  | Just q <- lriQuestion ri = LastQuestion (lriHeading ri) q
  | lriLegacy ri, null (lriItems ri) = LastEmpty (lriHeading ri)
  | lriThinking ri =
      LastWorking (lriHeading ri) (lastCompleted (lriItems ri))
  | not (null (lriItems ri)) =
      LastMessages (lriHeading ri) (takeLast (lriCount ri) (lriItems ri))
  | otherwise = LastEmpty (lriHeading ri)
  where
    lastCompleted items =
      case [ o | LriToolOnly o <- items, lsaState o /= LtsUnfinished ] of
        [] -> Nothing
        os -> Just (last os)

takeLast :: Int -> [AssistantItem] -> [AssistantItem]
takeLast n xs = drop (max 0 (length xs - n)) xs

viewTag :: LastView -> Text
viewTag v = case v of
  LastMessages {} -> "messages"
  LastQuestion {} -> "question"
  LastWorking {}  -> "working"
  LastEmpty {}    -> "empty"

renderedTools :: LastView -> [Text]
renderedTools v = case v of
  LastMessages _ items -> [ toolLine o | LriToolOnly o <- items ]
  LastWorking _ (Just o) -> [ toolLine o ]
  LastWorking _ Nothing -> []
  LastQuestion {} -> []
  LastEmpty {} -> []

mostRecentToolLine :: [AssistantItem] -> Maybe Text
mostRecentToolLine items = case [ o | LriToolOnly o <- items ] of
  [] -> Nothing
  os -> Just (toolLine (last os))

toolLine :: ToolOutcome -> Text
toolLine o =
  opEmoji nameText <> " " <> nameText <> suffix
  where
    nameText = fromMaybe "(unknown opcode)" (lsaName o)
    suffix = case lsaState o of
      LtsOk         -> ""
      LtsFailed     -> " (failed)"
      LtsUnfinished -> " (no result)"

renderLast :: LastView -> Text
renderLast view = case view of
  LastEmpty h -> heading h <> " \8212 no messages yet."
  LastMessages h [] -> renderLast (LastEmpty h)
  LastMessages h items ->
    heading h <> " \8212 " <> countLabel (length items) <> ":\n\n"
      <> renderItems (lthIndex h) items <> hintFor (lthIndex h) (length items) items
  LastWorking h mt ->
    heading h <> " \8212 still working:\n\n"
      <> maybe "no tools have completed yet" (\o -> "last completed: " <> toolLine o) mt
  LastQuestion h q ->
    heading h <> " \8212 waiting on your answer:\n\n"
      <> quoteBody (formatQ q) <> "\n\n" <> answerFooter (lthIndex h) q
  where
    formatQ q = case lqOptions q of
      [] -> lqText q
      os -> lqText q <> "\n\n"
              <> T.intercalate "\n" (zipWith optLine [1 :: Int ..] os)
    optLine n (QuestionOption lbl desc)
      | T.null desc = T.pack (show n) <> ") " <> lbl
      | otherwise   = T.pack (show n) <> ") " <> lbl <> " \8212 " <> desc

heading :: TabHeading -> Text
heading h =
  "\128212 Tab " <> tabIndexToText (lthIndex h) <> titlePart
  where
    titlePart = case lthTitle h of
      Just t | not (T.null (T.strip t)) -> " (" <> t <> ")"
      _ -> ""

countLabel :: Int -> Text
countLabel 1 = "last message"
countLabel n = "last " <> T.pack (show n) <> " messages"

renderItems :: TabIndex -> [AssistantItem] -> Text
renderItems idx items = T.intercalate "\n\n" (map renderItem items)
  where
    prefix = if length items > 1 then tabIndexToText idx <> ": " else ""
    renderItem item = prefix <> case item of
      LriText t -> t
      LriToolOnly o -> toolLine o <> " \8212 no reply text."

hintFor :: TabIndex -> Int -> [AssistantItem] -> Text
hintFor idx n items
  | any isText items = ""
  | n >= 5 = " /b to switch to that tab."
  | otherwise = " /last " <> tabIndexToText idx <> " 5 for more."
  where
    isText (LriText _) = True
    isText _ = False

quoteBody :: Text -> Text
quoteBody t =
  T.intercalate "\n"
    [ if T.null l then ">" else "> " <> l | l <- T.lines (normalizeNewlines t) ]

normalizeNewlines :: Text -> Text
normalizeNewlines = T.map other . T.replace "\r\n" "\n"
  where
    other '\r' = '\n'
    other '\x85' = '\n'
    other '\x2028' = '\n'
    other '\x2029' = '\n'
    other c = c

answerFooter :: TabIndex -> PendingQuestion -> Text
answerFooter idx q = case lqOptions q of
  [] -> "Answer with /" <> c <> " <your answer>."
  _  -> "Answer with /" <> c <> " 1 or /" <> c <> " <your answer>."
  where
    c = tabIndexToText idx
