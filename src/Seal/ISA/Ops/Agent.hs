{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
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

idField :: Value -> Maybe Text
idField = parseMaybe (withObject "in" (.: "id"))

textField :: Text -> Value -> Text
textField name v = fromMaybe "" (parseMaybe (withObject "in" (.: fromText name)) v)

textFieldMaybe :: Text -> Value -> Maybe Text
textFieldMaybe name v =
  case parseMaybe (withObject "in" (.:? fromText name)) v :: Maybe (Maybe Text) of
    Just (Just t) -> Just t
    _             -> Nothing

boolField :: Value -> Text -> Maybe Bool
boolField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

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

emptyToolsMsg :: Text
emptyToolsMsg =
  "the tools array is empty (or has no string elements), so the def would "
    <> "allow NO opcode at all — every tool call in the spawned child would "
    <> "fail with OpNotFound. The def was NOT written. Omit the tools field "
    <> "(or pass \"all\") to allow every opcode, or list explicit opcode names "
    <> "exactly as OPCODE_LIST reports them."

unknownToolsMsg :: [Text] -> Text
unknownToolsMsg bad =
  "unknown tool name(s): " <> T.intercalate ", " bad
    <> " — no opcode by that name is known to this build, so the def was NOT "
    <> "written (a def naming an opcode nothing answers spawns a child whose "
    <> "every tool call fails with OpNotFound). Use opcode names exactly as "
    <> "OPCODE_LIST reports them, or pass \"all\" (scalar string, or an array "
    <> "containing \"all\") for every opcode."

toolsArrayNames :: Value -> [Text]
toolsArrayNames v =
  case parseMaybe (withObject "in" (.:? "tools")) v :: Maybe (Maybe Value) of
    Just (Just (Array xs)) -> [ t | String t <- V.toList xs ]
    _                      -> []

groupField :: Value -> Maybe AgentDef -> Maybe Text
groupField v mExisting =
  case textFieldMaybe "group" v of
    Just g  -> let g' = T.strip g in if T.null g' then Nothing else Just g'
    Nothing -> adGroup =<< mExisting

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

checkAgentDefId :: Text -> Either Text ()
checkAgentDefId t = either (Left . ("invalid agent def id: " <>)) (const (Right ())) (mkAgentDefId t)

authorizeAgentDefManage :: Value -> Either Text ()
authorizeAgentDefManage v =
  case parseAgentDefAction v of
    Left e -> Left e
    Right action -> case action of
      AdWrite  -> authorizeDefWrite v
      AdRead   -> maybe (Left "read requires {id:string}") checkAgentDefId . idField $ v
      AdList   -> Right ()
      AdDelete -> maybe (Left "delete requires {id:string}") checkAgentDefId . idField $ v

authorizeDefWrite :: Value -> Either Text ()
authorizeDefWrite v =
  case toolsFieldProblem v of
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

handleDefWrite :: AgentDefBackend -> SessionId -> Value -> App OpResult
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
      case checkOptionalGroup (adGroup def) of
        Left why -> pure (OpResult [TrpText why] True (object []))
        Right () -> do
          liftIO (adbUpdate backend def)
          let recorded = encodeDefRecorded def wasNew []
          pure (OpResult [TrpText (if wasNew then "defined" else "updated")] False recorded)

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

ambiguousAgentDefMsg :: AgentDefId -> [Text] -> Text
ambiguousAgentDefMsg aid ids =
  "ambiguous agent def id \"" <> agentDefIdText aid <> "\". Matching ids: "
    <> T.intercalate ", " ids
    <> ". Use the full id to disambiguate."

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
  , aswParentSession :: SessionId
  , aswRunRecords   :: Maybe RunRecord.RunRecordRegistry
  , aswOnIdleCompletion :: Maybe (IO ())
  , aswOnSubagentSpawn :: Maybe (SessionId -> IO ())
  , aswOnSubagentSettle :: Maybe (SessionId -> IO ())
  , aswDefaultAgent :: IO (Maybe AgentDefId)
  }

data AgentHandoffDeps = AgentHandoffDeps
  { ahdWorker     :: !AgentWorkerBuilder
  , ahdEnsureTab  :: !(Maybe (SessionId -> IO ()))
  }

data AgentStartGate = AgentStartGate
  { gEffectiveRole :: Maybe Text
  , gOrchEnabled   :: Bool
  , gAllowSpawn    :: Maybe Bool
  }

