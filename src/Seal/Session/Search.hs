{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Search
  (
    SearchQuery (..)
  , AuthorFilter (..)
  , Author (..)
  , Hit (..)
  , SessionHits (..)
  , defaultSearchQuery
  , snippetText
  , searchTranscriptDir
  , searchBatchSize
  , keeps
  , SessionSearchBackend (..)
  , inMemorySessionSearchBackend
  , ripgrepSessionSearchBackend
  , engramSessionSearchBackend
  , resolveSessionSearchBackend
  , firstMatchingText
  ) where

import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.Foldable (find, for_)
import Data.Maybe (isNothing, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (OnDecodeError)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath (takeBaseName, takeDirectory, (</>))
import System.IO (hClose)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  , withCreateProcess )

import Seal.Agent.Injection
  ( Author (..), MessageContext (..), classifyMessage )
import Seal.Config.Paths
  ( SealPaths, resolveChildSessionPath, sessionConversationIndexPath
  , sessionConversationPath, sessionDir, sessionsRoot )
import Seal.Core.Types (OpName (..), SessionId, ToolCallId, mkSessionId)
import Seal.ISA.Registry (secretOpcodes)
import Seal.Memory.Embedding (EmbeddingBackend (..))
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..) )
import Seal.Attachment
  ( AttachmentKind (..), AttachmentRef (..), attachmentNote
  , uploadRelPath )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Transcript.ConvIndex
  ( convLineCount, ensureIndex, readConvIndexed, readConvLines )

data AuthorFilter = FilterUser | FilterAssistant | FilterAny
  deriving stock (Eq, Show)

data SearchQuery = SearchQuery
  { sqText :: !Text
  , sqAuthor :: !AuthorFilter
  , sqMaxSnippets :: !Int
  , sqSnippetWidth :: !Int
  , sqDescription :: !(Maybe Text)
  , sqFirstMessageHarness :: !Bool
  } deriving stock (Eq, Show)

defaultSearchQuery :: Text -> SearchQuery
defaultSearchQuery t = SearchQuery
  { sqText = T.strip t
  , sqAuthor = FilterAny
  , sqMaxSnippets = 3
  , sqSnippetWidth = 120
  , sqDescription = Nothing
  , sqFirstMessageHarness = False
  }

data Hit = Hit
  { hitIndex :: !Int
  , hitAuthor :: !Author
  , hitSnippet :: !Text
  } deriving stock (Eq, Show)

data SessionHits = SessionHits
  { shHits :: ![Hit]
  , shTotal :: !Int
  , shDescOnly :: !Bool
  , shUnreadable :: !Bool
    -- ^ The transcript could not be read, so the caller must not report
    -- "no match" as fact.
  , shOtherAuthor :: !Int
  } deriving stock (Eq, Show)

emptyHits :: SessionHits
emptyHits = SessionHits
  { shHits = [], shTotal = 0, shDescOnly = False, shUnreadable = False
  , shOtherAuthor = 0 }

snippetText :: ContentBlock -> Text
snippetText (CbText t) = t
snippetText (CbThinking t) = "[thinking] " <> t
snippetText (CbToolUse { cbName = OpName n }) = "[tool call: " <> n <> "]"
snippetText (CbToolResult { cbParts = parts, cbIsError = isErr }) =
  let label = if isErr then "[tool error]" else "[tool result]"
      content = T.intercalate "\n" [t | TrpText t <- parts]
  in if T.null content then label else label <> " " <> content
-- Attachments render by name and path only: the FILE CONTENTS are never
-- part of the match surface, for the same reason cbInput is not — an
-- attachment is user data, and search must not become an oracle over it.
snippetText (CbAttachment { cbAttachment = ref }) = case _attachmentRef_kind ref of
  KindImage -> "[attached image: " <> uploadRelPath (_attachmentRef_file ref) <> "]"
  KindFile -> attachmentNote ref

searchBatchSize :: Int
searchBatchSize = 500

