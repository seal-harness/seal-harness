{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The operator-configured transform chain applied to a logged tool output
-- before it is shown to the model.
module Seal.Tools.OutputTransform
  ( Processor (..)
  , TransformConfig (..)
  , defaultTransform
  , defaultProcessorTimeoutMicros
  , StageInput (..)
  , applyTransform
  , applyTransformWithTimeout
  , capText
  , runAgrSummary
  , transformMarker
  , transformConfigCodec
  , processorBiMap
  , preprocessToolOutputToml
  , restoreToolOutputToml
  ) where

import Control.Concurrent.Async (Async, wait, withAsync)
import Control.Exception (IOException, catch)
import Control.Monad (foldM, unless)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import System.Exit (ExitCode (..))
import System.FilePath (takeFileName)
import System.IO (Handle, IOMode (ReadMode), hClose, withBinaryFile)
import System.Process
  ( CreateProcess (..), ProcessHandle, StdStream (..), proc, waitForProcess )
import System.Timeout (timeout)
import Toml qualified
import Toml.Codec.BiMap (BiMap (..), TomlBiMap, TomlBiMapError (..))
import Toml.Type.AnyValue (AnyValue (..))
import Toml.Type.Value qualified as TV

import Seal.Tools.Exec.Proc (withManagedProcess)

data Processor
  = PTruncate
  | PAgr
  | PCommand [Text]
  | PUnknown Text
  deriving stock (Eq, Show)

newtype TransformConfig = TransformConfig
  { tcProcessors :: [Processor]
  } deriving stock (Eq, Show)

defaultTransform :: TransformConfig
defaultTransform = TransformConfig [PTruncate]

defaultProcessorTimeoutMicros :: Int
defaultProcessorTimeoutMicros = 30_000_000

data StageInput
  = FromFile FilePath Integer
  | FromText Text
  deriving stock (Eq, Show)

data CommandInput
  = InputNone
  | InputFile FilePath
  | InputText Text

applyTransform
  :: TransformConfig
  -> Int
  -> FilePath
  -> Integer
  -> IO Text
applyTransform = applyTransformWithTimeout defaultProcessorTimeoutMicros

applyTransformWithTimeout
  :: Int
  -> TransformConfig
  -> Int
  -> FilePath
  -> Integer
  -> IO Text
applyTransformWithTimeout procTimeout cfg cap path size = do
  let name = T.pack (takeFileName path)
  final <- foldM (step procTimeout cap name) (FromFile path size) (tcProcessors cfg)
  case final of
    FromFile p n -> do
      t <- readHeadWithMarker p n cap
      pure (capText cap t)
    FromText t -> pure (capText cap t)

step :: Int -> Int -> Text -> StageInput -> Processor -> IO StageInput
step procTimeout cap name input = \case
  PTruncate -> case input of
    FromFile p n -> FromText <$> readHeadWithMarker p n cap
    FromText t -> pure (FromText (capText cap t))
  PAgr -> case input of
    FromFile p n
      | n <= fromIntegral cap -> pure input
      | otherwise -> do
          mOut <- runCommand ["agr", T.pack p] InputNone cap procTimeout
          pure $ maybe input (\out -> FromText (out <> hints name out)) mOut
    FromText t
      | byteLength t <= cap -> pure input
      | otherwise -> do
          mOut <- runCommand ["agr", "-"] (InputText t) cap procTimeout
          pure $ maybe input (\out -> FromText (out <> hints name out)) mOut
  PCommand argv -> do
    let cmdInput = case input of
          FromFile p _ -> InputFile p
          FromText t -> InputText t
    mOut <- runCommand argv cmdInput cap procTimeout
    pure $ maybe input FromText mOut
  PUnknown _ -> pure input

hints :: Text -> Text -> Text
hints name out
  | not ("agr-summary: v1" `T.isPrefixOf` out) = ""
  | otherwise =
      (if "\n" `T.isSuffixOf` out then "" else "\n")
        <> "Dig deeper: SESSION_MANAGE {action: \"summarize_output\", file: \""
        <> name
        <> "\", find: \"...\"}\n"
        <> "         or SESSION_MANAGE {action: \"read_output\", file: \""
        <> name
        <> "\", offset: 0, limit: 500}"

readHeadText :: FilePath -> Integer -> Int -> IO Text
readHeadText path size cap
  | size <= fromIntegral cap = decodeLenient <$> BS.readFile path
  | otherwise =
      withBinaryFile path ReadMode $ \h -> decodeLenient <$> BS.hGet h cap

readHeadWithMarker :: FilePath -> Integer -> Int -> IO Text
readHeadWithMarker path size cap
  | size <= fromIntegral cap = readHeadText path size cap
  | otherwise = do
      t <- readHeadText path size cap
      pure (t <> transformMarker cap)

decodeLenient :: BS.ByteString -> Text
decodeLenient = TE.decodeUtf8With TEE.lenientDecode

byteLength :: Text -> Int
byteLength = BS.length . TE.encodeUtf8

transformMarker :: Int -> Text
transformMarker cap =
  "\n[output truncated at " <> T.pack (show cap)
    <> " bytes — redirect to a file and FILE_READ with pagination for full output]"

capText :: Int -> Text -> Text
capText cap t
  | byteLength t <= cap = t
  | let marker = transformMarker cap
  , marker `T.isSuffixOf` t
  , byteLength (T.dropEnd (T.length marker) t) <= cap = t
  | otherwise =
      decodeLenient (BS.take cap (TE.encodeUtf8 t)) <> transformMarker cap

runCommand
  :: [Text]
  -> CommandInput
  -> Int
  -> Int
  -> IO (Maybe Text)
runAgrSummary :: Int -> FilePath -> [Text] -> IO (Maybe Text)
runAgrSummary cap path extra =
  runCommand ("agr" : extra <> [T.pack path]) InputNone cap defaultProcessorTimeoutMicros

runCommand [] _ _ _ = pure Nothing
runCommand (exe : args) input cap timeoutMicros = do
  let hasStdin = case input of
        InputNone -> False
        _ -> True
      cp = (proc (T.unpack exe) (map T.unpack args))
        { std_in = if hasStdin then CreatePipe else NoStream
        , std_out = CreatePipe
        , std_err = CreatePipe
        }
  res <- timeout timeoutMicros $
    withManagedProcess cp
      (\ph mIn mOut mErr ->
        case (mOut, mErr) of
          (Just hOut, Just hErr) ->
            withAsync (drainHandle hErr) $ \errA ->
              case (mIn, input) of
                (Just hIn, InputFile p) ->
                  withAsync (writeFileToHandle p hIn) $ \inA ->
                    collect ph hOut errA (Just inA)
                (Just hIn, InputText t) ->
                  withAsync (writeTextToHandle t hIn) $ \inA ->
                    collect ph hOut errA (Just inA)
                _ -> collect ph hOut errA Nothing
          _ -> pure Nothing)
      `catch` \(_ :: IOException) -> pure Nothing
  case res of
    Nothing -> pure Nothing
    Just Nothing -> pure Nothing
    Just (Just bs)
      | BS.null bs -> pure Nothing
      | otherwise -> pure (Just (decodeLenient bs))
  where
    collect
      :: ProcessHandle
      -> Handle
      -> Async ()
      -> Maybe (Async ())
      -> IO (Maybe BS.ByteString)
    collect ph hOut errA inA = do
      outBytes <- readUpTo hOut (cap + 1)
      if BS.length outBytes > cap
        then pure (Just outBytes)
        else do
          wait errA
          maybe (pure ()) wait inA
          ec <- waitForProcess ph
          pure (case ec of
            ExitSuccess -> Just outBytes
            ExitFailure _ -> Nothing)

writeFileToHandle :: FilePath -> Handle -> IO ()
writeFileToHandle path h = do
  withBinaryFile path ReadMode (`copyChunks` h)
    `catch` \(_ :: IOException) -> pure ()
  hClose h `catch` \(_ :: IOException) -> pure ()

writeTextToHandle :: Text -> Handle -> IO ()
writeTextToHandle t h = do
  BS.hPut h (TE.encodeUtf8 t)
    `catch` \(_ :: IOException) -> pure ()
  hClose h `catch` \(_ :: IOException) -> pure ()

copyChunks :: Handle -> Handle -> IO ()
copyChunks src dst = go
  where
    go = do
      chunk <- BS.hGetSome src 32768
      if BS.null chunk
        then pure ()
        else BS.hPut dst chunk >> go

drainHandle :: Handle -> IO ()
drainHandle h = go
  where
    go = do
      chunk <- BS.hGetSome h 32768
      unless (BS.null chunk) go

readUpTo :: Handle -> Int -> IO BS.ByteString
readUpTo h = go []
  where
    go acc need
      | need <= 0 = pure (BS.concat (reverse acc))
      | otherwise = do
          chunk <- BS.hGetSome h (min 32768 need)
          if BS.null chunk
            then pure (BS.concat (reverse acc))
            else go (chunk : acc) (need - BS.length chunk)

processorBiMap :: TomlBiMap Processor AnyValue
processorBiMap = BiMap
  { forward = \case
      PTruncate -> Right (AnyValue (TV.Text "truncate"))
      PAgr -> Right (AnyValue (TV.Text "agr"))
      PUnknown t -> Right (AnyValue (TV.Text t))
      PCommand argv ->
        Right (AnyValue (TV.Text (sentinelPrefix <> encodeArgv argv)))
  , backward = \case
      AnyValue (TV.Text t)
        | Just rest <- T.stripPrefix sentinelPrefix t ->
            case A.eitherDecodeStrict' (TE.encodeUtf8 rest) of
              Right argv -> Right (PCommand argv)
              Left err -> Left (ArbitraryError ("invalid transform command: " <> T.pack err))
        | t == "truncate" -> Right PTruncate
        | t == "agr" -> Right PAgr
        | otherwise -> Right (PUnknown t)
      _ -> Left (ArbitraryError "transform entries must be a built-in name or an argv list")
  }

sentinelPrefix :: Text
sentinelPrefix = "__seal_cmd__:"

encodeArgv :: [Text] -> Text
encodeArgv = TE.decodeUtf8 . BL.toStrict . A.encode

transformConfigCodec :: Toml.TomlCodec TransformConfig
transformConfigCodec =
  Toml.dimap toMaybe fromMaybe (Toml.dioptional (Toml.arrayOf processorBiMap "transform"))
  where
    toMaybe cfg = Just (tcProcessors cfg)
    fromMaybe Nothing = defaultTransform
    fromMaybe (Just ps) = TransformConfig ps

preprocessToolOutputToml :: Text -> Text
preprocessToolOutputToml = rewriteTransformSection False

restoreToolOutputToml :: Text -> Text
restoreToolOutputToml = restoreTransformSection False

rewriteTransformSection :: Bool -> Text -> Text
rewriteTransformSection inSection src = T.intercalate "\n" (go inSection (T.splitOn "\n" src))
  where
    go _ [] = []
    go inSec (line : rest) =
      let trimmed = T.strip line
      in case tableHeader trimmed of
        Just sec ->
          let in' = sec == "tool_output"
          in line : go in' rest
        Nothing
          | inSec && isTransformKey trimmed ->
              let (chunkLines, remaining) = collectTransformLines (line : rest)
                  chunk = T.intercalate "\n" chunkLines
              in rewriteTransformValue chunk : go inSec remaining
          | otherwise -> line : go inSec rest

restoreTransformSection :: Bool -> Text -> Text
restoreTransformSection inSection src = T.intercalate "\n" (go inSection (T.splitOn "\n" src))
  where
    go _ [] = []
    go inSec (line : rest) =
      let trimmed = T.strip line
      in case tableHeader trimmed of
        Just sec ->
          let in' = sec == "tool_output"
          in line : go in' rest
        Nothing
          | inSec && isTransformKey trimmed ->
              let (chunkLines, remaining) = collectTransformLines (line : rest)
                  chunk = T.intercalate "\n" chunkLines
              in restoreTransformValue chunk : go inSec remaining
          | otherwise -> line : go inSec rest

tableHeader :: Text -> Maybe Text
tableHeader trimmed
  | "[" `T.isPrefixOf` trimmed
  , not ("[[" `T.isPrefixOf` trimmed) =
      let body = T.takeWhile (/= ']') (T.drop 1 trimmed)
      in Just (T.strip body)
  | otherwise = Nothing

isTransformKey :: Text -> Bool
isTransformKey trimmed =
  case T.stripPrefix "transform" trimmed of
    Just rest -> case T.uncons (T.stripStart rest) of
      Just ('=', _) -> True
      _ -> False
    Nothing -> False

collectTransformLines :: [Text] -> ([Text], [Text])
collectTransformLines [] = ([], [])
collectTransformLines (l : ls) =
  case T.findIndex (== '=') l of
    Nothing -> ([l], ls)
    Just eqIdx ->
      let valueStart = T.drop (eqIdx + 1) l
      in if valueStarted valueStart
           then gather 0 Nothing False [l] valueStart ls
           else ([l], ls)
  where
    valueStarted = not . T.null . T.strip

gather :: Int -> Maybe Char -> Bool -> [Text] -> Text -> [Text] -> ([Text], [Text])
gather depth quote escaped acc lastText rest =
  case scanValue depth quote escaped lastText of
    Done -> (reverse acc, rest)
    More d q e -> case rest of
      [] -> (reverse acc, [])
      (n : ns) -> gather d q e (n : acc) n ns

data ScanState = Done | More Int (Maybe Char) Bool

scanValue :: Int -> Maybe Char -> Bool -> Text -> ScanState
scanValue depth0 quote0 escaped0 txt = go depth0 quote0 escaped0 (T.unpack txt)
  where
    go depth quote escaped [] =
      if depth > 0 then More depth quote escaped else Done
    go depth quote escaped (c : cs)
      | escaped = go depth quote False cs
      | quote == Just '"' =
          if c == '\\' then go depth quote True cs
          else if c == '"' then go depth Nothing False cs
          else go depth quote False cs
      | quote == Just '\'' =
          if c == '\'' then go depth Nothing False cs
          else go depth quote False cs
      | c == '"' = go depth (Just '"') False cs
      | c == '\'' = go depth (Just '\'') False cs
      | c == '[' = go (depth + 1) quote False cs
      | c == ']' =
          let d = depth - 1
          in if d <= 0 then Done else go d quote False cs
      | otherwise = go depth quote False cs

rewriteTransformValue :: Text -> Text
rewriteTransformValue chunk =
  case T.findIndex (== '[') chunk of
    Nothing -> chunk
    Just i ->
      let (before, fromBracket) = T.splitAt i chunk
      in case findOuterEnd fromBracket of
           Nothing -> chunk
           Just (outerWithClose, suffix) ->
             let inner = T.drop 1 (T.dropEnd 1 outerWithClose)
                 inner' = rewriteNested inner
             in before <> "[" <> inner' <> "]" <> suffix

restoreTransformValue :: Text -> Text
restoreTransformValue chunk =
  case T.findIndex (== '[') chunk of
    Nothing -> chunk
    Just i ->
      let (before, fromBracket) = T.splitAt i chunk
      in case findOuterEnd fromBracket of
           Nothing -> chunk
           Just (outerWithClose, suffix) ->
             let inner = T.drop 1 (T.dropEnd 1 outerWithClose)
                 inner' = restoreStrings inner
             in before <> "[" <> inner' <> "]" <> suffix

findOuterEnd :: Text -> Maybe (Text, Text)
findOuterEnd t = go 0 Nothing False 0 (T.unpack t)
  where
    go :: Int -> Maybe Char -> Bool -> Int -> String -> Maybe (Text, Text)
    go _ _ _ _ [] = Nothing
    go depth quote escaped idx (c : cs)
      | escaped = go depth quote False (idx + 1) cs
      | quote == Just '"' =
          if c == '\\' then go depth quote True (idx + 1) cs
          else if c == '"' then go depth Nothing False (idx + 1) cs
          else go depth quote False (idx + 1) cs
      | quote == Just '\'' =
          if c == '\'' then go depth Nothing False (idx + 1) cs
          else go depth quote False (idx + 1) cs
      | c == '"' = go depth (Just '"') False (idx + 1) cs
      | c == '\'' = go depth (Just '\'') False (idx + 1) cs
      | c == '[' = go (depth + 1) quote False (idx + 1) cs
      | c == ']' =
          let d = depth - 1
          in if d == 0
               then let end = idx + 1
                    in Just (T.take end t, T.drop end t)
               else go d quote False (idx + 1) cs
      | otherwise = go depth quote False (idx + 1) cs

rewriteNested :: Text -> Text
rewriteNested = go Nothing False 0 []
  where
    go :: Maybe Char -> Bool -> Int -> [Text] -> Text -> Text
    go _ _ _ acc s | T.null s = T.concat (reverse acc)
    go quote escaped depth acc s =
      let c = T.head s
          rest = T.tail s
      in if escaped
           then go quote False depth (T.singleton c : acc) rest
           else if quote == Just '"'
             then if c == '\\'
                    then go quote True depth (T.singleton c : acc) rest
                    else if c == '"'
                      then go Nothing False depth (T.singleton c : acc) rest
                      else go quote False depth (T.singleton c : acc) rest
             else if quote == Just '\''
               then if c == '\''
                      then go Nothing False depth (T.singleton c : acc) rest
                      else go quote False depth (T.singleton c : acc) rest
               else if c == '"'
                 then go (Just '"') False depth (T.singleton c : acc) rest
                 else if c == '\''
                   then go (Just '\'') False depth (T.singleton c : acc) rest
                   else if c == '[' && depth == 0
                     then case parseNestedAt s of
                            Just (argv, _consumed, remaining) ->
                              let replacement = quoteBasic (sentinelPrefix <> encodeArgv argv)
                              in go Nothing False depth (replacement : acc) remaining
                            Nothing -> go Nothing False depth ("[" : acc) rest
                     else if c == '['
                       then go Nothing False (depth + 1) ("[" : acc) rest
                       else if c == ']'
                         then go Nothing False (max 0 (depth - 1)) ("]" : acc) rest
                         else go Nothing False depth (T.singleton c : acc) rest

parseNestedAt :: Text -> Maybe ([Text], Int, Text)
parseNestedAt s
  | not ("[" `T.isPrefixOf` s) = Nothing
  | otherwise = do
      let afterOpen = T.drop 1 s
      (items, consumedRest) <- parseArgvItems afterOpen
      pure (items, 1 + (T.length s - T.length consumedRest), consumedRest)

parseArgvItems :: Text -> Maybe ([Text], Text)
parseArgvItems = go []
  where
    go acc t =
      let t' = skipSpace t
      in case T.uncons t' of
           Just (']', rest) -> Just (reverse acc, rest)
           Nothing -> Nothing
           _ -> do
             (item, rest) <- parseString t'
             let rest' = T.dropWhile (`elem` (" \t\r\n" :: String)) rest
             case T.uncons rest' of
               Just (']', rest'') -> Just (reverse (item : acc), rest'')
               Just (',', rest'') -> go (item : acc) rest''
               _ -> Nothing
    skipSpace = T.dropWhile (`elem` (" \t\r\n" :: String))

parseString :: Text -> Maybe (Text, Text)
parseString t = case T.uncons t of
  Just ('"', rest) -> parseBasic rest []
  Just ('\'', rest) ->
    let (body, after) = T.break (== '\'') rest
    in if T.null after then Nothing else Just (body, T.tail after)
  _ -> Nothing

parseBasic :: Text -> [Char] -> Maybe (Text, Text)
parseBasic t acc = case T.uncons t of
  Nothing -> Nothing
  Just ('"', rest) -> Just (T.pack (reverse acc), rest)
  Just ('\\', rest) -> case T.uncons rest of
    Nothing -> Nothing
    Just ('"', r) -> parseBasic r ('"' : acc)
    Just ('\\', r) -> parseBasic r ('\\' : acc)
    Just ('n', r) -> parseBasic r ('\n' : acc)
    Just ('t', r) -> parseBasic r ('\t' : acc)
    Just ('r', r) -> parseBasic r ('\r' : acc)
    Just ('b', r) -> parseBasic r ('\b' : acc)
    Just ('f', r) -> parseBasic r ('\f' : acc)
    Just ('u', r) -> parseUnicode 4 r acc
    Just ('U', r) -> parseUnicode 8 r acc
    Just (c, r) -> parseBasic r (c : acc)
  Just (c, rest) -> parseBasic rest (c : acc)

parseUnicode :: Int -> Text -> [Char] -> Maybe (Text, Text)
parseUnicode n t acc =
  let (hex, rest) = T.splitAt n t
  in if T.length hex /= n || not (T.all isHex hex)
       then Nothing
       else case readHexText hex of
         Nothing -> Nothing
         Just cp
           | cp > 0x10FFFF -> Nothing
           | otherwise -> parseBasic rest (reverse (T.unpack (T.singleton (toEnum cp))) ++ acc)

isHex :: Char -> Bool
isHex c = isDigit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

readHexText :: Text -> Maybe Int
readHexText = T.foldl' stepHex (Just 0)
  where
    stepHex Nothing _ = Nothing
    stepHex (Just n) c
      | isDigit c = Just (n * 16 + (fromEnum c - fromEnum '0'))
      | c >= 'a' && c <= 'f' = Just (n * 16 + 10 + (fromEnum c - fromEnum 'a'))
      | c >= 'A' && c <= 'F' = Just (n * 16 + 10 + (fromEnum c - fromEnum 'A'))
      | otherwise = Nothing

restoreStrings :: Text -> Text
restoreStrings = go []
  where
    go acc t
      | T.null t = T.concat (reverse acc)
      | T.head t == '"' =
          case parseString t of
            Just (val, rest)
              | Just encoded <- T.stripPrefix sentinelPrefix val
              , Right argv <- A.eitherDecodeStrict' (TE.encodeUtf8 encoded) ->
                  let replacement = "[" <> T.intercalate ", " (map quoteBasic argv) <> "]"
                  in go (replacement : acc) rest
            Just (_, rest) ->
              let (literal, _) = T.splitAt (T.length t - T.length rest) t
              in go (literal : acc) rest
            Nothing -> T.concat (reverse (t : acc))
      | otherwise =
          let (plain, rest) = T.break (== '"') t
          in go (plain : acc) rest

quoteBasic :: Text -> Text
quoteBasic t = "\"" <> T.concatMap escape t <> "\""
  where
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape '\n' = "\\n"
    escape '\r' = "\\r"
    escape '\t' = "\\t"
    escape c = T.singleton c
