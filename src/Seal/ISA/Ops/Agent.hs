{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- | The Agent opcode group: three Audited definition opcodes
-- (@AGENT_DEF_WRITE@, @AGENT_DEF_READ@, @AGENT_DEF_LIST@, @AGENT_DEF_DELETE@)
-- and four Trusted lifecycle opcodes (@AGENT_INSTANCES@, @AGENT_START@,
-- @AGENT_STATUS@, @AGENT_STOP@, @AGENT_INTERRUPT@). Only the *definition*
-- mutations are Audited — running an instance is harness-internal, not an
-- evolutionary mutation, so the lifecycle ops are Trusted.
--
-- @AGENT_DEF_WRITE@ is an upsert: if the def already exists, its name/system/
-- tools are updated (the original 'adSession' provenance and 'adCreatedAt' are
-- preserved; only 'adUpdatedAt' is bumped); if not, a fresh def is created.
-- This merges the former AGENT_DEF_CREATE + AGENT_DEF_UPDATE into a single
-- opcode. @orRecorded@ carries a @was_new@ flag so the audit log still
-- distinguishes create vs update.
--
-- @AGENT_INSTANCES@ (renamed from @AGENT_LIST@) snapshots the in-process agent
-- runtime (running instances), NOT the definitions. @AGENT_DEF_LIST@ lists the
-- definitions. The rename stops the confusion between "list definitions" and
-- "list running instances".
--
-- @AGENT_START@ is the Seal analog of Hermes' @delegate_task@: it spawns one
-- or more child agents with isolated context, runs each against a goal to
-- completion (synchronously), and returns a structured JSON result per child.
-- The parent blocks until all children finish (or time out). See
-- 'Seal.Agent.Runtime.Delegation' for the full feature list. The opcode is a
-- thin shim over 'runDelegate' — it normalizes the model's input, resolves the
-- def, delegates the worker construction to the wiring layer's
-- 'AgentWorkerBuilder', and serializes the 'ChildResult' list to JSON.
module Seal.ISA.Ops.Agent
  ( agentDefWriteOp
  , agentDefManageOp
  , agentManageOp
  , AgentHandoffDeps (..)
  , agentDefReadOp
  , agentDefListOp
  , agentDefDeleteOp
  , agentInstancesOp
  , agentStartOp
  , agentStatusOp
  , agentStopOp
  , agentInterruptOp
  , AgentWorkerBuilder
  , AgentStartWiring (..)
  , AgentStartGate (..)
  , SpawnMode (..)
  , parseSpawnMode
  , gateOpen
  , authorizeStart
  , encodeForegroundResults
  , encodeSpawnInfos
  , toJSONChildResult
  , encodeHandoffSpawnInfos
  , completionMessage
  , killSwitchMsg
  , leafMsg
  , allowSpawnBlockedMsg
  ) where

import Control.Monad (join, forM_, when)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson
  ( Value (..), object, withObject, (.:), (.:?), (.=) )
import Control.Applicative ((<|>))
import Data.Aeson.Key (fromText)
import Data.Aeson.Types (parseMaybe)
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Data.Vector qualified as V

import Seal.Agent.Def.Backend (AgentDefBackend (..), ResolveResult (..), resolveAgentDefEntry)
import Seal.Agent.Injection (Injection (..), injectionMarker)
import Seal.Agent.PeerNotice (PeerNotice (..), PeerState (..), peerNoticeMessage, resultTextFor)
import Seal.Agent.Def.Types
  ( AgentDef (..), AgentDefId (..), mkAgentDefId, agentDefIdText
  , sanitizeAgentDefFields, sanitizeAgentTextField, agentFieldCapSmall
  )
import Seal.Agent.Runtime.Delegation.Worker (handoffRepo)
import Seal.Agent.Runtime.Delegation
  ( AgentWorkerBuilder
  , AgentCompletionCallback
  , SpawnCallback
  , ChildResult (..)
  , ChildProviderInfo (..)
  , renderChildProviderInfo
  , ChildExitReason (..)
  , ChildStatus (..)
  , ChildTask (..)
  , RepoSpec (..)
  , DelegationConfig
  , DelegateInput (..)
  , SpawnInfo (..)
  , SpawnPauseFlag
  , runDelegate
  , ParentActivity
  , SubagentId (..)
  , resolveDelegationConfig
  , runDelegateAsync
  , subagentIdText
  )
import Seal.Agent.Runtime.Registry
  ( AgentInstance (..), AgentRuntime, AgentStatus (..)
  , agentInstanceBySubagentId
  , interruptAgent, listAgents
  , registerCompletedAgentResult, registerRunningAgent, registerRunningPeer, stopAgent
  , hasRunningChildren )
import Seal.Agent.Runtime.RunRecord qualified as RunRecord
  ( RunRecordRegistry, shouldDeferDelivery )
import Seal.Agent.Runtime.AgentRecord (settleRunRecord)
import Seal.ISA.Ops.Session.SearchSchema (lookupKey)
import System.Directory (doesDirectoryExist)
import Seal.Config.Paths (SealPaths, agentSessionDir, sessionDir)
import Seal.Core.GroupName (checkOptionalGroup, groupFieldProblem)
import Seal.Core.Types (ModelId (..), OpName (..), SessionId, TrustLevel (..), sessionIdText)
import Seal.Handles.Transcript (appendCompletionToSidecar)
import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)
import Seal.Types.App (App)
import Seal.ISA.Opcode
import Seal.ISA.Ops.Repo (validateRepoUrl)
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Security.Policy (AllowList (..))
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)
import Seal.Tools.Args (branchNameText, mkBranchName)

-- ---------------------------------------------------------------------------
-- Worker-builder type
-- ---------------------------------------------------------------------------

-- (The 'AgentWorkerBuilder' type is re-exported from
-- 'Seal.Agent.Runtime.Delegation'; the wiring layer imports it from here for
-- convenience.)
-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | Extract the @id@ string field from a JSON object.
idField :: Value -> Maybe Text
idField = parseMaybe (withObject "in" (.: "id"))

-- | Extract a required text field (defaults to empty when absent).
textField :: Text -> Value -> Text
textField name v = fromMaybe "" (parseMaybe (withObject "in" (.: fromText name)) v)

-- | Extract an optional text field (defaults to 'Nothing' when absent).
textFieldMaybe :: Text -> Value -> Maybe Text
textFieldMaybe name v =
  case parseMaybe (withObject "in" (.:? fromText name)) v :: Maybe (Maybe Text) of
    Just (Just t) -> Just t
    _             -> Nothing

-- | Extract an optional boolean field (defaults to 'Nothing' when absent
-- or non-boolean). Mirrors 'Seal.ISA.Ops.Session.boolField'.
boolField :: Value -> Text -> Maybe Bool
boolField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Decode the @tools@ field. Accepted shapes:
--
--   * absent -> 'AllowAll'
--   * @"all"@ as a scalar string -> 'AllowAll'
--   * a JSON array -> 'AllowOnly' of the named opcodes, EXCEPT that any
--     array occurrence of @"all"@ means 'AllowAll'
--   * any other shape -> 'AllowAll' (permissive)
--
-- Issue #372: the array branch used to map every element — including the
-- literal @"all"@ — straight to an 'OpName', so @tools: ["all"]@ produced
-- @AllowOnly {"all"}@, an allow-list that matches no opcode. Every tool call
-- in the spawned child then returned 'OpNotFound' and the child's session was
-- wasted discovering that. The schema promises @\"all\"@ means every opcode,
-- so the array form now honours the same promise.
toolsField :: Value -> AllowList OpName
toolsField v =
  case parseMaybe (withObject "in" (.:? "tools")) v :: Maybe (Maybe Value) of
    Just (Just (String "all")) -> AllowAll
    Just (Just (Array xs))     ->
      let names = [ t | String t <- V.toList xs ]
      in if "all" `elem` names
           then AllowAll
           else AllowOnly (Set.fromList (map OpName names))
    _ -> AllowAll

-- | Why this @tools@ value cannot produce a usable allow-list, if it cannot.
-- 'Nothing' means the value is acceptable.
--
-- Two shapes are refused, and both are the same failure in different clothes:
-- a def whose allow-list matches no opcode, so every call in the spawned child
-- returns 'OpNotFound'. That discovery used to happen inside the child's
-- session, after the session was already spent (#372).
--
--   * an array naming an opcode no build knows (a typo, or a wrong-case name);
--   * an array that yields /no/ names at all — @[]@, or an array of non-string
--     elements — which would store @AllowOnly {}@.
--
-- @"all"@ is never an offender: it is the every-opcode shorthand, and its
-- presence already makes the whole list 'AllowAll'.
toolsFieldProblem :: Value -> Maybe Text
toolsFieldProblem v =
  case parseMaybe (withObject "in" (.:? "tools")) v :: Maybe (Maybe Value) of
    Just (Just (Array xs))
      | null names -> Just emptyToolsMsg
      | (b : bs) <- [ t | t <- names, t /= "all", Set.notMember t acceptedToolNames ] ->
          Just (unknownToolsMsg (b : bs))
      where
        names = [ t | String t <- V.toList xs ]
    _ -> Nothing

-- | The rejection for a @tools@ array that yields no opcode names.
emptyToolsMsg :: Text
emptyToolsMsg =
  "the tools array is empty (or has no string elements), so the def would "
    <> "allow NO opcode at all — every tool call in the spawned child would "
    <> "fail with OpNotFound. The def was NOT written. Omit the tools field "
    <> "(or pass \"all\") to allow every opcode, or list explicit opcode names "
    <> "exactly as OPCODE_LIST reports them."

-- | The rejection message for a def write naming unknown tool(s). It names
-- every offending entry, states that nothing was written, and points at the
-- one legitimate shorthand, so the author can fix the def on the next call
-- instead of debugging an empty tool list inside a child session.
unknownToolsMsg :: [Text] -> Text
unknownToolsMsg bad =
  "unknown tool name(s): " <> T.intercalate ", " bad
    <> " — no opcode by that name is known to this build, so the def was NOT "
    <> "written (a def naming an opcode nothing answers spawns a child whose "
    <> "every tool call fails with OpNotFound). Use opcode names exactly as "
    <> "OPCODE_LIST reports them, or pass \"all\" (scalar string, or an array "
    <> "containing \"all\") for every opcode."

-- | The string elements of a @tools@ array, for the audit record of a refused
-- write. Non-string elements are dropped (they are not opcode names, and
-- 'toolsFieldProblem' has already rejected the write); a non-array value
-- yields @[]@.
toolsArrayNames :: Value -> [Text]
toolsArrayNames v =
  case parseMaybe (withObject "in" (.:? "tools")) v :: Maybe (Maybe Value) of
    Just (Just (Array xs)) -> [ t | String t <- V.toList xs ]
    _                      -> []

-- | Resolve the @group@ field from the opcode input, preserving the existing
-- def's group when the input omits it (mirrors the gateway @stampAgentDef@
-- and the skill @stampSkill@ back-compat policy). An explicit empty string
-- clears the group (sets 'Nothing'); a non-empty stripped value sets it.
groupField :: Value -> Maybe AgentDef -> Maybe Text
groupField v mExisting =
  case textFieldMaybe "group" v of
    Just g  -> let g' = T.strip g in if T.null g' then Nothing else Just g'
    Nothing -> adGroup =<< mExisting

