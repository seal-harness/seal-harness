{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
-- | The provider-agnostic message/content/request/response model and the
-- 'Provider' capability class. Concrete providers (Anthropic, …) implement it;
-- 'SomeProvider' lets config pick one at runtime.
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

-- | A single block of content in a message.
--
-- __Partial field selectors warning:__ The record fields 'cbId', 'cbName',
-- 'cbInput', 'cbForId', 'cbParts', and 'cbIsError' are only defined on their
-- respective constructors ('CbToolUse' and 'CbToolResult'). They are partial
-- across the full type and will throw a runtime error if applied to the wrong
-- constructor. Always access them inside a constructor-specific pattern match;
-- never use them as bare accessor functions.
--
-- JSON keys (via 'stripPrefixToJSON'): @cbId@→@id@, @cbName@→@name@,
-- @cbInput@→@input@, @cbForId@→@forId@, @cbParts@→@parts@,
-- @cbIsError@→@isError@. The constructor tag (@CbText@/@CbToolUse@/
-- @CbToolResult@) is emitted by aeson's default 'TaggedObject' sum encoding
-- unchanged.
-- @CbThinking@ is serialized as @{"tag":"CbThinking","contents":"..."}@
-- and rewritten to @{"type":"thinking","thinking":"..."}@ for the frontend.
data ContentBlock
  = CbText Text
  | CbThinking Text
  | CbToolUse    { cbId :: ToolCallId, cbName :: OpName, cbInput :: Value }
  | CbToolResult { cbForId :: ToolCallId, cbParts :: [ToolResultPart], cbIsError :: Bool }
  | CbAttachment { cbAttachment :: AttachmentRef, cbImageData :: ImageData }
    -- ^ A file or image a person attached to their message. The transcript
    -- stores only the 'AttachmentRef'; 'cbImageData' holds an image's bytes
    -- for one provider request and is never serialized.
  deriving stock (Eq, Show, Generic)

-- | An attached image's bytes, read from the working copy just before a
-- request is sent. Never written anywhere: its JSON is @null@ and its
-- 'Show' gives only the size.
newtype ImageData = ImageData (Maybe ByteString)
  deriving stock (Eq)

instance Show ImageData where
  show (ImageData Nothing) = "ImageData Nothing"
  show (ImageData (Just bs)) = "ImageData <" <> show (BS.length bs) <> " bytes>"

instance ToJSON ImageData where toJSON _ = Null
instance FromJSON ImageData where parseJSON _ = pure noImageData

-- | No bytes loaded (the state of every attachment read from a transcript).
noImageData :: ImageData
noImageData = ImageData Nothing

-- | @CbAttachment@ is written as @{"tag":"CbAttachment","attachment":{..}}@;
-- every other block keeps aeson's generic tagged shape.
instance ToJSON ContentBlock where
  toJSON = \case
    CbAttachment ref _ -> object ["tag" .= ("CbAttachment" :: Text), "attachment" .= ref]
    other -> stripPrefixToJSON other

instance FromJSON ContentBlock where
  parseJSON v = case v of
    Object o | KeyMap.lookup "tag" o == Just (String "CbAttachment") ->
      (`CbAttachment` noImageData) <$> o .: "attachment"
    _ -> stripPrefixParseJSON v

-- | How one attachment reaches a model: an image with its bytes, or a text
-- note (a file, or an image whose bytes are not loaded).
data AttachmentPart
  = PartImage Text ByteString  -- ^ media type and bytes
  | PartText Text
  deriving stock (Eq, Show)

attachmentPart :: AttachmentRef -> ImageData -> AttachmentPart
attachmentPart ref (ImageData mBytes) = case (_attachmentRef_kind ref, mBytes) of
  (KindImage, Just bs) -> PartImage (_attachmentRef_mediaType ref) bs
  (KindImage, Nothing) -> PartText (attachmentUnavailableNote ref)
  (KindFile, _) -> PartText (attachmentNote ref)

-- | Provenance of a single conversation message: the channel it arrived on
-- and, when that channel authenticates one, the sender.
--
-- This is transcript metadata, not provider payload: the concrete provider
-- encoders ('Seal.Providers.Anthropic', 'Seal.Providers.Ollama',
-- 'Seal.Providers.OpenRouter') pattern-match the role and content blocks
-- only, so an origin never reaches the wire as a structured field. What the
-- model sees instead is the rendered tag produced by
-- 'Seal.Transcript.Origin.annotateOrigins' when the loop builds the request.
--
-- 'moChannel' is the lowercase channel tag (see
-- 'Seal.Core.ChannelKind.channelKindToText': @\"signal\"@, @\"telegram\"@, …);
-- 'moUserId' is the authenticated sender id exactly as the channel reported
-- it (a Signal phone/UUID, a Telegram numeric id) — already validated and
-- bounded by 'Seal.Core.MessageSource.mkMessageSource', never raw transport
-- text; 'moConversationId' is the server-derived conversation key.
--
-- Every field is persisted in @conversation.jsonl@, so it must stay
-- secret-free.
data MessageOrigin = MessageOrigin
  { moChannel :: Text
  , moUserId :: Maybe Text
  , moConversationId :: Maybe Text
  , moPasskeyId :: Maybe Text
  , moClientIp :: Maybe Text
  } deriving stock (Eq, Show, Generic)

-- JSON keys: @channel@, @userId@, @conversationId@; absent fields are omitted
-- (not null) so a per-message origin stays compact.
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

-- | One conversation message: a role, its content blocks, and — for a message
-- that arrived from an authenticated chat channel — its 'MessageOrigin'.
--
-- The 'Message' pattern is the two-argument view of this type, and it is what
-- nearly every call site uses: it builds a message with no origin and matches
-- one while ignoring the origin. Provider encoders, tool dispatch, and the
-- content helpers therefore keep working unchanged — provenance rides
-- alongside the payload, it is not part of it. Attach an origin with a record
-- update (@m { msgOrigin = Just o }@), which needs no constructor access.
data Message = MkMessage
  { msgRole :: Role
  , msgContent :: [ContentBlock]
  , msgOrigin :: Maybe MessageOrigin
  } deriving stock (Eq, Show, Generic)

-- | Build (and match) a message with no origin.
pattern Message :: Role -> [ContentBlock] -> Message
pattern Message r c <- MkMessage r c _
  where
    Message r c = MkMessage r c Nothing

{-# COMPLETE Message #-}

-- JSON keys: @role@, @content@, and @origin@ when present. An origin-less
-- message encodes exactly as it did before origins existed, so
-- @conversation.jsonl@ lines written by an older binary still decode (a
-- missing @origin@ means 'Nothing') and new web/CLI turns keep the old shape.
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

-- | Custom 'ToJSON': emits @name@ + @description@ always, and
-- @input_schema@ only when it differs from 'stubSchema'. The keys follow the
-- Anthropic wire shape (the @tools@ array is an external-facing payload, so
-- the external convention applies — not the internal strip-prefix camelCase).
-- This keeps the on-disk transcript envelope (@edTools@) and the debug
-- @requests.jsonl@ consistent with the provider encoders (which also use
-- @input_schema@ / @function.parameters@). The stub is omitted entirely so
-- no @input_schema@ token cost leaks in on-demand mode.
instance ToJSON ToolDefinition where
  toJSON (ToolDefinition n d sch) =
    if sch == stubSchema
      then object ["name" .= n, "description" .= d]
      else object ["name" .= n, "description" .= d, "input_schema" .= sch]

-- | Custom 'FromJSON': @name@ + @description@ required; @input_schema@
-- OPTIONAL, defaulting to 'stubSchema' when the key is ABSENT. The 'ToJSON'
-- instance omits @input_schema@ for stub tools, so a required-field reader
-- would reject those rows and — worse — take down the whole 'EnvelopeDelta'
-- parse (aeson's 'parseJSON' is sequential), losing the system prompt from
-- the reconstructed envelope. Key PRESENCE (not value null-ness)
-- distinguishes "stored stub, omitted by ToJSON" from "explicitly null": an
-- absent key defaults to 'stubSchema' (closing the stub round-trip), while a
-- present 'null' stays 'Null' (so the arbitrary-data round-trip property
-- still holds).
instance FromJSON ToolDefinition where
  parseJSON = withObject "ToolDefinition" $ \o -> ToolDefinition
    <$> o .: "name"
    <*> o .: "description"
    <*> pure (fromMaybe stubSchema (KeyMap.lookup (fromString "input_schema") o))

-- | The minimal placeholder @input_schema@ emitted when on-demand schema
-- loading is enabled. Both Anthropic and Ollama normally require an
-- @input_schema@ / @parameters@ field on every tool definition; when a
-- 'ToolDefinition' carries this exact value, the provider encoders OMIT
-- the field entirely rather than sending it inline — saving the few tokens
-- the stub would otherwise cost on every tool, every turn. The model is
-- expected to call @OPCODE_DESCRIBE@ to retrieve a tool's real schema
-- before calling it.
stubSchema :: Value
stubSchema = object ["type" .= ("object" :: Text)]

data ToolChoice = ToolAuto | ToolNone deriving stock (Eq, Show, Generic)
instance ToJSON ToolChoice where toJSON = stripPrefixToJSON
instance FromJSON ToolChoice where parseJSON = stripPrefixParseJSON

data CompletionRequest = CompletionRequest
  { crModel :: ModelId, crSystem :: Maybe Text, crMessages :: [Message]
  , crTools :: [ToolDefinition], crToolChoice :: ToolChoice, crMaxTokens :: Int }
  deriving stock (Eq, Show, Generic)
-- JSON keys: @crModel@→@model@, @crSystem@→@system@, @crMessages@→@messages@,
-- @crTools@→@tools@, @crToolChoice@→@toolChoice@, @crMaxTokens@→@maxTokens@.
instance ToJSON CompletionRequest where toJSON = stripPrefixToJSON
instance FromJSON CompletionRequest where parseJSON = stripPrefixParseJSON

data Usage = Usage { uInput :: Int, uOutput :: Int }
  deriving stock (Eq, Show, Generic)
-- JSON keys: @uInput@→@input@, @uOutput@→@output@.
instance ToJSON Usage where toJSON = stripPrefixToJSON
instance FromJSON Usage where parseJSON = stripPrefixParseJSON

data StopReason = StopEnd | StopToolUse | StopMaxTokens | StopOther Text
  deriving stock (Eq, Show, Generic)
instance ToJSON StopReason where toJSON = stripPrefixToJSON
instance FromJSON StopReason where parseJSON = stripPrefixParseJSON

data CompletionResponse = CompletionResponse
  { rsContent :: [ContentBlock], rsStop :: StopReason, rsUsage :: Usage }
  deriving stock (Eq, Show, Generic)
-- JSON keys: @rsContent@→@content@, @rsStop@→@stop@, @rsUsage@→@usage@.
instance ToJSON CompletionResponse where toJSON = stripPrefixToJSON
instance FromJSON CompletionResponse where parseJSON = stripPrefixParseJSON

class Provider p where
  complete   :: p -> CompletionRequest -> IO (Either Text CompletionResponse)
  listModels :: p -> IO (Either Text [ModelId])
  -- | Whether this provider's model accepts images in a user message. Asked
  -- only when a request carries an image; 'False' makes the turn fail with
  -- a fixed cause instead of sending (or dropping) the image. Fail-closed
  -- default: a provider that does not say otherwise takes no images.
  supportsImages :: p -> ModelId -> IO Bool
  supportsImages _ _ = pure False
  -- | Whether 'listModels' asks the provider (a network request with the
  -- stored credentials) rather than answering from a built-in list. Only
  -- then does a passing model list say the key works. Fail-closed default:
  -- a provider that does not say otherwise is not counted as asked.
  modelListAsksProvider :: p -> Bool
  modelListAsksProvider _ = False
  -- | Check the stored key with a call that needs it and spends no tokens,
  -- for providers whose model list answers without a key. The default is
  -- for a provider whose model list already needs the key.
  checkKey :: p -> IO KeyCheck
  checkKey _ = pure KeyProvenByList
  -- | Whether this provider's request encoder sends 'CbThinking' blocks on
  -- replay. 'True' is the safe default: counting content that is in fact
  -- dropped over-estimates (an early prompt), while not counting content that
  -- is sent under-estimates (a request that cannot fit). A named instance
  -- cannot be misclassified because it is the actual client that answers.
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
    -- Default: use the non-streaming 'complete' and emit events for each
    -- content block (text + tool calls), then a final 'StreamDone'.
    eresp <- complete p cr
    case eresp of
      Left err -> pure (Left err)
      Right resp -> do
        mapM_ (emitBlock k) (rsContent resp)
        _ <- k (StreamDone (rsStop resp) (rsUsage resp))
        pure (Right (StreamOutcome (rsStop resp) (rsUsage resp)))

-- | Emit 'StreamEvent's for a single 'ContentBlock' (used by the default
-- 'streamComplete' implementation that wraps the non-streaming 'complete').
emitBlock :: (StreamEvent -> IO Bool) -> ContentBlock -> IO ()
emitBlock k block = case block of
  CbText t -> unless (T.null t) $
    void (k (StreamTextChunk t))
  CbThinking t -> unless (T.null t) $
    void (k (StreamThinkingChunk t))
  CbToolUse tcid (OpName name) args ->
    void (k (StreamToolStart tcid (OpName name)) >>
          k (StreamToolEnd tcid (OpName name) args))
  CbToolResult{} -> pure ()  -- tool results are not model output
  CbAttachment{} -> pure ()  -- attachments come from people, not the model

data SomeProvider = forall p. Provider p => SomeProvider p

-- | 'replaysThinking' through the existential, named like 'completeSome' and
-- 'listSome'.
replaysThinkingSome :: SomeProvider -> Bool
replaysThinkingSome (SomeProvider p) = replaysThinking p

-- | What a provider found out about its stored key, beyond its model list.
data KeyCheck
  = KeyProvenByList
    -- ^ The model list itself needs the key, so a passing list is the check.
  | KeyAccepted
  | KeyRejected !Text
    -- ^ The provider refused the key; the text is the client's error sentence.
  | KeyNotChecked
    -- ^ The model list answers without a key and the key check could not be
    -- made, so nothing is known about the key.
  deriving stock (Eq, Show)

-- | A single streaming event emitted by 'streamComplete'. Mirrors the
-- 'LLMEvent' contract from OpenCode: text deltas, tool-call lifecycle
-- (start/delta/end), and a final done signal carrying the stop reason +
-- usage. The events arrive incrementally as the model generates; the
-- consumer aggregates them into 'ContentBlock's and writes to the
-- transcript live.
data StreamEvent
  = StreamTextChunk Text
  -- ^ A chunk of assistant text. Multiple chunks concatenate to form the
  -- final 'CbText' block(s).
  | StreamThinkingChunk Text
  -- ^ A chunk of model reasoning (extended thinking). Multiple chunks
  -- concatenate to form the final 'CbThinking' block.
  | StreamToolStart ToolCallId OpName
  -- ^ The model began emitting a tool call. The id is synthesized by the
  -- provider (Ollama carries no ids; the provider assigns sequential ones).
  | StreamToolDelta ToolCallId Text
  -- ^ A chunk of the tool-call's JSON arguments. Multiple deltas
  -- concatenate to form the final 'cbInput' 'Value' (parsed at 'StreamToolEnd').
  | StreamToolEnd ToolCallId OpName Value
  -- ^ A tool call completed. Carries the fully-parsed 'cbInput'.
  | StreamDone StopReason Usage
  -- ^ The generation finished. Carries the final stop reason + usage. This
  -- is always the last event (unless the stream was aborted by the callback
  -- returning 'False' or a transport error).
  deriving stock (Eq, Show, Generic)
instance ToJSON StreamEvent

-- | The aggregated outcome of a completed stream: the final stop reason +
-- usage. The loop uses this (alongside the accumulated 'ContentBlock's) to
-- decide whether to continue (tool calls / truncation) or finish.
data StreamOutcome = StreamOutcome
  { soStop :: StopReason
  , soUsage :: Usage
  } deriving stock (Eq, Show, Generic)
instance ToJSON StreamOutcome

-- | Retry policy for transient provider failures during streaming (same as
-- the non-streaming path: up to 2 retries, 50ms exponential backoff).
streamRetryPolicy :: RetryPolicyM IO
streamRetryPolicy =
  exponentialBackoff 50_000 <> limitRetries 2

-- | Call 'streamComplete' with retry on transient errors. Mirrors
-- 'providerCompleteWithRetry' in the non-streaming path. The transient-error
-- predicate is the same ('isTransientError' lives in the loop; here we
-- accept a predicate so the streaming provider can reuse it).
--
-- Every attempt gets its own event callback, built by @mkOnEvent@ from the
-- attempt number (0 for the first try). A stream that dies part-way must
-- leave nothing behind: the next attempt cannot append to the same
-- accumulator, or the reply would hold the dead attempt's text and tool
-- calls as well as the retry's. The callback builder is where the caller
-- starts a fresh accumulator (and, for a visible channel, drops the dead
-- attempt's preview).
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