gateOpen :: AgentStartGate
gateOpen = AgentStartGate { gEffectiveRole = Just "orchestrator", gOrchEnabled = True, gAllowSpawn = Nothing }

data SpawnMode = SpawnModeForeground | SpawnModeBackground
  deriving stock (Eq, Show)

parseSpawnMode :: Value -> SpawnMode
parseSpawnMode v =
  case textFieldMaybe "mode" v of
    Just "foreground" -> SpawnModeForeground
    _                 -> SpawnModeBackground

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

parseTask :: Value -> IO (Either Text ChildTask)
parseTask v =
  case idField v of
    Nothing -> pure (Left "Each task requires an 'id' (agent def id).")
    Just defId ->
      case textFieldMaybe "goal" v of
        Nothing -> pure (Left "Each task requires a 'goal'.")
        Just goal | T.null goal -> pure (Left "Each task requires a non-empty 'goal'.")
                 | otherwise -> pure (Right (ChildTask defId goal (textFieldMaybe "context" v) (textFieldMaybe "role" v) (fromMaybe False (boolField v "isolate_workdir")) Nothing Nothing True))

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

killSwitchMsg :: Text
killSwitchMsg = "Delegation spawning is disabled: delegation.orchestrator_enabled = false. Re-trying will not succeed until the operator re-enables it."

leafMsg :: Text
leafMsg = "AGENT_START is not available to this agent: its definition is a leaf (role: leaf). Ask the operator to grant the orchestrator role if delegation is required."

allowSpawnBlockedMsg :: Text
allowSpawnBlockedMsg =
  "AGENT_START is not available to this agent: its definition has "
    <> "allow_spawn = false. Re-trying will not succeed until the operator "
    <> "sets allow_spawn = true on this agent definition."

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
authorizeHandoff :: AgentStartWiring -> Value -> Either Text ()
authorizeHandoff _wiring v = do
  case lookupKey v "notify" of
    Nothing               -> Right ()
    Just (Bool _)         -> Right ()
    Just _                -> Left "AGENT_MANAGE handoff: invalid 'notify': expected true or false."
  case textFieldMaybe "goal" v of
    Just g | not (T.null (T.strip g)) -> Right ()
    Just _                            -> Left "AGENT_MANAGE handoff requires a non-empty 'goal'."
    Nothing                           -> Left "AGENT_MANAGE handoff requires a 'goal'."

handleInstances :: AgentRuntime -> App OpResult
handleInstances runtime = do
  insts <- liftIO (listAgents runtime)
  let rendered = case insts of
        [] -> "(no agents running)"
        _  -> T.intercalate "\n"
                [ subagentIdText (aiSubagentId i) <> ": " <> agentDefIdText (aiId i) <> " — " <> renderStatus (aiStatus i)
                    <> maybe "" (\r -> " (" <> exitReasonText (crExitReason r) <> ")") (nonCompletionReason i)
                | i <- insts ]
      recorded = object
        [ "count" .= length insts
        , "ids" .= fmap (subagentIdText . aiSubagentId) insts
        ]
  pure (OpResult [TrpText rendered] False recorded)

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
            forM_ (crChildSession result) $ \cs ->
              forM_ (aswOnSubagentSettle wiring) ($ cs)
            globalLogIO DebugS (ls ("[idle-diag] completion callback fired: subagent=" <> subagentIdText (crSubagentId result)
              <> " parentSid=" <> sessionIdText parentSid))
            let mRunRecords = aswRunRecords wiring
                mChildSession = crChildSession result
            defer <- case (mRunRecords, mChildSession) of
              (Just reg, Just childSid) -> RunRecord.shouldDeferDelivery reg childSid
              _ -> pure False
            if defer
              then globalLogIO DebugS (ls ("[idle-diag] completion deferred (descendants pending): subagent=" <> subagentIdText (crSubagentId result)))
              else do
                appendCompletionToSidecar paths parentSid (completionMessage result)
                globalLogIO DebugS (ls ("[idle-diag] completion appended to sidecar: subagent=" <> subagentIdText (crSubagentId result)
                  <> " parentSid=" <> sessionIdText parentSid
                  <> " childSession=" <> maybe "none" sessionIdText (crChildSession result)
                  <> " messageChars=" <> T.pack (show (T.length (completionMessage result)))))
                globalLogIO DebugS (ls ("[idle-diag] firing onIdleCompletion hook: subagent=" <> subagentIdText (crSubagentId result)))
                forM_ (aswOnIdleCompletion wiring) id
          spawnCb :: SpawnCallback
          spawnCb sid def childSid tid = do
            registerRunningAgent runtime (adId def) sid parentSid childSid (aswParentDepth wiring + 1) tid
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

