{-# LANGUAGE OverloadedStrings #-}
-- | Files and images a person attaches to a chat message, on the gateway
-- side: the upload route's work and the store of uploaded-but-unsent
-- attachments.
--
-- An upload is stored in the session's working copy through the
-- untrusted-side capability ('uioWriteUpload'), so it works the same in local
-- and remote mode and never touches the seal home. The store remembers, per
-- session, which attachments exist and whether they were sent: an attachment
-- belongs to the session it was uploaded to and can be sent once. A repeated
-- client @uploadId@ gets the first upload's answer and stores nothing twice.
--
-- The store lives in memory. After a restart, unsent uploads are forgotten
-- (the files stay in the working copy); sent ones live on in the transcript,
-- which is the source of truth for showing them.
module Seal.Gateway.Attachments
  ( AttachmentStore
  , newAttachmentStore
  , AttachmentError (..)
  , attachmentErrorStatus
  , attachmentErrorJson
  , UploadRequest (..)
  , handleUpload
  , takeAttachments
  , lookupAttachment
  , attachmentJson
  ) where

import Control.Concurrent.STM
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Types (Status, status400, status404, status409, status413, status502)

import Seal.Attachment
import Seal.Core.Types (SessionId)
import Seal.Gateway.ApiError (apiErrorJson, codeForStatus)
import Seal.Security.Crypto (generateToken, sha256Hash)
import Seal.Tools.Exec.UntrustedIO (UntrustedIO (..), renderUntrustedErr)

-- | One uploaded attachment and whether it was sent.
data Stored = Stored
  { _stored_session :: !SessionId
  , _stored_ref :: !AttachmentRef
  , _stored_sent :: !Bool
  }

-- | A client upload id is either still being stored or answered.
data Slot = SlotBusy | SlotDone !Text

data StoreState = StoreState
  { _storeState_byId :: !(Map Text Stored)
  , _storeState_byUpload :: !(Map (SessionId, UploadId) Slot)
  }

newtype AttachmentStore = AttachmentStore (TVar StoreState)

newAttachmentStore :: IO AttachmentStore
newAttachmentStore = AttachmentStore <$> newTVarIO (StoreState Map.empty Map.empty)

-- | Why an attachment request was refused. Each has a fixed wire reason.
data AttachmentError
  = AttBadRequest Text      -- ^ a missing or malformed field
  | AttTooLarge             -- ^ the file is over 'maxAttachmentBytes'
  | AttTooMany              -- ^ more than 'maxAttachmentsPerMessage'
  | AttInProgress           -- ^ the same uploadId is still being stored
  | AttUnknown              -- ^ no such attachment for this session
  | AttAlreadySent          -- ^ the attachment was already sent once
  | AttStoreFailed Text     -- ^ the working copy refused the file
  deriving stock (Eq, Show)

attachmentErrorStatus :: AttachmentError -> Status
attachmentErrorStatus = \case
  AttBadRequest _ -> status400
  AttTooLarge -> status413
  AttTooMany -> status400
  AttInProgress -> status409
  AttUnknown -> status404
  AttAlreadySent -> status409
  AttStoreFailed _ -> status502

-- | The wire reason: a fixed word the frontend can switch on.
attachmentErrorReason :: AttachmentError -> Text
attachmentErrorReason = \case
  AttBadRequest _ -> "invalid-request"
  AttTooLarge -> "too-large"
  AttTooMany -> "too-many"
  AttInProgress -> "upload-in-progress"
  AttUnknown -> "unknown-attachment"
  AttAlreadySent -> "already-sent"
  AttStoreFailed _ -> "store-failed"

attachmentErrorMessage :: AttachmentError -> Text
attachmentErrorMessage = \case
  AttBadRequest m -> m
  AttTooLarge -> "the file is larger than " <> T.pack (show (maxAttachmentBytes `div` (1024 * 1024))) <> " MB"
  AttTooMany -> "a message can carry at most " <> T.pack (show maxAttachmentsPerMessage) <> " attachments"
  AttInProgress -> "this upload is still being stored"
  AttUnknown -> "no such attachment in this session"
  AttAlreadySent -> "this attachment was already sent"
  AttStoreFailed _ -> "the file could not be stored in the working copy"

-- | @{error, code, reason}@: the usual error shape plus the fixed reason.
attachmentErrorJson :: AttachmentError -> Value
attachmentErrorJson e = case apiErrorJson (codeForStatus (attachmentErrorStatus e)) (attachmentErrorMessage e) of
  Object o -> Object (KeyMap.insert "reason" (String (attachmentErrorReason e)) o)
  other -> other

-- | What the upload route read from the request.
data UploadRequest = UploadRequest
  { _uploadRequest_name :: !(Maybe Text)
  , _uploadRequest_uploadId :: !(Maybe Text)
  , _uploadRequest_declaredType :: !Text
  , _uploadRequest_declaredLength :: !(Maybe Int)
  }

-- | The reply for one attachment:
-- @{attachmentId, name, size, kind, mediaType, path}@.
attachmentJson :: AttachmentRef -> Value
attachmentJson r = object
  [ "attachmentId" .= _attachmentRef_id r
  , "name" .= _attachmentRef_name r
  , "size" .= _attachmentRef_size r
  , "kind" .= _attachmentRef_kind r
  , "mediaType" .= _attachmentRef_mediaType r
  , "path" .= uploadRelPath (_attachmentRef_file r)
  ]

-- | Store one upload. @readBody@ reads the request body up to the given
-- number of bytes ('Left' when it is longer); @uio@ is the session's
-- untrusted-side capability.
handleUpload
  :: AttachmentStore -> UntrustedIO -> SessionId -> UploadRequest
  -> (Int -> IO (Either () ByteString))
  -> IO (Either AttachmentError AttachmentRef)
handleUpload (AttachmentStore tv) uio sid req readBody =
  case (_uploadRequest_uploadId req, _uploadRequest_name req) of
    (Nothing, _) -> pure (Left (AttBadRequest "uploadId is required"))
    (_, Nothing) -> pure (Left (AttBadRequest "name is required"))
    (Just rawId, Just rawName)
      | T.null (T.strip rawName) -> pure (Left (AttBadRequest "name is required"))
      | maybe False (> maxAttachmentBytes) (_uploadRequest_declaredLength req) -> pure (Left AttTooLarge)
      | otherwise -> case mkUploadId rawId of
          Left e -> pure (Left (AttBadRequest e))
          Right uid -> do
            claim <- atomically (claimSlot (sid, uid))
            case claim of
              Left err -> pure (Left err)
              Right (Just ref) -> pure (Right ref)
              Right Nothing -> do
                r <- storeUpload rawName
                atomically (finishSlot (sid, uid) r)
                pure r
  where
    claimSlot key = do
      st <- readTVar tv
      case Map.lookup key (_storeState_byUpload st) of
        Just SlotBusy -> pure (Left AttInProgress)
        Just (SlotDone aid) -> pure (Right (_stored_ref <$> Map.lookup aid (_storeState_byId st)))
        Nothing -> do
          writeTVar tv st { _storeState_byUpload = Map.insert key SlotBusy (_storeState_byUpload st) }
          pure (Right Nothing)
    finishSlot key = \case
      Left _ -> modifyTVar' tv $ \st ->
        st { _storeState_byUpload = Map.delete key (_storeState_byUpload st) }
      Right ref -> modifyTVar' tv $ \st -> st
        { _storeState_byUpload = Map.insert key (SlotDone (_attachmentRef_id ref)) (_storeState_byUpload st)
        , _storeState_byId = Map.insert (_attachmentRef_id ref) (Stored sid ref False) (_storeState_byId st)
        }
    storeUpload rawName = do
      eBody <- readBody maxAttachmentBytes
      case eBody of
        Left () -> pure (Left AttTooLarge)
        Right bytes -> do
          let digest = TE.decodeLatin1 (sha256Hash bytes)
              (kind, mediaType) = classifyUpload (_uploadRequest_declaredType req) bytes
              fmt = case (kind, sniffImage bytes) of
                (KindImage, Just (f, _, _)) -> Just f
                _ -> Nothing
              name = uploadNameFor digest rawName fmt
          stored <- uioWriteUpload uio name bytes
          ok <- case stored of
            Right _ -> pure (Right ())
            Left err -> do
              -- The stored name starts with the content hash, so the same
              -- file uploaded again under a new uploadId lands on the same
              -- name. That is fine when the file there is the same.
              back <- uioReadUpload uio name maxAttachmentBytes
              pure $ case back of
                Right existing | sha256Hash existing == sha256Hash bytes -> Right ()
                _ -> Left (AttStoreFailed (renderUntrustedErr err))
          case ok of
            Left e -> pure (Left e)
            Right () -> do
              token <- generateToken 12
              pure (Right AttachmentRef
                { _attachmentRef_id = "att_" <> token
                , _attachmentRef_name = displayName rawName
                , _attachmentRef_file = name
                , _attachmentRef_kind = kind
                , _attachmentRef_mediaType = mediaType
                , _attachmentRef_size = BS.length bytes
                , _attachmentRef_sha256 = digest
                })

-- | Mark the given attachments as sent with a message to @sid@ and return
-- them, or refuse the whole set: at most 'maxAttachmentsPerMessage', each
-- uploaded to this session, none sent before, no id twice.
takeAttachments :: AttachmentStore -> SessionId -> [Text] -> IO (Either AttachmentError [AttachmentRef])
takeAttachments (AttachmentStore tv) sid ids
  | length ids > maxAttachmentsPerMessage = pure (Left AttTooMany)
  | nub ids /= ids = pure (Left (AttBadRequest "an attachment is listed twice"))
  | otherwise = atomically $ do
      st <- readTVar tv
      let checkOne aid = case Map.lookup aid (_storeState_byId st) of
            Just s | _stored_session s /= sid -> Left AttUnknown
                   | _stored_sent s -> Left AttAlreadySent
                   | otherwise -> Right (_stored_ref s)
            Nothing -> Left AttUnknown
      case traverse checkOne ids of
        Left e -> pure (Left e)
        Right refs -> do
          writeTVar tv st
            { _storeState_byId = foldr (Map.adjust (\s -> s { _stored_sent = True })) (_storeState_byId st) ids }
          pure (Right refs)

-- | An attachment uploaded to @sid@ (sent or not), if the store knows it.
lookupAttachment :: AttachmentStore -> SessionId -> Text -> IO (Maybe AttachmentRef)
lookupAttachment (AttachmentStore tv) sid aid = do
  st <- readTVarIO tv
  pure $ case Map.lookup aid (_storeState_byId st) of
    Just s | _stored_session s == sid -> Just (_stored_ref s)
    _ -> Nothing