searchTranscriptDir :: SearchQuery -> FilePath -> IO (Either Text SessionHits)
searchTranscriptDir sq dir
  | T.null (sqText sq) = pure (Right emptyHits)
  | otherwise = do
      let convPath = dir </> "conversation.jsonl"
          idxPath = dir </> "conversation.idx"
      exists <- doesFileExist convPath
      if not exists
        then pure (Right (describeOnly sq emptyHits))
        else do
          eIdx <- ensureIndex convPath idxPath
          case eIdx of
            Left _ -> pure (Right (describeOnly sq emptyHits { shUnreadable = True }))
            Right () -> do
              total <- convLineCount idxPath
              acc <- go sq convPath idxPath 0 total emptyAcc
              pure (Right (finish sq acc))

go :: SearchQuery -> FilePath -> FilePath -> Int -> Int -> Acc -> IO Acc
go sq convPath idxPath start total acc
  | start >= total = pure acc
  | otherwise = do
      let end = min (start + searchBatchSize) total
      eLines <- readConvIndexed convPath idxPath start end
      case eLines of
        Left _ -> pure acc { accUnreadable = True }
        Right pairs -> do
          let decoded = [ (i, m) | (i, v) <- pairs
                                 , A.Success m <- [A.fromJSON v] ]
              acc' = foldl (stepMessage sq) acc decoded
          go sq convPath idxPath end total acc'

data Acc = Acc
  { accSecretIds :: !(Set ToolCallId)
  , accSeenUser :: !Bool
  , accHits :: ![Hit]
  , accTotal :: !Int
  , accOther :: !Int
  , accUnreadable :: !Bool
  }

emptyAcc :: Acc
emptyAcc = Acc Set.empty False [] 0 0 False

stepMessage :: SearchQuery -> Acc -> (Int, Message) -> Acc
stepMessage sq acc (lineNo, msg) =
  let isFirstUser = msgRole msg == User && not (accSeenUser acc)
      seenUser' = accSeenUser acc || msgRole msg == User
      msgSecretIds = Set.fromList
        [ tcid | CbToolUse tcid name _ <- msgContent msg
               , name `Set.member` secretOpcodes ]
      secretIds' = accSecretIds acc <> msgSecretIds
      redacted = redactWith secretIds' msg
      ctx = MessageContext
        { mcFirstMessageHarness = sqFirstMessageHarness sq && isFirstUser }
      classified = classifyMessage ctx redacted
      qLower = matchText sq
      matching = [ (a, b) | (a, b) <- classified
                          , qLower `T.isInfixOf` T.toCaseFold (snippetText b) ]
      admitted = [ (a, b) | (a, b) <- matching, authorAdmits (sqAuthor sq) a ]
      rejected = if null admitted && not (null matching) then 1 else 0
  in case admitted of
       ((a, b) : _) ->
         let hit = Hit lineNo a (boundSnippet (sqSnippetWidth sq) (snippetText b))
             shown = if length (accHits acc) < sqMaxSnippets sq
                       then hit : accHits acc
                       else accHits acc
         in acc { accSecretIds = secretIds', accSeenUser = seenUser'
                , accHits = shown, accTotal = accTotal acc + 1
                , accOther = accOther acc + rejected }
       [] ->
         acc { accSecretIds = secretIds', accSeenUser = seenUser'
             , accOther = accOther acc + rejected }

finish :: SearchQuery -> Acc -> SessionHits
finish sq acc =
  let hits = reverse (accHits acc)
      base = SessionHits
        { shHits = hits
        , shTotal = accTotal acc
        , shDescOnly = False
        , shUnreadable = accUnreadable acc
        , shOtherAuthor = accOther acc
        }
  in describeOnly sq base

describeOnly :: SearchQuery -> SessionHits -> SessionHits
describeOnly sq h
  | sqAuthor sq /= FilterAny = h
  | shTotal h > 0 = h
  | otherwise =
      case sqDescription sq of
        Just d | matchText sq `T.isInfixOf` T.toCaseFold d -> h { shDescOnly = True }
        _ -> h

matchText :: SearchQuery -> Text
matchText = T.toCaseFold . sqText

authorAdmits :: AuthorFilter -> Author -> Bool
authorAdmits FilterUser AuthorUser = True
authorAdmits FilterAssistant AuthorAssistant = True
authorAdmits FilterAny _ = True
authorAdmits _ _ = False

