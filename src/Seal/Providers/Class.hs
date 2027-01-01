{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
module Seal.Providers.Class
  ( Role (..)
  , ToolResultPart (..)
  , ContentBlock (..)
  , ImageData (..)
  , noImageData
  , AttachmentPart (..)
  , attachmentPart
  , MessageOrigin (..)
  , Message (msgRole, msgContent, msgOrigin)
  , pattern Message
  , textMsg
  , ToolDefinition (..)
  , stubSchema
  , ToolChoice (..)
  , CompletionRequest (..)
  , Usage (..)
  , StopReason (..)
  , CompletionResponse (..)
  , Provider (..)
  , SomeProvider (..)
  , replaysThinkingSome
  , KeyCheck (..)
  , StreamEvent (..)
  , StreamOutcome (..)
  , providerStreamWithRetry
  ) where

import Control.Monad (void, unless)
import Control.Retry
  ( RetryPolicyM, exponentialBackoff, limitRetries, retrying, rsIterNumber )
import Data.Aeson
import Data.Aeson.Key (fromString)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Attachment
  ( AttachmentKind (..), AttachmentRef (..), attachmentNote, attachmentUnavailableNote )
import Seal.Core.Types (ModelId, OpName (..), ToolCallId)
import Seal.Util.AesonUtils (stripPrefixToJSON, stripPrefixParseJSON)

data Role = User | Assistant deriving stock (Eq, Show, Generic)
instance ToJSON Role where toJSON = stripPrefixToJSON
instance FromJSON Role where parseJSON = stripPrefixParseJSON

newtype ToolResultPart = TrpText Text deriving stock (Eq, Show, Generic)
instance ToJSON ToolResultPart where toJSON = stripPrefixToJSON
instance FromJSON ToolResultPart where parseJSON = stripPrefixParseJSON

data ContentBlock
  = CbText Text
  | CbThinking Text
  | CbToolUse    { cbId :: ToolCallId, cbName :: OpName, cbInput :: Value }
  | CbToolResult { cbForId :: ToolCallId, cbParts :: [ToolResultPart], cbIsError :: Bool }
  | CbAttachment { cbAttachment :: AttachmentRef, cbImageData :: ImageData }
  deriving stock (Eq, Show, Generic)

newtype ImageData = ImageData (Maybe ByteString)
  deriving stock (Eq)

instance Show ImageData where
  show (ImageData Nothing) = "ImageData Nothing"
  show (ImageData (Just bs)) = "ImageData <" <> show (BS.length bs) <> " bytes>"

instance ToJSON ImageData where toJSON _ = Null
instance FromJSON ImageData where parseJSON _ = pure noImageData

noImageData :: ImageData
noImageData = ImageData Nothing

instance ToJSON ContentBlock where
  toJSON = \case
    CbAttachment ref _ -> object ["tag" .= ("CbAttachment" :: Text), "attachment" .= ref]
    other -> stripPrefixToJSON other

instance FromJSON ContentBlock where
  parseJSON v = case v of
    Object o | KeyMap.lookup "tag" o == Just (String "CbAttachment") ->
      (`CbAttachment` noImageData) <$> o .: "attachment"
    _ -> stripPrefixParseJSON v

data AttachmentPart
  = PartImage Text ByteString
  | PartText Text
  deriving stock (Eq, Show)

attachmentPart :: AttachmentRef -> ImageData -> AttachmentPart
attachmentPart ref (ImageData mBytes) = case (_attachmentRef_kind ref, mBytes) of
  (KindImage, Just bs) -> PartImage (_attachmentRef_mediaType ref) bs
  (KindImage, Nothing) -> PartText (attachmentUnavailableNote ref)
  (KindFile, _) -> PartText (attachmentNote ref)

data MessageOrigin = MessageOrigin
  { moChannel :: Text
  , moUserId :: Maybe Text
  , moConversationId :: Maybe Text
  , moPasskeyId :: Maybe Text
  , moClientIp :: Maybe Text
  } deriving stock (Eq, Show, Generic)

instance ToJSON MessageOrigin where
  toJSON o = object $ ["channel" .= moChannel o] <> userIdField <> conversationIdField <> passkeyIdField <> clientIpField
    where
      userIdField = case moUserId o of
        Nothing -> []
        Just u  -> ["userId" .= u]
      conversationIdField = case moConversationId o of
        Nothing -> []
        Just c  -> ["conversationId" .= c]
      passkeyIdField = case moPasskeyId o of
        Nothing -> []
        Just p  -> ["passkeyId" .= p]
      clientIpField = case moClientIp o of
        Nothing -> []
        Just i  -> ["clientIp" .= i]

instance FromJSON MessageOrigin where
  parseJSON = withObject "MessageOrigin" $ \o -> MessageOrigin
    <$> o .: "channel"
    <*> o .:? "userId"
    <*> o .:? "conversationId"
    <*> o .:? "passkeyId"
    <*> o .:? "clientIp"

data Message = MkMessage
  { msgRole :: Role
  , msgContent :: [ContentBlock]
  , msgOrigin :: Maybe MessageOrigin
  } deriving stock (Eq, Show, Generic)

pattern Message :: Role -> [ContentBlock] -> Message
pattern Message r c <- MkMessage r c _
  where
    Message r c = MkMessage r c Nothing

{-# COMPLETE Message #-}

instance ToJSON Message where
  toJSON (MkMessage r c mo) = object $
    ["role" .= r, "content" .= c] <> originField mo
    where
      originField = \case
        Nothing -> []
        Just o  -> ["origin" .= o]

instance FromJSON Message where
  parseJSON = withObject "Message" $ \o ->
    MkMessage <$> o .: "role" <*> o .: "content" <*> o .:? "origin"

textMsg :: Role -> Text -> Message
textMsg r t = Message r [CbText t]

data ToolDefinition = ToolDefinition
  { tdName :: OpName, tdDescription :: Text, tdInputSchema :: Value }
  deriving stock (Eq, Show, Generic)

instance ToJSON ToolDefinition where
  toJSON (ToolDefinition n d sch) =
    if sch == stubSchema
      then object ["name" .= n, "description" .= d]
      else object ["name" .= n, "description" .= d, "input_schema" .= sch]

instance FromJSON ToolDefinition where
  parseJSON = withObject "ToolDefinition" $ \o -> ToolDefinition
    <$> o .: "name"
    <*> o .: "description"
    <*> pure (fromMaybe stubSchema (KeyMap.lookup (fromString "input_schema") o))

stubSchema :: Value
stubSchema = object ["type" .= ("object" :: Text)]

data ToolChoice = ToolAuto | ToolNone deriving stock (Eq, Show, Generic)
instance ToJSON ToolChoice where toJSON = stripPrefixToJSON
instance FromJSON ToolChoice where parseJSON = stripPrefixParseJSON

data CompletionRequest = CompletionRequest
  { crModel :: ModelId, crSystem :: Maybe Text, crMessages :: [Message]
  , crTools :: [ToolDefinition], crToolChoice :: ToolChoice, crMaxTokens :: Int }
  deriving stock (Eq, Show, Generic)
instance ToJSON CompletionRequest where toJSON = stripPrefixToJSON
instance FromJSON CompletionRequest where parseJSON = stripPrefixParseJSON

data Usage = Usage { uInput :: Int, uOutput :: Int }
  deriving stock (Eq, Show, Generic)
instance ToJSON Usage where toJSON = stripPrefixToJSON
instance FromJSON Usage where parseJSON = stripPrefixParseJSON

data StopReason = StopEnd | StopToolUse | StopMaxTokens | StopOther Text
  deriving stock (Eq, Show, Generic)
instance ToJSON StopReason where toJSON = stripPrefixToJSON
instance FromJSON StopReason where parseJSON = stripPrefixParseJSON

data CompletionResponse = CompletionResponse
  { rsContent :: [ContentBlock], rsStop :: StopReason, rsUsage :: Usage }
  deriving stock (Eq, Show, Generic)
instance ToJSON CompletionResponse where toJSON = stripPrefixToJSON
instance FromJSON CompletionResponse where parseJSON = stripPrefixParseJSON

class Provider p where
  complete   :: p -> CompletionRequest -> IO (Either Text CompletionResponse)
  listModels :: p -> IO (Either Text [ModelId])
  supportsImages :: p -> ModelId -> IO Bool
  supportsImages _ _ = pure False
  modelListAsksProvider :: p -> Bool
  modelListAsksProvider _ = False
  checkKey :: p -> IO KeyCheck
  checkKey _ = pure KeyProvenByList
  replaysThinking :: p -> Bool
  replaysThinking _ = True
  -- | Stream a completion request, invoking the callback for each 'StreamEvent'
  -- as it arrives. The callback returns 'True' to continue streaming or 'False'
  -- to abort early (e.g. the consumer is no longer interested). The final
  -- 'StreamOutcome' carries the aggregated stop reason + usage. Providers
  -- that do not support streaming can fall back to 'complete' + emit a single
  -- 'StreamContentChunk' + 'StreamDone' (the default implementation does this).
  streamComplete
    :: p -> CompletionRequest -> (StreamEvent -> IO Bool) -> IO (Either Text StreamOutcome)
  streamComplete p cr k = do
    eresp <- complete p cr
    case eresp of
      Left err -> pure (Left err)
      Right resp -> do
        mapM_ (emitBlock k) (rsContent resp)
        _ <- k (StreamDone (rsStop resp) (rsUsage resp))
        pure (Right (StreamOutcome (rsStop resp) (rsUsage resp)))

emitBlock :: (StreamEvent -> IO Bool) -> ContentBlock -> IO ()
emitBlock k block = case block of
  CbText t -> unless (T.null t) $
    void (k (StreamTextChunk t))
  CbThinking t -> unless (T.null t) $
    void (k (StreamThinkingChunk t))
  CbToolUse tcid (OpName name) args ->
    void (k (StreamToolStart tcid (OpName name)) >>
          k (StreamToolEnd tcid (OpName name) args))
  CbToolResult{} -> pure ()
  CbAttachment{} -> pure ()

data SomeProvider = forall p. Provider p => SomeProvider p

replaysThinkingSome :: SomeProvider -> Bool
replaysThinkingSome (SomeProvider p) = replaysThinking p

data KeyCheck
  = KeyProvenByList
  | KeyAccepted
  | KeyRejected !Text
  | KeyNotChecked
  deriving stock (Eq, Show)

data StreamEvent
  = StreamTextChunk Text
  | StreamThinkingChunk Text
  | StreamToolStart ToolCallId OpName
  | StreamToolDelta ToolCallId Text
  | StreamToolEnd ToolCallId OpName Value
  | StreamDone StopReason Usage
  deriving stock (Eq, Show, Generic)
instance ToJSON StreamEvent

data StreamOutcome = StreamOutcome
  { soStop :: StopReason
  , soUsage :: Usage
  } deriving stock (Eq, Show, Generic)
instance ToJSON StreamOutcome

streamRetryPolicy :: RetryPolicyM IO
streamRetryPolicy =
  exponentialBackoff 50_000 <> limitRetries 2

providerStreamWithRetry
  :: SomeProvider -> (Text -> Bool) -> CompletionRequest
  -> (Int -> IO (StreamEvent -> IO Bool)) -> IO (Either Text StreamOutcome)
providerStreamWithRetry (SomeProvider p) isTransient cr mkOnEvent =
  retrying streamRetryPolicy shouldRetry $ \rs -> do
    k <- mkOnEvent (rsIterNumber rs)
    streamComplete p cr k
  where
    shouldRetry _ (Left err) = pure (isTransient err)
    shouldRetry _ (Right _)  = pure False
