{-# LANGUAGE OverloadedStrings #-}
-- | The delegation pipeline — the Seal analog of Hermes' @delegate_task@.
--
-- 'runDelegate' spawns one or more child agents with isolated context, runs each
-- against a goal to completion (synchronously), and returns a structured
-- result per child. The parent blocks until all children finish (or time out).
--
-- Each child gets:
--
--   * a fresh 'SessionId' and its own indexed transcript nested under
--     @\<parent-session\>\/agents\/\<child-id\>@ (the worker-builder opens it);
--   * a focused system prompt built from the def's @adSystem@ + the goal +
--     optional context (the worker-builder assembles it);
--   * a narrowed tool set: the def's @adTools@ allow-list with the delegation
--     blocklist always stripped (no recursive spawning, no def mutation, no
--     lifecycle introspection) — the worker-builder is responsible for
--     applying the blocklist when it constructs the child ISA registry.
--
-- Features ported from @delegate_task@:
--
--   * batch mode ('tasks' array) with a concurrency cap
--     (@delegation.max_concurrent_children@);
--   * depth cap (@delegation.max_spawn_depth@, default 3, clamped to [1,3])
--     + @orchestrator_enabled@ kill switch (the role field is accepted but the
--     wiring layer enforces the effective role when it builds the child's
--     ISA registry);
--   * timeout (@delegation.child_timeout_seconds@, default 600s, floor 30s)
--     via 'System.Timeout.timeout';
--   * a heartbeat thread that touches a parent-activity cell every 30s so a
--     gateway inactivity timeout doesn't fire while the child works;
--   * a spawn-pause flag so an operator can freeze new fan-out without
--     interrupting running children;
--   * per-child provider\/model override via @[delegation] provider/model/base_url@
--     (the worker-builder reads the override and resolves the child provider
--     from it instead of inheriting the parent's);
--   * rich result aggregation: summary, status, exit_reason, tokens,
--     tool_trace, files read/written (the worker reports via the
--     'ChildRunHooks' accumulators).
--
-- Differences from @delegate_task@ (by design):
--
--   * Children are /transcripted/ — each child's conversation + entries land
--     on disk under the parent's @agents\/\<child-id\>@ dir, surviving restart.
--   * The child run is the existing 'Seal.Agent.Loop.runTurn' with the goal as
--     the first user message — there is no separate child AIAgent class.
module Seal.Agent.Runtime.Delegation
  ( -- * Config
    DelegationConfig (..)
  , defaultDelegationConfig
  , resolveDelegationConfig
  , fromFileConfig
    -- * Identity
  , SubagentId (..)
  , mkSubagentId
  , subagentIdText
    -- * Tasks & results
  , ChildTask (..)
  , RepoSpec (..)
  , ChildResult (..)
  , ChildExitReason (..)
  , ChildStatus (..)
  , ChildProviderInfo (..)
  , renderChildProviderInfo
  , endpointHostOf
  , ToolTraceEntry (..)
    -- * Worker builder
  , AgentWorkerBuilder
  , ChildRunHooks (..)
  , ChildWorkerOutcome (..)
    -- * Run
  , catchChildSync
    -- ^ rethrows async exceptions ('Timeout'/'ThreadKilled') untouched;
    --   converts only synchronous ones to an error outcome.
  , runChildWithTimeout
  , withHeartbeat
    -- ^ brackets the 30s parent-activity heartbeat around a child run so
    --   the poller thread is stopped even when the run propagates an
    --   async exception (AGENT_STOP's killThread, the timeout budget).
    , DelegateInput (..)
    , runDelegate
    , runDelegateAsync
    , SpawnInfo (..)
    , AgentCompletionCallback
    , SpawnCallback
     -- * Pause control
  , SpawnPauseFlag (..)
  , newSpawnPauseFlag
  , setSpawnPaused
  , isSpawnPaused
    -- * Parent activity heartbeat
  , ParentActivity (..)
  , newParentActivity
  , touchParentActivity
  ) where

import Control.Concurrent (forkIO, killThread, myThreadId, threadDelay, ThreadId)
import Control.Concurrent.STM
  ( TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar
  , modifyTVar', retry )
import Control.Concurrent.MVar
  ( MVar, newEmptyMVar, newMVar, putMVar, readMVar, tryPutMVar
  , tryTakeMVar )
import Control.Exception (SomeAsyncException (..), SomeException, bracket, catch, fromException, throwIO)
import Control.Monad (forM, void, when)
import Data.Foldable (for_)
import Data.IORef (IORef, newIORef, readIORef)
import Data.Maybe (fromMaybe)
import Data.Aeson (object, ToJSON (..), (.=))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (diffUTCTime, getCurrentTime, UTCTime)
import System.Random (randomRIO)
import System.Timeout (timeout)
import Katip (Severity (..), ls)
import Seal.Logging.Global (globalLogIO)

import Seal.Agent.Def.Types (AgentDef (..))
import Seal.Core.Types (SessionId, sessionIdText)
import qualified Seal.Config.File as ConfigFile

-- ---------------------------------------------------------------------------
-- Child-run seam
-- ---------------------------------------------------------------------------

-- | Rethrow any async exception raised inside the child action; catch only
-- synchronous ones. 'System.Timeout.timeout' delivers its budget as an
-- async exception (a 'SomeAsyncException' wrapper that is /not/ an
-- 'Control.Exception.AsyncException.AsyncException'), and AGENT_STOP kills
-- the child thread with 'Control.Exception.AsyncException.ThreadKilled' —
-- a bare @catch @SomeException@ at the worker seam swallows both, so
-- @timeout@ never observes 'Nothing' and a killed child is reported as an
-- ordinary error result. Discriminating on 'SomeAsyncException' (not
-- 'Control.Exception.AsyncException.AsyncException') is what makes the
-- timeout budget propagate: @fromException e :: Maybe SomeAsyncException@
-- is 'Just' for 'Timeout' but 'Nothing' for a userError.
catchChildSync
  :: IO a
  -> (SomeException -> IO a)
  -> IO a
catchChildSync act handler =
  act `catch` \e -> case fromException e :: Maybe SomeAsyncException of
    Just _  -> throwIO e
    Nothing -> handler e

-- | Run a child worker under the delegation timeout budget. 'Nothing' means
-- the budget expired — the caller maps that to 'CsTimeout'/'CerTimeout'.
-- Point-free: it is 'System.Timeout.timeout' under a Haddock contract.
runChildWithTimeout :: Int -> IO ChildWorkerOutcome -> IO (Maybe ChildWorkerOutcome)
runChildWithTimeout = timeout

-- | Bracket the parent-activity heartbeat around the child run. The
-- release — stop-signal + kill — is mask-guaranteed to run when the run
-- returns, throws, or propagates an async exception; without it, a
-- propagated kill (AGENT_STOP) orphaned the 30s poller, which kept
-- touching the parent-activity cell forever, one leak per stopped child.
-- The tick is in microseconds: production passes 30_000_000 (30s); tests
-- pass ~20ms so the leak-or-plateau behavior is observable in bounded
-- time.
withHeartbeat
  :: Maybe ParentActivity
  -> Int
  -> IO a
  -> IO a
withHeartbeat mParentActivity tickMicros action =
  bracket
    (do stop <- newEmptyMVar
        tid <- forkIO (heartbeatLoop mParentActivity stop tickMicros)
        pure (stop, tid))
    (\(stop, tid) -> tryPutMVar stop () >> killThread tid)
    (const action)


-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------


-- | The @[delegation]@ section of @config.toml@. Every field is optional; a
-- missing key decodes as 'Nothing' and the resolver falls back to a default.
data DelegationConfig = DelegationConfig
  { dcMaxConcurrentChildren :: Maybe Int
    -- ^ Cap on parallel children per 'runDelegate' batch. Default 3, floor 1.
  , dcChildTimeoutSeconds :: Maybe Double
    -- ^ Hard per-child timeout in seconds. Default 600, floor 30.
  , dcMaxSpawnDepth :: Maybe Int
    -- ^ Max delegation tree depth. Default 3, clamped to [1,3].
  , dcOrchestratorEnabled :: Maybe Bool
    -- ^ Kill switch for the orchestrator role. Default True.
  , dcProvider :: Maybe Text
    -- ^ Per-child provider override (e.g. route subagents to a cheaper model).
  , dcModel :: Maybe Text
    -- ^ Per-child model override.
  , dcBaseUrl :: Maybe Text
    -- ^ Per-child base URL override (OpenAI-compatible direct endpoint).
  , dcApiKey :: Maybe Text
    -- ^ Per-child API key override (when @dcBaseUrl@ is set).
  , dcApiMode :: Maybe Text
    -- ^ Per-child API mode override (@chat_completions@ / @anthropic_messages@).
  , dcSubagentAutoApprove :: Maybe Bool
    -- ^ Whether subagent dangerous-command approvals auto-approve. Default
    -- False (auto-deny). Not yet wired (no approval callback in the child
    -- worker); reserved for future use.
  } deriving stock (Eq, Show)

-- | All fields absent — the operator did not set them.
defaultDelegationConfig :: DelegationConfig
defaultDelegationConfig = DelegationConfig
  { dcMaxConcurrentChildren = Nothing
  , dcChildTimeoutSeconds   = Nothing
  , dcMaxSpawnDepth          = Nothing
  , dcOrchestratorEnabled    = Nothing
  , dcProvider               = Nothing
  , dcModel                  = Nothing
  , dcBaseUrl                 = Nothing
  , dcApiKey                  = Nothing
  , dcApiMode                 = Nothing
  , dcSubagentAutoApprove    = Nothing
  }

-- | Compiled-in defaults used when the config is absent.
defaultMaxConcurrentChildren :: Int
defaultMaxConcurrentChildren = 3

defaultChildTimeoutSeconds :: Double
defaultChildTimeoutSeconds = 600

defaultMaxSpawnDepth :: Int
defaultMaxSpawnDepth = 3

minSpawnDepth :: Int
minSpawnDepth = 1

maxSpawnDepthCap :: Int
maxSpawnDepthCap = 3

minChildTimeoutSeconds :: Double
minChildTimeoutSeconds = 30

-- | Resolve a loaded 'DelegationConfig' to its effective numeric knobs, with
-- the documented clamps applied. Provider/model/base_url/api_key/api_mode
-- overrides are read directly from the config (they're 'Maybe'-typed).
resolveDelegationConfig :: DelegationConfig
                       -> (Int, Double, Int, Bool)
resolveDelegationConfig cfg =
  ( maxConc
  , childTimeout
  , maxDepth
  , orchEnabled
  )
  where
    maxConc = max 1 $ fromMaybe defaultMaxConcurrentChildren (dcMaxConcurrentChildren cfg)
    childTimeout = max minChildTimeoutSeconds $
                     fromMaybe defaultChildTimeoutSeconds (dcChildTimeoutSeconds cfg)
    rawDepth = fromMaybe defaultMaxSpawnDepth (dcMaxSpawnDepth cfg)
    maxDepth = max minSpawnDepth (min maxSpawnDepthCap rawDepth)
    orchEnabled = fromMaybe True (dcOrchestratorEnabled cfg)

-- | Convert a loaded 'DelegationFileConfig' (from 'Seal.Config.File') to a
-- 'DelegationConfig'. 'Nothing' maps to 'defaultDelegationConfig'.
fromFileConfig :: Maybe ConfigFile.DelegationFileConfig -> DelegationConfig
fromFileConfig Nothing = defaultDelegationConfig
fromFileConfig (Just dfc) = DelegationConfig
  { dcMaxConcurrentChildren = ConfigFile.dfcMaxConcurrentChildren dfc
  , dcChildTimeoutSeconds   = ConfigFile.dfcChildTimeoutSeconds dfc
  , dcMaxSpawnDepth          = ConfigFile.dfcMaxSpawnDepth dfc
  , dcOrchestratorEnabled    = ConfigFile.dfcOrchestratorEnabled dfc
  , dcProvider               = ConfigFile.dfcProvider dfc
  , dcModel                  = ConfigFile.dfcModel dfc
  , dcBaseUrl                 = ConfigFile.dfcBaseUrl dfc
  , dcApiKey                  = ConfigFile.dfcApiKey dfc
  , dcApiMode                 = ConfigFile.dfcApiMode dfc
  , dcSubagentAutoApprove    = ConfigFile.dfcSubagentAutoApprove dfc
  }

-- ---------------------------------------------------------------------------
-- Identity
-- ---------------------------------------------------------------------------

-- | Opaque identifier for one live subagent. Smart-constructed from the def
-- id + a short random suffix so multiple concurrent children of the same def
-- don't collide.
newtype SubagentId = SubagentId { unSubagentId :: Text }
  deriving stock (Eq, Ord, Show)

-- | Mint a fresh 'SubagentId' from a def-id text + 8 hex chars. The def id is
-- embedded for debuggability (the TUI can show which def a subagent ran);
-- the random suffix disambiguates concurrent spawns.
mkSubagentId :: Text -> IO SubagentId
mkSubagentId defIdText = do
  suffix <- randomRIO (0 :: Int, 0xFFFFFFFF)
  pure (SubagentId (defIdText <> "-" <> showHexI32 suffix))

subagentIdText :: SubagentId -> Text
subagentIdText (SubagentId t) = t

-- | Show an 'Int' as 8-char zero-padded lowercase hex.
showHexI32 :: Int -> Text
showHexI32 n = T.justifyRight 8 '0' (T.pack (go n))
  where
    go x
      | x <= 0    = "0"
      | otherwise = loop x ""
    loop y acc
      | y == 0    = acc
      | otherwise = let (q, r) = y `divMod` 16
                        c = if r < 10 then toEnum (r + fromEnum '0')
                                      else toEnum (r - 10 + fromEnum 'a')
                    in loop q (c : acc)

-- ---------------------------------------------------------------------------
-- Tasks & results
-- ---------------------------------------------------------------------------

-- | A repo checkout a top-level (handoff) session materializes in its own
-- workdir before its first turn: the URL plus the optional branch or tag --
-- exactly the pair @SETUP_REPO@ takes. 'rsBranch' = 'Nothing' asks for the
-- remote's default branch.
data RepoSpec = RepoSpec
  { rsUrl    :: !Text
  , rsBranch :: !(Maybe Text)
  } deriving stock (Eq, Show)

-- | One task to delegate. The def id resolves the provider/model/system/tools
-- template; the goal is the first user message; the context is optional
-- background appended to the system prompt.
data ChildTask = ChildTask
  { ctDefId   :: !Text
    -- ^ The agent def id to spawn from (must already exist via AGENT_DEF_WRITE).
  , ctGoal    :: !Text
    -- ^ The task goal — becomes the first user message in the child's turn.
  , ctContext :: !(Maybe Text)
    -- ^ Optional background context appended to the system prompt.
  , ctRole    :: !(Maybe Text)
    -- ^ Narrow-only per-task hint: @\"leaf\"@ downgrades an orchestrator
    -- def's child to a leaf (no spawning). Spawning capability is
    -- DEF-authoritative — a leaf def can never be widened by task input
    -- (issue #154: the effective role is computed in W2; this field is
    -- parsed but not yet dispatched on).
  , ctIsolateWorkdir :: !Bool
    -- ^ When 'True', the child gets a fresh empty workdir at
    -- @cache/workdirs/<child-session>@. When 'False' (the default), the
    -- child inherits the parent's workdir (WU-4: repo clones and plan
    -- files visible to children without re-cloning).
  , ctRepo :: !(Maybe RepoSpec)
    -- ^ The repo checkout to materialize in the child's own workdir before
    -- the run. Only read for a **top-level / handoff** spawn
    -- (@AGENT_MANAGE action=handoff@, which also sets 'ctIsolateWorkdir').
    -- Plain @AGENT_START@ children always pass 'Nothing'.
  , ctDescription :: !(Maybe Text)
    -- ^ What this session is working on, in 3–5 words — the name the caller
    -- gives the session it spawns. Only read for a **top-level / handoff**
    -- spawn: it becomes the new session's 'smDescription', which the sidebar,
    -- the chat header and @\/tab list@ show as the title (ahead of the
    -- agent's name). 'Nothing' keeps the previous behaviour — the session is
    -- named after its agent. Plain @AGENT_START@ children pass 'Nothing'.
  , ctNotify :: !Bool
    -- ^ Whether the spawning session wants a notice when this **handoff
    -- peer** stops thinking (`AGENT_MANAGE action=handoff`'s @notify@ input).
    -- 'True' by default; written to the peer's @agent.json@ as @arNotify@ by
    -- 'writeSpawnRecord'. Only read for a top-level / handoff spawn; plain
    -- @AGENT_START@ children pass 'True' and never consult it.
  } deriving stock (Eq, Show)

-- | Why a child stopped.
data ChildExitReason
  = CerCompleted
    -- ^ The child produced a final text response with no further tool calls.
  | CerMaxIterations
    -- ^ The child exhausted its per-run iteration budget (aeMaxTurns).
  | CerTimeout
    -- ^ The child hit @child_timeout_seconds@.
  | CerInterrupted
    -- ^ The parent (or operator) requested an interrupt.
  | CerError
    -- ^ The child raised an exception or the provider failed.
  deriving stock (Eq, Show)

-- | Aggregate status for the result entry.
data ChildStatus
  = CsCompleted
  | CsFailed
  | CsTimeout
  | CsInterrupted
  | CsError
  deriving stock (Eq, Show)

-- | One entry in the per-child tool-call trace.
data ToolTraceEntry = ToolTraceEntry
  { tteTool        :: !Text
    -- ^ The opcode name.
  , tteArgsBytes   :: !Int
    -- ^ Size of the JSON-encoded input in bytes.
  , tteResultBytes :: !Int
    -- ^ Size of the tool-result content in bytes.
  , tteIsError     :: !Bool
    -- ^ Whether the tool result carried an error.
  } deriving stock (Eq, Show)

instance ToJSON ToolTraceEntry where
  toJSON t = object
    [ "tool"         .= tteTool t
    , "args_bytes"   .= tteArgsBytes t
    , "result_bytes" .= tteResultBytes t
    , "is_error"     .= tteIsError t
    ]

-- | What a child actually ran, for the completion/foreground notifications
-- (issue #371). Captured at spawn time from the resolved provider + model, so
-- a parent agent that receives @provider error: …@ also learns WHICH provider
-- said it — otherwise it guesses, and the guess (in the incident behind #371)
-- was "Ollama must mean a local daemon", which led to a daemon being started
-- on the operator's machine.
--
-- SECRET-FREE BY CONSTRUCTION: a provider label, a model id, and an endpoint
-- HOST only. No key, no vault value, no query string, no userinfo. This type
-- is what 'orRecorded' carries, so anything added here becomes transcript
-- content — see 'endpointHostOf' for the host extraction that guarantees it.
data ChildProviderInfo = ChildProviderInfo
  { cpiLabel :: !Text
    -- ^ Provider label, e.g. @\"ollama\"@, @\"ollama-cloud\"@, @\"anthropic\"@.
  , cpiModel :: !(Maybe Text)
    -- ^ The resolved model id. 'Nothing' when the spawn failed before the
    -- model could be resolved (render whatever IS known rather than nothing).
  , cpiHost  :: !(Maybe Text)
    -- ^ The endpoint host (and port, when present) — e.g. @ollama.com@,
    -- @localhost:11434@. 'Nothing' when unresolved or empty.
  } deriving stock (Eq, Show)
-- | Render 'ChildProviderInfo' as a single notification fragment:
-- @provider=ollama@ollama.com model=glm-5.3@. Omits any part that is
-- unknown, and never renders an empty fragment.
renderChildProviderInfo :: ChildProviderInfo -> Text
renderChildProviderInfo cpi =
  T.intercalate " "
    ( providerPart
    : [ "model=" <> m | Just m <- [cpiModel cpi], not (T.null m) ] )
  where
    label = cpiLabel cpi
    providerPart
      | T.null label = ""
      | otherwise = case cpiHost cpi of
          Just h | not (T.null h) -> "provider=" <> label <> "@" <> h
          _                       -> "provider=" <> label

-- | Extract the non-secret HOST (@host@ or @host:port@) from a base URL.
-- Deliberately drops the scheme, path, query, and any userinfo, so an API key
-- embedded in a URL can never reach a transcript via this route. A URL the
-- parser cannot make sense of yields 'Nothing' rather than echoing the raw
-- string (that string is exactly what we must not leak).
endpointHostOf :: Text -> Maybe Text
endpointHostOf raw
  | T.null stripped = Nothing
  | not hasScheme   = Nothing
  | otherwise =
      let (authority, _path) = T.break (`elem` ['/', '?', '#']) afterScheme
          hostPort = snd (T.breakOnEnd "@" authority)
      in if T.null hostPort then Nothing else Just hostPort
  where
    stripped = T.strip raw
    -- Require a scheme. Without one we cannot tell a host from an opaque
    -- string, and echoing an opaque string is exactly the leak this function
    -- exists to prevent (it could be a key, a DSN, anything).
    (_, afterScheme') = T.breakOn "://" stripped
    hasScheme = not (T.null afterScheme')
    afterScheme = T.drop 3 afterScheme'

-- | The structured result of one delegated child. Mirrors the @entry@ dict
-- returned by @delegate_task@'s @_run_single_child@.
data ChildResult = ChildResult
  { crTaskIndex       :: !Int
  , crStatus          :: !ChildStatus
  , crSummary         :: !(Maybe Text)
    -- ^ The child's final text response (or an error message).
  , crExitReason      :: !ChildExitReason
  , crDurationSeconds :: !Double
  , crSubagentId      :: !SubagentId
  , crTokensInput     :: !Int
  , crTokensOutput    :: !Int
  , crToolTrace       :: ![ToolTraceEntry]
  , crError           :: !(Maybe Text)
    -- ^ Present only when status is CsError / CsTimeout / CsInterrupted.
  , crFilesRead       :: ![Text]
    -- ^ File paths the child read (worker reports via hooks; may be empty).
  , crFilesWritten    :: ![Text]
    -- ^ File paths the child wrote (worker reports via hooks; may be empty).
  , crChildSession    :: !(Maybe SessionId)
    -- ^ The fresh 'SessionId' the child ran under (for transcript lookup).
  , crProvider        :: !(Maybe ChildProviderInfo)
    -- ^ What the child actually ran (issue #371): resolved provider label,
    -- model, and non-secret endpoint host. 'Nothing' for workers that never
    -- resolve a provider (unit stubs), so existing fixtures stay honest.
    -- Secret-free — see 'ChildProviderInfo'.
  } deriving stock (Eq, Show)

instance ToJSON ChildResult where
  toJSON r = object
    [ "task_index"       .= crTaskIndex r
    , "subagent_id"      .= subagentIdText (crSubagentId r)
    , "status"           .= T.pack (show (crStatus r))
    , "summary"          .= crSummary r
    , "exit_reason"      .= T.pack (show (crExitReason r))
    , "duration_seconds" .= crDurationSeconds r
    , "tokens_input"     .= crTokensInput r
    , "tokens_output"    .= crTokensOutput r
    , "tool_trace"       .= crToolTrace r
    , "error"            .= crError r
    , "files_read"       .= crFilesRead r
    , "files_written"    .= crFilesWritten r
    , "child_session"    .= fmap sessionIdText (crChildSession r)
    , "provider"         .= (cpiLabel <$> crProvider r)
    , "model"            .= (cpiModel =<< crProvider r)
    , "endpoint_host"    .= (cpiHost =<< crProvider r)
    ]

-- ---------------------------------------------------------------------------
-- Worker builder
-- ---------------------------------------------------------------------------

-- | A worker-builder: given a def + fresh session id + the task + the run
-- hooks, run the child turn to completion and return the outcome.
--
-- The wiring layer (Cli.hs, Channels.Loop.hs, Gateway.Send.hs) closes over
-- the per-turn 'AgentEnv' deps (caps, execBackend, appEnv, eCfg, parent
-- session id, parent depth) and produces the IO action. Keeping this as a
-- parameter decouples the opcode from 'Seal.Agent.Loop.runTurn' / provider
-- resolution so the opcode is unit-testable with a fake worker.
type AgentWorkerBuilder
  =  AgentDef
  -> SessionId
  -> ChildTask
  -> ChildRunHooks
  -> IO ChildWorkerOutcome

-- | Thread-safe accumulators the worker-builder writes to during the child
-- run. 'runDelegate' reads them after the worker returns to populate the
-- 'ChildResult'. The worker appends to these via 'atomicModifyIORef'' (the
-- IORefs are single-writer-per-child, but atomicModify is cheap and safe).
data ChildRunHooks = ChildRunHooks
  { crhToolTrace    :: IORef [ToolTraceEntry]
    -- ^ Append-only tool-trace accumulator.
  , crhFilesRead    :: IORef [Text]
    -- ^ Append-only file-read accumulator.
  , crhFilesWritten :: IORef [Text]
    -- ^ Append-only file-written accumulator.
  , crhInterrupted  :: IORef Bool
    -- ^ Polled by the worker between iterations; when 'True' the worker
    -- should stop at its next turn boundary and return 'CwoInterrupted'.
  , crhProvider     :: IORef (Maybe ChildProviderInfo)
    -- ^ Where the worker records the provider identity it resolved at spawn
    -- time (issue #371). It is an IORef rather than an outcome field so the
    -- identity survives a worker that dies of an exception: 'runDelegate'
    -- reads it in the catch handler too, which is what makes the error and
    -- success notifications render the same identity.
  }

-- | What the worker-builder reports back to 'runDelegate'. The builder does
-- NOT fill @crTaskIndex@ / @crSubagentId@ / @crDurationSeconds@ — those are
-- filled in by the orchestrator. It DOES fill in the summary, tokens, exit
-- reason, and child session id it observed.
-- | The error text a crashed child should report, or 'Nothing' for a clean
-- exit. #398: the reason a child stopped is carried in 'cwoSummary' (the
-- worker's catch handler puts @show e@ there, and the provider-resolution path
-- puts its message there too), while 'crError' was left 'Nothing'.
-- 'registerCompletedAgentResult' renders 'Crashed' from 'crError', so every
-- provider failure surfaced as @crashed: unknown error@ — and the parent, and
-- the operator, learned nothing. Carrying the summary across fixes the display
-- without a second source of truth.
errorFromOutcome :: ChildWorkerOutcome -> Maybe Text
errorFromOutcome o = case cwoExitReason o of
  CerError -> cwoSummary o
  _        -> Nothing

data ChildWorkerOutcome = ChildWorkerOutcome
  { cwoSummary      :: !(Maybe Text)
    -- ^ The final text response from the child (or an error message).
  , cwoExitReason   :: !ChildExitReason
    -- ^ How the child's run ended (from the worker's perspective).
  , cwoTokensInput  :: !Int
  , cwoTokensOutput :: !Int
  , cwoChildSession :: !(Maybe SessionId)
    -- ^ The 'SessionId' the worker ran under (so the parent can look up the
    -- child's transcript later).
  }

-- ---------------------------------------------------------------------------
-- Pause control
-- ---------------------------------------------------------------------------

-- | A process-global flag that, when paused, makes 'runDelegate' reject new
-- spawns with a structured error. Running children keep running; only NEW
-- 'runDelegate' calls fail fast until 'setSpawnPaused' clears the flag.
newtype SpawnPauseFlag = SpawnPauseFlag (TVar Bool)

newSpawnPauseFlag :: IO SpawnPauseFlag
newSpawnPauseFlag = SpawnPauseFlag <$> newTVarIO False

setSpawnPaused :: SpawnPauseFlag -> Bool -> IO Bool
setSpawnPaused (SpawnPauseFlag tv) paused = do
  atomically (writeTVar tv paused)
  pure paused

isSpawnPaused :: SpawnPauseFlag -> IO Bool
isSpawnPaused (SpawnPauseFlag tv) = readTVarIO tv

-- ---------------------------------------------------------------------------
-- Parent activity heartbeat
-- ---------------------------------------------------------------------------

-- | A mutable cell the parent's gateway/loop touches to record \"the parent
-- is alive and working\". 'runDelegate' starts a heartbeat thread that
-- periodically touches this while a child runs, so the parent's gateway
-- inactivity timeout doesn't fire during a long delegation.
newtype ParentActivity = ParentActivity (MVar ())

newParentActivity :: IO ParentActivity
newParentActivity = ParentActivity <$> newMVar ()

-- | Touch the parent-activity cell (idempotent, never blocks).
touchParentActivity :: ParentActivity -> IO ()
touchParentActivity (ParentActivity mv) =
  void (tryPutMVar mv () >> tryTakeMVar mv)

-- ---------------------------------------------------------------------------
-- Run
-- ---------------------------------------------------------------------------

-- | The input to 'runDelegate' — one task to run (single mode) or many
-- (batch mode). The caller (the AGENT_START opcode) normalizes the model's
-- input to this before calling.
data DelegateInput
  = DiSingle !ChildTask
  | DiBatch ![ChildTask]

-- | Spawn-time info for one async-forked child. Returned immediately by
-- 'runDelegateAsync' so the parent can track the child via 'subagent_id'
-- and 'child_session' before it finishes.
data SpawnInfo = SpawnInfo
  { siSubagentId   :: !SubagentId
  , siChildSession :: !SessionId
  , siTaskIndex    :: !Int
  } deriving stock (Eq, Show)

-- | The callback the opcode layer provides to 'runDelegateAsync'. Called
-- from a forked child thread when the child completes (or errors/times
-- out). The callback is responsible for durably appending the
-- 'ChildResult' to the parent's transcript and updating the registry.
type AgentCompletionCallback = ChildResult -> IO ()

-- | The callback called from the parent thread AFTER the child worker
-- thread is forked. The opcode layer uses this to register the child in
-- the 'AgentRuntime' (so 'AGENT_INSTANCES' lists it while running, and
-- 'AGENT_STOP' can kill the correct thread). Receives the 'SubagentId',
-- the resolved 'AgentDef', the pre-minted 'SessionId', and the child's
-- forked 'ThreadId'.
type SpawnCallback = SubagentId -> AgentDef -> SessionId -> ThreadId -> IO ()

-- | The top-level delegation runner. Spawns one or more child agents, runs
-- each against its goal to completion (synchronously), and returns a
-- 'ChildResult' per task. The parent blocks until all children finish (or
-- time out). See the module header for the feature list.
runDelegate
  :: DelegationConfig
  -> SpawnPauseFlag
  -> Maybe ParentActivity
  -> Int
     -- ^ the parent's current delegation depth (0 = top-level parent)
  -> DelegateInput
  -> (ChildTask -> IO (Either Text (AgentDef, AgentWorkerBuilder, SessionId)))
     -- ^ resolver: look up the def, build the worker, mint a fresh child
     -- 'SessionId'. 'Left' = def not found / invalid / depth would be
     -- exceeded. Per-task so the caller can cache or re-resolve.
  -> IO (Either Text [ChildResult])
runDelegate cfg pauseFlag mParentActivity parentDepth input resolveTask = do
  paused <- isSpawnPaused pauseFlag
  if paused
    then pure (Left "Delegation spawning is paused. Clear the pause via the TUI or the AGENT_INTERRUPT RPC before retrying.")
    else do
      let (maxConc, childTimeout, maxDepth, _orchEnabled) = resolveDelegationConfig cfg
      if parentDepth >= maxDepth
        then pure (Left ("Delegation depth limit reached (depth=" <> T.pack (show parentDepth)
                          <> ", max_spawn_depth=" <> T.pack (show maxDepth)
                          <> "). Raise delegation.max_spawn_depth in config.toml if deeper nesting is required (cap: "
                          <> T.pack (show maxSpawnDepthCap) <> ")."))
        else do
          tasks <- case input of
            DiSingle t -> pure [t]
            DiBatch ts -> pure ts
          if null tasks
            then pure (Left "No tasks provided.")
            else do
              when (length tasks > maxConc) $
                -- We don't reject oversize batches; the semaphore caps
                -- parallelism. (delegate_task rejects; we cap.)
                pure ()
              runBatch maxConc childTimeout tasks
  where
    -- Run all tasks with a concurrency cap. Single-task short-cut avoids the
    -- thread-pool overhead.
    runBatch :: Int -> Double -> [ChildTask] -> IO (Either Text [ChildResult])
    runBatch maxConc childTimeout tasks =
      case tasks of
        [t] -> do
          r <- runOne 0 t childTimeout
          pure (Right [r])
        _   -> do
          sem <- newTVarIO maxConc
          mvars <- forM (zip [0 ..] tasks) $ \(idx, task) -> do
            resMVar <- newEmptyMVar
            void (forkIO $
              bracketSem sem $
                runOne idx task childTimeout >>= putMVar resMVar)
            pure resMVar
          results <- forM mvars readMVar
          pure (Right results)

    -- Acquire / release the counting semaphore around an IO action. The
    -- semaphore is a 'TVar Int' initialized to @maxConc@: each acquire
    -- atomically decrements (blocking if zero via 'retry'), each release
    -- atomically increments. This allows up to @maxConc@ concurrent holders,
    -- unlike the previous 'MVar'-based approach which was a binary semaphore
    -- (mutex) that serialized all children regardless of @maxConc@.
    bracketSem :: TVar Int -> IO a -> IO a
    bracketSem sem act = bracket acquire release (const act)
      where
        acquire = atomically $ do
          n <- readTVar sem
          if n > 0
            then writeTVar sem (n - 1)
            else retry
        release _ = atomically (modifyTVar' sem (+1))

    -- Run a single task to completion with a hard timeout and a heartbeat
    -- thread that touches the parent-activity cell.
    runOne :: Int -> ChildTask -> Double -> IO ChildResult
    runOne idx task childTimeout = do
      subagentId <- mkSubagentId (ctDefId task)
      let micros = round (childTimeout * 1000000) :: Int
      start <- getCurrentTime
      -- Thread-safe accumulators the worker writes to.
      traceRef     <- newIORef []
      readRef     <- newIORef []
      writtenRef  <- newIORef []
      interruptedRef <- newIORef False
      providerRef <- newIORef (Nothing :: Maybe ChildProviderInfo)
      let hooks = ChildRunHooks traceRef readRef writtenRef interruptedRef providerRef
      mRes <- resolveTask task >>= \case
        Left err -> pure (Left err)
        Right (def, worker, childSid) -> do
          let runWithCatch =
                catchChildSync (worker def childSid task hooks) $ \e ->
                                       pure (ChildWorkerOutcome
                                         (Just (T.pack (show (e :: SomeException))))
                                         CerError 0 0 (Just childSid))
          mOutcome <- withHeartbeat mParentActivity heartbeatTickMicros $
                      runChildWithTimeout micros runWithCatch
          pure (maybe (Left "timeout") Right mOutcome)
      end <- getCurrentTime
      let dur = realToFrac (end `diffUTCTime` start) :: Double
      case mRes of
        Left err -> do
          providerInfo <- readIORef providerRef
          pure (ChildResult
                  { crTaskIndex = idx
                  , crStatus = if err == "timeout" then CsTimeout else CsError
                  , crSummary = Nothing
                  , crExitReason = if err == "timeout" then CerTimeout else CerError
                  , crDurationSeconds = dur
                  , crSubagentId = subagentId
                  , crTokensInput = 0
                  , crTokensOutput = 0
                  , crToolTrace = []
                  , crError = Just (if err == "timeout"
                                      then "Subagent timed out after " <> T.pack (show childTimeout) <> "s."
                                      else err)
                  , crFilesRead = []
                  , crFilesWritten = []
                  , crChildSession = Nothing
                  , crProvider = providerInfo
                  })
        Right outcome -> do
          traceList <- readIORef traceRef
          filesRead <- readIORef readRef
          filesWritten <- readIORef writtenRef
          providerInfo <- readIORef providerRef
          pure (ChildResult
                  { crTaskIndex = idx
                  , crStatus = childStatusFor (cwoExitReason outcome)
                  , crSummary = cwoSummary outcome
                  , crExitReason = cwoExitReason outcome
                  , crDurationSeconds = dur
                  , crSubagentId = subagentId
                  , crTokensInput = cwoTokensInput outcome
                  , crTokensOutput = cwoTokensOutput outcome
                  , crToolTrace = reverse traceList
                  , crError = errorFromOutcome outcome
                  , crFilesRead = reverse filesRead
                  , crFilesWritten = reverse filesWritten
                  , crChildSession = cwoChildSession outcome
                  , crProvider = providerInfo
                   })

-- | The async delegation runner. Forks one worker per task (respecting
-- 'max_concurrent_children'), registers each child in the 'AgentRuntime'
-- at spawn time, and returns immediately with per-child 'SpawnInfo'.
-- Children run in parallel in forked threads; when a child finishes, its
-- 'ChildResult' is passed to the 'AgentCompletionCallback' (which the
-- opcode layer uses to append the result to the parent's transcript and
-- update the registry).
--
-- The pause check and depth check are synchronous (before any forking);
-- resolve errors and worker completion are async (in the forked threads).
-- Per-child timeout is governed solely by
-- 'dcChildTimeoutSeconds' (default 600s).
runDelegateAsync
  :: DelegationConfig
  -> SpawnPauseFlag
  -> Maybe ParentActivity
  -> Int
     -- ^ the parent's current delegation depth (0 = top-level parent)
  -> DelegateInput
  -> (ChildTask -> IO (Either Text (AgentDef, AgentWorkerBuilder)))
     -- ^ resolver: look up the def, build the worker. 'Left' = def not
     -- found / invalid / depth exceeded. The session id is NOT minted by
     -- the resolver — 'spawnOne' mints the session before calling it.
  -> AgentCompletionCallback
     -- ^ completion callback (called from forked child threads)
  -> SpawnCallback
     -- ^ spawn callback (called after resolve success, before the worker
     -- runs — used to register the child in the 'AgentRuntime').
  -> IO SessionId
     -- ^ mint a fresh 'SessionId' for each child (called before forking
     -- so the session is available in 'SpawnInfo' immediately).
  -> (ChildResult -> IO ())
     -- ^ record how the run ended. Called from the forked thread with the
     -- finished 'ChildResult' — the only place that can tell a timeout from
     -- a kill, which is what the durable record's state depends on.
  -> IO (Either Text [SpawnInfo])
runDelegateAsync cfg pauseFlag mParentActivity parentDepth input resolveTask callback spawnCallback mintSession settle = do
  paused <- isSpawnPaused pauseFlag
  if paused
    then pure (Left "Delegation spawning is paused. Clear the pause via the TUI or the AGENT_INTERRUPT RPC before retrying.")
    else do
      let (maxConc, childTimeout, maxDepth, _orchEnabled) = resolveDelegationConfig cfg
      if parentDepth >= maxDepth
        then pure (Left ("Delegation depth limit reached (depth=" <> T.pack (show parentDepth)
                          <> ", max_spawn_depth=" <> T.pack (show maxDepth)
                          <> "). Raise delegation.max_spawn_depth in config.toml if deeper nesting is required (cap: "
                          <> T.pack (show maxSpawnDepthCap) <> ")."))
        else do
          tasks <- case input of
            DiSingle t -> pure [t]
            DiBatch ts -> pure ts
          if null tasks
            then pure (Left "No tasks provided.")
            else do
              spawnInfos <- runBatchAsync maxConc childTimeout tasks
              pure (Right spawnInfos)
  where
    -- Fork all tasks with a concurrency cap. Returns immediately after
    -- forking (each forked thread runs the child to completion).
    runBatchAsync :: Int -> Double -> [ChildTask] -> IO [SpawnInfo]
    runBatchAsync maxConc childTimeout tasks =
      case tasks of
        [t] -> do
          si <- spawnOne 0 t childTimeout Nothing
          pure [si]
        _   -> do
          sem <- newTVarIO maxConc
          forM (zip [0 ..] tasks) $ \(idx, task) -> do
            spawnOne idx task childTimeout (Just sem)

    -- Spawn one child: resolve synchronously, register via spawnCallback,
    -- then fork the worker execution. Returns SpawnInfo immediately.
    -- The session is minted INSIDE the semaphore (when present) so that
    -- concurrent spawns don't mint in the same microsecond — the random
    -- suffix in 'mintSession' makes collisions vanishingly unlikely, but
    -- serializing the mint through the semaphore is a belt-and-suspenders
    -- guarantee.
    spawnOne :: Int -> ChildTask -> Double -> Maybe (TVar Int) -> IO SpawnInfo
    spawnOne idx task childTimeout mSem = do
      subagentId <- mkSubagentId (ctDefId task)
      let micros = round (childTimeout * 1000000) :: Int
          mkChild :: IO SpawnInfo
          mkChild = do
            childSid <- mintSession
            start <- getCurrentTime
            traceRef     <- newIORef []
            readRef     <- newIORef []
            writtenRef  <- newIORef []
            interruptedRef <- newIORef False
            providerRef <- newIORef (Nothing :: Maybe ChildProviderInfo)
            let hooks = ChildRunHooks traceRef readRef writtenRef interruptedRef providerRef
            mResolve <- resolveTask task
            case mResolve of
              Left err -> do
                -- Resolve error: fork the error callback (async).
                end <- getCurrentTime
                let dur = realToFrac (end `diffUTCTime` start) :: Double
                    result = mkErrorResult idx subagentId dur err Nothing
                void (forkIO (settle result >> callback result))
              Right (def, worker) -> do
                -- Fork the worker execution (async). The spawn callback
                -- (which registers the child in the runtime) is called
                -- INSIDE the forked thread before the worker runs, so the
                -- agent is always registered before the completion
                -- callback fires. This fixes a race where an instant
                -- worker could complete (and call the completion callback)
                -- before the spawn callback ran in the parent thread,
                -- causing the result to be silently dropped
                -- (registerCompletedAgentResult is a no-op when the agent
                -- isn't in the registry yet). The ThreadId from myThreadId
                -- inside the forked thread is the same as forkIO's return
                -- value, so AGENT_STOP can still kill the correct thread.
                globalLogIO DebugS (ls ("[idle-diag] about to fork child worker: subagent=" <> subagentIdText subagentId
                  <> " childSid=" <> sessionIdText childSid))
                void $ forkIO $ do
                  tid <- myThreadId
                  globalLogIO DebugS (ls ("[idle-diag] forked thread started, calling spawnCallback: subagent=" <> subagentIdText subagentId))
                  spawnCallback subagentId def childSid tid
                  globalLogIO DebugS (ls ("[idle-diag] spawnCallback completed, starting worker: subagent=" <> subagentIdText subagentId))
                  case mSem of
                    Nothing -> runWorker idx task childTimeout subagentId childSid micros start traceRef readRef writtenRef def worker hooks
                    Just sem -> bracketSem sem $
                      runWorker idx task childTimeout subagentId childSid micros start traceRef readRef writtenRef def worker hooks
            pure (SpawnInfo subagentId childSid idx)
      case mSem of
        Nothing -> mkChild
        Just sem -> bracketSem sem mkChild

    -- Run the worker to completion (called from a forked thread).
    runWorker :: Int -> ChildTask -> Double -> SubagentId -> SessionId -> Int
             -> UTCTime -> IORef [ToolTraceEntry] -> IORef [Text] -> IORef [Text]
             -> AgentDef -> AgentWorkerBuilder -> ChildRunHooks -> IO ()
    runWorker idx task childTimeout subagentId childSid micros start traceRef readRef writtenRef def worker hooks = do
      let runWithCatch =
            catchChildSync (worker def childSid task hooks) $ \e ->
                                   pure (ChildWorkerOutcome
                                     (Just (T.pack (show (e :: SomeException))))
                                     CerError 0 0 (Just childSid))
      mOutcome <- withHeartbeat mParentActivity heartbeatTickMicros $
                  runChildWithTimeout micros runWithCatch
      end <- getCurrentTime
      let dur = realToFrac (end `diffUTCTime` start) :: Double
      case mOutcome of
        Nothing -> do
          let result = mkTimeoutResult idx subagentId dur childSid childTimeout
          callback result
        Just outcome -> do
          traceList <- readIORef traceRef
          filesRead <- readIORef readRef
          filesWritten <- readIORef writtenRef
          providerInfo <- readIORef (crhProvider hooks)
          let result = ChildResult
                { crTaskIndex = idx
                , crStatus = childStatusFor (cwoExitReason outcome)
                , crSummary = cwoSummary outcome
                , crExitReason = cwoExitReason outcome
                , crDurationSeconds = dur
                , crSubagentId = subagentId
                , crTokensInput = cwoTokensInput outcome
                , crTokensOutput = cwoTokensOutput outcome
                , crToolTrace = reverse traceList
                , crError = errorFromOutcome outcome
                , crFilesRead = reverse filesRead
                , crFilesWritten = reverse filesWritten
                , crChildSession = cwoChildSession outcome
                , crProvider = providerInfo
                }
          -- Settle the child's durable record here, where the ChildResult
          -- exists. The worker cannot: it sees a timeout and a kill as the
          -- same async exception. This is the only place that can tell them
          -- apart, so it decides what the panel's row says.
          settle result
          callback result

    -- Acquire / release the counting semaphore around an IO action.
    bracketSem :: TVar Int -> IO a -> IO a
    bracketSem sem act = bracket acquire release (const act)
      where
        acquire = atomically $ do
          n <- readTVar sem
          if n > 0
            then writeTVar sem (n - 1)
            else retry
        release _ = atomically (modifyTVar' sem (+1))

-- | Build a 'ChildResult' for a resolve error (def not found, invalid
-- role, etc.).
mkErrorResult :: Int -> SubagentId -> Double -> Text -> Maybe SessionId -> ChildResult
mkErrorResult idx sid dur err mChildSession = ChildResult
  { crTaskIndex = idx
  , crStatus = CsError
  , crSummary = Nothing
  , crExitReason = CerError
  , crDurationSeconds = dur
  , crSubagentId = sid
  , crTokensInput = 0
  , crTokensOutput = 0
  , crToolTrace = []
  , crError = Just err
  , crFilesRead = []
  , crFilesWritten = []
  , crChildSession = mChildSession
  , crProvider = Nothing
  }

-- | Build a 'ChildResult' for a timeout.
mkTimeoutResult :: Int -> SubagentId -> Double -> SessionId -> Double -> ChildResult
mkTimeoutResult idx sid dur childSid childTimeout = ChildResult
  { crTaskIndex = idx
  , crStatus = CsTimeout
  , crSummary = Nothing
  , crExitReason = CerTimeout
  , crDurationSeconds = dur
  , crSubagentId = sid
  , crTokensInput = 0
  , crTokensOutput = 0
  , crToolTrace = []
  , crError = Just ("Subagent timed out after " <> T.pack (show childTimeout) <> "s.")
  , crFilesRead = []
  , crFilesWritten = []
  , crChildSession = Just childSid
  , crProvider = Nothing
  }

childStatusFor :: ChildExitReason -> ChildStatus
childStatusFor = \case
  CerCompleted    -> CsCompleted
  CerMaxIterations -> CsFailed
  CerTimeout      -> CsTimeout
  CerInterrupted  -> CsInterrupted
  CerError        -> CsError

-- | The heartbeat period: 30s in production. A named constant (not a
-- 'withHeartbeat' default) so both call sites pass it explicitly.
heartbeatTickMicros :: Int
heartbeatTickMicros = 30000000

-- | A heartbeat that touches the parent-activity cell while the child
-- runs. Stops when the stop-MVar is filled. The tick is injectable so
-- tests can observe leak-or-plateau behavior in bounded time.
heartbeatLoop :: Maybe ParentActivity -> MVar () -> Int -> IO ()
heartbeatLoop mParentActivity stopRef tickMicros = loop
  where
    loop = do
      stop <- tryTakeMVar stopRef
      case stop of
        Just ()  -> pure ()
        Nothing  -> do
          for_ mParentActivity touchParentActivity
          threadDelay tickMicros
          loop
