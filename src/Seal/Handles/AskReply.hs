{-# LANGUAGE OverloadedStrings #-}
module Seal.Handles.AskReply
  ( AskReplyStore
  , AskId (..)
  , askIdText
  , parseAskId
  , PendingAsk (..)
  , AskOutcome (..)
  , AskReply (..)
  , ApprovalScope (..)
  , ApprovalCache
  , newApprovalCache
  , approvalScopeText
  , parseApprovalScope
  , newAskReplyStore
  , AskKind (..)
  , askHuman
  , askGate
  , parseGateReply
  , gateDeliveryWord
  , sentinelTimedOut
  , sentinelCancelled
  , noPromptReply
  , lookupAskKind
  , deliverAnswer
  , deliverNextAnswer

  , deliverNextAnswerResolved
  , deliverNextAnswerResolvedId
  , deliverNextAnswerResolvedAny
  , resolveOptionIndex

  , cancelAsk
  , cancelSessionAsks
  , pendingForSession
  , lookupAsk
  , checkApproval
  , recordApproval
  , QuestionOption (..)
  , validateOptions
  , askHumanWithOptions
  , PendingQuestionInfo (..)
  , formatQuestionWithOptions
  ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.STM
  ( TMVar, TVar, atomically, modifyTVar', newEmptyTMVarIO, newTVarIO, readTVar, readTVarIO
  , takeTMVar, tryPutTMVar, writeTVar, tryReadTMVar )
import Control.Exception (onException)
import Control.Monad (void)
import Data.Aeson (FromJSON (..), ToJSON (..), Value, object, withObject, (.:), (.:?), (.!=), (.=))
import Data.Aeson.Key (fromText)
import Data.Bits ((.&.), (.|.), complement)
import Data.ByteString qualified as BS
import Data.IORef (IORef, newIORef, readIORef)
import Data.List (nub, sortBy)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Read qualified as TR (decimal)
import Data.Time (UTCTime, getCurrentTime)
import Data.UUID.Types qualified as U
import Data.Word (Word64)
import GHC.Generics (Generic)
import System.Random (randomIO)

import Seal.Core.Types (OpName (..), SessionId)

newtype AskId = AskId Text
  deriving stock (Eq, Ord, Show, Generic)

askIdText :: AskId -> Text
askIdText (AskId t) = t

parseAskId :: Text -> Either Text AskId
parseAskId t
  | isValidUuidText t = Right (AskId t)
  | otherwise         = Left ("invalid AskId: " <> t)

isValidUuidText :: Text -> Bool
isValidUuidText t = case U.fromString (T.unpack t) of
  Just _  -> True
  Nothing -> False

newAskId :: IO AskId
newAskId = do
  w1 <- randomIO
  w2 <- randomIO
  let v1 = (w1 .&. complement 0x0000F000) .|. (0x4000 :: Word64)
      v2 = (w2 .|. 0x8000000000000000) .&. complement 0x4000000000000000
  pure (AskId (T.pack (U.toString (U.fromWords64 v1 v2))))

data AskOutcome = AoAnswered | AoCancelled | AoTimedOut
  deriving stock (Eq, Show)

data ApprovalScope
  = ScopeOnce
  | ScopeForSession
  | ScopeAlways
  | ScopeRejected
  deriving stock (Eq, Show)

approvalScopeText :: ApprovalScope -> Text
approvalScopeText ScopeOnce        = "once"
approvalScopeText ScopeForSession  = "for_session"
approvalScopeText ScopeAlways      = "always"
approvalScopeText ScopeRejected    = "rejected"

instance ToJSON ApprovalScope where
  toJSON = toJSON . approvalScopeText

parseApprovalScope :: Text -> Either Text ApprovalScope
parseApprovalScope t = case T.toLower t of
  "once"        -> Right ScopeOnce
  "for_session" -> Right ScopeForSession
  "always"      -> Right ScopeAlways
  "rejected"    -> Right ScopeRejected
  _             -> Left ("unknown approval scope: " <> t)

data AskKind
  = AkAskHuman
  | AkGate
  deriving stock (Eq, Show)

instance ToJSON AskKind where
  toJSON AkAskHuman = toJSON ("ask_human" :: Text)
  toJSON AkGate     = toJSON ("gate" :: Text)

-- | The gate-reply grammar accepted by the loop — the union of surfaces:
-- the interactive readline button-equivalents (@y@\/@yes@\/@n@\/@no@), the
-- explicit scope words, and the wire forms. 'Nothing' on unrecognized
-- text — a non-answer, which is NEVER a rejection (the loop re-prompts).
parseGateReply :: Text -> Maybe ApprovalScope
parseGateReply t = case T.toLower (T.strip t) of
    "y"   -> Just ScopeOnce
    "yes" -> Just ScopeOnce
    "n"   -> Just ScopeRejected
    "no"  -> Just ScopeRejected
    _     -> gateDeliveryWord t

gateDeliveryWord :: Text -> Maybe ApprovalScope
gateDeliveryWord t = case T.toLower (T.strip t) of
    "once"              -> Just ScopeOnce
    "allow once"        -> Just ScopeOnce
    "for_session"       -> Just ScopeForSession
    "for session"       -> Just ScopeForSession
    "allow for session" -> Just ScopeForSession
    "always"            -> Just ScopeAlways
    "allow always"      -> Just ScopeAlways
    "reject"            -> Just ScopeRejected
    "rejected"          -> Just ScopeRejected
    _                   -> Nothing

sentinelTimedOut :: Text
sentinelTimedOut = "timed out"

sentinelCancelled :: Text
sentinelCancelled = "cancelled"

noPromptReply :: Text
noPromptReply = "child agents cannot prompt"

data AskReply = AskReply
  { arScope :: ApprovalScope
  , arText  :: Text
  } deriving stock (Eq, Show)

-- | One discrete choice offered to the human alongside an @ASK_HUMAN@
-- question. The 'qoLabel' is the value returned to the agent when the human
-- picks this choice; the 'qoDescription' is a one-line explanation shown
-- alongside the button (may be empty). Labels MUST be non-empty, ≤ 64
-- bytes (UTF-8), and unique within one question's offer set — enforced by
-- 'validateOptions'.
data QuestionOption = QuestionOption
  { qoLabel       :: !Text
  , qoDescription :: !Text
  } deriving stock (Eq, Show, Generic)

instance ToJSON QuestionOption where
  toJSON (QuestionOption lbl desc) = object
    [ fromText "label" .= lbl
    , fromText "description" .= desc
    ]

instance FromJSON QuestionOption where
  parseJSON = withObject "QuestionOption" $ \o -> QuestionOption
    <$> o .: fromText "label"
    <*> o .:? fromText "description" .!= ""

validateOptions :: [QuestionOption] -> Either Text [QuestionOption]
validateOptions [] = Left "options must be non-empty"
validateOptions opts
  | length opts > 8 = Left "options must be at most 8"
  | otherwise = case foldr checkOpt (Right []) opts of
      Left e -> Left e
      Right _ ->
        let labels = map qoLabel opts
        in if length labels /= length (nub labels)
             then Left "option labels must be unique"
             else Right opts
  where
    checkOpt _ (Left e) = Left e
    checkOpt opt@(QuestionOption lbl desc) (Right acc)
      | T.null lbl          = Left "option label must be non-empty"
      | labelBytes > 64     = Left ("option label exceeds 64 bytes: " <> lbl)
      | T.length desc > 200 = Left ("option description exceeds 200 chars: " <> qoLabel opt)
      | otherwise           = Right (opt : acc)
      where
        labelBytes = BS.length (TE.encodeUtf8 lbl)

formatQuestionWithOptions :: Text -> [QuestionOption] -> Text
formatQuestionWithOptions question [] = question
formatQuestionWithOptions question opts =
  question
  <> "\n\n"
  <> T.intercalate "\n" (zipWith formatLine [1 :: Int ..] opts)
  <> "\n\nReply with a number or type your own answer."
  where
    formatLine n (QuestionOption lbl desc)
      | T.null desc = T.pack (show n <> ") ") <> lbl
      | otherwise   = T.pack (show n <> ") ") <> lbl <> " — " <> desc

data PendingAsk = PendingAsk
  { paId        :: AskId
  , paKind      :: AskKind
  , paSession   :: SessionId
  , paQuestion  :: Text
  , paCreatedAt :: UTCTime
  , paMeta      :: Maybe Value
  , paOptions   :: [QuestionOption]
  , paSlot      :: TMVar (Either AskOutcome AskReply)
  }

data PendingQuestionInfo = PendingQuestionInfo
  { pqiId        :: !AskId
  , pqiKind      :: !AskKind
  , pqiSession   :: !SessionId
  , pqiQuestion  :: !Text
  , pqiCreatedAt :: !UTCTime
  , pqiMeta      :: !(Maybe Value)
  , pqiOptions   :: ![QuestionOption]
  } deriving stock (Eq, Show)

data AskReplyStore = AskReplyStore
  { arsPending   :: TVar (Map AskId PendingAsk)
  , arsTimeoutUs :: IORef Int
  }

newAskReplyStore :: Int -> IO AskReplyStore
newAskReplyStore timeoutUs =
  AskReplyStore <$> newTVarIO Map.empty <*> newIORef timeoutUs

data ApprovalCache = ApprovalCache
  { acSession  :: TVar (Map (SessionId, OpName) ApprovalScope)
  , acGlobal   :: TVar (Set OpName)
  }

newApprovalCache :: IO ApprovalCache
newApprovalCache = ApprovalCache <$> newTVarIO Map.empty <*> newTVarIO Set.empty

checkApproval :: ApprovalCache -> SessionId -> OpName -> IO (Maybe ApprovalScope)
checkApproval cache sid opName = do
  global <- readTVarIO (acGlobal cache)
  if opName `Set.member` global
    then pure (Just ScopeAlways)
    else do
      m <- readTVarIO (acSession cache)
      pure (Map.lookup (sid, opName) m)

recordApproval :: ApprovalCache -> SessionId -> OpName -> ApprovalScope -> IO ()
recordApproval cache sid opName scope =
  case scope of
    ScopeOnce       -> pure ()
    ScopeForSession -> atomically (modifyTVar' (acSession cache) (Map.insert (sid, opName) ScopeForSession))
    ScopeAlways     -> atomically (modifyTVar' (acGlobal cache) (Set.insert opName))
    ScopeRejected   -> atomically (modifyTVar' (acSession cache) (Map.insert (sid, opName) ScopeRejected))

askHuman
  :: AskReplyStore
  -> SessionId
  -> Text
  -> (AskId -> IO ())
  -> IO (Either AskOutcome Text)
askHuman store sid question notify = do
  r <- askHumanCore store sid AkAskHuman question Nothing [] notify
  pure (case r of
    Left o   -> Left o
    Right ar -> Right (arText ar))

askGate
  :: AskReplyStore
  -> SessionId
  -> Text
  -> Maybe Value
  -> (AskId -> IO ())
  -> IO (Either AskOutcome AskReply)
askGate store sid question meta =
  askHumanCore store sid AkGate question meta []

askHumanWithOptions
  :: AskReplyStore
  -> SessionId
  -> Text
  -> [QuestionOption]
  -> (AskId -> IO ())
  -> IO (Either AskOutcome Text)
askHumanWithOptions store sid question opts notify = do
  r <- askHumanCore store sid AkAskHuman question Nothing opts notify
  pure (case r of
    Left o   -> Left o
    Right ar -> Right (arText ar))

askHumanCore
  :: AskReplyStore
  -> SessionId
  -> AskKind
  -> Text
  -> Maybe Value
  -> [QuestionOption]
  -> (AskId -> IO ())
  -> IO (Either AskOutcome AskReply)
askHumanCore store sid kind question meta opts notify = do
  qid <- newAskId
  slot <- newEmptyTMVarIO
  now <- getCurrentTime
  let pa = PendingAsk { paId = qid, paKind = kind, paSession = sid, paQuestion = question
                      , paCreatedAt = now, paMeta = meta, paOptions = opts, paSlot = slot }
  atomically (modifyTVar' (arsPending store) (Map.insert qid pa))
  let reap = atomically (modifyTVar' (arsPending store) (Map.delete qid))
      wait = do
        notify qid
        timeoutUs <- readIORef (arsTimeoutUs store)
        if timeoutUs <= 0
          then atomically (takeTMVar slot)
          else do
            _ <- forkIO $ do
              threadDelay timeoutUs
              atomically $ do
                m <- readTVar (arsPending store)
                case Map.lookup qid m of
                  Nothing -> pure ()
                  Just pendingPa -> void (tryPutTMVar (paSlot pendingPa) (Left AoTimedOut))
            atomically (takeTMVar slot)
  wait `onException` reap

deliverAnswer :: AskReplyStore -> AskId -> AskReply -> IO Bool
deliverAnswer store qid reply = do
  mPa <- atomically $ do
    m <- readTVar (arsPending store)
    case Map.lookup qid m of
      Nothing -> pure Nothing
      Just pa -> do
        let slot = paSlot pa
        won <- tryPutTMVar slot (Right reply)
        if won
          then writeTVar (arsPending store) (Map.delete qid m) >> pure (Just pa)
          else pure Nothing
  pure (case mPa of Just _ -> True; Nothing -> False)

data DeliverySurface
  = DsButtons
  | DsButtonless
  deriving stock (Eq, Show)

routeInMap
  :: DeliverySurface
  -> (SessionId -> Bool)
  -> Text
  -> Map AskId PendingAsk
  -> Maybe (PendingAsk, AskReply)
routeInMap surface matches body m =
  case surface of
    DsButtons -> askHumanTarget
    DsButtonless ->
      case gateDeliveryWord body of
        Just scope ->
          case oldestBy isGate of
            Just pa -> Just (pa, AskReply scope (approvalScopeText scope))
            Nothing -> askHumanTarget
        Nothing -> askHumanTarget
  where
    oldestBy p = case filter p (sortByCreatedAt (Map.elems m)) of
      pa : _ -> Just pa
      []     -> Nothing
    isGate pa  = matches (paSession pa) && paKind pa == AkGate
    isHuman pa = matches (paSession pa) && paKind pa == AkAskHuman
    askHumanTarget = case oldestBy isHuman of
      Just pa -> Just (pa, AskReply ScopeOnce (resolveOptionIndex body (paOptions pa)))
      Nothing -> Nothing

deliverRouted
  :: DeliverySurface -> (SessionId -> Bool) -> AskReplyStore -> Text
  -> IO (Maybe (AskId, AskReply, Bool))
deliverRouted surface matches store body =
  atomically $ do
    m <- readTVar (arsPending store)
    case routeInMap surface matches body m of
      Nothing -> pure Nothing
      Just (pa, reply) -> do
        won <- tryPutTMVar (paSlot pa) (Right reply)
        writeTVar (arsPending store) (Map.delete (paId pa) m)
        pure (Just (paId pa, reply, won))

deliverNextAnswer :: AskReplyStore -> SessionId -> Text -> IO Bool
deliverNextAnswer store sid ans = do
  mR <- deliverRouted DsButtonless (== sid) store ans
  case mR of
    Just (_, _, won) -> pure won
    Nothing          -> pure False

sortByCreatedAt :: [PendingAsk] -> [PendingAsk]
sortByCreatedAt = sortBy (\a b -> compare (paCreatedAt a) (paCreatedAt b))

resolveOptionIndex :: Text -> [QuestionOption] -> Text
resolveOptionIndex body opts =
  let stripped = T.strip body
  in case TR.decimal stripped :: Either String (Integer, Text) of
       Right (n, rest) | T.null rest && n >= 1 && n <= fromIntegral (length opts) ->
         maybe body qoLabel (indexAt (fromInteger n - 1) opts)
       _ -> body
  where
    indexAt :: Int -> [a] -> Maybe a
    indexAt 0 (x : _) = Just x
    indexAt k (_ : xs) | k > 0 = indexAt (k - 1) xs
    indexAt _ _ = Nothing

deliverNextAnswerResolved :: AskReplyStore -> SessionId -> Text -> IO (Text, Bool)
deliverNextAnswerResolved store sid body = do
  mR <- deliverRouted DsButtonless (== sid) store body
  case mR of
    Just (_, reply, won) -> pure (arText reply, won)
    Nothing              -> pure (body, False)

-- | 'deliverNextAnswerResolved' plus the 'AskId' of the question that was
-- resolved. The gateway's @POST \/api\/sessions\/:id\/send@ path needs the id
-- so it can broadcast @ask_resolved@ (which dismisses the question in the web
-- UI). Reading the id first and delivering second would reintroduce the
-- TOCTOU race the single-transaction design exists to remove, so both the
-- resolution and the id come out of one STM transaction.
--
-- 'Nothing' when the session has no pending question — the body was not an
-- answer. 'Just' carries @(question id, resolved text, accepted)@: on a
-- concurrent resolution the question is dropped and @accepted@ is 'False'
-- (the text was not delivered).
--
-- This is the WEB-COMPOSER delivery — a button surface: free text NEVER
-- answers a confirmation gate (approval buttons and the kind-aware cancel
-- route resolve gates); text answers the oldest pending ASK_HUMAN only.
-- Nothing is delivered to gates, including gate scope words — an ordinary
-- message can never silently resolve an approval.
deliverNextAnswerResolvedId
  :: AskReplyStore -> SessionId -> Text -> IO (Maybe (AskId, Text, Bool))
deliverNextAnswerResolvedId store sid body =
  deliverRouted DsButtons (== sid) store body >>= \mR ->
    pure (case mR of
            Just (qid, reply, won) -> Just (qid, arText reply, won)
            Nothing                -> Nothing)

deliverNextAnswerResolvedAny :: AskReplyStore -> Text -> IO (Text, Bool)
deliverNextAnswerResolvedAny store body = do
  mR <- deliverRouted DsButtonless (const True) store body
  case mR of
    Just (_, reply, won) -> pure (arText reply, won)
    Nothing              -> pure (body, False)

cancelAsk :: AskReplyStore -> AskId -> IO Bool
cancelAsk store qid = do
  mPa <- atomically $ do
    m <- readTVar (arsPending store)
    case Map.lookup qid m of
      Nothing -> pure Nothing
      Just pa -> do
        won <- tryPutTMVar (paSlot pa) (Left AoCancelled)
        if won
          then writeTVar (arsPending store) (Map.delete qid m) >> pure (Just pa)
          else pure Nothing
  pure (case mPa of Just _ -> True; Nothing -> False)

cancelSessionAsks :: AskReplyStore -> SessionId -> IO ()
cancelSessionAsks store sid = do
  toCancel <- atomically $ do
    m <- readTVar (arsPending store)
    let matching = Map.filter (\pa -> paSession pa == sid) m
        remaining = Map.difference m matching
    writeTVar (arsPending store) remaining
    pure (Map.elems matching)
  mapM_ (\pa -> atomically (void (tryPutTMVar (paSlot pa) (Left AoCancelled)))) toCancel

pendingForSession
  :: AskReplyStore -> SessionId
  -> IO [PendingQuestionInfo]
pendingForSession store sid =
  map (\pa -> PendingQuestionInfo
              { pqiId = paId pa
              , pqiKind = paKind pa
              , pqiSession = paSession pa
              , pqiQuestion = paQuestion pa
              , pqiCreatedAt = paCreatedAt pa
              , pqiMeta = paMeta pa
              , pqiOptions = paOptions pa
              })
  . filter (\pa -> paSession pa == sid)
  . Map.elems <$> readTVarIO (arsPending store)

lookupAsk :: AskReplyStore -> AskId -> IO (Maybe (SessionId, Text))
lookupAsk store qid = do
  m <- readTVarIO (arsPending store)
  case Map.lookup qid m of
    Nothing -> pure Nothing
    Just pa -> do
      mRes <- atomically (tryReadTMVar (paSlot pa))
      case mRes of
        Just _  -> pure Nothing
        Nothing -> pure (Just (paSession pa, paQuestion pa))

lookupAskKind :: AskReplyStore -> AskId -> IO (Maybe AskKind)
lookupAskKind store qid = do
  m <- readTVarIO (arsPending store)
  pure (paKind <$> Map.lookup qid m)
