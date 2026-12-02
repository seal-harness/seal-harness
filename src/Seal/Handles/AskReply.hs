{-# LANGUAGE OverloadedStrings #-}
-- | The medium-agnostic ask/reply primitive.
--
-- Synchronous channels (the CLI TUI) can block inline on a direct prompt —
-- the human is right there typing. Asynchronous channels (web, Signal,
-- Telegram, …) cannot: the agent loop is running in one request/thread, and
-- the human's answer will arrive in a *separate* future message. This module
-- provides the shared, in-process store that bridges that gap without knowing
-- anything about the transport.
--
-- The flow:
--
-- 1. The agent calls @ASK_HUMAN@, which runs @ccPrompt q@.
-- 2. The channel's @ccPrompt@ closure calls 'askHuman', which mints a fresh
--    'AskId', registers a 'PendingAsk' (with an empty answer slot) in the
--    store, fires a medium-specific @notify@ callback (web: broadcast a WS
--    event; Signal: @chSend@ the question to the peer; Telegram: send a
--    message), and **blocks** on the answer slot (an STM 'TMVar').
-- 3. The human's reply arrives through the channel's inbound path (web:
--    POST @/api/sessions/:id/questions/:qid/answer@; Signal/Telegram: the
--    next inbound message from that peer). That path calls 'deliverAnswer',
--    which fills the answer slot and unblocks the agent-loop thread.
-- 4. 'askHuman' returns the answer (or an 'AskOutcome' on timeout/cancel),
--    and @ccPrompt@ maps it to 'Text' for the opcode.
--
-- The store is keyed by 'AskId'. 'pendingForSession' lets a channel list the
-- open questions for a session (so the frontend can render them on
-- reconnect). 'cancelAsk' abandons a question (timeout, session close).
-- 'deliverAnswer' is idempotent on a given 'AskId' (a second answer is
-- rejected).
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
  , deliverNextAnswerAny
  , deliverNextAnswerResolved
  , deliverNextAnswerResolvedId
  , deliverNextAnswerResolvedAny
  , findByAskIdPrefix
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

-- | A UUID-backed identifier for one pending question. Minted by 'askHuman';
-- | quoted in the notify event so the medium's inbound path can quote it back
-- | in 'deliverAnswer'. The text form is a canonical UUID string.
newtype AskId = AskId Text
  deriving stock (Eq, Ord, Show, Generic)

-- | The text form (a UUID string) — the value the medium carries in its
-- answer-delivery path (the web route param, the Signal reply metadata, …).
askIdText :: AskId -> Text
askIdText (AskId t) = t

-- | Parse an 'AskId' from its text form. 'Left' on malformed input.
parseAskId :: Text -> Either Text AskId
parseAskId t
  | isValidUuidText t = Right (AskId t)
  | otherwise         = Left ("invalid AskId: " <> t)

-- | True if the text is a valid UUID (8-4-4-4-12 hex, case-insensitive).
isValidUuidText :: Text -> Bool
isValidUuidText t = case U.fromString (T.unpack t) of
  Just _  -> True
  Nothing -> False

-- | Mint a fresh random 'AskId' (UUID v4). IO because it reads randomness.
newAskId :: IO AskId
newAskId = do
  w1 <- randomIO
  w2 <- randomIO
  let v1 = (w1 .&. complement 0x0000F000) .|. (0x4000 :: Word64)
      v2 = (w2 .|. 0x8000000000000000) .&. complement 0x4000000000000000
  pure (AskId (T.pack (U.toString (U.fromWords64 v1 v2))))

-- | The outcome when 'askHuman' unblocks without an answer.
data AskOutcome = AoAnswered | AoCancelled | AoTimedOut
  deriving stock (Eq, Show)

-- | The scope of a human approval for an Untrusted opcode. Determines how
-- long the approval is cached (so subsequent calls to the same opcode skip
-- the prompt). 'ScopeOnce' never caches; 'ScopeForSession' caches for the
-- session; 'ScopeAlways' caches globally; 'ScopeRejected' denies this call
-- (and, for 'ScopeForSession'/'ScopeAlways', future calls to the same opcode).
data ApprovalScope
  = ScopeOnce
  | ScopeForSession
  | ScopeAlways
  | ScopeRejected
  deriving stock (Eq, Show)

-- | The wire text for an 'ApprovalScope' (used by the API + frontend).
approvalScopeText :: ApprovalScope -> Text
approvalScopeText ScopeOnce        = "once"
approvalScopeText ScopeForSession  = "for_session"
approvalScopeText ScopeAlways      = "always"
approvalScopeText ScopeRejected    = "rejected"

-- | ToJSON for 'ApprovalScope' — encodes as the wire text (so transcript
-- evidence carries a human-readable scope, not a constructor tag).
instance ToJSON ApprovalScope where
  toJSON = toJSON . approvalScopeText

-- | Parse an 'ApprovalScope' from its wire text. 'Left' on unknown.
parseApprovalScope :: Text -> Either Text ApprovalScope
parseApprovalScope t = case T.toLower t of
  "once"        -> Right ScopeOnce
  "for_session" -> Right ScopeForSession
  "always"      -> Right ScopeAlways
  "rejected"    -> Right ScopeRejected
  _             -> Left ("unknown approval scope: " <> t)

-- | What kind of ask a pending question is. Delivery text is routed by
-- kind: gate asks are answered by explicit scope words on button-less
-- surfaces (and by buttons on button surfaces — never by text); ASK_HUMAN
-- asks are answered by the human's typed reply.
data AskKind
  = AkAskHuman
  | AkGate
  deriving stock (Eq, Show)

-- | Wire encoding for 'AskKind' — the WS @ask@ event and the questions
-- payload carry it so clients can route replies by kind. Additive: old
-- clients ignore the extra field; new clients default it when absent.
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

-- | The delivery-path gate grammar (button-less surfaces — chat channels,
-- the CLI @\/bg@ REPL — and the qid REST text route on gate asks):
-- explicit scope words only. Bare @y@\/@yes@\/@n@\/@no@ are deliberately
-- NOT delivery words — they answer pending ASK_HUMAN asks (or route as
-- normal messages), so an ordinary reply can never silently resolve an
-- approval gate.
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

-- | Sentinel reply texts: exact-match constants the channel caps return
-- for non-human outcomes, which the loop maps to truthful denials. A human
-- typing one of these at a gate receives the same truthful outcome — never
-- a fabricated decision.
sentinelTimedOut :: Text
sentinelTimedOut = "timed out"

-- | Sentinel for a cancelled ask (session close; future \/stop wiring).
sentinelCancelled :: Text
sentinelCancelled = "cancelled"

-- | Sentinel returned by child agents' no-op 'ccPrompt': children cannot
-- prompt the human, so every gated opcode in a child denies truthfully by
-- policy instead of fabricating a human rejection.
noPromptReply :: Text
noPromptReply = "child agents cannot prompt"

-- | The structured reply to a pending question. For @ASK_HUMAN@, 'arScope' is
-- 'ScopeOnce' and 'arText' is the human's typed reply. For the confirmation
-- gate, 'arScope' is the chosen button and 'arText' is a display label
-- (e.g. @"yes, once"@, @"rejected"@).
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

-- | ToJSON for 'QuestionOption' — encodes as @{label, description}@ (the
-- 'qo' field prefix stripped so the wire shape matches the LLM schema + the
-- frontend 'QuestionOption' type).
instance ToJSON QuestionOption where
  toJSON (QuestionOption lbl desc) = object
    [ fromText "label" .= lbl
    , fromText "description" .= desc
    ]

-- | FromJSON for 'QuestionOption' — decodes from @{label, description}@.
-- 'description' defaults to empty when absent.
instance FromJSON QuestionOption where
  parseJSON = withObject "QuestionOption" $ \o -> QuestionOption
    <$> o .: fromText "label"
    <*> o .:? fromText "description" .!= ""

-- | Validate a list of 'QuestionOption's for an @ASK_HUMAN@ invocation.
-- Pure (no IO); returns 'Right' the validated list on success, 'Left' an
-- error message on failure. Rules:
--
-- 1. Non-empty list (1 ≤ length).
-- 2. At most 8 options.
-- 3. Each 'qoLabel' non-empty and ≤ 64 bytes (UTF-8; 'Data.Text.length'
--    counts code points, so we measure bytes explicitly to bound non-ASCII).
-- 4. Each 'qoDescription' ≤ 200 chars.
-- 5. Labels unique within the list (case-sensitive).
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

-- | Format a question + its options as a numbered list for chat channels
-- (Signal, CLI TUI). When the options are non-empty, the format is:
--
-- @
-- \<question\>
--
-- 1) main — the default branch
-- 2) develop — ...
--
-- Reply with a number or type your own answer.
-- @
--
-- When the options are empty, just the question text (today's behavior).
-- Pure (no IO).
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

-- | One pending question: the session it belongs to, the question text, the
-- timestamp it was minted, optional metadata (opcode name + input for the
-- confirmation gate), the offered options (for @ASK_HUMAN@; empty for the
-- confirmation gate), and the answer slot. The slot carries 'Left' on
-- cancel/timeout, 'Right' on a delivered answer.
data PendingAsk = PendingAsk
  { paId        :: AskId
  , paKind      :: AskKind
  -- ^ 'AkGate' for the confirmation gate, 'AkAskHuman' for ASK_HUMAN.
  -- Routes delivery text: gates answer only to explicit scope words on
  -- button-less surfaces (buttons otherwise); ASK_HUMAN to any reply.
  , paSession   :: SessionId
  , paQuestion  :: Text
  , paCreatedAt :: UTCTime
  , paMeta      :: Maybe Value  -- ^ opcode name + input (for the confirmation gate); Nothing for ASK_HUMAN
  , paOptions   :: [QuestionOption]  -- ^ offered options (for ASK_HUMAN); empty for open-ended + the confirmation gate
  , paSlot      :: TMVar (Either AskOutcome AskReply)
  }

-- | A read-only view of a pending question for medium rendering (the web
-- frontend polls this via GET @/api/sessions/:id/questions@; the WS @ask@
-- event carries the same fields). Does /not/ expose the answer slot.
data PendingQuestionInfo = PendingQuestionInfo
  { pqiId        :: !AskId
  , pqiKind      :: !AskKind
  , pqiSession   :: !SessionId
  , pqiQuestion  :: !Text
  , pqiCreatedAt :: !UTCTime
  , pqiMeta      :: !(Maybe Value)
  , pqiOptions   :: ![QuestionOption]
  } deriving stock (Eq, Show)

-- | The shared, in-process store. STM-backed: a 'TVar' of pending questions
-- keyed by 'AskId'. The timeout (microseconds; 0 = block indefinitely) bounds
-- how long 'askHuman' waits before returning 'AoTimedOut'.
data AskReplyStore = AskReplyStore
  { arsPending   :: TVar (Map AskId PendingAsk)
  , arsTimeoutUs :: IORef Int
  }

-- | Build a new store with the given default timeout in microseconds
-- (0 = block indefinitely). The timeout bounds every 'askHuman' call.
newAskReplyStore :: Int -> IO AskReplyStore
newAskReplyStore timeoutUs =
  AskReplyStore <$> newTVarIO Map.empty <*> newIORef timeoutUs

-- | The approval cache: maps @(SessionId, OpName)@ → 'ApprovalScope' so that
-- "for this session" and "always" approvals short-circuit the prompt for
-- subsequent calls to the same opcode. 'ScopeForSession' entries are keyed
-- by session; 'ScopeAlways' entries use a synthetic global session key.
data ApprovalCache = ApprovalCache
  { acSession  :: TVar (Map (SessionId, OpName) ApprovalScope)
  , acGlobal   :: TVar (Set OpName)
  }

-- | Build a new, empty approval cache.
newApprovalCache :: IO ApprovalCache
newApprovalCache = ApprovalCache <$> newTVarIO Map.empty <*> newTVarIO Set.empty

-- | Check the approval cache for a @(SessionId, OpName)@ pair. Returns
-- 'Just ScopeRejected' if the opcode was previously rejected (for this
-- session or globally), 'Just scope' if it was approved at that scope,
-- 'Nothing' if no prior approval exists (the caller should prompt).
checkApproval :: ApprovalCache -> SessionId -> OpName -> IO (Maybe ApprovalScope)
checkApproval cache sid opName = do
  global <- readTVarIO (acGlobal cache)
  if opName `Set.member` global
    then pure (Just ScopeAlways)
    else do
      m <- readTVarIO (acSession cache)
      pure (Map.lookup (sid, opName) m)

-- | Record an approval in the cache. 'ScopeOnce' is a no-op (no caching);
-- 'ScopeForSession' inserts a session-scoped entry; 'ScopeAlways' inserts a
-- global entry; 'ScopeRejected' inserts a session-scoped rejection (so
-- subsequent calls in the same session short-circuit to denied). A
-- 'ScopeRejected' does NOT elevate to global — the human may want to allow
-- the opcode in another session.
recordApproval :: ApprovalCache -> SessionId -> OpName -> ApprovalScope -> IO ()
recordApproval cache sid opName scope =
  case scope of
    ScopeOnce       -> pure ()
    ScopeForSession -> atomically (modifyTVar' (acSession cache) (Map.insert (sid, opName) ScopeForSession))
    ScopeAlways     -> atomically (modifyTVar' (acGlobal cache) (Set.insert opName))
    ScopeRejected   -> atomically (modifyTVar' (acSession cache) (Map.insert (sid, opName) ScopeRejected))

-- | Register a pending question, fire the @notify@ callback with its 'AskId',
-- and block until the answer is delivered, the question is cancelled, or the
-- timeout elapses. Returns 'Right' the reply, or 'Left' the outcome. The
-- @notify@ callback is the medium-specific seam: the web broadcasts a WS
-- event, Signal/Telegram @chSend@ the question to the peer. It is invoked
-- /before/ blocking so the medium surfaces the question immediately. If
-- @notify@ throws, the pending question is left registered (the caller may
-- still deliver an answer); this is intentional — a flaky notify should not
-- strand the agent loop, and 'cancelSessionAsks' cleans up on session close.
askHuman
  :: AskReplyStore
  -> SessionId
  -> Text          -- ^ the question text
  -> (AskId -> IO ())  -- ^ the medium-specific notify callback
  -> IO (Either AskOutcome Text)
askHuman store sid question notify = do
  r <- askHumanCore store sid AkAskHuman question Nothing [] notify
  pure (case r of
    Left o   -> Left o
    Right ar -> Right (arText ar))

-- | Like 'askHuman' but for the confirmation gate: mints an 'AkGate' ask
-- carrying the question text (@"Allow <NAME> <JSON>? [y/N] "@) and optional
-- metadata (opcode name + input). Gate asks are answered by explicit scope
-- words on button-less surfaces and by approval buttons elsewhere — never
-- by arbitrary text. Returns the full 'AskReply' (scope + wire-form text).
askGate
  :: AskReplyStore
  -> SessionId
  -> Text          -- ^ the question text
  -> Maybe Value   -- ^ optional metadata (opcode name + input)
  -> (AskId -> IO ())  -- ^ the medium-specific notify callback
  -> IO (Either AskOutcome AskReply)
askGate store sid question meta =
  askHumanCore store sid AkGate question meta []

-- | Like 'askHuman' but carries the offered 'QuestionOption's in the
-- 'PendingAsk'. The options are surfaced in the WS @ask@ event + the
-- @GET .../questions@ REST route so the frontend can render one button per
-- option. The @notify@ callback fires before the blocking wait so the medium
-- can surface the question + options immediately. Returns the human's typed
-- reply (a chosen option's label or a free-text "Other" reply).
askHumanWithOptions
  :: AskReplyStore
  -> SessionId
  -> Text              -- ^ the question text
  -> [QuestionOption]  -- ^ the offered options (validated by the opcode before this call)
  -> (AskId -> IO ())  -- ^ the medium-specific notify callback
  -> IO (Either AskOutcome Text)
askHumanWithOptions store sid question opts notify = do
  r <- askHumanCore store sid AkAskHuman question Nothing opts notify
  pure (case r of
    Left o   -> Left o
    Right ar -> Right (arText ar))

-- | The shared core for 'askHuman'/'askHumanWithMeta'/'askHumanWithOptions'.
askHumanCore
  :: AskReplyStore
  -> SessionId
  -> AskKind             -- ^ the ask kind ('AkGate' vs 'AkAskHuman')
  -> Text              -- ^ the question text
  -> Maybe Value       -- ^ optional metadata (opcode name + input)
  -> [QuestionOption]  -- ^ offered options (empty for open-ended + the confirmation gate)
  -> (AskId -> IO ())  -- ^ the medium-specific notify callback
  -> IO (Either AskOutcome AskReply)
askHumanCore store sid kind question meta opts notify = do
  qid <- newAskId
  slot <- newEmptyTMVarIO
  now <- getCurrentTime
  let pa = PendingAsk { paId = qid, paKind = kind, paSession = sid, paQuestion = question
                      , paCreatedAt = now, paMeta = meta, paOptions = opts, paSlot = slot }
  atomically (modifyTVar' (arsPending store) (Map.insert qid pa))
  -- The entry is registered above and removed only by 'deliverAnswer',
  -- 'cancelAsk' or 'cancelSessionAsks'. None of those runs if this thread
  -- exits some other way -- an async exception (turn abort, server shutdown,
  -- 'killThread'), or 'notify' throwing. The entry would then sit in
  -- 'arsPending' for the life of the process, and
  -- GET /api/sessions/:id/questions would keep returning a question that no
  -- turn is waiting on. The web UI renders that authoritative list, so it
  -- would show an already-resolved question on every visit to the session.
  -- Reap our own entry on any abnormal exit: a stranded ask must be
  -- structurally impossible, not merely unlikely.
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

-- | Deliver an answer to a pending question. Returns 'True' if the answer
-- | was accepted (the question was pending and not yet answered), 'False'
-- | otherwise (unknown id, already answered, or already cancelled). The
-- | accepted answer unblocks the waiting 'askHuman' thread. Idempotent on a
-- | given 'AskId': a second call is rejected.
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

-- | What surface a delivery request comes from. Button surfaces (the web
-- composer) resolve gates via their own approval buttons, so free text
-- never answers a gate there; button-less surfaces (chat channels, the
-- CLI @\/bg@ REPL) accept explicit gate scope words.
data DeliverySurface
  = DsButtons    -- ^ approval buttons exist — text answers ASK_HUMAN asks only
  | DsButtonless -- ^ no buttons — explicit gate scope words answer gates
  deriving stock (Eq, Show)

-- | The kind-partitioned routing shared by the FIFO delivery family: a
-- gate-grammar word targets the oldest pending 'AkGate' ask (on button-less
-- surfaces only, falling back to the oldest 'AkAskHuman' when no gate is
-- pending — the word may be that question's answer); every other text
-- targets the oldest pending 'AkAskHuman' ask. 'Nothing' when no ask
-- matches (the caller routes the text as a normal message). Pure — the
-- caller performs the delivery in one STM transaction.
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

-- | Deliver one inbound text per 'routeInMap', in a single STM transaction.
-- Removes the chosen ask from the pending map whether the delivery won the
-- answer slot or lost a concurrent resolution (matching the historical FIFO
-- behavior). Returns the ask id, the delivered reply, and whether the
-- delivery was accepted.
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

-- | Deliver an answer to the /oldest/ pending ask for a session, routed by
-- kind. Used by inbox-driven async channels (Signal, Telegram) where the
-- human's reply arrives as the next inbound message from the peer. Explicit
-- gate scope words answer the oldest pending gate (falling back to an
-- ASK_HUMAN when no gate is pending); any other text answers the oldest
-- pending ASK_HUMAN. Returns 'True' if an ask was found and answered,
-- 'False' if nothing matched (the caller may route the text as a plain
-- turn instead).
deliverNextAnswer :: AskReplyStore -> SessionId -> Text -> IO Bool
deliverNextAnswer store sid ans = do
  mR <- deliverRouted DsButtonless (== sid) store ans
  case mR of
    Just (_, _, won) -> pure won
    Nothing          -> pure False

-- | Sort pending questions oldest-first by 'paCreatedAt'. 'Map.elems' is
-- unsorted (keyed by 'AskId'), so an explicit sort is needed for FIFO
-- delivery.
sortByCreatedAt :: [PendingAsk] -> [PendingAsk]
sortByCreatedAt = sortBy (\a b -> compare (paCreatedAt a) (paCreatedAt b))

-- | Deliver an inbound line as the answer to the oldest pending ask across
-- /all/ sessions (FIFO by 'paCreatedAt'), routed by kind exactly like
-- 'deliverNextAnswer'. This is the session-agnostic counterpart that serves
-- channels with a single shared input stream answering questions for more
-- than one session (the CLI TUI's REPL, where a @/bg@ turn forks a
-- background session whose confirmation prompts must be answerable from
-- the same @>@ prompt that serves the active session). Returns 'True' if an
-- ask was found and answered, 'False' if none exists (the caller may route
-- the line as a normal turn).
deliverNextAnswerAny :: AskReplyStore -> Text -> IO Bool
deliverNextAnswerAny store ans = do
  mR <- deliverRouted DsButtonless (const True) store ans
  case mR of
    Just (_, _, won) -> pure won
    Nothing          -> pure False

-- | Resolve a 1-based numeric index into the pending ask's 'paOptions'.
-- If the body (after 'T.strip') is a decimal 'Int' in @[1..length opts]@,
-- return the indexed option's 'qoLabel'; otherwise return the body as-is.
-- Pure (safe inside STM).
resolveOptionIndex :: Text -> [QuestionOption] -> Text
resolveOptionIndex body opts =
  let stripped = T.strip body
  in case TR.decimal stripped of
       Right (n, rest) | T.null rest && n >= 1 && n <= length opts ->
         qoLabel (opts !! (n - 1))
       _ -> body

-- | Like 'deliverNextAnswer' but resolves a 1-based numeric index into the
-- oldest pending ask's 'paOptions' to the indexed option's label. The
-- resolution + the delivery happen in the /same/ STM transaction (gate:
-- Architect #4, Security #2 — eliminates the TOCTOU race + the double-read
-- of the original @resolveStockIndex@ design). 'T.strip' is applied before
-- parsing; @02@ → 2 is accepted. Out-of-range numbers, non-numeric text,
-- and asks with no options are delivered as-is ("Other"). Returns
-- @(deliveredText, accepted)@. Use 'deliverNextAnswerResolvedId' when the
-- caller also needs the answered question's 'AskId'.
-- Button-less routing: this is NOT the web-composer path — see
-- 'deliverNextAnswerResolvedId'.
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

-- | The session-agnostic counterpart of 'deliverNextAnswerResolved' (mirrors
-- 'deliverNextAnswerAny'). Finds the oldest pending ask across /all/ sessions
-- (FIFO by 'paCreatedAt'), resolves a numeric index to the indexed label
-- (same 'resolveOptionIndex' logic), delivers, returns @(deliveredText,
-- accepted)@. Used by the CLI TUI's foreground REPL
-- ('Seal.Channel.Cli':716) where one input stream serves the active session
-- plus any @/bg@ background sessions. Button-less routing: explicit gate
-- scope words answer the oldest pending gate; any other text the oldest
-- pending ASK_HUMAN.
deliverNextAnswerResolvedAny :: AskReplyStore -> Text -> IO (Text, Bool)
deliverNextAnswerResolvedAny store body = do
  mR <- deliverRouted DsButtonless (const True) store body
  case mR of
    Just (_, reply, won) -> pure (arText reply, won)
    Nothing              -> pure (body, False)

-- | 'True' if the question was pending and is now cancelled.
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

-- | Cancel every pending question for a session (e.g. on session close or
-- | agent termination). Each still-waiting 'askHuman' thread unblocks with
-- | 'AoCancelled'. Already-answered questions are unaffected.
cancelSessionAsks :: AskReplyStore -> SessionId -> IO ()
cancelSessionAsks store sid = do
  toCancel <- atomically $ do
    m <- readTVar (arsPending store)
    let matching = Map.filter (\pa -> paSession pa == sid) m
        remaining = Map.difference m matching
    writeTVar (arsPending store) remaining
    pure (Map.elems matching)
  mapM_ (\pa -> atomically (void (tryPutTMVar (paSlot pa) (Left AoCancelled)))) toCancel

-- | List the pending questions for a session, oldest-first. Used by a medium
-- | to render open questions on reconnect (the web frontend polls this via
-- | GET /api/sessions/:id/questions). Does /not/ expose the answer slot.
-- | Includes the metadata (opcode name + input) when present so the frontend
-- | can display it, and the offered options (for @ASK_HUMAN@) so the frontend
-- | can render one button per option.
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

-- | Find a pending ask by an 8-hex prefix of its 'AskId'. Used by the
-- Telegram inbound path: the @callback_data@ is @\"<8hex>:<label>\"@, and
-- this scans the session's pending asks for one whose 'askIdText' starts
-- with the prefix. Returns 'Nothing' if no match (the body was not a
-- callback — fall through to 'deliverNextAnswerResolved').
findByAskIdPrefix :: AskReplyStore -> SessionId -> Text -> IO (Maybe AskId)
findByAskIdPrefix store sid prefix = do
  ps <- pendingForSession store sid
  pure (case filter (T.isPrefixOf prefix . askIdText . pqiId) ps of
    [] -> Nothing
    info : _ -> Just (pqiId info))

-- | Look up a single pending question by id (for the delivery path to
-- | validate). Returns 'Nothing' if the id is unknown or already answered.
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

-- | Look up a pending ask's kind by id — the cancel and answer-text routes
-- route by kind (a gate rejection is a human decision; an ASK_HUMAN cancel
-- is a dismissal). 'Nothing' if the id is unknown or already resolved.
lookupAskKind :: AskReplyStore -> AskId -> IO (Maybe AskKind)
lookupAskKind store qid = do
  m <- readTVarIO (arsPending store)
  pure (paKind <$> Map.lookup qid m)
