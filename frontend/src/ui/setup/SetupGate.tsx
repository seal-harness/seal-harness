import { useEffect, useState, type ReactNode } from 'react'
import { sendMessage } from '../../core/api/sessions'
import { newSession } from '../../core/api/setup'
import { createSetupFlow, stepOf } from '../../core/setup/flow'
import { usePorts, useStore } from '../bind/core'
import { navigate } from '../shell/router'
import { testOutcome } from './ConnectResult'
import { DoneStep } from './DoneStep'
import { vaultClosed, type ConnectState, type RepoStepState } from '../../core/setup/flow'
import type { ProviderCard } from '../../core/api/setup'
import { FailCard, Frame, type RailStep } from './parts'
import { MachineStep } from './MachineStep'
import { ProviderStep } from './ProviderStep'
import { RepositoryStep } from './RepositoryStep'
import { providerName } from './providers'
import { setupRail } from './rail'
import { VAULT_FAILED, VaultStep } from './VaultStep'

/**
 * First-run setup, after the access gate. A browser that finds setup already
 * complete goes straight to the app; one that starts setup stays here until
 * the person leaves the last page.
 */
export function SetupGate({ isProtected, children }: { isProtected: boolean; children: ReactNode }) {
  const ports = usePorts()
  const [flow] = useState(() => createSetupFlow(ports))
  const s = useStore(flow)

  // Read once; the steps have a "check again" button (no reload on window focus).
  useEffect(() => { void flow.reload() }, [flow])

  if (s.open) return <>{children}</>
  if (s.page === null || s.data === null) {
    return (
      <Frame subtitle="First-run setup">
        {s.load === 'failed' && s.error?.status === 403 ? (
          <div className="onb-content">
            <FailCard title="Set up access first" actions={<button type="button" className="btn btn-primary" onClick={() => void flow.reload()}>Check again</button>}>
              <div className="muted">Seal answers setup questions only once access to this page is set up. In a terminal on the machine that runs Seal Harness, run <span className="code">seal access-control enroll</span> and open the link it prints, then check again.</div>
            </FailCard>
          </div>
        ) : s.load === 'failed' && s.error ? (
          <div className="onb-content">
            <FailCard title="Seal did not report its setup state" actions={<button type="button" className="btn btn-primary" onClick={() => void flow.reload()}>Try again</button>}
              details={{ summary: s.error.status ? `Answered with HTTP ${s.error.status}` : 'No answer', lines: [`GET /api/setup: ${s.error.message}`] }}>
              <div className="muted">{s.error.message}</div>
            </FailCard>
          </div>
        ) : <p className="hint" aria-live="polite">Checking setup…</p>}
      </Frame>
    )
  }

  const card = s.data.providers.find((c) => c.id === s.provider)
  const passkey = isProtected ? { hint: 'Passkey registered' } : { hint: 'Not protected', tone: 'warn' as const }
  const vaultCode = stepOf(s.data, 'vault')?.code
  const vaultShut = vaultCode === 'vault_locked' || vaultCode === 'vault_not_open'
  const done = {
    passkey,
    vault: { hint: vaultShut ? 'Created · locked right now' : 'Vault open', tone: vaultShut ? ('warn' as const) : undefined },
    provider: providerHint(s.connect, card),
    repository: s.data.steps.find((st) => st.id === 'repository')?.status === 'ready'
      ? { hint: 'Set up' }
      : { hint: 'Not set up', tone: 'faint' as const },
    machines: s.data.machine_count > 0
      ? { hint: s.data.machine_count === 1 ? '1 machine' : `${s.data.machine_count} machines` }
      : { hint: 'Not set up', tone: 'faint' as const },
  }

  // Finished steps can be opened again from the rail. Keyed by id, not by
  // position, so a step inserted earlier cannot silently move a back link.
  const back = (rail: RailStep[]): RailStep[] => rail.map((r) => (r.state !== 'done' ? r
    : r.id === 'provider' ? { ...r, onOpen: flow.toProvider }
    : r.id === 'repository' ? { ...r, onOpen: flow.toRepository }
    : r.id === 'machines' ? { ...r, onOpen: flow.toMachines }
    : r))

  switch (s.page) {
    case 'vault':
      return <VaultStep rail={setupRail('vault', done, s.vaultFailure ? VAULT_FAILED[s.vaultFailure.kind] : false)} step={stepOf(s.data, 'vault')} busy={s.vaultBusy} failure={s.vaultFailure}
        onCreate={(spec) => void flow.createVault(spec)} onReopen={() => void flow.reopenVault()} onReload={() => void flow.reload()}
        onUseKey={(input) => void flow.useKey(input)} onStartOver={(spec) => void flow.startOver(spec)}
        onNext={flow.toProvider} />
    case 'provider':
      // Keyed by the chosen provider: a different provider is a different page,
      // so a key typed for one can never be submitted under another.
      return <ProviderStep key={s.provider ?? 'none'} rail={back(setupRail('provider', done, providerFailed(s.connect)))} providers={s.data.providers}
        selected={s.provider} loading={s.load === 'loading'} skipFailure={s.skipFailure} state={s.connect}
        vaultReady={stepOf(s.data, 'vault')?.status === 'ready'}
        onSelect={flow.selectProvider} onConnect={(input) => void flow.connect(input)} onTest={() => void flow.test()}
        onFinish={() => void flow.finish()} onBack={flow.backToVault} onReopen={() => void flow.reopenForKey()}
        onToVault={flow.toVault} onChooseModel={async (m) => (await flow.chooseModel(m)).ok}
        onCheckAgain={() => void flow.reload()} onOtherAddress={() => addressField()}
        onSkip={() => void flow.skip()} />
    case 'repository':
      return <RepositoryStep rail={setupRail('repository', done, repoFailed(s.repo))} step={stepOf(s.data, 'repository')}
        state={s.repo} onAdd={(f) => void flow.addRepo(f)} onCheck={() => void flow.checkRepo()}
        onReplace={(t) => void flow.replaceToken(t)} onNext={flow.toMachines} onSkip={flow.skipRepo} onAddAnother={flow.addAnother}
        onReopen={() => void flow.reopenForKey()} />
    case 'machines':
      return <MachineStep rail={setupRail('machines', done)} step={stepOf(s.data, 'machines')}
        reach={s.data.reached_machines} allowLocalhost={s.data.allow_localhost}
        recorded={s.data.local_execution_recorded} hardened={s.data.hardened_build}
        busy={s.localBusy} failure={s.localFailure} defaultFailed={s.localDefaultFailed} choice={s.localChoice}
        onRecord={(allow) => void flow.setLocalAllowed(allow)} onStage={flow.stageLocal}
        onAdded={() => void flow.reload()} onContinue={flow.skipMachines} onSkip={flow.skipMachines}
        onReopen={() => void flow.reopenForKey()} onReload={() => void flow.reload()} />
    case 'done':
      return <DoneStep rail={back(setupRail('done', done))} data={s.data} isProtected={isProtected} card={card} connect={s.connect}
        repos={s.repos}
        onOpen={flow.enter} onCheckAgain={() => void flow.recheck()} onFixVault={flow.toVault} onFixProvider={flow.toProvider} onFixRepo={flow.toRepository} onFixMachines={flow.toMachines}
        onSend={async (text) => {
          const created = await newSession(ports)
          if (!created.ok) return created.error.message
          const sent = await sendMessage(ports, created.value.session_id, text)
          if (!sent.ok) return sent.error.message
          navigate({ page: 'session', id: created.value.session_id })
          flow.enter()
          return null
        }} />
  }
}