boundSnippet :: Int -> Text -> Text
boundSnippet width t
  | T.length t <= width = t
  | otherwise = T.take width t <> "\x2026"

redactWith :: Set ToolCallId -> Message -> Message
redactWith ids m = m { msgContent = map redactBlock (msgContent m) }
  where
    redactBlock (CbToolResult tcid parts isErr)
      | tcid `Set.member` ids = CbToolResult tcid (map redactPart parts) isErr
      | otherwise = CbToolResult tcid parts isErr
    redactBlock b = b
    redactPart (TrpText t) | not (T.null t) = TrpText "<redacted:secret>"
    redactPart p = p

data SessionSearchBackend = SessionSearchBackend
  { ssbSearch :: SealPaths -> [SessionMeta] -> SearchQuery
              -> IO (Either Text [(SessionId, SessionHits)])
  , ssbBackendName :: Text
  }

inMemorySessionSearchBackend :: SessionSearchBackend
inMemorySessionSearchBackend = SessionSearchBackend
  { ssbSearch = inMemorySearch
  , ssbBackendName = "in-memory"
  }

inMemorySearch
  :: SealPaths -> [SessionMeta] -> SearchQuery
  -> IO (Either Text [(SessionId, SessionHits)])
inMemorySearch paths metas sq = do
  rs <- mapM (\m -> do
                dir <- sessionSearchDir paths m
                (,) (smId m) <$> searchTranscriptDir (perSessionQuery m sq) dir)
             metas
  let pairs = [ (sid, h) | (sid, Right h) <- rs, keeps h ]
  pure (Right pairs)

perSessionQuery :: SessionMeta -> SearchQuery -> SearchQuery
perSessionQuery m sq =
  sq { sqDescription = smDescription m
     , sqFirstMessageHarness =
         sqFirstMessageHarness sq || smChannel m `elem` ["agent", "cron"]
     }

-- | Should this session survive §6.2 step 5's drop?
--
-- The base rule is "a message matched, or only the description did". Two
-- carve-outs are load-bearing, because both counts are built from sessions
-- that render NO row:
--
-- * a session retained /solely/ by 'shOtherAuthor' feeds the cross-filter
--   hint. Dropping it here would compute that count from sessions already
--   discarded — it would always read zero.
-- * an 'shUnreadable' session feeds the "could not be read — index corrupt"
--   footer. It renders no row, but the caller must not silently omit a
--   session it failed to search, or the operator reads the absence as
--   "nothing matched there".
keeps :: SessionHits -> Bool
keeps h =
  shTotal h > 0 || shDescOnly h || shOtherAuthor h > 0 || shUnreadable h

firstMatchingText :: SealPaths -> SessionId -> Text -> IO (Maybe Text)
firstMatchingText paths sid query
  | T.null qLower = pure Nothing
  | otherwise = scanTranscript paths sid (find (T.isInfixOf qLower . T.toCaseFold))
  where
    qLower = T.toCaseFold (T.strip query)

scanTranscript :: SealPaths -> SessionId -> ([Text] -> Maybe Text) -> IO (Maybe Text)
scanTranscript paths sid pick = do
  let convPath = sessionConversationPath paths sid
      idxPath  = sessionConversationIndexPath paths sid
  exists <- doesFileExist convPath
  if not exists
    then pure Nothing
    else do
      _ <- ensureIndex convPath idxPath
      totalLines <- convLineCount idxPath
      searchBatch convPath idxPath pick 0 totalLines

searchBatch :: FilePath -> FilePath -> ([Text] -> Maybe Text) -> Int -> Int -> IO (Maybe Text)
searchBatch convPath idxPath pick start total
  | start >= total = pure Nothing
  | otherwise = do
      let end = min (start + 500) total
      eMsgs <- readConvLines convPath idxPath start end
      let msgs = case eMsgs of Right ms -> ms; Left _ -> []
          rendered = concatMap renderMsgForSearch msgs
      case pick rendered of
        Just snip -> pure (Just snip)
        Nothing   -> searchBatch convPath idxPath pick end total

