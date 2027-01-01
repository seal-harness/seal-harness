module Main (main) where

import qualified Seal.Audit.LogSpec
import Seal.TestHelpers.SshAgentGuard (withNoLeakedSshAgents)
import Seal.TestHelpers.TimingFormatter (timingFormatter)
import Test.Hspec
import Test.Hspec.Core.Runner (Config (..), defaultConfig, hspecWith)

import qualified Seal.Core.ChannelKindSpec
import qualified Seal.Core.MessageSourceSpec
import qualified Seal.Core.AllowListSpec
import qualified Seal.Core.GroupNameSpec
import qualified Seal.Core.TypesSpec
import qualified Seal.Core.PagingSpec
import qualified Seal.Core.SystemPromptSpec
import qualified Seal.Core.TurnEngineChoiceSpec
import qualified Seal.Gateway.ConfigSpec
import qualified Seal.Gateway.EmbeddedSpec
import qualified Seal.Gateway.ProviderIconSpec
import qualified Seal.Gateway.ApiErrorSpec
import qualified Seal.Gateway.ApiRouteSpec
import qualified Seal.Gateway.DispatchRoutesSpec
import qualified Seal.Gateway.MachineKeygenSpec
import qualified Seal.Gateway.MachineKeysSpec
import qualified Seal.Gateway.AccessControlSpec
import qualified Seal.Gateway.OriginGuardSpec
import qualified Seal.Gateway.MutationGuardSpec
import qualified Seal.Gateway.AuditSpec
import qualified Seal.Command.AccessControlSpec
import qualified Seal.Gateway.ApiIntegrationSpec
import qualified Seal.Gateway.AgentIntegrationSpec
import qualified Seal.Gateway.ApiSpec
import qualified Seal.Gateway.ApiFilesSpec
import qualified Seal.Gateway.ApiFilesSiteSpec
import qualified Seal.Gateway.SubagentsSpec
import qualified Seal.Gateway.ApiTranscriptOwnMetaSpec
import qualified Seal.Gateway.MediaTypeSpec
import qualified Seal.Gateway.SitePreviewSpec
import qualified Seal.Gateway.SitePreviewOriginSpec
import qualified Seal.Gateway.AttachmentsSpec
import qualified Seal.Gateway.AttachmentSettingsSpec
import qualified Seal.Gateway.ContextSettingsSpec
import qualified Seal.AttachmentSpec
import qualified Seal.Gateway.BroadcastSpec
import qualified Seal.Gateway.EntryCursorSpec
import qualified Seal.Gateway.OpenApiSpec
import qualified Seal.Gateway.PatIngestionSpec
import qualified Seal.Gateway.SendSpec
import qualified Seal.Gateway.SendPlainSpec
import qualified Seal.Gateway.ServerSpec
import qualified Seal.Gateway.StreamBrokerSpec
import qualified Seal.Gateway.StreamSpec
import qualified Seal.Gateway.StreamHealthSpec
import qualified Seal.Gateway.TranscriptSpec
import qualified Seal.Util.AppendLogSpec
import qualified Seal.Util.StrictIOSpec
import qualified Seal.AppMainSpec
import qualified Seal.Session.BranchSpec
import qualified Seal.Session.MachineSpec
import qualified Seal.Session.MachineRoutingSpec
import qualified Seal.Session.MetaSpec
import qualified Seal.Session.AgentMetaCacheSpec
import qualified Seal.Session.ExecCacheSpec
import qualified Seal.Session.MarkSpec
import qualified Seal.Session.TitleSpec
import qualified Seal.Session.StoreSpec
import qualified Seal.Session.SearchSpec
import qualified Seal.Session.LogSpec
import qualified Seal.Session.LockSpec
import qualified Seal.Session.LockFocusSpec
import qualified Seal.Text.LineFileSpec
import qualified Seal.Tools.Exec.CaptureLocalSpec
import qualified Seal.Tools.Exec.CaptureRemoteSpec
import qualified Seal.Tools.Exec.CaptureSpec
import qualified Seal.Tools.Exec.TypesSpec
import qualified Seal.Tools.Exec.UntrustedSpec
import qualified Seal.Tools.Exec.UntrustedIORemoteSpec
import qualified Seal.Tools.Exec.UntrustedIOUploadSpec
import qualified Seal.Tools.Exec.LocalSpec
import qualified Seal.Tools.Exec.ProgramRunSpec
import qualified Seal.Tools.Exec.HardenedBuildSpec
import qualified Seal.Tools.Exec.ExecErrorMappingSpec
import qualified Seal.Tools.Exec.SelfKeyGuardSpec
import qualified Seal.Tools.Exec.LogRedactionSpec
import qualified Seal.Tools.Exec.MachineProbeSpec
import qualified Seal.Tools.Exec.RemoteSpec
import qualified Seal.Tools.Exec.FileExplorerSpec
import qualified Seal.Tools.ArgsSpec
import qualified Seal.Tools.Ssh.AgentSpec
import qualified Seal.Tools.Exec.CapabilityScopingFailSpec
import qualified Seal.Tools.Exec.UIOSpec
import qualified Seal.Tools.Exec.UIOParitySpec
import qualified Seal.Tools.Exec.WorkdirFsSpec
import qualified Seal.ISA.Ops.UIOUnrestrictedFailSpec
import qualified Seal.ISA.Ops.UIOConstructionFailSpec
import qualified Seal.Web.SearchSpec
import qualified Seal.Web.FetchSpec
import qualified Seal.Web.UrlSafetySpec
import qualified Seal.Config.WorkdirSpec
import qualified Seal.Media.ImageSpec
import qualified Seal.Media.TtsSpec
import qualified Seal.ConfigSpec
import qualified Seal.Config.PathsSpec
import qualified Seal.Config.PathsReadDirSpec
import qualified Seal.Config.TemplatesSpec
import qualified Seal.Security.CryptoSpec
import qualified Seal.Security.WebAuthnSpec
import qualified Seal.Security.TlsCertSpec
import qualified Seal.Security.WebAuthn.CborSpec
import qualified Seal.Security.WebAuthn.DerSpec
import qualified Seal.Security.PathSpec
import qualified Seal.Security.SecretsSpec
import qualified Seal.Security.Vault.AgeSpec
import qualified Seal.Security.VaultSpec
import qualified Seal.Security.PolicySpec
import qualified Seal.Security.ScrubSpec
import qualified Seal.Security.CommandSpec
import qualified Seal.Security.EnrollmentGrantSpec
import qualified Seal.Security.DaemonLockSpec
import qualified Seal.Security.AdoptionSpec
import qualified Seal.Command.HelpSpec
import qualified Seal.Command.ModelSpec
import qualified Seal.Command.ParseSpec
import qualified Seal.Command.ProviderSpec
import qualified Seal.Command.SessionSpec
import qualified Seal.Command.ServeSpec
import qualified Seal.Command.ShutdownSpec
import qualified Seal.Command.SkillSpec
import qualified Seal.Command.RepoSpec
import qualified Seal.Command.AgentSpec
import qualified Seal.Command.BackgroundSpec
import qualified Seal.Command.MachineSpec
import qualified Seal.Analyze.AnalyseSpec
import qualified Seal.Analyze.ContextSpec
import qualified Seal.Command.AnalyzeSpec
import qualified Seal.CapabilityScopingAnalyzeSpec
import qualified Seal.Analyze.RenderSpec
import qualified Seal.Command.CallSpec
import qualified Seal.Command.ChannelSpec
import qualified Seal.Command.SpecSpec
import qualified Seal.Command.TabSpec
import qualified Seal.Command.NewSpec
import qualified Seal.Config.BootPlanSpec
import qualified Seal.Config.CredentialsSpec
import qualified Seal.Config.FileSpec
import qualified Seal.Config.MigrateSpec
import qualified Seal.Config.MachinesSpec
import qualified Seal.Tools.Exec.MachineSpec
import qualified Seal.ISA.Ops.MachineSpec
import qualified Seal.ISA.Ops.MachineSchemaSpec
import qualified Seal.ISA.Ops.MachinePromptSpec
import qualified Seal.Gateway.MachineDisplaySpec
import qualified Seal.Gateway.SessionJsonSpec
import qualified Seal.ISA.DispatchMachineSpec
import qualified Seal.Config.SecuritySpec
import qualified Seal.Config.SecurityAccessControlSpec
import qualified Seal.Config.SecurityScopingFailSpec
import qualified Seal.CapabilityScopingWorkdirFsFailSpec
import qualified Seal.Vault.BackendSpec
import qualified Seal.Vault.ProvisionSpec
import qualified Seal.Setup.StateSpec
import qualified Seal.Gateway.SetupApiSpec
import qualified Seal.Gateway.BuildSpec
import qualified Seal.Vault.IdentityPathScopingFailSpec
import qualified Seal.Vault.CommandsSpec
import qualified Seal.IngestSpec
import qualified Seal.Channel.CliSpec
import qualified Seal.Channel.CapsSpec
import qualified Seal.Channel.WiringSpec
import qualified Seal.Channels.Chat.TypesSpec
import qualified Seal.Channels.CursorSpec
import qualified Seal.Channels.Chat.RouteSpec
import qualified Seal.Channels.Chat.LastRenderSpec
import qualified Seal.Channels.Chat.TabRenderSpec
import qualified Seal.Channels.Chat.RateLimitSpec
import qualified Seal.Channels.Chat.HttpClientSpec
import qualified Seal.Channels.Chat.WsClientSpec
import qualified Seal.Channels.Chat.WatchPersistSpec
import qualified Seal.Channels.Chat.BubbleSpec
import qualified Seal.Channels.Chat.LoopSpec
import qualified Seal.Channels.Chat.FrameSpec
import qualified Seal.Channels.Chat.SignalAdapterSpec
import qualified Seal.Channels.Chat.TelegramAdapterSpec
import qualified Seal.Channels.Chat.TelegramFetchSpec
import qualified Seal.Channels.Chat.TelegramCommandsSpec
import qualified Seal.Channels.Chat.AdmitSpec
import qualified Seal.Transcript.TypesSpec
import qualified Seal.Transcript.ConvSpec
import qualified Seal.Transcript.ConvIndexSpec
import qualified Seal.Transcript.EntriesSpec
import qualified Seal.Transcript.OriginSpec
import qualified Seal.Transcript.ToolPairingSpec
import qualified Seal.Transcript.ToolTallySpec
import qualified Seal.Transcript.InFlightSpec
import qualified Seal.Transcript.OpenQuestionSpec
import qualified Seal.Transcript.LastTurnSpec
import qualified Seal.Transcript.TurnFailureSpec
import qualified Seal.Transcript.ReconstructSpec
import qualified Seal.Handles.AskReplySpec
import qualified Seal.Handles.ChannelSpec
import qualified Seal.Handles.HarnessSpec
import qualified Seal.Handles.TabSpec
import qualified Seal.Handles.TranscriptSpec
import qualified Seal.Harness.IdSpec
import qualified Seal.Harness.RegistrySpec
import qualified Seal.Harness.ReconcileSpec
import qualified Seal.Harness.TmuxSpec
import qualified Seal.Harness.TmuxIOSpec
import qualified Seal.Harness.DiscoverySpec
import qualified Seal.Tabs.TypesSpec
import qualified Seal.TabsSpec
import qualified Seal.Tabs.PartitionSpec
import qualified Seal.Tabs.PersistSpec
import qualified Seal.Tabs.RelaySpec
import qualified Seal.Tabs.WizardSpec
import qualified Seal.Routing.RouteSpec
import qualified Seal.Memory.PathSpec
import qualified Seal.Memory.StoreSpec
import qualified Seal.Memory.EmbeddingSpec
import qualified Seal.Memory.EngramBackendSpec
import qualified Seal.Skills.TypesSpec
import qualified Seal.Cron.TypesSpec
import qualified Seal.Cron.StoreSpec
import qualified Seal.Cron.OperationsSpec
import qualified Seal.ISA.Ops.CronSpec
import qualified Seal.Cron.SchedulerSpec
import qualified Seal.Cron.ProgramSpec
import qualified Seal.Cron.RunnerSpec
import qualified Seal.Gateway.HealthSpec
import qualified Seal.Gateway.ToolResultPreviewSpec
import qualified Seal.VersionSpec
import qualified Seal.Skills.BackendSpec
import qualified Seal.Skills.BackendNoDirectFsFailSpec
import qualified Seal.Skills.PromptSpec
import qualified Seal.Skills.BuiltinsSpec
import qualified Seal.Agent.Def.TypesSpec
import qualified Seal.Agent.Def.BackendSpec
import qualified Seal.Agent.Def.BackendNoDirectFsFailSpec
import qualified Seal.Agent.PromptPartsSpec
import qualified Seal.Agent.Runtime.RegistrySpec
import qualified Seal.Agent.Runtime.Delegation.WorkerSpec
import qualified Seal.Agent.Runtime.Delegation.ProviderIdentitySpec
import qualified Seal.Agent.Runtime.Delegation.ConcurrentSpec
import qualified Seal.Agent.Runtime.AgentRecordSpec
import qualified Seal.Agent.Runtime.RunRecordSpec
import qualified Seal.ISA.Ops.MemorySpec
import qualified Seal.ISA.Ops.SkillsSpec
import qualified Seal.ISA.Ops.RepoSpec
import qualified Seal.ISA.Ops.AgentSpec
import qualified Seal.ISA.Ops.AgentHandoffSpec
import qualified Seal.ISA.Ops.SessionSpec
import qualified Seal.ISA.Ops.Session.SearchFilterSpec
import qualified Seal.ISA.Ops.Session.Wu5Spec
import qualified Seal.ISA.Ops.Session.Wu6Spec
import qualified Seal.ISA.Ops.Session.OwnTitleSpec
import qualified Seal.ISA.Ops.RegistrySpec
import qualified Seal.SourceControl.RepoSpec
import qualified Seal.SourceControl.RegistrySpec
import qualified Seal.SourceControl.AgentRegistrySpec
import qualified Seal.TestHelpers.SshAgentGuardSpec
import qualified Seal.TestHelpers.ArbitraryGuardSpec
import qualified Seal.Scripts.InstallScriptSpec
import qualified Seal.SourceControl.CloneSpec
import qualified Seal.SourceControl.AccessCheckSpec
import qualified Seal.SourceControl.RefAdvertSpec
import qualified Seal.Phase6aSpec
import qualified Seal.Phase6bSpec
import qualified Seal.Phase7aSpec
import qualified Seal.Phase5Spec
import qualified Seal.Phase4Spec
import qualified Seal.Signal.ConfigSpec
import qualified Seal.Telegram.ConfigSpec
import qualified Seal.Providers.AnthropicSpec
import qualified Seal.Providers.Anthropic.OAuthSpec
import qualified Seal.Providers.ClassSpec
import qualified Seal.Channels.ConfigSpec
import qualified Seal.Providers.OpenRouterSpec
import qualified Seal.Providers.OpenAIStreamSpec
import qualified Seal.Providers.OllamaSpec
import qualified Seal.Providers.OllamaCopySpec
import qualified Seal.Providers.OllamaReadinessSpec
import qualified Seal.Providers.OllamaReadinessProbeSpec
import qualified Seal.Command.ServeWiringSpec
import qualified Seal.Providers.ContextWindowSpec
import qualified Seal.Providers.RegistrySpec
import qualified Seal.Agent.LoopSpec

