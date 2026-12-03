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
-- The limits (largest file, files per message, unsent bytes per session)
-- come from the settings, read at request time ('loadAttachmentLimits'), so
-- a change applies without a restart. A session's unsent uploads count
-- uploads still being stored; sent ones do not count.
--
-- The store lives in memory. After a restart, unsent uploads are forgotten
-- (the files stay in the working copy); sent ones live on in the transcript,
-- which is the source of truth for showing them.
module Seal.Gateway.Attachments
  ( AttachmentStore
  , newAttachmentStore
  , loadAttachmentLimits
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
import Katip (Severity (..), ls)

import Seal.Attachment
import Seal.Config.File (loadRuntimeConfig, resolveAttachmentLimits)
import Seal.Core.Types (SessionId)
import Seal.Gateway.ApiError (apiErrorJson, codeForStatus)
import Seal.Logging.Global (globalLogIO)
import Seal.Security.Crypto (generateToken, sha256Hash)
import Seal.Tools.Exec.UntrustedIO (UntrustedIO (..), renderUntrustedErr)

-- | One uploaded attachment and whether it was sent.
data Stored = Stored
  { _stored_session :: !SessionId
  , _stored_ref :: !AttachmentRef
  , _stored_sent :: !Bool
  }

-- | A client upload id is either still being stored (with the bytes it has
-- reserved against the session's limit) or answered.
data Slot = SlotBusy !Int | SlotDone !Text

data StoreState = StoreState
  { _storeState_byId :: !(Map Text Stored)
  , _storeState_byUpload :: !(Map (SessionId, UploadId) Slot)
  }

newtype AttachmentStore = AttachmentStore (TVar StoreState)

newAttachmentStore :: IO AttachmentStore
newAttachmentStore = AttachmentStore <$> newTVarIO (StoreState Map.empty Map.empty)

-- | The attachment limits from the settings file at @cfgPath@. A file that
-- cannot be read, or a value out of range, gives the built-in default for
-- that limit and a log line.
loadAttachmentLimits :: FilePath -> IO AttachmentLimits
loadAttachmentLimits cfgPath = do
  eCfg <- loadRuntimeConfig cfgPath
  case eCfg of
    Left err -> do
      globalLogIO WarningS (ls ("attachments: settings unreadable, using the default limits: " <> err))
      pure defaultAttachmentLimits
    Right cfg -> do
      let (limits, warnings) = resolveAttachmentLimits cfg
      mapM_ (globalLogIO WarningS . ls) warnings
      pure limits

-- | The bytes a session holds in unsent uploads, including the bytes
-- reserved by uploads still being stored, leaving out one upload id.
unsentBytes :: SessionId -> (SessionId, UploadId) -> StoreState -> Int
unsentBytes sid skip st =
  sum [ _attachmentRef_size (_stored_ref s)
      | s <- Map.elems (_storeState_byId st), _stored_session s == sid, not (_stored_sent s) ]
  + sum [ n | (key@(ksid, _), SlotBusy n) <- Map.toList (_storeState_byUpload st), ksid == sid, key /= skip ]

-- | Why an attachment request was refused. Each has a fixed wire reason.
data AttachmentError
  = AttBadRequest Text      -- ^ a missing or malformed field
  | AttTooLarge !Int        -- ^ the file is over the largest file (bytes)
  | AttTooMany !Int         -- ^ more than the most files per message
  | AttSessionLimit !Int    -- ^ the session's unsent uploads would pass this many bytes
  | AttInProgress           -- ^ the same uploadId is still being stored
  | AttUnknown              -- ^ no such attachment for this session
  | AttAlreadySent          -- ^ the attachment was already sent once
  | AttStoreFailed Text     -- ^ the working copy refused the file
  deriving stock (Eq, Show)

attachmentErrorStatus :: AttachmentError -> Status
attachmentErrorStatus = \case
  AttBadRequest _ -> status400
  AttTooLarge _ -> status413
  AttTooMany _ -> status400
  AttSessionLimit _ -> status413
  AttInProgress -> status409
  AttUnknown -> status404
  AttAlreadySent -> status409
  AttStoreFailed _ -> status502

-- | The wire reason: a fixed word the frontend can switch on.
attachmentErrorReason :: AttachmentError -> Text
attachmentErrorReason = \case
  AttBadRequest _ -> "invalid-request"
  AttTooLarge _ -> "too-large"
  AttTooMany _ -> "too-many"
  AttSessionLimit _ -> "session-upload-limit"
  AttInProgress -> "upload-in-progress"
  AttUnknown -> "unknown-attachment"
  AttAlreadySent -> "already-sent"
  AttStoreFailed _ -> "store-failed"

attachmentErrorMessage :: AttachmentError -> Text
attachmentErrorMessage = \case
  AttBadRequest m -> m
  AttTooLarge n -> "the file is larger than " <> megabytes n
  AttTooMany n -> "a message can carry at most " <> T.pack (show n) <> " attachments"
  AttSessionLimit n -> "this session's files that were not sent yet would pass "
    <> megabytes n <> "; send some first"
  AttInProgress -> "this upload is still being stored"
  AttUnknown -> "no such attachment in this session"
  AttAlreadySent -> "this attachment was already sent"
  AttStoreFailed _ -> "the file could not be stored in the working copy"

-- | A byte count as whole megabytes, for messages.
megabytes :: Int -> Text
megabytes n = T.pack (show (n `div` (1024 * 1024))) <> " MB"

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

-- | Store one upload under the given limits. @readBody@ reads the request
-- body up to the given number of bytes ('Left' when it is longer); @uio@ is
-- the session's untrusted-side capability.
handleUpload
  :: AttachmentStore -> AttachmentLimits -> UntrustedIO -> SessionId -> UploadRequest
  -> (Int -> IO (Either () ByteString))
  -> IO (Either AttachmentError AttachmentRef)
handleUpload (AttachmentStore tv) limits uio sid req readBody =
  case (_uploadRequest_uploadId req, _uploadRequest_name req) of
    (Nothing, _) -> pure (Left (AttBadRequest "uploadId is required"))
    (_, Nothing) -> pure (Left (AttBadRequest "name is required"))
    (Just rawId, Just rawName)
      | T.null (T.strip rawName) -> pure (Left (AttBadRequest "name is required"))
      | maybe False (> maxFile) (_uploadRequest_declaredLength req) -> pure (Left (AttTooLarge maxFile))
      | otherwise -> case mkUploadId rawId of
          Left e -> pure (Left (AttBadRequest e))
          Right uid -> do
            claim <- atomically (claimSlot (sid, uid))
            case claim of
              Left err -> pure (Left err)
              Right (Just ref) -> pure (Right ref)
              Right Nothing -> do
                r <- storeUpload (sid, uid) rawName
                atomically (finishSlot (sid, uid) r)
                pure r
  where
    maxFile = min attachmentBytesCeiling (_attachmentLimits_maxFileBytes limits)
    limit = _attachmentLimits_maxUnsentBytesPerSession limits
    claimSlot key = do
      st <- readTVar tv
      case Map.lookup key (_storeState_byUpload st) of
        Just (SlotBusy _) -> pure (Left AttInProgress)
        Just (SlotDone aid) -> pure (Right (_stored_ref <$> Map.lookup aid (_storeState_byId st)))
        Nothing
          | Just n <- _uploadRequest_declaredLength req
          , unsentBytes sid key st + n > limit -> pure (Left (AttSessionLimit limit))
          | otherwise -> do
              writeTVar tv st { _storeState_byUpload = Map.insert key (SlotBusy 0) (_storeState_byUpload st) }
              pure (Right Nothing)
    -- Reserve the read bytes against the session's limit, or give the slot
    -- up when they do not fit.
    reserve key n = do
      st <- readTVar tv
      if unsentBytes sid key st + n > limit
        then do
          writeTVar tv st { _storeState_byUpload = Map.delete key (_storeState_byUpload st) }
          pure False
        else do
          writeTVar tv st { _storeState_byUpload = Map.insert key (SlotBusy n) (_storeState_byUpload st) }
          pure True
    finishSlot key = \case
      Left _ -> modifyTVar' tv $ \st ->
        st { _storeState_byUpload = Map.delete key (_storeState_byUpload st) }
      Right ref -> modifyTVar' tv $ \st -> st
        { _storeState_byUpload = Map.insert key (SlotDone (_attachmentRef_id ref)) (_storeState_byUpload st)
        , _storeState_byId = Map.insert (_attachmentRef_id ref) (Stored sid ref False) (_storeState_byId st)
        }
    storeUpload key rawName = do
      eBody <- readBody maxFile
      case eBody of
        Left () -> pure (Left (AttTooLarge maxFile))
        Right bytes -> do
          fits <- atomically (reserve key (BS.length bytes))
          if fits then writeUpload rawName bytes else pure (Left (AttSessionLimit limit))
    writeUpload rawName bytes = do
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
          back <- uioReadUpload uio name attachmentBytesCeiling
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
            , _attachmentRef_pixels = imageSizeOf (_uploadRequest_declaredType req) bytes
            })

-- | Mark the given attachments as sent with a message to @sid@ and return
-- them, or refuse the whole set: at most @maxFiles@, each uploaded to this
-- session, none sent before, no id twice.
takeAttachments :: AttachmentStore -> Int -> SessionId -> [Text] -> IO (Either AttachmentError [AttachmentRef])
takeAttachments (AttachmentStore tv) maxFiles sid ids
  | length ids > maxFiles = pure (Left (AttTooMany maxFiles))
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