renderMsgForSearch :: Message -> [Text]
renderMsgForSearch msg =
  let roleStr = case msgRole msg of
        User      -> "User"
        Assistant -> "Assistant"
      blockText (CbText t)          = [t]
      blockText (CbThinking t)      = ["[thinking] " <> t]
      blockText (CbToolUse{cbName = OpName n}) = ["[tool call: " <> n <> "]"]
      blockText (CbAttachment{cbAttachment = ref}) = ["[attachment] " <> _attachmentRef_name ref]
      blockText (CbToolResult{cbParts = parts, cbIsError = isErr}) =
        let label = if isErr then "[tool error]" else "[tool result]"
            content = T.intercalate "\n" [t | TrpText t <- parts]
        in [if T.null content then label else label <> " " <> content]
  in [roleStr] <> concatMap blockText (msgContent msg)

ripgrepSessionSearchBackend :: SessionSearchBackend
ripgrepSessionSearchBackend = SessionSearchBackend
  { ssbSearch = ripgrepSearch
  , ssbBackendName = "ripgrep"
  }

ripgrepSearch
  :: SealPaths -> [SessionMeta] -> SearchQuery
  -> IO (Either Text [(SessionId, SessionHits)])
ripgrepSearch paths metas sq
  | T.null (sqText sq) || not (T.all isAscii (sqText sq)) =
      inMemorySearch paths metas sq
  | otherwise = do
      let qStr = T.unpack (sqText sq)
          root = sessionsRoot paths
      exists <- doesDirectoryExist root
      if not exists
        then pure (Right [])
        else do
          eFiles <- tryRg ["-i", "-l", "--", qStr, root]
          case eFiles of
            Left _ -> inMemorySearch paths metas sq
            Right out -> do
              let matching = Set.fromList
                    (mapMaybe pathToSessionId (T.lines (TE.decodeUtf8With lenient out)))
                  descCandidates =
                    [ m | m <- metas
                        , maybe False (T.isInfixOf (matchText sq) . T.toCaseFold)
                            (smDescription m) ]
                  named = [ m | m <- metas, smId m `Set.member` matching ]
                  candidates = named <> [ m | m <- descCandidates, m `notElem` named ]
              inMemorySearch paths candidates sq
  where
    isAscii c = c < '\x80'

tryRg :: [String] -> IO (Either Text BS.ByteString)
tryRg args = do
  let cp = (proc "rg" args)
        { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe }
  withCreateProcess cp $ \mIn mOut mErr ph -> do
    for_ mIn hClose
    case (mOut, mErr) of
      (Just out, Just _err) -> do
        outBs <- BS.hGetContents out
        let !_ = BS.length outBs
        ec <- waitForProcess ph
        case ec of
          ExitSuccess   -> pure (Right outBs)
          ExitFailure 1 -> pure (Right outBs)
          ExitFailure _ -> pure (Left "rg failed")
      _ -> do
        _ <- waitForProcess ph
        pure (Left "rg: missing handles")

pathToSessionId :: Text -> Maybe SessionId
pathToSessionId filePath =
  let dir = takeDirectory (T.unpack filePath)
      sidText = T.pack (takeBaseName dir)
  in either (const Nothing) Just (mkSessionId sidText)

engramSessionSearchBackend :: SessionSearchBackend
engramSessionSearchBackend = SessionSearchBackend
  { ssbSearch = inMemorySearch
  , ssbBackendName = "engram"
  }

resolveSessionSearchBackend
  :: EmbeddingBackend
  -> SealPaths
  -> (FilePath -> IO (Maybe FilePath))
  -> IO SessionSearchBackend
resolveSessionSearchBackend embedding _paths findBin =
  if ebBackendName embedding == "engram"
    then pure engramSessionSearchBackend
    else do
      mRg <- findBin "rg"
      case mRg of
        Just _  -> pure ripgrepSessionSearchBackend
        Nothing -> pure inMemorySessionSearchBackend

sessionSearchDir :: SealPaths -> SessionMeta -> IO FilePath
sessionSearchDir paths m = do
  let topLevel = sessionDir paths (smId m)
  exists <- doesFileExist (topLevel </> "conversation.jsonl")
  if exists || isNothing (smParent m)
    then pure topLevel
    else do
      mChild <- resolveChildSessionPath paths (smId m)
      pure (maybe topLevel snd mChild)

lenient :: OnDecodeError
lenient _ _ = Nothing