import qualified Seal.Agent.InjectionSpec
import qualified Seal.Agent.PeerNoticeSpec
import qualified Seal.Transcript.ConvIndexReadSpec
import qualified Seal.Agent.ImagesSpec
import qualified Seal.Agent.StreamTimeoutSpec

import qualified Seal.Agent.ContextUsageSpec
import qualified Seal.Agent.ContextCompactionSpec
import qualified Seal.Agent.ContextChoiceSpec
import qualified Seal.Agent.VccCompactionSpec
import qualified Seal.Agent.VccRecallSpec
import qualified Seal.Agent.ContextWarningSpec
import qualified Seal.ISA.DispatchSpec
import qualified Seal.RepoDiscoverySpec
import qualified Seal.ISA.IntegrationSpec
import qualified Seal.ISA.Ops.HumanSpec
import qualified Seal.ISA.Ops.FileSpec
import qualified Seal.ISA.Ops.ShellSpec
import qualified Seal.ISA.Ops.ProcessSpec
import qualified Seal.ISA.Ops.BrowserSpec
import qualified Seal.ISA.Ops.BinGitSpec
import qualified Seal.ISA.Ops.BinSpec
import qualified Seal.ISA.Ops.BinGhSpec
import qualified Seal.ISA.Ops.SearchSpec
import qualified Seal.ISA.Ops.PatchSpec
import qualified Seal.ISA.Ops.SecretSpec
import qualified Seal.ISA.RegistrySpec
import qualified Seal.ISA.RepeatDetectSpec
import qualified Seal.Logging.LoggerSpec
import qualified Seal.Logging.ExceptionsSpec
import qualified Seal.Tools.TimeoutSpec
import qualified Seal.Tools.OutputLogSpec
import qualified Seal.Tools.OutputTransformSpec
import qualified Seal.Tools.Exec.AbortSpec
import qualified Seal.Tools.Exec.HostKeyAdoptionSpec
import qualified Seal.Tools.Exec.TimeoutSpec