-- ---------------------------------------------------------------------------
-- Action enum (AGENT_DEF_MANAGE)
-- ---------------------------------------------------------------------------

data AgentDefAction = AdWrite | AdRead | AdList | AdDelete

parseAgentDefAction :: Value -> Either Text AgentDefAction
parseAgentDefAction v =
  case parseMaybe (withObject "in" (.: "action")) v of
    Just t -> case t :: Text of
      "write"  -> Right AdWrite
      "read"   -> Right AdRead
      "list"   -> Right AdList
      "delete" -> Right AdDelete
      other    -> Left ("unknown agent def action: " <> other)
    Nothing -> Left "missing or invalid action field"

-- | Shared id validator (used by write/read/delete).
checkAgentDefId :: Text -> Either Text ()
checkAgentDefId t = either (Left . ("invalid agent def id: " <>)) (const (Right ())) (mkAgentDefId t)

-- | Authorize gate for AGENT_DEF_MANAGE — dispatches per-action validation.
authorizeAgentDefManage :: Value -> Either Text ()
authorizeAgentDefManage v =
  case parseAgentDefAction v of
    Left e -> Left e
    Right action -> case action of
      AdWrite  -> authorizeDefWrite v
      AdRead   -> maybe (Left "read requires {id:string}") checkAgentDefId . idField $ v
      AdList   -> Right ()
      AdDelete -> maybe (Left "delete requires {id:string}") checkAgentDefId . idField $ v

-- | Authorize the write action (shared with the legacy AGENT_DEF_WRITE shim).
authorizeDefWrite :: Value -> Either Text ()
authorizeDefWrite v =
  case toolsFieldProblem v of
    -- #372: reject a tools value that cannot produce a usable allow-list at
    -- the gate, so a bad def never reaches the handler and the model gets the
    -- remedy before any IO happens.
    Just why -> Left why
    Nothing
      | Just why <- groupFieldProblem v -> Left ("AGENT_DEF_WRITE: " <> why)
    Nothing -> case idField v of
      Nothing -> Left "AGENT_DEF_WRITE requires {id:string}"
      Just idTxt -> case checkAgentDefId idTxt of
        Left e -> Left e
        Right () -> case T.strip <$> textFieldMaybe "role" v of
          Nothing -> Right ()
          Just "" -> Right ()
          Just r
            | r == "orchestrator" || r == "leaf" -> Right ()
            | otherwise ->
              Left ("AGENT_DEF_WRITE: role must be \"orchestrator\" or \"leaf\" (got: " <> r <> ")")

-- | Handle the write action (shared with the legacy AGENT_DEF_WRITE shim).
handleDefWrite :: AgentDefBackend -> SessionId -> Value -> App OpResult
-- Issue #372: a tools value that cannot produce a usable allow-list FAILS the
-- write, and nothing is stored. The old behaviour — save the def, note the bad
-- names in @orRecorded.unknown_tools@ — moved the discovery into the child's
-- session, where every call returned 'OpNotFound' and the session was already
-- spent. The guard is first so no def is read or written on this path.
handleDefWrite _backend _session v
  | Just why <- toolsFieldProblem v =
      pure (OpResult [TrpText why] True (object ["unknown_tools" .= toolsArrayNames v]))
  | Just why <- groupFieldProblem v =
      pure (OpResult [TrpText why] True (object []))
