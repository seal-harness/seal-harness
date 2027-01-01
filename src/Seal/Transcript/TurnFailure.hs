{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Classifying a failed turn into one user-facing descriptor.
--
-- The harness already catches turn exceptions and logs them
-- ('Seal.Logging.Exceptions.withExceptionLogging'), but on the web surface the
-- sanitized result was dropped on the floor, so a failed turn was
-- indistinguishable from a completed one. This module owns the /vocabulary/ of
-- that failure: what kind it is, how it is phrased for each surface, and what
-- crosses the wire.
--
-- == Why the cause is a closed enum and not @show e@
--
-- The first design draft carried @T.pack (show e)@ as the cause. That was
-- wrong, and the design review caught it: the harness's redaction machinery
-- ('Seal.Handles.Transcript.redactMessages') is /provenance/-based — it blanks
-- tool results whose opcode is in @secretOpcodes@ — and there is no
-- secret-/value/ scrubber anywhere in the tree. An arbitrary exception message
-- can embed a vault value, a credential in a URI, or a path under @~/.seal@.
-- That text would have been written into @conversation.jsonl@ (which the model
-- reads) and fanned out to Telegram/Signal (which cannot be un-sent).
--
-- So the cause is a closed 'FailureCause' vocabulary. Leaks are structurally
-- impossible rather than scrubbed after the fact, matching the harness's actual
-- invariant: 'Seal.ISA.Opcode.orRecorded' is documented as "what the transcript
-- records (secret-free)" — exclusion by construction.
--
-- The full raw @show e@ still goes to @seal.log@, joined to the user-facing
-- report by 'tfRef'.
--
-- The raw text is also what a person needs to find out what went wrong, so
-- 'failureDetail' extracts it for the turn engine's failure listener only,
-- after 'Seal.Security.Scrub.scrubDetail' removed secrets from it.
-- It is never part of a 'TurnFailure'.
module Seal.Transcript.TurnFailure
  ( TurnFailure (..)
  , FailureCause (..)
  , ProviderFailed (..)
  , classifyProviderError
  , classify
  , failureDetail
  , headlineFor
  , renderCause
  , renderForUser
  , renderForChat
  , renderForLog
  , renderForModel
  , causeWire
  , parseCause
  ) where

import Control.Exception (ErrorCall, Exception, SomeException, displayException, fromException)
import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.List (isInfixOf)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Providers.Class
  ( ContentBlock (..), Message, pattern Message, Role (..) )
import Seal.Transcript.Error (TranscriptError (..))

data FailureCause
  = CauseUnicode
  | CauseNoSpace
  | CauseTooManyFiles
  | CauseTranscriptDead
  | CauseProviderUnresolved
  | CauseProviderRateLimited
  | CauseProviderKeyRejected
  | CauseProviderTimeout
  | CauseProviderUnreachable
  | CauseReplyBrokeOff
  | CauseProviderError
  | CauseUnusableResponse
  | CauseImagesNotSupported
  | CauseContextTooLarge
  | CauseInterrupted
  | CauseOther Text
  deriving stock (Eq, Show)

data TurnFailure = TurnFailure
  { tfHeadline :: !Text
  , tfCause    :: FailureCause
  , tfRef      :: !Text
  }
  deriving stock (Eq, Show)

data ProviderFailed = ProviderFailed !FailureCause !(Maybe Text)

instance Show ProviderFailed where
  show (ProviderFailed c _) = "ProviderFailed (" <> show c <> ")"

instance Exception ProviderFailed

classifyProviderError :: Text -> FailureCause
classifyProviderError err
  | has "HTTP 429"                         = CauseProviderRateLimited
  | has "HTTP 401" || has "HTTP 403"       = CauseProviderKeyRejected
  | has "timed out" || has "HTTP 408" || has "HTTP 504" = CauseProviderTimeout
  | has "stream stalled" || has "total cap while still receiving" = CauseProviderTimeout
  | has "broke off"                        = CauseReplyBrokeOff
  | has "could not reach" || has "connection or transport error" = CauseProviderUnreachable
  | otherwise                              = CauseProviderError
  where
    has marker = marker `T.isInfixOf` err

classify :: Maybe SomeException -> SomeException -> Text -> TurnFailure
classify mInner outer ref =
  let cause = case fromException outer of
        Just (ProviderFailed c _) -> c
        Nothing -> case fromException outer of
          Just (TranscriptError _ inner) ->
            maybe CauseTranscriptDead classifyCause (inner `firstJust` mInner)
          Nothing -> classifyCause outer
  in TurnFailure (headlineFor cause) cause ref

failureDetail :: Maybe SomeException -> SomeException -> Maybe Text
failureDetail mInner outer = case fromException outer of
  Just (ProviderFailed _ d) -> d
  Nothing -> case fromException outer of
    Just (TranscriptError msg inner) ->
      Just (maybe msg (T.pack . displayException) (inner `firstJust` mInner))
    Nothing -> Just (T.pack (displayException outer))

firstJust :: Maybe a -> Maybe a -> Maybe a
firstJust (Just x) _ = Just x
firstJust Nothing  y = y

classifyCause :: SomeException -> FailureCause
classifyCause e
  | isUnicode e      = CauseUnicode
  | isNoSpace e      = CauseNoSpace
  | isTooManyFiles e = CauseTooManyFiles
  | otherwise        = CauseOther (typeName e)
  where
    shown = displayException e
    isUnicode ex =
      let m = displayException ex
      in "Cannot decode byte" `isInfixOf` m || "Invalid UTF-8" `isInfixOf` m
    isNoSpace _ = "No space left on device" `isInfixOf` shown
    isTooManyFiles _ = "Too many open files" `isInfixOf` shown

typeName :: SomeException -> Text
typeName e =
  case fromException e :: Maybe IOError of
    Just _  -> "IOError"
    Nothing -> case fromException e :: Maybe ErrorCall of
      Just _  -> "ErrorCall"
      Nothing -> "Exception"

headlineFor :: FailureCause -> Text
headlineFor = \case
  CauseUnicode            -> "invalid UTF-8 in tool output"
  CauseNoSpace            -> "out of disk space"
  CauseTooManyFiles       -> "out of open file handles"
  CauseTranscriptDead     -> "the session transcript became unavailable"
  CauseProviderUnresolved -> "the model provider could not be resolved"
  CauseProviderRateLimited -> "the provider refused the request: too many requests"
  CauseProviderKeyRejected -> "the provider refused the API key"
  CauseProviderTimeout    -> "the provider did not answer in time"
  CauseProviderUnreachable -> "the provider could not be reached"
  CauseReplyBrokeOff -> "the reply broke off"
  CauseProviderError      -> "the provider returned an error"
  CauseUnusableResponse   -> "the model returned an unusable response"
  CauseImagesNotSupported -> "the model does not accept images"
  CauseContextTooLarge    -> "the conversation is too large for the model"
  CauseInterrupted -> "the turn was cut off when Seal stopped"
  CauseOther _            -> "an internal error stopped the turn"

renderCause :: FailureCause -> Text
renderCause = \case
  CauseUnicode            -> "UnicodeException"
  CauseNoSpace            -> "resource exhausted (No space left on device)"
  CauseTooManyFiles       -> "resource exhausted (Too many open files)"
  CauseTranscriptDead     -> "session transcript unavailable"
  CauseProviderUnresolved -> "model provider could not be resolved"
  CauseProviderRateLimited -> "provider rate limit"
  CauseProviderKeyRejected -> "provider key rejected"
  CauseProviderTimeout    -> "provider timeout"
  CauseProviderUnreachable -> "provider unreachable"
  CauseReplyBrokeOff -> "reply broke off"
  CauseProviderError      -> "provider error"
  CauseUnusableResponse   -> "unusable model response"
  CauseImagesNotSupported -> "images not supported"
  CauseContextTooLarge    -> "context window exceeded"
  CauseInterrupted -> "Seal stopped during the turn"
  CauseOther tn           -> tn

renderForUser :: TurnFailure -> Text
renderForUser f =
  "Turn failed \8212 " <> tfHeadline f <> "\n\n"
  <> "Cause: " <> renderCause (tfCause f) <> "\n"
  <> "Reference: " <> tfRef f

renderForChat :: TurnFailure -> Text
renderForChat f =
  "Turn failed \8212 " <> tfHeadline f <> " (ref " <> tfRef f <> ")"

renderForLog :: TurnFailure -> Text
renderForLog f =
  "turn failure: " <> tfHeadline f
  <> "; cause=" <> renderCause (tfCause f)
  <> "; ref=" <> tfRef f

renderForModel :: TurnFailure -> Message
renderForModel f = Message Assistant [CbText text]
  where
    text = "A previous turn failed: " <> tfHeadline f
      <> " (cause: " <> renderCause (tfCause f)
      <> ", ref " <> tfRef f <> ")"

causeWire :: FailureCause -> Text
causeWire = \case
  CauseUnicode            -> "unicode"
  CauseNoSpace            -> "no-space"
  CauseTooManyFiles       -> "too-many-files"
  CauseTranscriptDead     -> "transcript-dead"
  CauseProviderUnresolved -> "provider-unresolved"
  CauseProviderRateLimited -> "provider-rate-limited"
  CauseProviderKeyRejected -> "provider-key-rejected"
  CauseProviderTimeout    -> "provider-timeout"
  CauseProviderUnreachable -> "provider-unreachable"
  CauseReplyBrokeOff -> "reply-broke-off"
  CauseProviderError      -> "provider-error"
  CauseUnusableResponse   -> "unusable-response"
  CauseImagesNotSupported -> "images-not-supported"
  CauseContextTooLarge    -> "context-too-large"
  CauseInterrupted -> "interrupted"
  CauseOther tn           -> "other:" <> tn

parseCause :: Text -> FailureCause
parseCause t = case t of
  "unicode"             -> CauseUnicode
  "no-space"            -> CauseNoSpace
  "too-many-files"      -> CauseTooManyFiles
  "transcript-dead"     -> CauseTranscriptDead
  "provider-unresolved" -> CauseProviderUnresolved
  "provider-rate-limited" -> CauseProviderRateLimited
  "provider-key-rejected" -> CauseProviderKeyRejected
  "provider-timeout"    -> CauseProviderTimeout
  "provider-unreachable" -> CauseProviderUnreachable
  "reply-broke-off" -> CauseReplyBrokeOff
  "provider-error"      -> CauseProviderError
  "unusable-response"   -> CauseUnusableResponse
  "images-not-supported" -> CauseImagesNotSupported
  "context-too-large"   -> CauseContextTooLarge
  "interrupted" -> CauseInterrupted
  other                 -> maybe (CauseOther other) CauseOther (T.stripPrefix "other:" other)

instance ToJSON TurnFailure where
  toJSON f = object
    [ "headline" .= tfHeadline f
    , "cause"    .= causeWire (tfCause f)
    , "ref"      .= tfRef f
    ]

instance FromJSON TurnFailure where
  parseJSON = withObject "TurnFailure" $ \o ->
    TurnFailure
      <$> o .: "headline"
      <*> (parseCause <$> o .: "cause")
      <*> o .: "ref"