main :: IO ()
main = do
  fmt <- timingFormatter
  -- Force the profile guards' package root before any spec body runs: several
  -- specs move (or delete) the process CWD, after which a lazy resolution
  -- would read the wrong place and the guards would pass vacuously.
  Seal.CapabilityScopingAnalyzeSpec.prime
  withNoLeakedSshAgents $
    hspecWith defaultConfig
      { configFormat = Just fmt
      , configQuickCheckMaxSize = Just quickCheckMaxSize
      } specs

-- | A size ceiling for every QuickCheck property in the suite.
--
-- QuickCheck grows its size parameter from 0 to 100 over a run, and generated
-- values grow with it. Most generators cope, but any composite one built out
-- of bare 'listOf' multiplies per level: an unbounded @Text@ nested two lists
-- deep made a single generated @[Message]@ reach megabytes, turning a one-line
-- property into ~6 s and tens of GB of allocation. That one generator was 27 %
-- of the suite's total execution time.
--
-- The instance-level bounds in "Seal.TestHelpers.Arbitrary" fix the generator
-- that caused it. This is the backstop: a future generator that nests without
-- bounding still cannot make the suite pathologically slow, and the guard
-- spec ("Seal.TestHelpers.ArbitraryGuardSpec") fails loudly at the source.
-- Specs that need larger values ask for them at the call site with 'resize'.
-- See docs/test-suite-time-audit-2026-12-14.md.
quickCheckMaxSize :: Int
quickCheckMaxSize = 40