handleDefWrite backend session v = do
  let mId = idField v >>= either (const Nothing) Just . mkAgentDefId
      roleField vv = case T.strip <$> textFieldMaybe "role" vv of
        Just ""  -> Nothing
        r        -> r
  case mId of
    Nothing -> pure (OpResult [TrpText "invalid agent def id"] True (object []))
    Just aid -> do
      mExisting <- liftIO (adbRead backend aid)
      now <- liftIO getCurrentTime
      let (def0, wasNew) = case mExisting of
            Just existing ->
              ( existing
                  { adName = textField "name" v
                  , adSystem = textFieldMaybe "system" v
                  , adTools = toolsField v
                  , adGroup = groupField v (Just existing)
                  , adRole = roleField v
                  , adDescription = sanitizeAgentTextField agentFieldCapSmall <$> textFieldMaybe "description" v
, adAllowSpawn = Nothing
                  , adUpdatedAt = now
                  }
              , False
              )
            Nothing ->
              ( AgentDef
                  { adId = aid
                  , adName = textField "name" v
                  , adProvider = textField "provider" v
                  , adModel = ModelId (textField "model" v)
                  , adSystem = textFieldMaybe "system" v
                  , adTools = toolsField v
                  , adGroup = groupField v Nothing
                  , adRole = roleField v
                  , adDescription = sanitizeAgentTextField agentFieldCapSmall <$> textFieldMaybe "description" v
, adAllowSpawn = Nothing
                  , adCreatedAt = now
                  , adUpdatedAt = now
                  , adSession = session
                  }
              , True
              )
          def = sanitizeAgentDefFields def0
      -- A group kept from the existing def is checked too: it may come from
      -- a file's frontmatter rather than from a write.
      case checkOptionalGroup (adGroup def) of
        Left why -> pure (OpResult [TrpText why] True (object []))
        Right () -> do
          liftIO (adbUpdate backend def)
          -- No unknown_tools list is recorded: the guard above already refused
          -- every write carrying one (#372), so it would always be empty here.
          let recorded = encodeDefRecorded def wasNew []
          pure (OpResult [TrpText (if wasNew then "defined" else "updated")] False recorded)

-- | Handle the read action (shared with the legacy AGENT_DEF_READ shim).
handleDefRead :: AgentDefBackend -> Value -> App OpResult
handleDefRead backend v = do
  let mId = idField v >>= either (const Nothing) Just . mkAgentDefId
  case mId of
    Nothing -> pure (OpResult [TrpText "invalid agent def id"] True (object []))
    Just aid -> do
      rDef <- liftIO (resolveAgentDefEntry backend aid)
      case rDef of
        ResolveNotFound ->
          pure (OpResult [TrpText "agent def not found"] True (object ["id" .= agentDefIdText aid]))
        ResolveAmbiguous ids ->
          pure (OpResult [TrpText (ambiguousAgentDefMsg aid ids)] True (object ["id" .= agentDefIdText aid]))
        ResolveFound d  -> do
          let rendered = renderDef d
              recorded = encodeDefRecorded d False []
          pure (OpResult [TrpText rendered] False recorded)

-- | Format an ambiguity error for an agent def id, listing the
-- fully-qualified ids that matched so the user can disambiguate.
ambiguousAgentDefMsg :: AgentDefId -> [Text] -> Text
ambiguousAgentDefMsg aid ids =
  "ambiguous agent def id \"" <> agentDefIdText aid <> "\". Matching ids: "
    <> T.intercalate ", " ids
    <> ". Use the full id to disambiguate."

-- | Handle the list action (shared with the legacy AGENT_DEF_LIST shim).
handleDefList :: AgentDefBackend -> App OpResult
handleDefList backend = do
  defs <- liftIO (adbList backend)
  let rendered = case defs of
        [] -> "(no agent definitions)"
        _  -> T.intercalate "\n"
                [ agentDefIdText (adId d) <> roleSuffix (adRole d) <> ": " <> adName d
                    <> " (" <> adProvider d <> "/" <> modelName <> ")"
                | d <- defs, let ModelId modelName = adModel d ]
      recorded = object
        [ "count" .= length defs
        , "ids" .= fmap (agentDefIdText . adId) defs
        , "roles" .= object
            [ fromText (agentDefIdText (adId d)) .= adRole d | d <- defs ]
        ]
  pure (OpResult [TrpText rendered] False recorded)

-- | Handle the delete action (shared with the legacy AGENT_DEF_DELETE shim).
handleDefDelete :: AgentDefBackend -> Value -> App OpResult
handleDefDelete backend v = do
  let mId = idField v >>= either (const Nothing) Just . mkAgentDefId
  case mId of
    Nothing -> pure (OpResult [TrpText "invalid agent def id"] True (object []))
    Just aid -> do
      rExisting <- liftIO (resolveAgentDefEntry backend aid)
      case rExisting of
        ResolveAmbiguous ids ->
          pure (OpResult [TrpText (ambiguousAgentDefMsg aid ids)] True (object ["id" .= agentDefIdText aid]))
        ResolveNotFound -> do
          liftIO (adbDelete backend aid)
          pure (OpResult [TrpText "deleted (was not present)"] False (object ["id" .= agentDefIdText aid]))
        ResolveFound _ -> do
          liftIO (adbDelete backend aid)
          pure (OpResult [TrpText "deleted"] False (object ["id" .= agentDefIdText aid]))

-- ---------------------------------------------------------------------------
-- knownOpNames — the universe of opcode names the harness exposes
-- ---------------------------------------------------------------------------

-- | The universe of opcode names the harness actually exposes. A tools
-- entry outside this set is rejected by the write handler (#372).
knownOpNames :: Set.Set Text

-- | Opcode names that this build /cannot service locally/ because the
-- @-f remote-only-untrusted@ Cabal flag (hardened build; it adds the
-- @-DREMOTE_ONLY_UNTRUSTED@ cpp-option and drops
-- @Seal.Tools.Exec.Local@ from @exposed-modules@) compiled the local
-- untrusted executor out of the artifact.
--
-- __Why this exemption exists (#372).__ The write handler now REJECTS a tools
-- entry that names no opcode, instead of warn-and-saving a def whose
-- allow-list silently matches nothing. That rejection must not fire on a name
-- the *codebase* legitimately exposes — only on names no build has. These four
-- are known-but-locally-unavailable under the flag, so they stay accepted:
-- a def authored on a default build stays valid on a hardened node (where the
-- opcodes fail closed at call time rather than vanishing from the allow-list),
-- and @make hardened@ keeps its def-writing tests green.
buildOmittedOpNames :: Set.Set Text
#if defined(REMOTE_ONLY_UNTRUSTED)
buildOmittedOpNames = Set.fromList
  [ "SHELL_EXEC", "BIN_EXEC", "PROCESS_MANAGE", "SETUP_REPO" ]
#else
buildOmittedOpNames = Set.empty
#endif

-- | The tool names a def may legally carry in /this/ build.
acceptedToolNames :: Set.Set Text
acceptedToolNames = knownOpNames `Set.union` buildOmittedOpNames

knownOpNames = Set.fromList
  [ "SHOW_HUMAN", "ASK_HUMAN", "SECRET_MANAGE"
  , "MEMORY_WRITE", "MEMORY_READ", "MEMORY_LIST", "MEMORY_SEARCH", "MEMORY_ARCHIVE"
  , "MEMORY_MANAGE"
  , "SKILL_WRITE", "SKILL_LOAD", "SKILL_LIST", "SKILL_DELETE"
  , "SKILL_MANAGE"
  , "AGENT_DEF_WRITE", "AGENT_DEF_READ", "AGENT_DEF_LIST", "AGENT_DEF_DELETE"
  , "AGENT_DEF_MANAGE"
  , "AGENT_INSTANCES", "AGENT_START", "AGENT_STATUS", "AGENT_STOP", "AGENT_INTERRUPT"
  , "AGENT_MANAGE"
  , "SEARCH_FILES", "FILE_READ", "FILE_WRITE", "FILE_PATCH"
  , "SHELL_EXEC", "SETUP_REPO", "BIN_EXEC", "PROCESS_MANAGE"
 , "WEB_FETCH", "WEB_SEARCH", "BROWSER_MANAGE"
  , "HARNESS_LIST", "HARNESS_START", "HARNESS_STOP"
  , "SESSION_NEW", "SESSION_LIST", "SESSION_SEARCH", "SESSION_GET"
  , "SESSION_MANAGE"
  , "CRON_MANAGE"
  , "OPCODE_DESCRIBE", "OPCODE_LIST"
  ]

-- ---------------------------------------------------------------------------
-- Consolidated opcode: AGENT_DEF_MANAGE
-- ---------------------------------------------------------------------------

-- | AGENT_DEF_MANAGE: action-based entry point for all agent definition
-- operations. The @action@ field discriminates between @write@, @read@,
-- @list@, and @delete@.
agentDefManageOp :: AgentDefBackend -> SessionId -> Opcode
agentDefManageOp backend session = TrustedOpcode
  { toName = OpName "AGENT_DEF_MANAGE"
  , toTrust = Trusted
  , toDesc = "Manage agent definitions. Use action to select: write (create/update upsert), read (by id), list (all defs), delete (by id, idempotent)."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "action" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["write", "read", "list", "delete"] :: [Text])
              , "description" .= ("Operation to perform." :: Text)
              ]
          , fromText "id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Agent def id ([A-Za-z0-9_-]+) (write, read, delete)." :: Text)
              ]
          , fromText "name" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Human-readable agent name (write)." :: Text)
              ]
          , fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider label, e.g. \"ollama\" (write)." :: Text)
              ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model id, e.g. \"llama3\" (write)." :: Text)
              ]
          , fromText "system" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional system prompt (write)." :: Text)
              ]
          , fromText "tools" .= object
              [ "type" .= (["array", "string"] :: [Text])
              , "description" .= ("Allowed opcode names (write). Pass \"all\" — as the scalar string \"all\", or as an array containing \"all\" — to allow every opcode; omit for every opcode. An array of explicit opcode names (e.g. [\"FILE_READ\",\"SHELL_EXEC\"]) restricts the child to exactly those; a name no opcode answers (e.g. a typo) is REJECTED and the def is not written. Omit the field for the default (every opcode)." :: Text)
              , "items" .= object [ "type" .= ("string" :: Text) ]
              ]
          , fromText "group" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional display group (e.g. \"core\") (write). Omit for the default (ungrouped) section." :: Text)
              ]
          , fromText "role" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional delegation role: \"orchestrator\" or \"leaf\" (write)." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("One-line catalog summary (write)." :: Text)
              ]
          ]
      , "required" .= (["action"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeAgentDefManage
  , toBlocking = False
  , toRun = \_ v ->
      case parseAgentDefAction v of
        Left e -> pure (OpResult [TrpText e] True (object []))
        Right action -> case action of
          AdWrite  -> handleDefWrite backend session v
          AdRead   -> handleDefRead backend v
          AdList   -> handleDefList backend
          AdDelete -> handleDefDelete backend v
  }

-- ---------------------------------------------------------------------------
-- Legacy shims (backward compatibility)
-- ---------------------------------------------------------------------------

-- | AGENT_DEF_WRITE (legacy shim): delegates to the write handler.
agentDefWriteOp :: AgentDefBackend -> SessionId -> Opcode
agentDefWriteOp backend session = TrustedOpcode
  { toName = OpName "AGENT_DEF_WRITE"
  , toTrust = Trusted
  , toDesc = "Create or update an agent definition by id (upsert; preserves provenance on update). (Legacy — prefer AGENT_DEF_MANAGE with action=\"write\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Agent def id ([A-Za-z0-9_-]+)." :: Text)
              ]
          , fromText "name" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Human-readable agent name." :: Text)
              ]
          , fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider label, e.g. \"ollama\"." :: Text)
              ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model id, e.g. \"llama3\"." :: Text)
              ]
          , fromText "system" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional system prompt." :: Text)
              ]
          , fromText "tools" .= object
              [ "type" .= (["array", "string"] :: [Text])
              , "description" .= ("Allowed opcode names. Pass \"all\" — as the scalar string \"all\", or as an array containing \"all\" — to allow every opcode; omit for every opcode. An array of explicit opcode names restricts the child to exactly those; a name no opcode answers is REJECTED and the def is not written." :: Text)
              , "items" .= object [ "type" .= ("string" :: Text) ]
              ]
          , fromText "group" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional display group (e.g. \"core\"). Omit for the default (ungrouped) section." :: Text)
              ]
          , fromText "role" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional delegation role: \"orchestrator\" (may spawn sub-agents, depth-capped) or \"leaf\" (default; cannot spawn). The def is authoritative — AGENT_START's per-task role can only narrow an orchestrator def to leaf, never widen a leaf." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional one-line description rendered into the <available_agents> catalog (single line; control characters and catalog-fence tokens are sanitized)." :: Text)
              ]
          ]
      , "required" .= (["id", "name", "provider", "model"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeDefWrite
  , toBlocking = False
  , toRun = \_ v -> handleDefWrite backend session v
  }
-- ---------------------------------------------------------------------------
-- AGENT_DEF_READ
-- ---------------------------------------------------------------------------

-- | AGENT_DEF_READ (legacy shim): delegates to the read handler.
agentDefReadOp :: AgentDefBackend -> Opcode
agentDefReadOp backend = TrustedOpcode
  { toName = OpName "AGENT_DEF_READ"
  , toTrust = Trusted
  , toDesc = "Read one agent definition by id. (Legacy — prefer AGENT_DEF_MANAGE with action=\"read\".)"
  , toInSchema = singleStringSchema "id" "The agent def id to read."
  , toOutSchema = object []
  , toAuthorize = maybe (Left "AGENT_DEF_READ requires {id:string}") checkAgentDefId . idField
  , toBlocking = False
  , toRun = \_ v -> handleDefRead backend v
  }

-- | AGENT_DEF_LIST (legacy shim): delegates to the list handler.
agentDefListOp :: AgentDefBackend -> Opcode
agentDefListOp backend = TrustedOpcode
  { toName = OpName "AGENT_DEF_LIST"
  , toTrust = Trusted
  , toDesc = "List all agent definitions (id + role + name + provider/model). (Legacy — prefer AGENT_DEF_MANAGE with action=\"list\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object []
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ _ -> handleDefList backend
  }

-- | AGENT_DEF_DELETE (legacy shim): delegates to the delete handler.
agentDefDeleteOp :: AgentDefBackend -> Opcode
agentDefDeleteOp backend = TrustedOpcode
  { toName = OpName "AGENT_DEF_DELETE"
  , toTrust = Trusted
  , toDesc = "Delete an agent definition by id (idempotent). (Legacy — prefer AGENT_DEF_MANAGE with action=\"delete\".)"
  , toInSchema = singleStringSchema "id" "The agent def id to delete."
  , toOutSchema = object []
  , toAuthorize = maybe (Left "AGENT_DEF_DELETE requires {id:string}") checkAgentDefId . idField
  , toBlocking = False
  , toRun = \_ v -> handleDefDelete backend v
  }
-- ---------------------------------------------------------------------------
-- AgentStartWiring (wiring-layer bundle for AGENT_START / AGENT_MANAGE start)
-- ---------------------------------------------------------------------------

-- | The wiring-layer bundle the AGENT_START opcode closes over. The
-- 'AgentWorkerBuilder' resolves the def's provider+model, opens a fresh
-- indexed transcript under @\<parent-session\>\/agents\/\<child-id\>@, builds
-- a fresh 'AgentEnv' bound to the new session + child transcript, runs the
-- turn with the goal as the first user message, and reports the outcome via
-- 'ChildWorkerOutcome'. The 'DelegationConfig' / 'SpawnPauseFlag' /
-- 'ParentActivity' are process-global (or per-channel) and threaded in
-- here so the opcode doesn't read config. The spawner's lineage is not
-- carried in this record: it reaches spawned children via @buildWorker@'s
-- @parentLineage@ parameter → @DelegationWorkerDeps@'s @dwdParentLineage@
-- → the worker prepends the minted @childSid@ and passes the chain to the
-- child-registry seam, where it is baked into the child session ops.
data AgentStartWiring = AgentStartWiring
  { aswDefBackend   :: AgentDefBackend
  , aswRuntime      :: AgentRuntime
  , aswConfig       :: IO DelegationConfig
  , aswPauseFlag    :: SpawnPauseFlag
  , aswParentActivity :: Maybe ParentActivity
  , aswMintSession  :: IO SessionId
  , aswParentDepth  :: Int
  , aswWorker       :: AgentWorkerBuilder
  , aswGate         :: AgentStartGate
  , aswPaths        :: SealPaths
    -- ^ The harness paths (for appending completion messages to the
    -- parent's transcript via direct file append).
  , aswParentSession :: SessionId
    -- ^ The parent's session id (so the completion callback knows which
    -- @conversation.jsonl@ to append to).
  , aswRunRecords   :: Maybe RunRecord.RunRecordRegistry
    -- ^ The durable run-record registry (WU-5). When 'Just', the
    -- completion callback checks 'shouldDeferDelivery' before appending to
    -- the sidecar — a child with pending descendants has its delivery
    -- deferred until the descendants settle. 'Nothing' in test wirings
    -- without the registry (delivery is never deferred).
  , aswOnIdleCompletion :: Maybe (IO ())
    -- ^ Wake-up hook: when a background sub-agent completes and the parent
    -- session is idle (no turn in flight), this action triggers a synthetic
    -- turn so the sidecar completions are read and processed. 'Nothing' in
    -- test wirings. The action is closed over the parent session id at
    -- wiring time.
  , aswOnSubagentSpawn :: Maybe (SessionId -> IO ())
    -- ^ Called with the CHILD's session id once a spawn is registered, so a
    -- live listener learns a sub-agent started. 'Nothing' in test wirings.
    --
    -- A callback rather than a broker field: nothing under @src/Seal/ISA@@
    -- imports @Seal.Gateway@, and that trust split is the point. The wiring
    -- site inside the turn engine closes over its own broker, exactly as
    -- 'aswOnIdleCompletion' already does.
  , aswOnSubagentSettle :: Maybe (SessionId -> IO ())
    -- ^ Called with the CHILD's session id when its run ends, however it ends,
    -- so a live listener learns the state changed. The listener reads the
    -- child's settled record for what the new state is; passing it here would
    -- duplicate the projection.
  , aswDefaultAgent :: IO (Maybe AgentDefId)
    -- ^ The configured default agent (@default_agent@ in @config.toml@), or
    -- 'Nothing'. Used by @AGENT_MANAGE handoff@ when no agent id is named and
    -- the calling session has no bound agent. 'Nothing' in test wirings.
  }

-- | Handoff-specific dependencies for @AGENT_MANAGE action=handoff@.
-- Grouped separately from 'AgentStartWiring' to avoid adding fields to
-- the already-large start wiring (which is constructed in many places).
-- The 'ahdEnsureTab' callback creates a frontend tab for the new
-- top-level session; 'Nothing' in test wirings.
data AgentHandoffDeps = AgentHandoffDeps
  { ahdWorker     :: !AgentWorkerBuilder
    -- ^ The worker builder for top-level sessions (uses @dwdTopLevel = True@).
  , ahdEnsureTab  :: !(Maybe (SessionId -> IO ()))
    -- ^ When 'Just', called with the new session id to create an active
    -- tab in the frontend (unless the caller passes @active_tab = false@).
  }

-- | The role/switch condition the nested AGENT_START enforces before it
-- will spawn. Leaf children (and orchestrator children while the kill
-- switch is off) get a present-but-rejecting op whose authorize returns
-- the dedicated error. The per-def @adAllowSpawn@ override is captured in
-- 'gAllowSpawn': @Just False@ blocks spawning regardless of role; @Just
-- True@ allows spawning even for a leaf role (escape hatch); @Nothing@
-- defers to the role-based default.
data AgentStartGate = AgentStartGate
  { gEffectiveRole :: Maybe Text
  , gOrchEnabled   :: Bool
  , gAllowSpawn    :: Maybe Bool
  }

-- | The open gate for top-level (operator-authorized) turns: spawning is
-- governed only by the depth cap, spawn-pause, and per-spawn resolver
-- checks.
gateOpen :: AgentStartGate
gateOpen = AgentStartGate { gEffectiveRole = Just "orchestrator", gOrchEnabled = True, gAllowSpawn = Nothing }

-- | The spawn mode parsed from the @mode@ field of @AGENT_MANAGE start@.
-- @foreground@ blocks and returns results in-band; @background@ (the
-- default) forks children and delivers completion via push notification.
data SpawnMode = SpawnModeForeground | SpawnModeBackground
  deriving stock (Eq, Show)

-- | Parse the @mode@ field from the input value. Defaults to
-- 'SpawnModeBackground' when absent or unrecognized.
parseSpawnMode :: Value -> SpawnMode
parseSpawnMode v =
  case textFieldMaybe "mode" v of
    Just "foreground" -> SpawnModeForeground
    _                 -> SpawnModeBackground

-- | Parse the model's input into a 'DelegateInput'. Single mode requires
-- @id@ + @goal@; batch mode requires a @tasks@ array of @{id, goal, ...}@.
parseInput :: Value -> IO (Either Text DelegateInput)
parseInput v =
  case parseMaybe (withObject "in" (.:? "tasks")) v :: Maybe (Maybe Value) of
    Just (Just (Array arr)) | not (V.null arr) -> do
      tasks <- mapM parseTask (V.toList arr)
      case sequence tasks of
        Left err     -> pure (Left err)
        Right tsList -> pure (Right (DiBatch tsList))
    _ -> do
      let mDefId = idField v
          mGoal  = textFieldMaybe "goal" v
      case (mDefId, mGoal) of
        (Just defId, Just goal) | not (T.null goal) ->
          pure (Right (DiSingle (ChildTask defId goal (textFieldMaybe "context" v) (textFieldMaybe "role" v) (fromMaybe False (boolField v "isolate_workdir")) Nothing Nothing True)))
        (Just _, Just _) -> pure (Left "AGENT_START requires a non-empty 'goal'.")
        (Just _, Nothing) -> pure (Left "AGENT_START single-task mode requires a 'goal'.")
        (Nothing, _) -> pure (Left "AGENT_START requires an 'id' (agent def id) in single-task mode, or a 'tasks' array in batch mode.")

-- | Parse one element of the @tasks@ array into a 'ChildTask'.
parseTask :: Value -> IO (Either Text ChildTask)
parseTask v =
  case idField v of
    Nothing -> pure (Left "Each task requires an 'id' (agent def id).")
    Just defId ->
      case textFieldMaybe "goal" v of
        Nothing -> pure (Left "Each task requires a 'goal'.")
        Just goal | T.null goal -> pure (Left "Each task requires a non-empty 'goal'.")
                 | otherwise -> pure (Right (ChildTask defId goal (textFieldMaybe "context" v) (textFieldMaybe "role" v) (fromMaybe False (boolField v "isolate_workdir")) Nothing Nothing True))

-- | Resolve a task to its def + worker. Returns Left if the def id is
-- invalid or the def doesn't exist. The role/kill-switch gate is enforced
-- at authorize time ('authorizeStart') and in 'buildChildRegistryAdapter'
-- (which consults the def's @adAllowSpawn@ when building the child's
-- nested gate). The session id is NOT minted here — 'spawnOne' in
-- 'runDelegateAsync' mints the session before calling the resolver,
-- eliminating the double-mint that doubled the collision surface.
resolveTask
  :: AgentDefBackend
  -> AgentRuntime
  -> Int
  -> Bool
  -> AgentWorkerBuilder
  -> ChildTask
  -> IO (Either Text (AgentDef, AgentWorkerBuilder))
resolveTask defBackend _runtime _parentDepth _orchEnabled worker task = do
  case mkAgentDefId (ctDefId task) of
    Left err -> pure (Left err)
    Right aid -> do
      mDef <- adbRead defBackend aid
      case mDef of
        Nothing  -> pure (Left ("agent def not found: " <> ctDefId task))
        Just def -> pure (Right (def, worker))

-- | The dedicated kill-switch error. Distinct from the depth/leaf/pause
-- messages so the parent transcript distinguishes all spawn-failure causes.
killSwitchMsg :: Text
killSwitchMsg = "Delegation spawning is disabled: delegation.orchestrator_enabled = false. Re-trying will not succeed until the operator re-enables it."

-- | The dedicated leaf-role error: a leaf agent cannot spawn — actionable
-- for both the model and the operator.
leafMsg :: Text
leafMsg = "AGENT_START is not available to this agent: its definition is a leaf (role: leaf). Ask the operator to grant the orchestrator role if delegation is required."

-- | The dedicated @adAllowSpawn = Just False@ error: the def explicitly
-- forbids spawning, overriding the role-based default.
allowSpawnBlockedMsg :: Text
allowSpawnBlockedMsg =
  -- Note: written as a concatenation rather than a haskell string gap —
  -- this module enables CPP (#372), whose line splicing eats the
  -- backslash-newline a gap depends on.
  "AGENT_START is not available to this agent: its definition has "
    <> "allow_spawn = false. Re-trying will not succeed until the operator "
    <> "sets allow_spawn = true on this agent definition."

-- | Register a finished child in the runtime registry (post-hoc; the worker
-- ran synchronously to completion). Records the instance with status
-- 'Stopped' (the synchronous child has already finished by the time this is
-- ---------------------------------------------------------------------------
-- Agent runtime action enum (AGENT_MANAGE)
-- ---------------------------------------------------------------------------

data AgentAction
  = AgInstances
  | AgStart
  | AgHandoff
  | AgStatus
  | AgStop
  | AgInterrupt

parseAgentAction :: Value -> Either Text AgentAction
parseAgentAction v =
  case parseMaybe (withObject "in" (.: "action")) v of
    Just t -> case t :: Text of
      "instances" -> Right AgInstances
      "start"     -> Right AgStart
      "handoff"   -> Right AgHandoff
      "status"    -> Right AgStatus
      "stop"      -> Right AgStop
      "interrupt" -> Right AgInterrupt
      other       -> Left ("unknown agent action: " <> other)
    Nothing -> Left "missing or invalid action field"

-- | Authorize gate for the `start` action (shared with the legacy
-- AGENT_START shim). Checks both the input shape (goal or tasks present)
-- and the role/kill-switch/@adAllowSpawn@ gate from the wiring. The
-- @gAllowSpawn@ override takes precedence: @Just False@ always blocks,
-- @Just True@ always allows (even a leaf), @Nothing@ defers to the
-- role-based default.
authorizeStart :: AgentStartWiring -> Value -> Either Text ()
authorizeStart wiring v =
  let shapeGate =
        let hasGoal = case textFieldMaybe "goal" v of { Just _ -> True; Nothing -> False }
            hasTasks = case parseMaybe (withObject "in" (.:? "tasks")) v :: Maybe (Maybe Value) of { Just (Just _) -> True; _ -> False }
        in if hasGoal || hasTasks
             then Right ()
             else Left "AGENT_START requires {goal:string} (single) or {tasks:array} (batch)."
      roleGate = case gAllowSpawn (aswGate wiring) of
        Just False -> Left allowSpawnBlockedMsg
        Just True  -> Right ()
        Nothing -> case (gEffectiveRole (aswGate wiring), gOrchEnabled (aswGate wiring)) of
          (Just "orchestrator", True)  -> Right ()
          (Just "orchestrator", False) -> Left killSwitchMsg
          (_, _)                       -> Left leafMsg
  in shapeGate *> roleGate

-- | Authorize gate for AGENT_MANAGE — dispatches per-action validation.
authorizeAgentManage :: AgentStartWiring -> Value -> Either Text ()
authorizeAgentManage wiring v =
  case parseAgentAction v of
    Left e -> Left e
    Right action -> case action of
      AgInstances -> Right ()
      AgStart     -> authorizeStart wiring v
      AgHandoff   -> authorizeHandoff wiring v
      AgStatus    -> maybe (Left "status requires {subagent_id:string}") (const (Right ())) . subagentIdField $ v
      AgStop      -> maybe (Left "stop requires {subagent_id:string}") (const (Right ())) . subagentIdField $ v
      AgInterrupt -> maybe (Left "interrupt requires {subagent_id:string}") (const (Right ())) . subagentIdField $ v
-- | Authorize gate for the @handoff@ action. Requires a non-empty @goal@
-- (single-task only — no batch mode). @id@ is OPTIONAL: given one, the
-- handoff uses that agent def; omitted, 'handleHandoff' resolves it (the
-- session's bound agent, else the configured default agent). The
-- role/kill-switch gate is NOT applied: a handoff creates a top-level
-- session (operator-authorized), so the gate is always open regardless of
-- the caller's role.
authorizeHandoff :: AgentStartWiring -> Value -> Either Text ()
authorizeHandoff _wiring v = do
  -- A present 'notify' that is not a JSON boolean (null included) is refused:
  -- a silently-ignored opt-out is the worst outcome.
  case lookupKey v "notify" of
    Nothing               -> Right ()
    Just (Bool _)         -> Right ()
    Just _                -> Left "AGENT_MANAGE handoff: invalid 'notify': expected true or false."
  -- @id@ is optional: omitted, 'handleHandoff' resolves the agent
  -- (the session's bound agent, else the configured default agent).
  case textFieldMaybe "goal" v of
    Just g | not (T.null (T.strip g)) -> Right ()
    Just _                            -> Left "AGENT_MANAGE handoff requires a non-empty 'goal'."
    Nothing                           -> Left "AGENT_MANAGE handoff requires a 'goal'."

-- | Handle the instances action (shared with the legacy AGENT_INSTANCES shim).
handleInstances :: AgentRuntime -> App OpResult
handleInstances runtime = do
  insts <- liftIO (listAgents runtime)
  let rendered = case insts of
        [] -> "(no agents running)"
        _  -> T.intercalate "\n"
                [ subagentIdText (aiSubagentId i) <> ": " <> agentDefIdText (aiId i) <> " — " <> renderStatus (aiStatus i)
                    -- WU-3: a completed child shows WHY it ended — the
                    -- exit reason from the stored aiResult (the same
                    -- field handleStatus enriches from), so a timed-out
                    -- child is distinguishable from a normally-stopped
                    -- one at a glance in AGENT_INSTANCES.
                    <> maybe "" (\r -> " (" <> exitReasonText (crExitReason r) <> ")") (nonCompletionReason i)
                | i <- insts ]
      recorded = object
        [ "count" .= length insts
        , "ids" .= fmap (subagentIdText . aiSubagentId) insts
        ]
  pure (OpResult [TrpText rendered] False recorded)

-- | Handle the start action (shared with the legacy AGENT_START shim).
-- Async: forks children, returns immediately with per-child SpawnInfo.
handleStart :: AgentStartWiring -> Value -> App OpResult
handleStart wiring v = do
  input <- liftIO (parseInput v)
  case input of
    Left err -> pure (OpResult [TrpText err] True (object []))
    Right di -> do
      let mode = parseSpawnMode v
      case mode of
        SpawnModeForeground -> handleStartForeground wiring v di
        SpawnModeBackground -> handleStartBackground wiring v di

-- | Handle the start action in foreground (blocking) mode. Calls
-- 'runDelegate' (synchronous) and returns the ChildResult(s) directly as
-- the tool result text. No sidecar append — the result is in-band.
handleStartForeground :: AgentStartWiring -> Value -> DelegateInput -> App OpResult
handleStartForeground wiring _v di = do
  cfg <- liftIO (aswConfig wiring)
  let (_, _, _, orchEnabled) = resolveDelegationConfig cfg
      runtime = aswRuntime wiring
      resolver task = do
        mResolve <- resolveTask (aswDefBackend wiring)
                                runtime
                                (aswParentDepth wiring)
                                orchEnabled
                                (aswWorker wiring)
                                task
        case mResolve of
          Left err -> pure (Left err)
          Right (def, worker) -> do
            childSid <- aswMintSession wiring
            pure (Right (def, worker, childSid))
  eResults <- liftIO (runDelegate
                        cfg
                        (aswPauseFlag wiring)
                        (aswParentActivity wiring)
                        (aswParentDepth wiring)
                        di
                        resolver)
  case eResults of
    Left err -> pure (OpResult [TrpText err] True (object []))
    Right results ->
      pure (OpResult [TrpText (encodeForegroundResults results)] False
             (object ["results" .= fmap toJSONChildResult results]))

-- | Handle the start action in background (async) mode. Forks children,
-- returns immediately with per-child SpawnInfo. Existing behavior.
handleStartBackground :: AgentStartWiring -> Value -> DelegateInput -> App OpResult
handleStartBackground wiring _v di = do
      cfg <- liftIO (aswConfig wiring)
      let (_, _, _, orchEnabled) = resolveDelegationConfig cfg
          runtime = aswRuntime wiring
          parentSid = aswParentSession wiring
          paths = aswPaths wiring
          callback :: AgentCompletionCallback
          callback result = do
            registerCompletedAgentResult runtime (crSubagentId result) result
            -- Tell a live listener the run ended. Fired here rather than at
            -- the end of the body so it happens on EVERY completion path —
            -- deferred delivery, a crash, a stop — because every one of them
            -- registers a completed result first.
            forM_ (crChildSession result) $ \cs ->
              forM_ (aswOnSubagentSettle wiring) ($ cs)
            globalLogIO DebugS (ls ("[idle-diag] completion callback fired: subagent=" <> subagentIdText (crSubagentId result)
              <> " parentSid=" <> sessionIdText parentSid))
            -- WU-5: descendant settle — if the child has pending
            -- descendants, defer the completion delivery. The child's
            -- results would be partial; wait for its descendants to
            -- settle so the child can synthesize a final summary. When
            -- the registry is unavailable (tests) or the child has no
            -- pending descendants, deliver immediately.
            let mRunRecords = aswRunRecords wiring
                mChildSession = crChildSession result
            defer <- case (mRunRecords, mChildSession) of
              (Just reg, Just childSid) -> RunRecord.shouldDeferDelivery reg childSid
              _ -> pure False
            if defer
              then globalLogIO DebugS (ls ("[idle-diag] completion deferred (descendants pending): subagent=" <> subagentIdText (crSubagentId result)))
              else do
                -- Append the completion message to a sidecar file. The turn
                -- engine reads this file at the start of the parent's next turn
                -- and injects the messages into the conversation. This avoids
                -- interfering with the single-writer daemon's in-memory diff
                -- state (itsWritten) during the ongoing turn — writing directly
                -- to conversation.jsonl while the daemon is active causes the
                -- daemon's diff to desynchronize, corrupting the transcript.
                appendCompletionToSidecar paths parentSid (completionMessage result)
                globalLogIO DebugS (ls ("[idle-diag] completion appended to sidecar: subagent=" <> subagentIdText (crSubagentId result)
                  <> " parentSid=" <> sessionIdText parentSid
                  <> " childSession=" <> maybe "none" sessionIdText (crChildSession result)
                  <> " messageChars=" <> T.pack (show (T.length (completionMessage result)))))
                -- Wake-up hook: if the parent session is idle (no turn in
                -- flight), trigger a synthetic turn so the sidecar
                -- completions are read and processed. Without this, the
                -- completions sit in the sidecar until the user sends
                -- another message — the session appears dead even though
                -- sub-agents have finished.
                globalLogIO DebugS (ls ("[idle-diag] firing onIdleCompletion hook: subagent=" <> subagentIdText (crSubagentId result)))
                forM_ (aswOnIdleCompletion wiring) id
          spawnCb :: SpawnCallback
          spawnCb sid def childSid tid = do
            registerRunningAgent runtime (adId def) sid parentSid childSid (aswParentDepth wiring + 1) tid
            -- Tell a live listener a sub-agent started. Fired AFTER the
            -- registry gains the entry, so anything reacting can already see
            -- the child rather than racing its registration.
            forM_ (aswOnSubagentSpawn wiring) ($ childSid)
      eSpawnInfos <- liftIO (runDelegateAsync
                               cfg
                               (aswPauseFlag wiring)
                               (aswParentActivity wiring)
                               (aswParentDepth wiring)
                               di
                               (resolveTask (aswDefBackend wiring)
                                            runtime
                                            (aswParentDepth wiring)
                                            orchEnabled
                                            (aswWorker wiring))
                               callback
                               spawnCb
                               (aswMintSession wiring)
                               (settleRecord paths parentSid))
      case eSpawnInfos of
        Left err -> pure (OpResult [TrpText err] True (object []))
        Right spawnInfos ->
          pure (OpResult [TrpText (encodeSpawnInfos spawnInfos)] False
                 (object ["results" .= fmap toJSONSpawnInfo spawnInfos]))

-- | Handle the @handoff@ action: spawn a new **top-level** agent session
-- (not a child of the caller). The new session:
--
--   * Lives at @sessions/\<sid\>@ (visible to @SESSION_LIST@).
--   * Has @smParent = Nothing@ (no parent in metadata).
--   * Has lineage @[sid]@ only (no chain back to the caller).
--   * Runs at delegation depth 0 (top-level).
--   * Gets a full session registry (all opcodes, like a top-level session).
--   * Gets its OWN workdir (@ctIsolateWorkdir = True@) — a top-level peer
--     never shares the caller's workspace.
--   * Carries a repo and a branch: the caller's @repo@/@branch@ arguments
--     when given (validated), else the calling session's own repo *and*
--     branch. The worker records both in the new session's @session.json@
--     and clones with the audited 'SETUP_REPO' opcode — same arguments the
--     creating session used — before the first turn.
--
-- The result is registered in the 'AgentRuntime' (visible via
-- @AGENT_INSTANCES@ / @AGENT_STATUS@). When the peer's first run ends, the
-- caller is told with a peer notice (unless @notify=false@ or the peer still
-- has running children — see 'deliverPeer'). The caller can read the peer's
-- transcript at any time with @SESSION_GET@ (it is not in the caller's
-- lineage, so the self/ancestor read guard doesn't block it).
--
-- Single-task only (no batch mode). Always async (no foreground mode).
handleHandoff :: AgentStartWiring -> AgentHandoffDeps -> Value -> App OpResult
handleHandoff wiring handoffDeps v = do
  let mGoal    = textFieldMaybe "goal" v
      activeTab = fromMaybe True (boolField v "active_tab")
  -- The caller's meta is read once: it supplies the bound agent (an
  -- id-less handoff's first choice) and the repo/branch an id-less or
  -- explicit handoff inherits.
  mCallerMeta <- liftIO (readSessionMeta (aswPaths wiring) (aswParentSession wiring))
  -- No id given: the session's bound agent, else the configured default
  -- agent, else a truthful refusal — never a guess.
  mDefId <- case idField v of
    Just defIdText -> pure (Just defIdText)
    Nothing -> case mCallerMeta >>= smAgent of
      Just aid -> pure (Just (agentDefIdText aid))
      Nothing  -> fmap agentDefIdText <$> liftIO (aswDefaultAgent wiring)
  let notify = fromMaybe True (boolField v "notify")
  case (mDefId, mGoal) of
    (Just defId, Just goal) | not (T.null (T.strip goal)) ->
      case explicitHandoffRepo v of
        Left err -> pure (OpResult [TrpText err] True (object []))
        Right (mExplicitUrl, mExplicitBranch) -> do
          -- Resolve the repo ONCE, against the caller's own meta: the
          -- explicit values win, else the caller's persisted repo AND
          -- branch. The same pure rule runs again in the worker (it writes
          -- the meta and performs the clone), so the result text and the new
          -- session can never disagree.
          let effectiveRepo = handoffRepo mExplicitUrl mExplicitBranch mCallerMeta
          cfg <- liftIO (aswConfig wiring)
          let (_, _, _, orchEnabled) = resolveDelegationConfig cfg
              runtime = aswRuntime wiring
              -- WU-4: the caller is the parent session — the parent for
              -- the sidecar append and the lineage registration.
              parentSid = aswParentSession wiring
              -- Handoff sessions are top-level peers: their own workdir
              -- (ctIsolateWorkdir) and their own repo checkout.
              task = ChildTask defId goal (textFieldMaybe "context" v) Nothing True
                              effectiveRepo (handoffDescription v) notify
              callback :: AgentCompletionCallback
              callback result = do
                registerCompletedAgentResult runtime (crSubagentId result) result
                forM_ (crChildSession result) $ \cs ->
                  forM_ (aswOnSubagentSettle wiring) ($ cs)
                globalLogIO DebugS (ls ("[handoff] completion registered: subagent=" <> subagentIdText (crSubagentId result)
                  <> " session=" <> maybe "none" sessionIdText (crChildSession result)))
                -- The peer's first turn is the worker's `runTurn`
                -- (Worker.hs:555), never `runSessionTurn` — so the engine's
                -- idle hook cannot fire for it. This callback is the one
                -- place the first run's end is delivered (DoD 7: one message
                -- per run end). Later turns come through the engine instead.
                deliverPeer result
                globalLogIO DebugS (ls ("[handoff] peer notice handled: subagent=" <> subagentIdText (crSubagentId result)
                  <> " parentSid=" <> sessionIdText parentSid
                  <> " childSession=" <> maybe "none" sessionIdText (crChildSession result)))
              -- Deliver the peer notice for the first autonomous run.
              -- notify=false appends nothing and fires no wake; a peer that
              -- still has running children is not idle yet (DoD 6) — the
              -- gateway's later idle transition notifies then.
              deliverPeer result = case crChildSession result of
                -- No peer session exists (def resolution failed before one
                -- was made). There is no session id for a peer notice, so the
                -- old completion message is delivered instead — a failure
                -- report must not be dropped (it is the whole point of
                -- telling the caller).
                Nothing ->
                  when notify $ do
                    appendCompletionToSidecar (aswPaths wiring) parentSid (completionMessage result)
                    forM_ (aswOnIdleCompletion wiring) id
                Just childSid -> do
                  stillRunning <- liftIO (hasRunningChildren runtime childSid)
                  let silent = not notify || stillRunning
                  if silent
                    then globalLogIO DebugS (ls ("[handoff] notice suppressed: subagent=" <> subagentIdText (crSubagentId result)
                           <> " notify=" <> T.pack (show notify)
                           <> " runningChildren=" <> T.pack (show stillRunning)))
                    else do
                      mMeta <- liftIO (readSessionMeta (aswPaths wiring) childSid)
                      let notice = peerNoticeFromResult childSid mMeta result
                      appendCompletionToSidecar (aswPaths wiring) parentSid (peerNoticeMessage notice)
                      globalLogIO DebugS (ls ("[handoff] peer notice appended: subagent=" <> subagentIdText (crSubagentId result)
                        <> " parentSid=" <> sessionIdText parentSid
                        <> " peer=" <> sessionIdText childSid
                        <> " messageChars=" <> T.pack (show (T.length (peerNoticeMessage notice)))))
                      forM_ (aswOnIdleCompletion wiring) id
              spawnCb :: SpawnCallback
              -- WU-4: register the SPAWNING session as the parent. The
              -- session is a peer though, so it does not keep the caller
              -- from going idle ('hasRunningChildren').
              spawnCb sid def childSid tid = do
                registerRunningPeer runtime (adId def) sid parentSid childSid 0 tid
                forM_ (aswOnSubagentSpawn wiring) ($ childSid)
          eSpawnInfos <- liftIO (runDelegateAsync
                                   cfg
                                   (aswPauseFlag wiring)
                                   (aswParentActivity wiring)
                                   0
                                   (DiSingle task)
                                   (resolveTask (aswDefBackend wiring)
                                                runtime
                                                0
                                                orchEnabled
                                                (ahdWorker handoffDeps))
                                   callback
                                   spawnCb
                                   (aswMintSession wiring)
                                   (settleRecord (aswPaths wiring) parentSid))
          case eSpawnInfos of
            Left err -> pure (OpResult [TrpText err] True (object []))
            Right spawnInfos -> do
              when activeTab $
                forM_ (ahdEnsureTab handoffDeps) $ \ensureTab ->
                  liftIO (mapM_ (ensureTab . siChildSession) spawnInfos)
              pure (OpResult [TrpText (encodeHandoffSpawnInfos notify effectiveRepo spawnInfos)] False
                     (object ["results" .= fmap toJSONSpawnInfo spawnInfos]))
    (Just _, Just _) -> pure (OpResult [TrpText "AGENT_MANAGE handoff requires a non-empty 'goal'."] True (object []))
    (Just _, Nothing) -> pure (OpResult [TrpText "AGENT_MANAGE handoff requires a 'goal'."] True (object []))
    (Nothing, _) -> pure (OpResult [TrpText handoffNoAgentMsg] True (object []))

-- | The refusal when a handoff names no agent and none can be resolved
-- (no bound agent, no configured default).
handoffNoAgentMsg :: Text
handoffNoAgentMsg =
  "AGENT_MANAGE handoff: no agent named, and this session has no bound agent \
  \and no default_agent is configured"

-- | Parse and validate the optional @repo@ and @branch@ fields of a handoff:
-- 'Right' the normalised (trimmed) values — exactly what 'validateRepoUrl'
-- and 'mkBranchName' accept — or 'Left' an actionable error. An absent or
-- blank field means "inherit the caller's".
--
-- The repo is a git URL only (no registry-id lookup): the handoff is
-- model-invoked and the model has no repo-id surface. A branch on its own is
-- allowed — it asks for a different branch of the inherited repo.
explicitHandoffRepo :: Value -> Either Text (Maybe Text, Maybe Text)
explicitHandoffRepo v = do
  mUrl <- case textFieldMaybe "repo" v of
    Nothing -> Right Nothing
    Just raw
      | T.null (T.strip raw) -> Right Nothing
      | otherwise -> case validateRepoUrl raw of
          Left err  -> Left ("AGENT_MANAGE handoff: invalid 'repo': " <> err)
          Right url -> Right (Just url)
  mBranch <- case textFieldMaybe "branch" v of
    Nothing -> Right Nothing
    Just raw
      | T.null (T.strip raw) -> Right Nothing
      | otherwise -> case mkBranchName raw of
          Left err  -> Left ("AGENT_MANAGE handoff: invalid 'branch': " <> err)
          Right bn  -> Right (Just (branchNameText bn))
  pure (mUrl, mBranch)

-- | The optional @description@ field of a handoff: the new session's title.
--
-- This is the one piece of information only the caller has — what the session
-- it is spawning is actually for — so it is an input rather than a config
-- default. A global default title would name every handoff session the same
-- thing, which reads worse than the agent's name as soon as there are three.
--
-- Blank (or absent) is 'Nothing': the session keeps the previous behaviour and
-- is named after its agent. The title becomes 'smDescription' in the new
-- session's @session.json@, which the sidebar, the chat header and @\/tab list@
-- show ahead of the agent's name.
handoffDescription :: Value -> Maybe Text
handoffDescription v =
  case T.strip <$> textFieldMaybe "description" v of
    Just t | not (T.null t) -> Just t
    _                       -> Nothing

-- | Encode handoff 'SpawnInfo' as a text block for the model. Similar to
-- 'encodeSpawnInfos' but with the handoff-specific @resultTextFor notify@
-- paragraph (whether the caller will be told when the peer stops thinking).
-- The repo and branch the new session carries (explicit or inherited) are
-- named so the caller can confirm the handoff kept them.
encodeHandoffSpawnInfos :: Bool -> Maybe RepoSpec -> [SpawnInfo] -> Text
encodeHandoffSpawnInfos _ _ [] = "(no handoff session spawned)"
encodeHandoffSpawnInfos notify mRepo infos =
  T.intercalate "\n" (map renderOne infos)
  -- Concatenated rather than written as a haskell string gap: this module
  -- enables CPP (#372) and CPP's line splicing eats a gap's backslash-newline.
  <> "\n\n" <> resultTextFor notify
  where
    renderOne si =
      subagentIdText (siSubagentId si) <> " | " <>
      sessionIdText (siChildSession si) <> " | running (handoff)" <>
      " | repo: " <> maybe "none" renderRepo mRepo
    renderRepo spec = rsUrl spec <> maybe "" ("@" <>) (rsBranch spec)

-- | Handle the status action (shared with the legacy AGENT_STATUS shim).
-- Enriched: when the registry has a completed entry with aiResult, the
-- response includes summary, child_session, exit_reason, and duration.
handleStatus :: AgentRuntime -> Value -> App OpResult
handleStatus runtime v = do
  let mSid = subagentIdField v
  case mSid of
    Nothing -> pure (OpResult [TrpText "invalid subagent id"] True (object []))
    Just sid -> do
      mInst <- liftIO (agentInstanceBySubagentId runtime sid)
      case mInst of
        Nothing -> pure (OpResult [TrpText "not running"] False
                         (object ["subagent_id" .= subagentIdText sid, "status" .= ("stopped" :: Text)]))
        Just inst -> do
          let s = aiStatus inst
              baseRecord = [ "subagent_id" .= subagentIdText sid
                           , "status" .= renderStatus s
                           ]
          case aiResult inst of
            Nothing ->
              pure (OpResult [TrpText (renderStatus s)] False (object baseRecord))
            Just result ->
              let enriched = baseRecord
                    ++ [ "summary" .= crSummary result
                       , "child_session" .= fmap sessionIdText (crChildSession result)
                       , "exit_reason" .= T.pack (show (crExitReason result))
                       , "duration_seconds" .= crDurationSeconds result
                       ]
                  statusText = renderStatus s <> maybe "" ("\n" <>) (crSummary result)
              in pure (OpResult [TrpText statusText] False (object enriched))

-- | Handle the stop action (shared with the legacy AGENT_STOP shim).
handleStop :: AgentRuntime -> Value -> App OpResult
handleStop runtime v = do
  let mSid = subagentIdField v
  case mSid of
    Nothing -> pure (OpResult [TrpText "invalid subagent id"] True (object []))
    Just sid -> do
      _ <- liftIO (stopAgent runtime sid)
      pure (OpResult [TrpText "stopped"] False (object ["subagent_id" .= subagentIdText sid]))

-- | Handle the interrupt action (shared with the legacy AGENT_INTERRUPT shim).
handleInterrupt :: AgentRuntime -> Value -> App OpResult
handleInterrupt runtime v = do
  let mSid = subagentIdField v
  case mSid of
    Nothing -> pure (OpResult [TrpText "invalid subagent id"] True (object []))
    Just sid -> do
      found <- liftIO (interruptAgent runtime sid)
      let msg = if found then "interrupt requested" else "subagent not running"
      pure (OpResult [TrpText msg] False (object ["subagent_id" .= subagentIdText sid, "found" .= found]))

-- ---------------------------------------------------------------------------
-- Consolidated opcode: AGENT_MANAGE
-- ---------------------------------------------------------------------------

-- | AGENT_MANAGE: action-based entry point for all agent runtime lifecycle
-- operations. The @action@ field discriminates between @instances@, @start@,
-- @status@, @stop@, and @interrupt@. The @start@ action carries the full
-- 'AgentStartWiring' (delegation config, worker builder, role/kill-switch
-- gate, batch mode).
agentManageOp :: AgentStartWiring -> AgentHandoffDeps -> Opcode
agentManageOp wiring handoffDeps = TrustedOpcode
  { toName = OpName "AGENT_MANAGE"
  , toTrust = Trusted
  , toDesc = "Manage agent runtime. Use action to select: instances (list running), start (spawn child agents — background mode delivers completion automatically via push notification; do NOT poll status for completion), handoff (spawn a new top-level agent session — a top-level peer: its own workdir, and it carries the caller's repo AND branch, cloned into it with SETUP_REPO before its first turn, unless `repo`/`branch` override them; returns session_id + subagent_id. You are told when it stops thinking and is waiting for input or an answer (unless notify is false — then use SESSION_GET to check); do NOT poll it with AGENT_MANAGE status while notify is on), status (for debugging/observability only — NOT for completion checking; completion is delivered automatically), stop (kill agent), interrupt (cooperative stop). For start: mode=\"foreground\" blocks and returns results in-band; mode=\"background\" (default) returns immediately and delivers completion via push notification."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "action" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["instances", "start", "handoff", "status", "stop", "interrupt"] :: [Text])
              , "description" .= ("Operation to perform." :: Text)
              ]
          , fromText "mode" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["foreground", "background"] :: [Text])
              , "description" .= ("Spawn mode for start: \"foreground\" blocks until children complete and returns results in-band; \"background\" (default) returns immediately and delivers completion via push notification." :: Text)
              ]
          , fromText "id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Agent def id (start single-task, or handoff)." :: Text)
              ]
          , fromText "goal" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Task goal (start single-task, or handoff)." :: Text)
              ]
          , fromText "context" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Background context (start, handoff)." :: Text)
              ]
          , fromText "role" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Role hint: \"leaf\" (start)." :: Text)
              ]
          , fromText "tasks" .= object
              [ "type" .= ("array" :: Text)
              , "description" .= ("Batch: [{id, goal, context?, role?, isolate_workdir?}] (start)." :: Text)
              ]
          , fromText "subagent_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Subagent id (status/stop/interrupt)." :: Text)
              ]
          , fromText "active_tab" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("When true (default), create an active frontend tab for the new session. Only meaningful for handoff." :: Text)
              ]
          , fromText "repo" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Handoff only: git URL for the new session's repo (https://, http://, git://, ssh://, or git@host:path). Cloned into the new session's own workdir via SETUP_REPO before its first turn. Omit to inherit the calling session's repo." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Handoff only: the new session's title — what it is working on, in 3-5 words (e.g. \"Setup repo step\", \"Machine SSH key\"). Becomes the tab title and the sidebar name; do not name the repository, which is already shown. Omit to name the session after its agent." :: Text)
              ]
          , fromText "branch" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Handoff only: branch or tag to check out (SETUP_REPO's `branch` argument). Omit to inherit the calling session's branch when the repo is inherited, or to use the remote's default branch when `repo` is given." :: Text)
              ]
          , fromText "notify" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Handoff only. When true (default), you are told when the new session stops thinking and is waiting for input or an answer. When false, you are never told — no message is delivered and you are not woken. The result text says which way it was set." :: Text)
              ]
          ]
      , "required" .= (["action"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeAgentManage wiring
  , toBlocking = True
  , toRun = \_ v ->
      case parseAgentAction v of
        Left e -> pure (OpResult [TrpText e] True (object []))
        Right action -> case action of
          AgInstances -> handleInstances (aswRuntime wiring)
          AgStart     -> handleStart wiring v
          AgHandoff   -> handleHandoff wiring handoffDeps v
          AgStatus    -> handleStatus (aswRuntime wiring) v
          AgStop      -> handleStop (aswRuntime wiring) v
          AgInterrupt -> handleInterrupt (aswRuntime wiring) v
  }

-- ---------------------------------------------------------------------------
-- Legacy shims (backward compatibility)
-- ---------------------------------------------------------------------------

-- | AGENT_INSTANCES (legacy shim): delegates to the instances handler.
agentInstancesOp :: AgentRuntime -> Opcode
agentInstancesOp runtime = TrustedOpcode
  { toName = OpName "AGENT_INSTANCES"
  , toTrust = Trusted
  , toDesc = "List running agent instances (subagent_id + def id + status). (Legacy — prefer AGENT_MANAGE with action=\"instances\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object []
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ _ -> handleInstances runtime
  }

-- | AGENT_START (legacy shim): delegates to the start handler.
agentStartOp :: AgentStartWiring -> Opcode
agentStartOp wiring = TrustedOpcode
  { toName = OpName "AGENT_START"
  , toTrust = Trusted
  , toDesc = "Spawn one or more child agents asynchronously. Returns immediately with per-child subagent_id + child_session (status=running). Completion is delivered automatically via push notification — do NOT poll AGENT_STATUS for completion. Single mode: {id, goal, context?, role?, isolate_workdir?}. Batch mode: {tasks: [{id, goal, context?, role?, isolate_workdir?}, ...]}. (Legacy — prefer AGENT_MANAGE with action=\"start\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Agent def id (single-task mode)." :: Text)
              ]
          , fromText "goal" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The task goal — becomes the child's first user message (single-task mode)." :: Text)
              ]
          , fromText "context" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional background context appended to the child's system prompt." :: Text)
              ]
          , fromText "role" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional narrow-only role hint: only \"leaf\" is meaningful per-task (downgrades an orchestrator def's child to leaf). Spawning capability comes from the def's role field — a leaf def can never be widened by task input." :: Text)
              ]
          , fromText "tasks" .= object
              [ "type" .= ("array" :: Text)
              , "description" .= ("Batch mode: array of {id, goal, context?, role?}. Cap on parallelism is delegation.max_concurrent_children." :: Text)
              ]
          ]
      , "required" .= (["goal"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeStart wiring
  , toBlocking = True
  , toRun = \_ v -> handleStart wiring v
  }

-- | AGENT_STATUS (legacy shim): delegates to the status handler.
agentStatusOp :: AgentRuntime -> Opcode
agentStatusOp runtime = TrustedOpcode
  { toName = OpName "AGENT_STATUS"
  , toTrust = Trusted
  , toDesc = "Read one running agent's status by subagent_id. For debugging/observability only — NOT for completion checking. Completion is delivered automatically via push notification. (Legacy — prefer AGENT_MANAGE with action=\"status\".)"
  , toInSchema = singleStringSchema "subagent_id" "The subagent id (from AGENT_START's result)."
  , toOutSchema = object []
  , toAuthorize = maybe (Left "AGENT_STATUS requires {subagent_id:string}") (const (Right ())) . subagentIdField
  , toBlocking = False
  , toRun = \_ v -> handleStatus runtime v
  }

-- | AGENT_STOP (legacy shim): delegates to the stop handler.
agentStopOp :: AgentRuntime -> Opcode
agentStopOp runtime = TrustedOpcode
  { toName = OpName "AGENT_STOP"
  , toTrust = Trusted
  , toDesc = "Stop a running agent instance by subagent_id (idempotent). (Legacy — prefer AGENT_MANAGE with action=\"stop\".)"
  , toInSchema = singleStringSchema "subagent_id" "The subagent id to stop."
  , toOutSchema = object []
  , toAuthorize = maybe (Left "AGENT_STOP requires {subagent_id:string}") (const (Right ())) . subagentIdField
  , toBlocking = False
  , toRun = \_ v -> handleStop runtime v
  }

-- | AGENT_INTERRUPT (legacy shim): delegates to the interrupt handler.
agentInterruptOp :: AgentRuntime -> Opcode
agentInterruptOp runtime = TrustedOpcode
  { toName = OpName "AGENT_INTERRUPT"
  , toTrust = Trusted
  , toDesc = "Request that a running subagent stop at its next iteration boundary (cooperative; the worker polls an interrupt flag between turns). (Legacy — prefer AGENT_MANAGE with action=\"interrupt\".)"
  , toInSchema = singleStringSchema "subagent_id" "The subagent id to interrupt."
  , toOutSchema = object []
  , toAuthorize = maybe (Left "AGENT_INTERRUPT requires {subagent_id:string}") (const (Right ())) . subagentIdField
  , toBlocking = False
  , toRun = \_ v -> handleInterrupt runtime v
  }

-- ---------------------------------------------------------------------------
-- JSON encoding of ChildResult
-- ---------------------------------------------------------------------------

renderStatus :: AgentStatus -> Text
renderStatus = \case
  Starting     -> "starting"
  Running      -> "running"
  Idle         -> "idle"
  Stopped      -> "stopped"
  Interrupted  -> "interrupted"
  Crashed m    -> "crashed: " <> m

-- | The stored result of a child that did NOT complete normally, if any —
-- 'Nothing' for running children and for children whose exit reason was
-- CerCompleted (no suffix is wanted on those lines).
nonCompletionReason :: AgentInstance -> Maybe ChildResult
nonCompletionReason i = case aiResult i of
  Just r | crExitReason r /= CerCompleted -> Just r
  _ -> Nothing

-- | The peer notice for a handoff peer's first autonomous run, from the
-- 'ChildResult' and the peer's own session meta (its title and agent).
--
-- A failed run (any non-completed status) is reported as failed with the
-- closed exit-reason vocabulary — never as waiting for input, never with
-- exception text.
peerNoticeFromResult :: SessionId -> Maybe SessionMeta -> ChildResult -> PeerNotice
peerNoticeFromResult childSid mMeta result = PeerNotice
  { pnPeer = childSid
  , pnTitle = mMeta >>= smDescription
  , pnAgent = (mMeta >>= smAgentName) <|> (cpiLabel <$> crProvider result)
  , pnState = state
  , pnReply = if state == PeerFailed then Nothing else crSummary result
  , pnQuestion = Nothing
  , pnCause = if state == PeerFailed then Just (exitReasonText (crExitReason result)) else Nothing
  }
  where
    state = case crStatus result of
      CsCompleted -> PeerIdle
      _           -> PeerFailed

-- | A one-word human rendering of a non-completion exit reason for the
-- AGENT_INSTANCES line suffix.
exitReasonText :: ChildExitReason -> Text
exitReasonText = \case
  CerCompleted     -> "completed"
  CerError         -> "error"
  CerMaxIterations -> "max-iterations"
  CerTimeout       -> "timeout"
  CerInterrupted   -> "interrupted"

-- | Extract the @subagent_id@ string field from a JSON object.
subagentIdField :: Value -> Maybe SubagentId
subagentIdField v = do
  t <- parseMaybe (withObject "in" (.: "subagent_id")) v
  if T.null t then Nothing else Just (SubagentId t)

-- ---------------------------------------------------------------------------
-- Helpers (def rendering / encoding)
-- ---------------------------------------------------------------------------

-- | Build a JSON-Schema object with a single required string property.
singleStringSchema :: Text -> Text -> Value
singleStringSchema fieldName fieldDesc =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [fromText fieldName .= object
           [ "type" .= ("string" :: Text)
           , "description" .= fieldDesc
           ]]
    , "required" .= ([fieldName] :: [Text])
    ]

