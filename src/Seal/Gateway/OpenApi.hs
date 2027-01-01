{-# LANGUAGE DataKinds #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
module Seal.Gateway.OpenApi
  ( sealOpenApi
  , encodeOpenApi
  , openApiMeta
  ) where

import Data.Aeson qualified as A
import Data.ByteString.Lazy (ByteString)
import Data.OpenApi (OpenApi (..), Info (..), ToSchema)
import Data.Text (Text)
import Trasa.Core
  ( Meta (..), Many, Path, Query, Rec
  , RequestBody, ResponseBody
  , match, end, capture, qend, bodyless, body, one, (./), resp )
import Trasa.OpenApi
import qualified Trasa.Method as M

import Seal.Gateway.Route
  ( SealRoute (..), allRoutes
  , SessionIdOrErr (..), AgentDefIdOrErr (..), SkillIdOrErr (..)
  , RepoIdOrErr (..), TabIndexOrErr (..), AskIdOrErr (..), CronJobIdOrErr (..)
  , sessionIdCapture, agentDefIdCapture, skillIdCapture
  , repoIdCapture, tabIndexCapture, askIdCapture, cronJobIdCapture, textCapture
  , freeFormBodyCodec
  )

sealOpenApi :: OpenApi
sealOpenApi = baseDoc
  { _openApiInfo = (_openApiInfo baseDoc)
      { _infoTitle = "Seal Harness Gateway API"
      , _infoVersion = "0.1.0.0"
      } }
  where
    baseDoc = Trasa.OpenApi.toOpenApi openApiMeta allRoutes

encodeOpenApi :: ByteString
encodeOpenApi = A.encode sealOpenApi

openApiMeta :: SealRoute caps qrys req resp
            -> Meta OpenApiCaptureCodec OpenApiCaptureCodec
                     (Many OpenApiBodyCodec) (Many OpenApiBodyCodec)
                     caps qrys req resp
openApiMeta = \case
  RouteHealth -> api (match "health" ./ end) qend bodyless (resp (one openApiJsonBody)) M.get
  RouteCommands -> api (match "commands" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteMachines -> api (match "machines" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteTabsList -> api (match "tabs" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteTabsNew -> api (match "tabs" ./ match "new" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteTabsClose -> api (match "tabs" ./ capture oaTabIndex ./ match "close" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteTabsRename -> api (match "tabs" ./ capture oaTabIndex ./ match "rename" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteTabsDismiss -> api (match "tabs" ./ capture oaTabIndex ./ match "dismiss" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteTabsAcknowledge -> api (match "tabs" ./ capture oaTabIndex ./ match "acknowledge" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteTabsRelease -> api (match "tabs" ./ capture oaTabIndex ./ match "release" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteTabsDestroy -> api (match "tabs" ./ capture oaTabIndex ./ match "destroy" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteLists -> api (match "lists" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionsList -> api (match "sessions" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionTranscript -> api (match "sessions" ./ capture oaSessionId ./ match "transcript" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionToolResult -> api (match "sessions" ./ capture oaSessionId ./ match "transcript" ./ match "tool-result" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionSend -> api (match "sessions" ./ capture oaSessionId ./ match "send" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSessionStop -> api (match "sessions" ./ capture oaSessionId ./ match "stop" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteSessionSetupRepo -> api (match "sessions" ./ capture oaSessionId ./ match "setup-repo" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSessionAgents -> api (match "sessions" ./ capture oaSessionId ./ match "agents" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionDescription -> api (match "sessions" ./ capture oaSessionId ./ match "description" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteSessionPrompt -> api (match "sessions" ./ capture oaSessionId ./ match "prompt" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteSessionAgent -> api (match "sessions" ./ capture oaSessionId ./ match "agent" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteSessionQuestions -> api (match "sessions" ./ capture oaSessionId ./ match "questions" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionState -> api (match "sessions" ./ capture oaSessionId ./ match "state" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSessionAnswer -> api (match "sessions" ./ capture oaSessionId ./ match "questions" ./ capture oaAskId ./ match "answer" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSessionAskCancel -> api (match "sessions" ./ capture oaSessionId ./ match "questions" ./ capture oaAskId ./ match "cancel" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteSessionNew -> api (match "sessions" ./ match "new" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSessionNewFrom -> api (match "sessions" ./ capture oaSessionId ./ match "new" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteHarnesses -> api (match "harnesses" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteHarnessDiscover -> api (match "harnesses" ./ match "discover" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteAgentsList -> api (match "agents" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteAgentDefaultGet -> api (match "agents" ./ match "default" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteAgentDefaultPut -> api (match "agents" ./ match "default" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteAgentGet -> api (match "agents" ./ capture oaAgentDefId ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteAgentCreate -> api (match "agents" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteAgentUpdate -> api (match "agents" ./ capture oaAgentDefId ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteAgentDelete -> api (match "agents" ./ capture oaAgentDefId ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteSkillsList -> api (match "skills" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSkillGet -> api (match "skills" ./ capture oaSkillId ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSkillCreate -> api (match "skills" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSkillUpdate -> api (match "skills" ./ capture oaSkillId ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteSkillDelete -> api (match "skills" ./ capture oaSkillId ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteReposList -> api (match "repos" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteRepoCreate -> api (match "repos" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteRepoGet -> api (match "repos" ./ capture oaRepoId ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteRepoUpdate -> api (match "repos" ./ capture oaRepoId ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteRepoDelete -> api (match "repos" ./ capture oaRepoId ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteRepoDeployKey -> api (match "repos" ./ capture oaRepoId ./ match "deploy-key" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteRepoDeployKeyGenerate -> api (match "repos" ./ capture oaRepoId ./ match "deploy-key" ./ match "generate" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteRepoCheck -> api (match "repos" ./ capture oaRepoId ./ match "check" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteRepoBranches -> api (match "repos" ./ capture oaRepoId ./ match "branches" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteProvidersList -> api (match "providers" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteProviderModels -> api (match "providers" ./ capture oaText ./ match "models" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteProviderModelContext -> api (match "providers" ./ capture oaText ./ match "models" ./ capture oaText ./ match "context" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteProvidersAll -> api (match "providers" ./ match "all" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteProviderCreate -> api (match "providers" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteProviderUpdate -> api (match "providers" ./ capture oaText ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteProviderDelete -> api (match "providers" ./ capture oaText ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteProviderDefaultGet -> api (match "providers" ./ match "default" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteProviderDefaultPut -> api (match "providers" ./ match "default" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteChannelsList -> api (match "channels" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteChannelCreate -> api (match "channels" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteChannelUpdate -> api (match "channels" ./ capture oaText ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteChannelDelete -> api (match "channels" ./ capture oaText ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteUiStateGet -> api (match "ui" ./ match "state" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteUiStatePut -> api (match "ui" ./ match "state" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteUiCustomModels -> api (match "ui" ./ match "custom-models" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteUiRepos -> api (match "ui" ./ match "repos" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteAdopt -> api (match "adopt" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteFilesList -> api (match "files" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteFilesContent -> api (match "files" ./ match "content" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteFilesDownload -> api (match "files" ./ match "download" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteFilesStat -> api (match "files" ./ match "stat" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteFilesManifest -> api (match "files" ./ match "download" ./ match "manifest" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteFilesChunk -> api (match "files" ./ match "download" ./ match "chunk" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSetupState -> api (match "setup" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteSetupVault -> api (match "setup" ./ match "vault" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSetupVaultReopen -> api (match "setup" ./ match "vault" ./ match "reopen" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteSetupLocalExecution -> api (match "setup" ./ match "local-execution" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteProviderTest -> api (match "providers" ./ capture oaText ./ match "test" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteCronList -> api (match "cron" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteCronCreate -> api (match "cron" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteCronGet -> api (match "cron" ./ capture oaCronJobId ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteCronUpdate -> api (match "cron" ./ capture oaCronJobId ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteCronDelete -> api (match "cron" ./ capture oaCronJobId ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteVersion -> api (match "version" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteHealthChecks -> api (match "health" ./ match "checks" ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteMachineGet -> api (match "machines" ./ capture oaText ./ end) qend bodyless (resp (one ffBody)) M.get
  RouteMachineCreate -> api (match "machines" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post
  RouteMachineDefault -> api (match "machines" ./ match "default" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteMachineUpdate -> api (match "machines" ./ capture oaText ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.put
  RouteMachineDelete -> api (match "machines" ./ capture oaText ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteMachineKeyCreate -> api (match "machines" ./ capture oaText ./ match "key" ./ end) qend bodyless (resp (one ffBody)) M.post
  RouteMachineKeyDiscard -> api (match "machines" ./ capture oaText ./ match "key" ./ capture oaText ./ end) qend bodyless (resp (one ffBody)) M.delete
  RouteMachineKeyClassify -> api (match "machines" ./ match "key" ./ match "classify" ./ end) qend (body (one ffBody)) (resp (one ffBody)) M.post

api
  :: Path OpenApiCaptureCodec caps
  -> Rec (Query OpenApiCaptureCodec) qrys
  -> RequestBody (Many OpenApiBodyCodec) req
  -> ResponseBody (Many OpenApiBodyCodec) resp
  -> M.Method
  -> Meta OpenApiCaptureCodec OpenApiCaptureCodec
           (Many OpenApiBodyCodec) (Many OpenApiBodyCodec)
           caps qrys req resp
api p = Meta (match "api" ./ p)

oaSessionId :: OpenApiCaptureCodec SessionIdOrErr
oaSessionId = openApiCaptureCodec sessionIdCapture

oaAgentDefId :: OpenApiCaptureCodec AgentDefIdOrErr
oaAgentDefId = openApiCaptureCodec agentDefIdCapture

oaSkillId :: OpenApiCaptureCodec SkillIdOrErr
oaSkillId = openApiCaptureCodec skillIdCapture

oaRepoId :: OpenApiCaptureCodec RepoIdOrErr
oaRepoId = openApiCaptureCodec repoIdCapture

oaTabIndex :: OpenApiCaptureCodec TabIndexOrErr
oaTabIndex = openApiCaptureCodec tabIndexCapture

oaAskId :: OpenApiCaptureCodec AskIdOrErr
oaAskId = openApiCaptureCodec askIdCapture

oaCronJobId :: OpenApiCaptureCodec CronJobIdOrErr
oaCronJobId = openApiCaptureCodec cronJobIdCapture

oaText :: OpenApiCaptureCodec Text
oaText = openApiCaptureCodec textCapture

ffBody :: ToSchema a => OpenApiBodyCodec a
ffBody = openApiBodyCodec freeFormBodyCodec