/** Focus the address field: "Use Ollama on another machine" now that the field
 *  is on this page rather than on a page of its own. */
const addressField = (): void => { document.getElementById('connect-address')?.focus() }

/** A failed save-and-test, as the rail words it, or false. */
function providerFailed(state: ConnectState): string | false {
  const closed = vaultClosed(state)
  if (closed) return closed === 'locked' ? 'Key not saved (vault locked)' : 'Key not saved (no vault)'
  switch (testOutcome(state)) {
    case 'key-rejected': return 'Key rejected'
    case 'unreachable': return 'Couldn’t reach it'
    // A throttled test is not a failure: the step stays current.
    case 'rate-limited': return false
    case 'other': return 'Needs attention'
    default: return state.phase === 'failed' ? 'Needs attention' : false
  }
}

/** The rail's line for the repository step, when its access check did not pass. */
function repoFailed(state: RepoStepState): string | false {
  if (state.phase !== 'added') return false
  if (state.check.phase === 'checking') return false
  if (state.check.phase === 'failed') return 'Not checked'
  return state.check.result.ok ? false : 'Can’t read it'
}


/**
 * The rail's line for the provider step: the chosen provider and how its key
 * stands. One function for what three used to say separately — the chosen
 * name, a failed test, and a throttled one that is neither a pass nor a failure.
 */
function providerHint(state: ConnectState, card: ProviderCard | undefined): { hint: string; tone?: 'warn' } {
  if (!card) return { hint: 'Chosen' }
  const name = providerName(card)
  const closed = vaultClosed(state)
  if (closed) return { hint: closed === 'locked' ? 'Key not saved (vault locked)' : 'Key not saved (no vault)', tone: 'warn' }
  switch (testOutcome(state)) {
    case 'key-rejected': return { hint: 'Key rejected', tone: 'warn' }
    case 'unreachable': return { hint: `${state.phase === 'test-failed' && state.saved ? 'Key saved · ' : ''}Couldn’t reach it`, tone: 'warn' }
    // A throttled test is not a failure: the key is saved, merely untested.
    case 'rate-limited': return { hint: state.phase === 'test-failed' && state.saved ? 'Key saved · not tested' : 'Not tested', tone: 'warn' }
    case 'other': return { hint: 'Needs attention', tone: 'warn' }
  }
  if (state.phase === 'connected') {
    if (!state.verified) return { hint: 'Saved, not checked', tone: 'warn' }
    return { hint: state.models !== null ? `${name} · ${state.models} ${state.models === 1 ? 'model' : 'models'}` : name }
  }
  return { hint: name }
}