-- | Encode the secret-free 'AgentDef' fields into the 'orRecorded' payload.
-- The @was_new@ flag distinguishes create vs update in the audit log.
encodeDefRecorded :: AgentDef -> Bool -> [Text] -> Value
encodeDefRecorded d wasNew unknownTools = object $
  [ "id"         .= agentDefIdText (adId d)
  , "name"       .= adName d
  , "provider"   .= adProvider d
  , "model"      .= adModel d
  , "system"     .= adSystem d
  , "tools"      .= encodeTools (adTools d)
  , "group"      .= adGroup d
  , "role"       .= adRole d
  , "description" .= adDescription d
  , "created_at" .= adCreatedAt d
  , "updated_at" .= adUpdatedAt d
  , "session"    .= adSession d
  , "was_new"    .= wasNew
  ] ++ [ "unknown_tools" .= unknownTools | not (null unknownTools) ]

-- | The @[\<role\>]@ suffix rendered after a def id in AGENT_DEF_LIST
-- output (and the W3 catalog): present only when the def carries a role.
roleSuffix :: Maybe Text -> Text
roleSuffix (Just r) = " [" <> r <> "]"
roleSuffix Nothing  = ""

-- | Encode an 'AllowList OpName' for the recorded payload: @\"all\"@ for
-- 'AllowAll', or a JSON array of opcode-name strings for 'AllowOnly'.
encodeTools :: AllowList OpName -> Value
encodeTools AllowAll       = String "all"
encodeTools (AllowOnly xs) = Array (V.fromList [ String t | OpName t <- Set.toList xs ])