specs :: Spec
specs = do
  Seal.Core.ChannelKindSpec.spec
  Seal.Core.MessageSourceSpec.spec
  Seal.Core.AllowListSpec.spec
  Seal.Core.GroupNameSpec.spec
  Seal.Core.TypesSpec.spec
  Seal.Core.PagingSpec.spec
  Seal.Core.SystemPromptSpec.spec
  Seal.Core.TurnEngineChoiceSpec.spec
  Seal.Gateway.ConfigSpec.spec
  Seal.Gateway.EmbeddedSpec.spec
  Seal.Gateway.ProviderIconSpec.spec
  Seal.Gateway.ApiErrorSpec.spec
  Seal.Gateway.ApiRouteSpec.spec
  Seal.Gateway.DispatchRoutesSpec.spec
  Seal.Gateway.MachineKeygenSpec.spec
  Seal.Gateway.MachineKeysSpec.spec
  Seal.Gateway.AccessControlSpec.spec
  Seal.Gateway.OriginGuardSpec.spec
  Seal.Gateway.MutationGuardSpec.spec
  Seal.Gateway.AuditSpec.spec
  Seal.Command.AccessControlSpec.spec
  Seal.Gateway.ApiSpec.spec
  Seal.Gateway.ApiFilesSpec.spec
  Seal.Gateway.ApiFilesSiteSpec.spec
  -- NOTE: ApiTranscriptSpec exports specWith (it needs a shared state dir)
  -- and is not wired into this runner — a pre-existing gap, unrelated to the
  -- transcript-resolution change. Tracked separately rather than changed here.
  Seal.Gateway.SubagentsSpec.spec
  Seal.Gateway.SubagentsSpec.routeSpec
  Seal.Gateway.ApiTranscriptOwnMetaSpec.spec
  Seal.Gateway.MediaTypeSpec.spec
  Seal.Gateway.SitePreviewSpec.spec
  Seal.Gateway.SitePreviewOriginSpec.spec
  Seal.Gateway.AttachmentsSpec.spec
  Seal.Gateway.AttachmentSettingsSpec.spec
  Seal.Gateway.ContextSettingsSpec.spec
  Seal.AttachmentSpec.spec
  Seal.Gateway.ApiIntegrationSpec.spec
  Seal.Gateway.AgentIntegrationSpec.spec
  Seal.Gateway.BroadcastSpec.spec
  Seal.Gateway.EntryCursorSpec.spec
  Seal.Gateway.PatIngestionSpec.spec
  Seal.Gateway.SendSpec.spec
  Seal.Gateway.SendSpec.turnFailureSpec
  Seal.Gateway.SendSpec.peerNotifySpec
  Seal.Gateway.SendPlainSpec.spec
  Seal.Gateway.ServerSpec.spec
  Seal.Gateway.StreamBrokerSpec.spec
  Seal.Gateway.StreamSpec.spec
  Seal.Gateway.StreamHealthSpec.spec
  Seal.Gateway.TranscriptSpec.spec
  Seal.Gateway.OpenApiSpec.spec
  Seal.Util.AppendLogSpec.spec
  Seal.Util.StrictIOSpec.spec
  Seal.AppMainSpec.spec
  Seal.Session.BranchSpec.spec
  Seal.Session.MachineSpec.spec
  Seal.Session.MachineRoutingSpec.spec
  Seal.Session.MetaSpec.spec
  Seal.Session.AgentMetaCacheSpec.spec
  Seal.Session.ExecCacheSpec.spec
  Seal.Session.MarkSpec.spec
  Seal.Session.TitleSpec.spec
  Seal.Session.StoreSpec.spec
  Seal.Session.SearchSpec.spec
  Seal.Session.LogSpec.spec
  Seal.Session.LockSpec.spec
  Seal.Session.LockFocusSpec.spec
  Seal.Text.LineFileSpec.spec
  Seal.Tools.Exec.CaptureLocalSpec.spec
  Seal.Tools.Exec.CaptureRemoteSpec.spec
  Seal.Tools.Exec.CaptureSpec.spec
  Seal.Tools.Exec.TypesSpec.spec
  Seal.Tools.Exec.UntrustedSpec.spec
  Seal.Tools.Exec.UntrustedIORemoteSpec.spec
  Seal.Tools.Exec.UntrustedIOUploadSpec.spec
  Seal.Tools.Exec.LocalSpec.spec
  Seal.Tools.Exec.ProgramRunSpec.spec
  Seal.Tools.Exec.HardenedBuildSpec.spec
  Seal.Tools.Exec.ExecErrorMappingSpec.spec
  Seal.Tools.Exec.SelfKeyGuardSpec.spec
  Seal.Tools.Exec.LogRedactionSpec.spec
  Seal.Tools.Exec.MachineProbeSpec.spec
  Seal.Tools.Exec.RemoteSpec.spec
  Seal.Tools.ArgsSpec.spec
  Seal.Tools.Ssh.AgentSpec.spec
  Seal.Tools.Exec.CapabilityScopingFailSpec.spec
  Seal.Tools.Exec.UIOSpec.spec
  Seal.Tools.Exec.UIOParitySpec.spec
  Seal.Tools.Exec.WorkdirFsSpec.spec
  Seal.Tools.Exec.FileExplorerSpec.spec
  Seal.ISA.Ops.UIOUnrestrictedFailSpec.spec
  Seal.ISA.Ops.UIOConstructionFailSpec.spec
  Seal.Web.SearchSpec.spec
  Seal.Web.FetchSpec.spec
  Seal.Web.UrlSafetySpec.spec
  Seal.Config.WorkdirSpec.spec
  Seal.Media.ImageSpec.spec
  Seal.Media.TtsSpec.spec
  Seal.ConfigSpec.spec
  Seal.Config.PathsSpec.spec
  Seal.Config.PathsReadDirSpec.spec
  Seal.Config.TemplatesSpec.spec
  Seal.Security.CryptoSpec.spec
  Seal.Security.WebAuthnSpec.spec
  Seal.Security.TlsCertSpec.spec
  Seal.Security.WebAuthn.CborSpec.spec
  Seal.Security.WebAuthn.DerSpec.spec
  Seal.Security.PathSpec.spec
  Seal.Security.SecretsSpec.spec
  Seal.Security.Vault.AgeSpec.spec
  Seal.Security.VaultSpec.spec
  Seal.Security.PolicySpec.spec
  Seal.Security.ScrubSpec.spec
  Seal.Security.CommandSpec.spec
  Seal.Security.EnrollmentGrantSpec.spec
  Seal.Security.DaemonLockSpec.spec
  Seal.Security.AdoptionSpec.spec
  Seal.Command.HelpSpec.spec
  Seal.Command.ModelSpec.spec
  Seal.Command.ParseSpec.spec
  Seal.Command.ProviderSpec.spec
  Seal.Command.SessionSpec.spec
  Seal.Command.ServeSpec.spec
  Seal.Command.ShutdownSpec.spec
  Seal.Command.SkillSpec.spec
  Seal.Command.RepoSpec.spec
  Seal.Command.AgentSpec.spec
  Seal.Command.BackgroundSpec.spec
  Seal.Command.MachineSpec.spec
  Seal.Analyze.AnalyseSpec.spec
  Seal.Analyze.ContextSpec.spec
  Seal.Command.AnalyzeSpec.spec
  Seal.CapabilityScopingAnalyzeSpec.spec
  Seal.Analyze.RenderSpec.spec
  Seal.Command.CallSpec.spec
  Seal.Command.ChannelSpec.spec
  Seal.Command.SpecSpec.spec
  Seal.Command.TabSpec.spec
  Seal.Command.NewSpec.spec
  Seal.Config.BootPlanSpec.spec
  Seal.Config.CredentialsSpec.spec
  Seal.Config.FileSpec.spec
  Seal.Tools.Exec.MachineSpec.spec
  Seal.ISA.Ops.MachineSpec.spec
  Seal.ISA.Ops.MachineSchemaSpec.spec
  Seal.ISA.Ops.MachinePromptSpec.spec
  Seal.Gateway.MachineDisplaySpec.spec
  Seal.Gateway.SessionJsonSpec.spec
  Seal.ISA.DispatchMachineSpec.spec
  Seal.Config.MigrateSpec.spec
  Seal.Config.MachinesSpec.spec
  Seal.Config.SecuritySpec.spec
  Seal.Config.SecurityAccessControlSpec.spec
  Seal.Config.SecurityScopingFailSpec.spec
  Seal.CapabilityScopingWorkdirFsFailSpec.spec
  Seal.Vault.BackendSpec.spec
  Seal.Vault.ProvisionSpec.spec
  Seal.Setup.StateSpec.spec
  Seal.Gateway.SetupApiSpec.spec
  Seal.Gateway.BuildSpec.spec
  Seal.Vault.IdentityPathScopingFailSpec.spec
  Seal.Vault.CommandsSpec.spec
  Seal.IngestSpec.spec
  Seal.Channel.CliSpec.spec
  Seal.Channel.CapsSpec.spec
  Seal.Channel.WiringSpec.spec
  Seal.Channels.Chat.TypesSpec.spec
  Seal.Channels.CursorSpec.spec
  Seal.Channels.Chat.RouteSpec.spec
  Seal.Channels.Chat.LastRenderSpec.spec
  Seal.Channels.Chat.TabRenderSpec.spec
  Seal.Channels.Chat.RateLimitSpec.spec
  Seal.Channels.Chat.HttpClientSpec.spec
  Seal.Channels.Chat.WsClientSpec.spec
  Seal.Channels.Chat.WatchPersistSpec.spec
  Seal.Channels.Chat.BubbleSpec.spec
  Seal.Channels.Chat.LoopSpec.spec
  Seal.Channels.Chat.FrameSpec.spec
  Seal.Channels.Chat.SignalAdapterSpec.spec
  Seal.Channels.Chat.TelegramAdapterSpec.spec
  Seal.Channels.Chat.TelegramFetchSpec.spec
  Seal.Channels.Chat.TelegramCommandsSpec.spec
  Seal.Channels.Chat.AdmitSpec.spec
  Seal.Transcript.TypesSpec.spec
  Seal.Transcript.ConvSpec.spec
  Seal.Transcript.ConvIndexSpec.spec
  Seal.Transcript.EntriesSpec.spec
  Seal.Transcript.OriginSpec.spec
  Seal.Transcript.ToolPairingSpec.spec
  Seal.Transcript.ToolTallySpec.spec
  Seal.Transcript.InFlightSpec.spec
  Seal.Transcript.OpenQuestionSpec.spec
  Seal.Transcript.LastTurnSpec.spec
  Seal.Transcript.TurnFailureSpec.spec
  Seal.Transcript.ReconstructSpec.spec
  Seal.Handles.AskReplySpec.spec
  Seal.Handles.ChannelSpec.spec
  Seal.Handles.HarnessSpec.spec
  Seal.Handles.TabSpec.spec
  Seal.Handles.TranscriptSpec.spec
  Seal.Harness.IdSpec.spec
  Seal.Harness.RegistrySpec.spec
  Seal.Harness.ReconcileSpec.spec
  Seal.Harness.TmuxSpec.spec
  Seal.Harness.TmuxIOSpec.spec
  Seal.Harness.DiscoverySpec.spec
  Seal.Tabs.TypesSpec.spec
  Seal.TabsSpec.spec
  Seal.Tabs.PartitionSpec.spec
  Seal.Tabs.PersistSpec.spec
  Seal.Tabs.RelaySpec.spec
  Seal.Tabs.WizardSpec.spec
  Seal.Routing.RouteSpec.spec
  Seal.Memory.PathSpec.spec
  Seal.Memory.StoreSpec.spec
  Seal.Memory.EmbeddingSpec.spec
  Seal.Memory.EngramBackendSpec.spec
  Seal.Skills.TypesSpec.spec
  Seal.Cron.TypesSpec.spec
  Seal.Cron.StoreSpec.spec
  Seal.Cron.OperationsSpec.spec
  Seal.ISA.Ops.CronSpec.spec
  Seal.Cron.SchedulerSpec.spec
  Seal.Cron.ProgramSpec.spec
  Seal.Cron.RunnerSpec.spec
  Seal.Gateway.HealthSpec.spec
  Seal.Gateway.ToolResultPreviewSpec.spec
  Seal.VersionSpec.spec
  Seal.Skills.BackendSpec.spec
  Seal.Skills.PromptSpec.spec
  Seal.Skills.BuiltinsSpec.spec
  Seal.Agent.Def.TypesSpec.spec
  Seal.Agent.Def.BackendSpec.spec
  Seal.Agent.Def.BackendNoDirectFsFailSpec.spec
  Seal.Skills.BackendNoDirectFsFailSpec.spec
  Seal.Agent.PromptPartsSpec.spec
  Seal.Agent.Runtime.RegistrySpec.spec
  Seal.Agent.Runtime.Delegation.WorkerSpec.spec
  Seal.Agent.Runtime.Delegation.ProviderIdentitySpec.spec
  Seal.Agent.Runtime.Delegation.ConcurrentSpec.spec
  Seal.Agent.Runtime.AgentRecordSpec.spec
  Seal.Agent.Runtime.RunRecordSpec.spec
  Seal.ISA.Ops.MemorySpec.spec
  Seal.ISA.Ops.SkillsSpec.spec
  Seal.ISA.Ops.RepoSpec.spec
  Seal.ISA.Ops.AgentSpec.spec
  Seal.ISA.Ops.AgentHandoffSpec.spec
  Seal.ISA.Ops.SessionSpec.spec
  Seal.ISA.Ops.Session.SearchFilterSpec.spec
  Seal.ISA.Ops.Session.Wu5Spec.spec
  Seal.ISA.Ops.Session.Wu6Spec.spec
  Seal.ISA.Ops.Session.OwnTitleSpec.spec
  Seal.ISA.Ops.RegistrySpec.spec
  Seal.SourceControl.RepoSpec.spec
  Seal.SourceControl.RegistrySpec.spec
  Seal.SourceControl.AgentRegistrySpec.spec
  Seal.TestHelpers.SshAgentGuardSpec.spec
  Seal.TestHelpers.ArbitraryGuardSpec.spec
  Seal.Scripts.InstallScriptSpec.spec
  Seal.SourceControl.CloneSpec.spec
  Seal.SourceControl.AccessCheckSpec.spec
  Seal.SourceControl.RefAdvertSpec.spec
  Seal.Phase6aSpec.spec
  Seal.Phase6bSpec.spec
  Seal.Phase7aSpec.spec
  Seal.Phase5Spec.spec
  Seal.Phase4Spec.spec
  Seal.Signal.ConfigSpec.spec
  Seal.Telegram.ConfigSpec.spec
  Seal.Channels.ConfigSpec.spec
  Seal.Providers.AnthropicSpec.spec
  Seal.Providers.Anthropic.OAuthSpec.spec
  Seal.Providers.ClassSpec.spec
  Seal.Providers.ContextWindowSpec.spec
  Seal.Providers.OllamaSpec.spec
  Seal.Providers.OllamaCopySpec.spec
  Seal.Providers.OllamaReadinessSpec.spec
  Seal.Providers.OllamaReadinessProbeSpec.spec
  Seal.Command.ServeWiringSpec.spec
  Seal.Providers.OpenRouterSpec.spec
  Seal.Providers.OpenAIStreamSpec.spec
  Seal.Providers.RegistrySpec.spec
  Seal.Agent.LoopSpec.spec

  Seal.Agent.InjectionSpec.spec
  Seal.Agent.PeerNoticeSpec.spec
  Seal.Transcript.ConvIndexReadSpec.spec
  Seal.Agent.ImagesSpec.spec
  Seal.Agent.StreamTimeoutSpec.spec

  Seal.Agent.ContextUsageSpec.spec
  Seal.Agent.ContextCompactionSpec.spec
  Seal.Agent.ContextChoiceSpec.spec
  Seal.Agent.VccCompactionSpec.spec
  Seal.Agent.VccRecallSpec.spec
  Seal.Agent.ContextWarningSpec.spec
  Seal.ISA.DispatchSpec.spec
  Seal.ISA.IntegrationSpec.spec
  Seal.ISA.Ops.HumanSpec.spec
  Seal.ISA.Ops.FileSpec.spec
  Seal.ISA.Ops.ShellSpec.spec
  Seal.ISA.Ops.BinGitSpec.spec
  Seal.ISA.Ops.ProcessSpec.spec
  Seal.ISA.Ops.BrowserSpec.spec
  Seal.ISA.Ops.BinSpec.spec
  Seal.ISA.Ops.BinGhSpec.spec
  Seal.ISA.Ops.SearchSpec.spec
  Seal.ISA.Ops.PatchSpec.spec
  Seal.RepoDiscoverySpec.spec
  Seal.ISA.Ops.SecretSpec.spec
  Seal.ISA.RegistrySpec.spec
  Seal.ISA.RepeatDetectSpec.spec
  Seal.Logging.LoggerSpec.spec
  Seal.Logging.ExceptionsSpec.spec
  Seal.Logging.ExceptionsSpec.forkIOLoggedSpec
  Seal.Audit.LogSpec.spec
  Seal.Tools.TimeoutSpec.spec
  Seal.Tools.OutputLogSpec.spec
  Seal.Tools.OutputTransformSpec.spec
  Seal.Tools.Exec.AbortSpec.spec
  Seal.Tools.Exec.HostKeyAdoptionSpec.spec
  Seal.Tools.Exec.TimeoutSpec.spec
