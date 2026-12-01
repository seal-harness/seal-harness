import { useEffect, useState, type ReactNode } from 'react'
import { sendMessage } from '../../core/api/sessions'
import { newSession } from '../../core/api/setup'
import { createSetupFlow, stepOf } from '../../core/setup/flow'
import { usePorts, useStore } from '../bind/core'
import { navigate } from '../shell/router'
import { connectFailed } from './ConnectResult'
import { ConnectStep } from './ConnectStep'
import { DoneStep } from './DoneStep'
import type { ConnectState } from '../../core/setup/flow'
import { FailCard, Frame, type RailStep } from './parts'
import { ProviderStep } from './ProviderStep'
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
            <FailCard title="Set up access first" actions={<button type="button" className="btn btn-sm btn-primary" onClick={() => void flow.reload()}>Check again</button>}>
              <div className="muted">Seal answers setup questions only once access to this page is set up. In a terminal on the machine that runs Seal Harness, run <span className="code">seal access-control enroll</span> and open the link it prints, then check again.</div>
            </FailCard>
          </div>
        ) : s.load === 'failed' && s.error ? (
          <div className="onb-content">
            <FailCard title="Seal did not report its setup state" actions={<button type="button" className="btn btn-sm btn-primary" onClick={() => void flow.reload()}>Try again</button>}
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
    provider: { hint: card ? providerName(card) : 'Chosen' },
    connect: connectedHint(s.connect),
  }

  // Finished steps after the vault can be opened again from the rail.
  const back = (rail: RailStep[]): RailStep[] => rail.map((r, i) => (r.state !== 'done' ? r
    : i === 2 ? { ...r, onOpen: flow.back }
    : i === 3 && card ? { ...r, onOpen: flow.toKey }
    : r))

  switch (s.page) {
    case 'vault':
      return <VaultStep rail={setupRail('vault', done, s.vaultFailure ? VAULT_FAILED[s.vaultFailure.kind] : false)} step={stepOf(s.data, 'vault')} busy={s.vaultBusy} failure={s.vaultFailure}
        onCreate={(spec) => void flow.createVault(spec)} onReopen={() => void flow.reopenVault()} onReload={() => void flow.reload()} />
    case 'provider':
      return <ProviderStep rail={setupRail('provider', done)} providers={s.data.providers} selected={s.provider} loading={s.load === 'loading'} skipFailure={s.skipFailure}
        onSelect={flow.selectProvider} onContinue={() => flow.toConnect()} onCheckAgain={() => void flow.reload()}
        onOtherAddress={() => flow.toConnect(true)} onSkip={() => void flow.skip()} />
    case 'connect':
      if (!card) return null
      return <ConnectStep rail={back(connectRail(setupRail('connect', done, connectFailed(s.connect, providerName(card))), s.connect))} card={card} state={s.connect}
        onConnect={(input) => void flow.connect(input)} onTest={() => void flow.test()} onBack={flow.back} onFinish={() => void flow.finish()}
        onReopen={() => void flow.reopenForKey()} onToVault={flow.toVault} onChooseModel={async (m) => (await flow.chooseModel(m)).ok} />
    case 'done':
      return <DoneStep rail={back(setupRail('done', done))} data={s.data} isProtected={isProtected} card={card} connect={s.connect}
        onOpen={flow.enter} onCheckAgain={() => void flow.recheck()} onFixVault={flow.toVault} onFixProvider={flow.toKey}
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

/** A throttled test leaves the step current, with a hint that the key isn't tested. */
function connectRail(rail: RailStep[], state: ConnectState): RailStep[] {
  if (state.phase !== 'test-failed' || state.cause !== 'provider-rate-limited') return rail
  return rail.map((r, i) => (i === rail.length - 1 ? { ...r, hint: state.saved ? 'Key saved · not tested' : 'Not tested' } : r))
}

/** The rail's line for a finished connect step: "Connected" only when Seal really asked the provider. */
function connectedHint(state: ConnectState): { hint: string; tone?: 'warn' } {
  if (state.phase !== 'connected') return { hint: 'Saved, not tested', tone: 'warn' }
  if (!state.verified) return { hint: 'Saved, not checked', tone: 'warn' }
  return { hint: state.models !== null ? `Connected · ${state.models} ${state.models === 1 ? 'model' : 'models'}` : 'Connected' }
}