-- | Render an 'AgentDef' as a Markdown-ish text block for the model.
renderDef :: AgentDef -> Text
renderDef d =
  "# " <> adName d <> " (" <> agentDefIdText (adId d) <> ")\n\n"
  <> "provider: " <> adProvider d <> "\n"
  <> "model: " <> modelName <> "\n"
  <> "system: " <> fromMaybe "(none)" (adSystem d) <> "\n"
  <> "tools: " <> renderTools (adTools d)
  where
    ModelId modelName = adModel d

-- | Render an 'AllowList OpName' as a comma-separated list, or @\"all\"@.
renderTools :: AllowList OpName -> Text
renderTools AllowAll       = "all"
renderTools (AllowOnly xs) = T.intercalate ", " [ t | OpName t <- Set.toList xs ]

-- ---------------------------------------------------------------------------
-- Async spawn helpers
-- ---------------------------------------------------------------------------

-- | Render the spawn-info list as a text block for the model (the
-- @orParts@ text the model sees). One line per child:
-- @subagent_id | child_session | status@.
encodeSpawnInfos :: [SpawnInfo] -> Text
encodeSpawnInfos [] = "(no children spawned)"
encodeSpawnInfos infos = T.intercalate "\n" (map renderOne infos)
  <>
  "\n\nSub-agents are running in the background. Completion will be delivered to you automatically as a message — do NOT call AGENT_MANAGE status, sleep, or any polling tool. Track the expected child IDs and wait for completion events to arrive. Only send your final answer after ALL expected completions have arrived. If a completion event arrives AFTER your final answer, reply with NO_REPLY."
  where
    renderOne si =
      subagentIdText (siSubagentId si) <> " | " <>
      sessionIdText (siChildSession si) <> " | running"