handleHandoff :: AgentStartWiring -> AgentHandoffDeps -> Value -> App OpResult
handleHandoff wiring handoffDeps v = do
  let mGoal    = textFieldMaybe "goal" v
      activeTab = fromMaybe True (boolField v "active_tab")
  mCallerMeta <- liftIO (readSessionMeta (aswPaths wiring) (aswParentSession wiring))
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
          let effectiveRepo = handoffRepo mExplicitUrl mExplicitBranch mCallerMeta
          cfg <- liftIO (aswConfig wiring)
          let (_, _, _, orchEnabled) = resolveDelegationConfig cfg
              runtime = aswRuntime wiring
              parentSid = aswParentSession wiring
              task = ChildTask defId goal (textFieldMaybe "context" v) Nothing True
                              effectiveRepo (handoffDescription v) notify
              callback :: AgentCompletionCallback
              callback result = do
                registerCompletedAgentResult runtime (crSubagentId result) result
                forM_ (crChildSession result) $ \cs ->
                  forM_ (aswOnSubagentSettle wiring) ($ cs)
                globalLogIO DebugS (ls ("[handoff] completion registered: subagent=" <> subagentIdText (crSubagentId result)
                  <> " session=" <> maybe "none" sessionIdText (crChildSession result)))
                deliverPeer result
                globalLogIO DebugS (ls ("[handoff] peer notice handled: subagent=" <> subagentIdText (crSubagentId result)
                  <> " parentSid=" <> sessionIdText parentSid
                  <> " childSession=" <> maybe "none" sessionIdText (crChildSession result)))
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

handoffNoAgentMsg :: Text
handoffNoAgentMsg =
  "AGENT_MANAGE handoff: no agent named, and this session has no bound agent \
  \and no default_agent is configured"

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

handoffDescription :: Value -> Maybe Text
handoffDescription v =
  case T.strip <$> textFieldMaybe "description" v of
    Just t | not (T.null t) -> Just t
    _                       -> Nothing

encodeHandoffSpawnInfos :: Bool -> Maybe RepoSpec -> [SpawnInfo] -> Text
encodeHandoffSpawnInfos _ _ [] = "(no handoff session spawned)"
encodeHandoffSpawnInfos notify mRepo infos =
  T.intercalate "\n" (map renderOne infos)
  <> "\n\n" <> resultTextFor notify
  where
    renderOne si =
      subagentIdText (siSubagentId si) <> " | " <>
      sessionIdText (siChildSession si) <> " | running (handoff)" <>
      " | repo: " <> maybe "none" renderRepo mRepo
    renderRepo spec = rsUrl spec <> maybe "" ("@" <>) (rsBranch spec)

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

handleStop :: AgentRuntime -> Value -> App OpResult
handleStop runtime v = do
  let mSid = subagentIdField v
  case mSid of
    Nothing -> pure (OpResult [TrpText "invalid subagent id"] True (object []))
    Just sid -> do
      _ <- liftIO (stopAgent runtime sid)
      pure (OpResult [TrpText "stopped"] False (object ["subagent_id" .= subagentIdText sid]))

handleInterrupt :: AgentRuntime -> Value -> App OpResult
handleInterrupt runtime v = do
  let mSid = subagentIdField v
  case mSid of
    Nothing -> pure (OpResult [TrpText "invalid subagent id"] True (object []))
    Just sid -> do
      found <- liftIO (interruptAgent runtime sid)
      let msg = if found then "interrupt requested" else "subagent not running"
      pure (OpResult [TrpText msg] False (object ["subagent_id" .= subagentIdText sid, "found" .= found]))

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

renderStatus :: AgentStatus -> Text
renderStatus = \case
  Starting     -> "starting"
  Running      -> "running"
  Idle         -> "idle"
  Stopped      -> "stopped"
  Interrupted  -> "interrupted"
  Crashed m    -> "crashed: " <> m