-- | Encode a 'SpawnInfo' as JSON for the 'orRecorded' payload.
toJSONSpawnInfo :: SpawnInfo -> Value
toJSONSpawnInfo si = object
  [ "subagent_id"   .= subagentIdText (siSubagentId si)
  , "child_session" .= sessionIdText (siChildSession si)
  , "status"        .= ("running" :: Text)
  ]

-- | Render the foreground ChildResult list as a text block for the model.
-- One block per child with status, exit reason, child session, and summary.
encodeForegroundResults :: [ChildResult] -> Text
encodeForegroundResults [] = "(no children spawned)"
encodeForegroundResults results = T.intercalate "\n\n" (map renderOne results)
  where
    renderOne r =
      let sid = subagentIdText (crSubagentId r)
          status = T.pack (show (crStatus r))
          exitReason = T.pack (show (crExitReason r))
          mSummary = crSummary r
          mChildSession = sessionIdText <$> crChildSession r
          header = "[subagent " <> sid <> " completed] status=" <> status
                     <> " exit=" <> exitReason
          sessionLine = case mChildSession of
            Just cs -> " child_session=" <> cs
            Nothing -> ""
          summaryLine = case mSummary of
            Just s  -> "\n" <> s
            Nothing -> case crError r of
              Just e  -> "\nerror: " <> e
              Nothing -> ""
          -- #371: name what the child actually ran, on success and failure
          -- alike, so the parent never has to guess which provider erred.
          providerLine = case crProvider r of
            Just cpi | not (T.null (renderChildProviderInfo cpi)) ->
              " " <> renderChildProviderInfo cpi
            _ -> ""
      in header <> providerLine <> sessionLine <> summaryLine

-- | Encode a 'ChildResult' as JSON for the 'orRecorded' payload.
toJSONChildResult :: ChildResult -> Value
toJSONChildResult r = object
  [ "subagent_id"   .= subagentIdText (crSubagentId r)
  , "status"        .= T.pack (show (crStatus r))
  , "exit_reason"   .= T.pack (show (crExitReason r))
  , "summary"       .= crSummary r
  , "child_session" .= fmap sessionIdText (crChildSession r)
  , "duration_seconds" .= crDurationSeconds r
    -- #371: name what the child actually ran. Secret-free by construction
    -- (label, model, endpoint host only) — see 'ChildProviderInfo'.
  , "provider"      .= (cpiLabel <$> crProvider r)
  , "model"         .= (cpiModel =<< crProvider r)
  , "endpoint_host" .= (cpiHost =<< crProvider r)
  ]

-- | Build the user-role harness message appended to the parent's
-- @conversation.jsonl@ when a child completes. The parent's next turn sees
-- this as a user message, so the model learns the child finished without
-- polling 'AGENT_STATUS'. The message is secret-free (only the summary,
-- status, child session, and exit reason — never @crParts@).
completionMessage :: ChildResult -> Text
completionMessage r =
  let sid = subagentIdText (crSubagentId r)
      status = T.pack (show (crStatus r))
      mSummary = crSummary r
      mChildSession = sessionIdText <$> crChildSession r
      exitReason = T.pack (show (crExitReason r))
      header = injectionMarker InCompletion <> sid <> " completed] status="
                 <> status
                 <> " exit=" <> exitReason
      sessionLine = case mChildSession of
        Just cs -> " child_session=" <> cs
        Nothing -> ""
      summaryLine = case mSummary of
        Just s  -> "\n" <> s
        Nothing -> case crError r of
          Just e  -> "\nerror: " <> e
          Nothing -> ""
      -- #371: identify the provider/model on BOTH paths. Without it a parent
      -- receiving "provider error: stream timed out" has no idea WHICH
      -- provider said so — in the incident behind #371 it assumed "Ollama"
      -- meant a local daemon and started one on the operator's machine.
      providerLine = case crProvider r of
        Just cpi | not (T.null (renderChildProviderInfo cpi)) ->
          " " <> renderChildProviderInfo cpi
        _ -> ""
  in header <> providerLine <> sessionLine <> summaryLine
     <> "\n\nIf you have already sent your final answer, reply with NO_REPLY."

-- | Record how one sub-agent run ended, in the child's own durable record.
--
-- Called with the finished 'ChildResult' from the delegating fork, which is
-- the only place that can distinguish a timeout from a kill: the child's own
-- worker thread sees both as the same async exception. A handoff child is a
-- top-level session of its own, so its record lives in its own directory; every
-- other child's lives under the parent that started it.
settleRecord :: SealPaths -> SessionId -> ChildResult -> IO ()
settleRecord paths parentSid result =
  case crChildSession result of
    Nothing -> pure ()
    Just childSid -> do
      dir <- recordDir paths parentSid childSid
      settleRunRecord dir (crStatus result) (crExitReason result)
  where
    -- Match where the worker wrote the spawn record: a nested child under its
    -- parent, a top-level (handoff) child in its own session directory.
    recordDir p parent child = do
      nested <- doesDirectoryExist (agentSessionDir p parent child)
      pure (if nested then agentSessionDir p parent child else sessionDir p child)