nonCompletionReason :: AgentInstance -> Maybe ChildResult
nonCompletionReason i = case aiResult i of
  Just r | crExitReason r /= CerCompleted -> Just r
  _ -> Nothing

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

exitReasonText :: ChildExitReason -> Text
exitReasonText = \case
  CerCompleted     -> "completed"
  CerError         -> "error"
  CerMaxIterations -> "max-iterations"
  CerTimeout       -> "timeout"
  CerInterrupted   -> "interrupted"

subagentIdField :: Value -> Maybe SubagentId
subagentIdField v = do
  t <- parseMaybe (withObject "in" (.: "subagent_id")) v
  if T.null t then Nothing else Just (SubagentId t)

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

roleSuffix :: Maybe Text -> Text
roleSuffix (Just r) = " [" <> r <> "]"
roleSuffix Nothing  = ""

encodeTools :: AllowList OpName -> Value
encodeTools AllowAll       = String "all"
encodeTools (AllowOnly xs) = Array (V.fromList [ String t | OpName t <- Set.toList xs ])

renderDef :: AgentDef -> Text
renderDef d =
  "# " <> adName d <> " (" <> agentDefIdText (adId d) <> ")\n\n"
  <> "provider: " <> adProvider d <> "\n"
  <> "model: " <> modelName <> "\n"
  <> "system: " <> fromMaybe "(none)" (adSystem d) <> "\n"
  <> "tools: " <> renderTools (adTools d)
  where
    ModelId modelName = adModel d

renderTools :: AllowList OpName -> Text
renderTools AllowAll       = "all"
renderTools (AllowOnly xs) = T.intercalate ", " [ t | OpName t <- Set.toList xs ]

encodeSpawnInfos :: [SpawnInfo] -> Text
encodeSpawnInfos [] = "(no children spawned)"
encodeSpawnInfos infos = T.intercalate "\n" (map renderOne infos)
  <>
  "\n\nSub-agents are running in the background. Completion will be delivered to you automatically as a message — do NOT call AGENT_MANAGE status, sleep, or any polling tool. Track the expected child IDs and wait for completion events to arrive. Only send your final answer after ALL expected completions have arrived. If a completion event arrives AFTER your final answer, reply with NO_REPLY."
  where
    renderOne si =
      subagentIdText (siSubagentId si) <> " | " <>
      sessionIdText (siChildSession si) <> " | running"

toJSONSpawnInfo :: SpawnInfo -> Value
toJSONSpawnInfo si = object
  [ "subagent_id"   .= subagentIdText (siSubagentId si)
  , "child_session" .= sessionIdText (siChildSession si)
  , "status"        .= ("running" :: Text)
  ]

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
          providerLine = case crProvider r of
            Just cpi | not (T.null (renderChildProviderInfo cpi)) ->
              " " <> renderChildProviderInfo cpi
            _ -> ""
      in header <> providerLine <> sessionLine <> summaryLine

toJSONChildResult :: ChildResult -> Value
toJSONChildResult r = object
  [ "subagent_id"   .= subagentIdText (crSubagentId r)
  , "status"        .= T.pack (show (crStatus r))
  , "exit_reason"   .= T.pack (show (crExitReason r))
  , "summary"       .= crSummary r
  , "child_session" .= fmap sessionIdText (crChildSession r)
  , "duration_seconds" .= crDurationSeconds r
  , "provider"      .= (cpiLabel <$> crProvider r)
  , "model"         .= (cpiModel =<< crProvider r)
  , "endpoint_host" .= (cpiHost =<< crProvider r)
  ]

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
      providerLine = case crProvider r of
        Just cpi | not (T.null (renderChildProviderInfo cpi)) ->
          " " <> renderChildProviderInfo cpi
        _ -> ""
  in header <> providerLine <> sessionLine <> summaryLine
     <> "\n\nIf you have already sent your final answer, reply with NO_REPLY."

settleRecord :: SealPaths -> SessionId -> ChildResult -> IO ()
settleRecord paths parentSid result =
  case crChildSession result of
    Nothing -> pure ()
    Just childSid -> do
      dir <- recordDir paths parentSid childSid
      settleRunRecord dir (crStatus result) (crExitReason result)
  where
    recordDir p parent child = do
      nested <- doesDirectoryExist (agentSessionDir p parent child)
      pure (if nested then agentSessionDir p parent child else sessionDir p child)
